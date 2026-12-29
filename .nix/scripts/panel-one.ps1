param([string]$Source = "claude")
$ErrorActionPreference = "Stop"

$name = if ($Source -ceq "codex") { "quota-codex" } else { "quota" }
$script = Join-Path $env:USERPROFILE ".han/scripts/quota.lua"
han.exe run --name $name $script $Source | Out-Host
exit $LASTEXITCODE
