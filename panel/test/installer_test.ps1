$ErrorActionPreference = "Stop"
$installer = Join-Path $PSScriptRoot "../../.nix/scripts/panel-install.ps1"
$source = Join-Path $PSScriptRoot "../quota.lua"
$tempRoot = [IO.Path]::GetFullPath([IO.Path]::GetTempPath())
$tempHome = [IO.Directory]::CreateTempSubdirectory("gaze-panel-").FullName
$entry = Join-Path $tempHome ".han/scripts/quota.lua"
$marker = "-- Installed by sadirano/gaze"
$encoding = [System.Text.Encoding]::UTF8
$installed = [byte[]]($encoding.GetBytes("$marker`n") + [IO.File]::ReadAllBytes($source))

function Assert-Content([byte[]]$Expected) {
    if (![Linq.Enumerable]::SequenceEqual[byte]([IO.File]::ReadAllBytes($entry), $Expected)) {
        throw "Unexpected content in $entry"
    }
}

try {
    & $installer -TargetHome $tempHome
    Assert-Content $installed
    if (@(Get-ChildItem -LiteralPath $tempHome -File -Recurse -Force).Count -ne 1) {
        throw "Expected exactly one installed file"
    }

    [IO.File]::SetLastWriteTimeUtc($entry, [DateTime]::UtcNow.AddDays(-1))
    $previousWrite = [IO.File]::GetLastWriteTimeUtc($entry)
    & $installer -TargetHome $tempHome
    Assert-Content $installed
    if ([IO.File]::GetLastWriteTimeUtc($entry) -ne $previousWrite) {
        throw "Installer rewrote an identical installed file"
    }

    [IO.File]::WriteAllBytes($entry, $encoding.GetBytes("$marker`r`n-- older copy"))
    & $installer -TargetHome $tempHome
    Assert-Content $installed

    Copy-Item -LiteralPath $source -Destination $entry
    & $installer -TargetHome $tempHome
    Assert-Content $installed

    $custom = $encoding.GetBytes("-- custom quota panel`n$marker")
    [IO.File]::WriteAllBytes($entry, $custom)
    $refused = $false
    try {
        & $installer -TargetHome $tempHome
    } catch {
        if ($_.Exception.Message -notlike "Refusing to overwrite *") { throw }
        $refused = $true
    }
    if (!$refused) { throw "Installer accepted a conflicting panel" }
    Assert-Content $custom

    & $installer -TargetHome $tempHome -Force
    Assert-Content $installed
    "ok panel installer"
} finally {
    $resolved = [IO.Path]::GetFullPath($tempHome)
    if ([IO.Path]::GetDirectoryName($resolved) -ieq [IO.Path]::TrimEndingDirectorySeparator($tempRoot) -and
        [IO.Path]::GetFileName($resolved) -like "gaze-panel-*") {
        [IO.Directory]::Delete($resolved, $true)
    }
}
