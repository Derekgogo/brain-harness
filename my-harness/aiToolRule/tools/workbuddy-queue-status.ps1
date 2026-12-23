[CmdletBinding()]
param(
  [string]$StateDir = '',
  [string]$ToolsDir = ''
)

$ErrorActionPreference = 'Stop'
$scriptToolsDir = (Resolve-Path -LiteralPath $PSScriptRoot).Path
$toolsDir = if (-not [string]::IsNullOrWhiteSpace($ToolsDir)) { (Resolve-Path -LiteralPath $ToolsDir).Path } else { $scriptToolsDir }
$stateDir = if (-not [string]::IsNullOrWhiteSpace($StateDir)) { [IO.Path]::GetFullPath($StateDir) } elseif (-not [string]::IsNullOrWhiteSpace($env:AGENT_CHANNEL_STATE_DIR)) { [IO.Path]::GetFullPath($env:AGENT_CHANNEL_STATE_DIR) } else { Join-Path $toolsDir 'channel-state' }
& (Join-Path $toolsDir 'workbuddy-dispatch-queue.ps1') -Action status -StateDir $stateDir -ToolsDir $toolsDir
