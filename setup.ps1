[CmdletBinding()]
param(
  [string]$KbRoot = '',
  [string]$UserHome = $env:USERPROFILE,
  [string]$ProjectsRoot = ''
)

$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'

if ([string]::IsNullOrWhiteSpace($KbRoot)) { $KbRoot = Split-Path -Parent $PSCommandPath }
$KbRoot = [IO.Path]::GetFullPath($KbRoot).TrimEnd('\', '/')
if ([string]::IsNullOrWhiteSpace($ProjectsRoot)) { $ProjectsRoot = Join-Path $env:USERPROFILE 'projects' }

$tokens = [ordered]@{
  '{{KB_ROOT}}' = $KbRoot
  '{{USER_HOME}}' = $UserHome.TrimEnd('\', '/')
  '{{PROJECTS_ROOT}}' = $ProjectsRoot.TrimEnd('\', '/')
}
$self = [IO.Path]::GetFullPath($PSCommandPath)
$exts = @('.md', '.txt', '.ps1', '.js', '.json', '.example', '.html')

$changed = 0
$allFiles = @(Get-ChildItem -LiteralPath $KbRoot -Recurse -File -Force)
$files = @($allFiles | Where-Object {
  ($exts -contains $_.Extension.ToLower()) -and ($_.FullName -ne $self) -and ($_.FullName -notmatch '\\.git\\')
})
foreach ($file in $files) {
  $path = $file.FullName
  $bytes = [IO.File]::ReadAllBytes($path)
  $bom = ($bytes.Length -ge 3 -and $bytes[0] -eq 0xEF -and $bytes[1] -eq 0xBB -and $bytes[2] -eq 0xBF)
  $text = [IO.File]::ReadAllText($path, [Text.UTF8Encoding]::new($false))
  $orig = $text
  $isJson = ($path -match '\.(json|example)$')
  foreach ($k in $tokens.Keys) {
    $v = $tokens[$k]
    if ($isJson) { $v = $v.Replace('\', '\\') }
    $text = $text.Replace($k, $v)
  }
  if ($text -ne $orig) {
    [IO.File]::WriteAllText($path, $text, [Text.UTF8Encoding]::new($bom))
    $changed++
    Write-Output ('[init] replaced: ' + $path.Substring($KbRoot.Length + 1))
  }
}
Write-Output ('[init] placeholders replaced in ' + $changed + ' file(s)')

$localNode = Join-Path $KbRoot '_tools\node\node.exe'
if (Test-Path -LiteralPath $localNode) {
  $env:Path = (Split-Path -Parent $localNode) + ';' + $env:Path
  Write-Output ('[init] using local node: ' + $localNode)
}

$node = Get-Command node -ErrorAction SilentlyContinue
$buildExit = 0
if ($node) {
  $previousHarness = $env:MY_HARNESS
  $env:MY_HARNESS = Join-Path $KbRoot 'my-harness'
  Push-Location (Join-Path $KbRoot 'knowledge-workbench')
  try {
    node build-index.js
    $buildExit = $LASTEXITCODE
    Write-Output ('[init] build-index exit=' + $buildExit)
  } finally {
    Pop-Location
    if ($null -eq $previousHarness) {
      Remove-Item Env:MY_HARNESS -ErrorAction SilentlyContinue
    } else {
      $env:MY_HARNESS = $previousHarness
    }
  }
} else {
  Write-Output '[init] node not found: install Node.js (LTS), then run: node knowledge-workbench\build-index.js'
  $buildExit = 1
}

$struct = Join-Path $KbRoot 'my-harness\aiToolRule\harness-structure-check.ps1'
if (Test-Path -LiteralPath $struct) {
  if (Get-Command pwsh -ErrorAction SilentlyContinue) {
    & pwsh -NoProfile -ExecutionPolicy Bypass -File $struct -HarnessDir (Join-Path $KbRoot 'my-harness')
  } else {
    & powershell -NoProfile -ExecutionPolicy Bypass -File $struct -HarnessDir (Join-Path $KbRoot 'my-harness')
  }
  $structExit = $LASTEXITCODE
  Write-Output ('[init] structure-check exit=' + $structExit)
  if ($structExit -ne 0) { exit $structExit }
} else {
  Write-Output '[init] structure-check script not found'
}

if ($buildExit -ne 0) { exit $buildExit }
