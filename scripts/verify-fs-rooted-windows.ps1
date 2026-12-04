# Run both native artifacts in fresh, separate trees. A single exclusive file
# elects the caller that performs the remainder of the contract tests.
param(
    [Parameter(Mandatory)][string]$Executable,
    [Parameter(Mandatory)][string]$Directory,
    [ValidateSet('leaf', 'directory', 'file')][string]$Scenario = 'leaf'
)
$ErrorActionPreference = 'Stop'
$root = (New-Item -ItemType Directory -Path $Directory).FullName
if ($Scenario -eq 'leaf') {
    $target = (New-Item -ItemType Directory -Path (Join-Path $root 'target')).FullName
    [IO.File]::WriteAllText((Join-Path $root 'plain'), 'original')
    try {
        $null = New-Item -ItemType Junction -Path (Join-Path $root 'junction') -Target $target
    } catch {
        throw "Cannot create the unprivileged directory junction in $root. Use an NTFS temporary directory. $_"
    }
    $publication = (New-Item -ItemType Directory -Path (Join-Path $root 'publication')).FullName
    [IO.File]::WriteAllText((Join-Path $publication 'plain'), 'original')
    [IO.File]::WriteAllText((Join-Path $publication 'busy'), 'peer')
    $busy = [IO.File]::Open((Join-Path $publication 'busy'), 'Open', 'ReadWrite', 'ReadWrite')
    $held = [IO.File]::Open((Join-Path $publication 'plain'), 'Open', 'Read', [IO.FileShare]7)
}

$info = New-Object Diagnostics.ProcessStartInfo
$info.FileName = $Executable
$info.WorkingDirectory = $root
$info.UseShellExecute = $false
if ($Scenario -ne 'leaf') { $info.Arguments = $Scenario }
$processes = @([Diagnostics.Process]::Start($info), [Diagnostics.Process]::Start($info))
try {
    $codes = foreach ($process in $processes) {
        if (-not $process.WaitForExit(60000)) { throw 'Rooted create fixture timed out' }
        $process.ExitCode
    }
    if ((($codes | Sort-Object) -join ',') -ne '42,43') {
        throw "Expected one exclusive creator and one collision, got $codes"
    }
    if ($Scenario -eq 'leaf') {
        $original = New-Object byte[] 8
        if ($held.Read($original, 0, 8) -ne 8 -or [Text.Encoding]::ASCII.GetString($original) -ne 'original') {
            throw 'Reader in parent process lost the original file'
        }
    }
} finally {
    if ($Scenario -eq 'leaf') {
        $held.Dispose()
        $busy.Dispose()
    }
    foreach ($process in $processes) {
        if (-not $process.HasExited) { $process.Kill() }
        $process.Dispose()
    }
}

# Construct the supplementary scalar independently of the shell's code page.
if ($Scenario -eq 'file') {
    if ([IO.File]::ReadAllText((Join-Path $root 'claim')) -cne 'payload') { throw 'Incorrect file bytes' }
    return
}
$name = [string][char]0xe9 + [char]::ConvertFromUtf32(0x1f600)
$moved = Join-Path $root $(if ($Scenario -eq 'directory') { 'claim/moved' } else { 'moved' })
$bytes = [IO.File]::ReadAllBytes((Join-Path $moved $name))
if ([BitConverter]::ToString($bytes) -ne '70-61-79-6C-6F-61-64') { throw 'Incorrect file bytes' }
if ($Scenario -eq 'directory') {
    if (!(Test-Path -LiteralPath (Join-Path $root 'claim') -PathType Container) -or
        (Test-Path -LiteralPath (Join-Path $root 'claim/child'))) {
        throw 'Portable rename did not retain the expected directory'
    }
    if ([IO.File]::ReadAllText((Join-Path $moved 'regular')) -cne 'payload') { throw 'Incorrect regular file bytes' }
    foreach ($entry in @('cancelled', 'early', 'fault', 'length', 'unfinished')) {
        if ((Get-Item -LiteralPath (Join-Path $moved $entry)).Length -ne 0) { throw "Portable $entry should be empty" }
    }
    if (Test-Path -LiteralPath (Join-Path $moved 'leaf')) { throw 'Invalid component was created' }
    Write-Output "Verified retained-directory publication and peer cleanup with exits $(($codes | Sort-Object) -join ',') in $Executable"
    return
}
if ((Test-Path (Join-Path $root 'child')) -or (Test-Path (Join-Path $root 'stream'))) {
    throw 'Unexpected child or stream base file'
}
if ((Get-Item -LiteralPath (Join-Path $root 'plain') -Stream * | Measure-Object).Count -ne 1) {
    throw 'Unexpected alternate data stream on plain'
}
if ((Get-ChildItem -LiteralPath $target -Force | Measure-Object).Count -ne 0) {
    throw 'Expected an empty junction target'
}

foreach ($removed in @('stage','renamed','empty-dir','moved-empty','unavailable')) {
    if (Test-Path -LiteralPath (Join-Path $publication $removed)) { throw "Unexpected entry $removed" }
}
if ([IO.File]::ReadAllText((Join-Path $publication 'plain')) -ne 'payload') { throw 'Replacement entry lost' }
if (-not [IO.File]::Exists((Join-Path $root 'elected'))) { throw 'Missing published entry' }
$winners = @(Get-ChildItem -LiteralPath $root -File | Where-Object { $_.Name -match '^[0-9]+$' })
if ($winners.Count -ne 1) {
    throw 'Expected exactly one successful no-replace publisher'
}
if ([IO.File]::ReadAllText((Join-Path $root 'elected')) -ne $winners[0].Name) {
    throw 'Published bytes do not belong to the successful no-replace caller'
}
if ([IO.File]::ReadAllText((Join-Path $publication 'busy')) -ne 'peer') { throw 'Sharing conflict changed peer' }
foreach ($retained in @('keep','full/member')) {
    if (-not [IO.File]::Exists((Join-Path $publication $retained))) { throw "Missing retained entry $retained" }
}
Write-Output "Verified no-replace winner, held-reader replacement and exact cleanup in $Executable"
