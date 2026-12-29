param(
    [ValidateNotNullOrEmpty()][string]$TargetHome = $env:USERPROFILE,
    [switch]$Force
)
$ErrorActionPreference = "Stop"

$source = [IO.File]::ReadAllBytes((Join-Path $PSScriptRoot "../../panel/quota.lua"))
$destination = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath(
    (Join-Path $TargetHome ".han/scripts/quota.lua")
)
$marker = "-- Installed by sadirano/gaze"
$encoding = [System.Text.Encoding]::UTF8
$content = [byte[]]($encoding.GetBytes("$marker`n") + $source)

if (Test-Path -LiteralPath $destination) {
    $existing = [IO.File]::ReadAllBytes($destination)
    if ([Linq.Enumerable]::SequenceEqual[byte]($existing, $content)) {
        return
    }
    $firstLine = ($encoding.GetString($existing) -split '\r?\n', 2)[0]
    if (!$Force -and $firstLine -cne $marker -and
        ![Linq.Enumerable]::SequenceEqual[byte]($existing, $source)) {
        throw "Refusing to overwrite $destination. Use -Force to replace it."
    }
}

[void][IO.Directory]::CreateDirectory((Split-Path -Parent $destination))
[IO.File]::WriteAllBytes($destination, $content)
