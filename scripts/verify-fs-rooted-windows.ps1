# Run both native artifacts in fresh, separate trees. A single exclusive file
# elects the caller that performs the remainder of the contract tests.
param(
    [Parameter(Mandatory)][string]$Executable,
    [Parameter(Mandatory)][string]$Directory,
    [ValidateSet('leaf', 'directory', 'file', 'race')][string]$Scenario = 'leaf'
)
$ErrorActionPreference = 'Stop'
$root = (New-Item -ItemType Directory -Path $Directory).FullName
if ($Scenario -eq 'race') {
    # At boundary N, move the live directory, put a reparse point to the outside
    # sentinel at its old name, then exclusively create peer-N in the moved directory.
    $outside = (New-Item -ItemType Directory -Path (Join-Path $root 'outside')).FullName
    [IO.File]::WriteAllText((Join-Path $outside 'sentinel'), 'outside')
    $null = New-Item -ItemType Directory -Path (Join-Path $root 'R')
    $swaps = @(
        @('R', 'R.1', 'Junction'),
        @('R.1/C', 'R.1/C.2', 'Junction'),
        @('R.1/C.2/D', 'R.1/C.2/D.3', 'SymbolicLink'),
        @('R.1/C.2', 'R.1/C.4', 'Junction'),
        @('R.1/C.4/D.3', 'R.1/C.4/D.5', 'Junction'))
    $info = New-Object Diagnostics.ProcessStartInfo
    $info.FileName = $Executable
    $info.WorkingDirectory = $root
    $info.UseShellExecute = $false
    $info.RedirectStandardInput = $true
    $info.RedirectStandardOutput = $true
    $process = [Diagnostics.Process]::Start($info)
    try {
        $process.StandardInput.NewLine = "`n"
        for ($n = 1; $n -le $swaps.Count; $n++) {
            $read = $process.StandardOutput.ReadLineAsync()
            if (-not $read.Wait(60000)) { throw "Rooted race fixture did not reach boundary $n" }
            if ($read.Result -ne "sync $n") {
                $null = $process.WaitForExit(60000)
                throw "Rooted race fixture stopped before boundary $n with $($process.ExitCode): '$($read.Result)'"
            }
            $from, $to, $kind = $swaps[$n - 1]
            $old = Join-Path $root $from
            $moved = Join-Path $root $to
            try {
                [IO.Directory]::Move($old, $moved)
            } catch {
                throw "Cannot move $from to $to while the fixture holds share-delete handles at boundary $n. $_"
            }
            try {
                $null = New-Item -ItemType $kind -Path $old -Target $outside
            } catch {
                throw "Cannot create the $kind at $old (boundary $n). Junctions need an NTFS temporary directory; directory symbolic links need an elevated runner or Developer Mode. $_"
            }
            [IO.File]::Open((Join-Path $moved "peer-$n"), 'CreateNew').Dispose()
            $process.StandardInput.WriteLine('go')
        }
        if (-not $process.WaitForExit(60000)) { throw 'Rooted race fixture timed out' }
        if ($process.ExitCode -ne 42) { throw "Rooted race fixture failed with $($process.ExitCode)" }
    } finally {
        if (-not $process.HasExited) { $process.Kill() }
        $process.Dispose()
    }
    if (@(Get-ChildItem -LiteralPath $outside -Force).Count -ne 1 -or
        [IO.File]::ReadAllText((Join-Path $outside 'sentinel')) -cne 'outside') {
        throw 'A rooted operation reached the outside sentinel directory'
    }
    foreach ($link in @('R', 'R.1/C', 'R.1/C.2', 'R.1/C.4/D', 'R.1/C.4/D.3')) {
        $item = Get-Item -LiteralPath (Join-Path $root $link) -Force
        if (-not ($item.Attributes -band [IO.FileAttributes]::ReparsePoint)) { throw "$link is not a reparse point" }
    }
    $expected = @{
        'R.1' = @('C', 'C.2', 'C.4', 'peer-1')
        'R.1/C.4' = @('D', 'D.3', 'D.5', 'peer-2', 'peer-4')
        'R.1/C.4/D.5' = @('peer-3', 'peer-5', ([string][char]0xe9 + ([char]::ConvertFromUtf32(0x1f600) * 127)))
    }
    foreach ($directory in $expected.Keys) {
        $names = @(Get-ChildItem -LiteralPath (Join-Path $root $directory) -Force | ForEach-Object Name | Sort-Object)
        if (($names -join '|') -cne (($expected[$directory] | Sort-Object) -join '|')) {
            throw "Unexpected entries in ${directory}: $($names -join ', ')"
        }
    }
    $file = Join-Path $root ('R.1/C.4/D.5/' + $expected['R.1/C.4/D.5'][2])
    if ([IO.File]::ReadAllText($file) -cne 'payload') { throw 'Incorrect raced file bytes' }
    Write-Output "Verified rooted creation across five junction and symbolic-link boundaries in $Executable"
    return
}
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
