param(
  [Parameter(Mandatory = $true)][string]$DiffFile,
  [Parameter(Mandatory = $true)][string]$OutDir,
  [int]$MaxLinesPerSlice = 150,
  [int]$MaxSlices = 6
)
$ErrorActionPreference = 'Stop'

function Get-Sha256([string]$Value) {
  $sha = [Security.Cryptography.SHA256]::Create()
  return [BitConverter]::ToString($sha.ComputeHash([Text.Encoding]::UTF8.GetBytes($Value))).Replace('-', '').ToLowerInvariant()
}

function Get-DiffFileName([string]$HeaderLine) {
  if ($HeaderLine -match '^diff --git a/(\S+) b/(\S+)') { return $Matches[2] }
  return 'unknown'
}

function Fail([string]$Message, [int]$Code) {
  [Console]::Error.WriteLine('deepseek-slice: ' + $Message)
  exit $Code
}

$text = [IO.File]::ReadAllText($DiffFile, [Text.Encoding]::UTF8) -replace "`r`n", "`n"
$lines = @($text -split "`n")
if ($lines.Count -gt 0 -and $lines[-1] -eq '') { $lines = @($lines[0..($lines.Count - 2)]) }
$total = $lines.Count
if ($total -eq 0) { Fail 'empty diff' 2 }
$diffHash = Get-Sha256 ($lines -join "`n")

$blocks = @()
$current = $null
for ($k = 0; $k -lt $total; $k++) {
  if ($lines[$k] -match '^diff --git ') {
    if ($current) { $blocks += $current }
    $current = @{ Start = $k; Lines = @($lines[$k]) }
  } elseif ($current) {
    $current.Lines += $lines[$k]
  }
}
if ($current) { $blocks += $current }
if ($blocks.Count -eq 0) { $blocks = @(@{ Start = 0; Lines = @($lines) }) }

$slices = @()
foreach ($block in $blocks) {
  $bl = @($block.Lines)
  $hunkStarts = @()
  for ($j = 0; $j -lt $bl.Count; $j++) { if ($bl[$j] -match '^@@') { $hunkStarts += $j } }
  if ($hunkStarts.Count -eq 0) {
    # binary / rename / empty file: keep the whole block as one slice
    $slices += @{ File = (Get-DiffFileName $bl[0]); Text = @($bl); Start = $block.Start + 1; End = $block.Start + $bl.Count; Hunks = 0; Contexts = @() }
    continue
  }
  $header = @($bl[0..($hunkStarts[0] - 1)])
  $hunks = @()
  for ($h = 0; $h -lt $hunkStarts.Count; $h++) {
    $hs = $hunkStarts[$h]
    $he = if ($h + 1 -lt $hunkStarts.Count) { $hunkStarts[$h + 1] - 1 } else { $bl.Count - 1 }
    $hunkLines = @($bl[$hs..$he])
    if ($hunkLines.Count -gt $MaxLinesPerSlice) {
      Fail ('single hunk exceeds MaxLinesPerSlice at diff line ' + ($block.Start + $hs + 1)) 2
    }
    $hunks += @{ Off = $hs; Lines = $hunkLines; Ctx = (($bl[$hs] -replace '^@@[^@]*@@\s*', '').Trim()) }
  }
  $groups = @()
  $group = @()
  $groupLines = 0
  foreach ($h in $hunks) {
    if ($group.Count -gt 0 -and ($groupLines + $h.Lines.Count) -gt $MaxLinesPerSlice) {
      $groups += , @($group)
      $group = @()
      $groupLines = 0
    }
    $group += $h
    $groupLines += $h.Lines.Count
  }
  if ($group.Count -gt 0) { $groups += , @($group) }

  for ($g = 0; $g -lt $groups.Count; $g++) {
    $grp = @($groups[$g])
    $body = @($header)
    $ctx = @()
    foreach ($h in $grp) { $body += $h.Lines; if ($h.Ctx) { $ctx += $h.Ctx } }
    $minOff = $grp[0].Off
    $maxOff = $grp[-1].Off + $grp[-1].Lines.Count - 1
    $start = if ($g -eq 0) { $block.Start + 1 } else { $block.Start + $minOff + 1 }
    $end = if ($g -eq $groups.Count - 1) { $block.Start + $bl.Count } else { $block.Start + $maxOff + 1 }
    $slices += @{ File = (Get-DiffFileName $header[0]); Text = $body; Start = $start; End = $end; Hunks = $grp.Count; Contexts = $ctx }
  }
}

if ($slices.Count -gt $MaxSlices) {
  Fail ('slice count ' + $slices.Count + ' exceeds MaxSlices ' + $MaxSlices + '; split by hand or raise the limit') 3
}

$expected = 1
foreach ($s in $slices) {
  if ($s.Start -ne $expected) { Fail ('slice range gap/overlap at diff line ' + $s.Start + ' (expected ' + $expected + ')') 4 }
  $expected = $s.End + 1
}
if ($expected -ne ($total + 1)) { Fail ('slice range does not cover full diff: covered ' + ($expected - 1) + ' of ' + $total) 4 }

if (-not (Test-Path -LiteralPath $OutDir)) { [void](New-Item -ItemType Directory -Path $OutDir -Force) }
$utf8 = New-Object Text.UTF8Encoding($false)
$manifest = @()
for ($i = 0; $i -lt $slices.Count; $i++) {
  $id = ('slice-{0:D2}' -f ($i + 1))
  $s = $slices[$i]
  $sliceText = ($s.Text -join "`n") + "`n"
  [IO.File]::WriteAllText((Join-Path $OutDir ($id + '.diff')), $sliceText, $utf8)
  $manifest += @{ id = $id; file = $s.File; diff_start = $s.Start; diff_end = $s.End; hunk_count = $s.Hunks; sha256 = (Get-Sha256 $sliceText); contexts = @($s.Contexts) }
  Write-Host ($id + '  lines ' + $s.Start + '-' + $s.End + '  ' + $s.File + '  hunks=' + $s.Hunks)
}
$doc = [ordered]@{
  diff_file = ([IO.Path]::GetFullPath($DiffFile))
  diff_sha256 = $diffHash
  diff_lines = $total
  max_lines_per_slice = $MaxLinesPerSlice
  max_slices = $MaxSlices
  slice_count = $slices.Count
  slices = $manifest
}
[IO.File]::WriteAllText((Join-Path $OutDir 'slices.json'), ($doc | ConvertTo-Json -Depth 6), $utf8)
Write-Host ('SLICES=' + $slices.Count + ' LINES=' + $total + ' DIFF_SHA256=' + $diffHash)
