<#
.SYNOPSIS
Offline Translate SDK delivery wrapper: check / pack / verify.

.DESCRIPTION
Thin wrapper around sdk_delivery.py. Default action is the read-only "check";
"pack" refuses to run when check has FAIL items (e.g. tag behind HEAD).

.EXAMPLE
.\quick_sdk.ps1
.EXAMPLE
.\quick_sdk.ps1 -Pack -Tag sdk-v1.0.2
.EXAMPLE
.\quick_sdk.ps1 -Pack -NewTag sdk-v1.0.3
.EXAMPLE
.\quick_sdk.ps1 -All -NewTag sdk-v1.0.3
#>
[CmdletBinding()]
param(
    [switch]$Check,
    [switch]$Pack,
    [switch]$Verify,
    [switch]$All,
    [string]$Tag = '',
    [string]$NewTag = '',
    [string]$Out = '',
    [string]$Zip = '',
    [switch]$NoDocs,
    [string]$Driver = '',
    [string]$PythonExe = 'python'
)

$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8
$env:PYTHONIOENCODING = 'utf-8'

$project = (Resolve-Path (Join-Path $PSScriptRoot '..\..')).Path

if (-not $Driver -and $env:SDK_DELIVERY_PY) { $Driver = $env:SDK_DELIVERY_PY }
if (-not $Driver) {
    $Driver = Join-Path $env:USERPROFILE '.workbuddy\skills\pack-offline-translate-sdk\scripts\sdk_delivery.py'
}
if (-not (Test-Path -LiteralPath $Driver)) {
    throw "sdk_delivery.py not found: $Driver`nSet SDK_DELIVERY_PY or pass -Driver."
}

$actions = @()
if ($All) { $actions = @('check', 'pack', 'verify') }
elseif ($Pack) { $actions = @('pack') }
elseif ($Verify) { $actions = @('verify') }
else { $actions = @('check') }

foreach ($action in $actions) {
    $pyArgs = @($Driver, $action, '--project', $project)
    if ($action -eq 'pack') {
        if ($NewTag) { $pyArgs += @('--new-tag', $NewTag) }
        elseif ($Tag) { $pyArgs += @('--tag', $Tag) }
        if ($Out) { $pyArgs += @('--out', $Out) }
        if ($Zip) { $pyArgs += @('--zip', $Zip) }
        if ($NoDocs) { $pyArgs += '--no-docs' }
    }
    Write-Host "[quick_sdk] $action  project=$project" -ForegroundColor Cyan
    & $PythonExe @pyArgs
    $code = $LASTEXITCODE
    if ($code -ne 0) {
        throw "[quick_sdk] $action failed with exit $code. Fix blockers before continuing."
    }
}
