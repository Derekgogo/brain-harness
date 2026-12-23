param(
    [Parameter(Mandatory = $true)][ValidateSet('deepseek', 'workbuddy', 'glm')][string]$Channel,
    [Parameter(Mandatory = $true)][string]$ProjectDir,
    [int]$MaxWaitSeconds = 1200,
    [int]$ProbeTimeoutMs = 60000
)

$ErrorActionPreference = 'Stop'

$toolsDir = Split-Path -Parent $MyInvocation.MyCommand.Path
$stateDir = Join-Path $toolsDir 'channel-state'

switch ($Channel) {
    'workbuddy' {
        $stateFile = Join-Path $stateDir 'workbuddy.state.json'
        $probeArgs = @{ Mode = 'workbuddy'; Probe = $true }
    }
    'deepseek' {
        $stateFile = Join-Path $stateDir 'deepseek-recovery-state\magpie.state.json'
        $probeArgs = @{ Mode = 'deepseek'; Probe = $true; DeepseekTimeoutMs = $ProbeTimeoutMs }
    }
    'glm' {
        $stateFile = Join-Path $stateDir 'glm.state.json'
        $probeArgs = @{ Mode = 'glm-audit'; Probe = $true }
    }
}

function Read-State {
    if (-not (Test-Path -LiteralPath $stateFile -PathType Leaf)) {
        return $null
    }
    try {
        return (Get-Content -LiteralPath $stateFile -Raw -Encoding UTF8 | ConvertFrom-Json)
    } catch {
        return $null
    }
}

$deadline = (Get-Date).AddSeconds($MaxWaitSeconds)
$state = Read-State
while ($null -ne $state -and $state.status -eq 'OPEN' -and $state.cooldownUntil) {
    $until = [datetime]::MinValue
    if (-not [datetime]::TryParse([string]$state.cooldownUntil, [ref]$until)) {
        Write-Host '[status=BLOCKED]'
        Write-Host ('[reason=unparsable-cooldown] ' + $state.cooldownUntil)
        exit 2
    }
    $seconds = [int](($until - (Get-Date)).TotalSeconds)
    if ($seconds -le 0) { break }
    if ($seconds -gt $MaxWaitSeconds) {
        Write-Host '[status=BLOCKED]'
        Write-Host ('[reason=cooldown-exceeds-max-wait] seconds=' + $seconds)
        exit 2
    }
    Write-Host ('[wait=cooldown] channel=' + $Channel + ' seconds=' + $seconds)
    Start-Sleep -Seconds $seconds
    $state = Read-State
}

if ($null -ne $state -and $state.status -eq 'OPEN' -and $state.cooldownUntil) {
    $until = [datetime]::MinValue
    if ([datetime]::TryParse([string]$state.cooldownUntil, [ref]$until) -and $until -gt (Get-Date)) {
        Write-Host '[status=BLOCKED]'
        Write-Host ('[reason=still-open] cooldown=' + $state.cooldownUntil)
        exit 2
    }
}

if ((Get-Date) -gt $deadline) {
    Write-Host '[status=BLOCKED]'
    Write-Host '[reason=max-wait-exceeded]'
    exit 2
}

$script = Join-Path $toolsDir 'three-way-collab.ps1'
& $script -ProjectDir $ProjectDir @probeArgs
$exitCode = $LASTEXITCODE
Write-Host ('[probe-exit=' + $exitCode + ']')
exit $exitCode
