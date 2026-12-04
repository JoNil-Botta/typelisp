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
    # At boundary N, rename an object with no open descendants (NTFS refuses to
    # rename a directory below which a handle is open), put a reparse point to the
    # outside sentinel at its old name, then create peer-N in a retained
    # directory. Directory boundaries 1-3 use unprivileged junctions. File
    # boundaries 4 and 5 use file symbolic links, which the fixture must refuse.
    $outside = (New-Item -ItemType Directory -Path (Join-Path $root 'outside')).FullName
    $sentinel = Join-Path $outside 'sentinel'
    [IO.File]::WriteAllText($sentinel, 'outside-sentinel')
    $stamp = [IO.File]::GetLastWriteTimeUtc($sentinel)
    $null = New-Item -ItemType Directory -Path (Join-Path $root 'R')
    $null = New-Item -ItemType Directory -Path (Join-Path $root 'R/S')
    $file = [string][char]0xe9 + [char]::ConvertFromUtf32(0x1f600)
    # 255 UTF-16 units: one BMP scalar and 127 surrogate pairs.
    $long = [string][char]0xe9 + ([char]::ConvertFromUtf32(0x1f600) * 127)
    $swaps = @{
        1 = @(@('R', 'R.1', 'Junction'), @('R.1/S', 'R.1/S.1', 'Junction'))
        2 = @(, @('R.1/C', 'R.1/C.2', 'Junction'))
        3 = @(, @('R.1/C.2/D', 'R.1/C.2/D.3', 'Junction'))
        4 = @(, @("R.1/C.2/D.3/$file", 'R.1/C.2/D.3/F.4', 'SymbolicLink'))
        5 = @(, @('R.1/C.2/D.3/F.4', 'R.1/C.2/D.3/F.5', 'SymbolicLink'))
    }
    $peers = @{ 1 = 'R.1'; 2 = 'R.1/C.2'; 3 = 'R.1/C.2/D.3'; 4 = 'R.1/C.2/D.3'; 5 = 'R.1/C.2/D.3' }
    # Any open of the sentinel through a followed link fails with a sharing
    # violation, which the fixture does not accept as a reparse refusal.
    $hold = [IO.File]::Open($sentinel, 'Open', 'Read', 'None')
    $info = New-Object Diagnostics.ProcessStartInfo
    $info.FileName = $Executable
    $info.WorkingDirectory = $root
    $info.UseShellExecute = $false
    $info.RedirectStandardInput = $true
    $info.RedirectStandardOutput = $true
    $info.RedirectStandardError = $true
    $process = [Diagnostics.Process]::Start($info)
    $stderr = $process.StandardError.ReadToEndAsync()
    try {
        # Raw bytes after any UTF-8 preamble the StandardInput writer flushed
        # at start; the fixture skips that preamble and requires exactly `go`.
        $go = [byte[]](0x67, 0x6f, 0x0a)
        for ($n = 1; $n -le $swaps.Count; $n++) {
            $read = $process.StandardOutput.ReadLineAsync()
            if (-not $read.Wait(60000)) { throw "Rooted race fixture did not reach boundary $n" }
            if ($read.Result -ne "sync $n") {
                $null = $process.WaitForExit(60000)
                $null = $stderr.Wait(10000)
                throw "Rooted race fixture stopped before boundary $n with $($process.ExitCode): '$($read.Result)' $($stderr.Result)"
            }
            foreach ($swap in $swaps[$n]) {
                $from, $to, $kind = $swap
                $old = Join-Path $root $from.Replace('/', '\')
                $moved = Join-Path $root $to.Replace('/', '\')
                try {
                    if ([IO.Directory]::Exists($old)) { [IO.Directory]::Move($old, $moved) }
                    else { [IO.File]::Move($old, $moved) }
                } catch {
                    throw "Cannot rename $from to $to at boundary $n while the fixture holds share-delete handles. $_"
                }
                if ($kind -eq 'Junction') {
                    try {
                        $null = New-Item -ItemType Junction -Path $old -Target $outside
                    } catch {
                        throw "Cannot create the unprivileged junction at $old (boundary $n). Use an NTFS temporary directory. $_"
                    }
                } else {
                    # Windows PowerShell 5.1 New-Item needs elevation for any
                    # symbolic link. mklink also accepts Developer Mode. Keep its
                    # stderr as text rather than a terminating NativeCommandError.
                    $made = & {
                        $ErrorActionPreference = 'Continue'
                        & cmd.exe /d /c mklink $old $sentinel 2>&1
                    } | Out-String
                    if ($LASTEXITCODE -ne 0) {
                        throw "Cannot create the file symbolic link at $old (boundary $n). mklink needs SeCreateSymbolicLinkPrivilege: run the verifier elevated or enable Windows Developer Mode. $made"
                    }
                }
                if (-not ([IO.File]::GetAttributes($old) -band [IO.FileAttributes]::ReparsePoint)) {
                    throw "$from is not a reparse point after boundary $n"
                }
            }
            [IO.File]::Open((Join-Path (Join-Path $root $peers[$n]) "peer-$n"), 'CreateNew').Dispose()
            $process.StandardInput.BaseStream.Write($go, 0, $go.Length)
            $process.StandardInput.BaseStream.Flush()
        }
        if (-not $process.WaitForExit(60000)) { throw 'Rooted race fixture timed out' }
        if ($process.ExitCode -ne 42) {
            $null = $stderr.Wait(10000)
            throw "Rooted race fixture failed with $($process.ExitCode) $($stderr.Result)"
        }
    } finally {
        if (-not $process.HasExited) { $process.Kill() }
        $process.Dispose()
        $hold.Dispose()
    }
    # Nothing may be created, written or replaced through a link.
    $entries = @(Get-ChildItem -LiteralPath $outside -Force | ForEach-Object Name)
    if (($entries -join '|') -cne 'sentinel' -or
        [IO.File]::ReadAllText($sentinel) -cne 'outside-sentinel' -or
        [IO.File]::GetLastWriteTimeUtc($sentinel) -ne $stamp -or
        ([IO.File]::GetAttributes($sentinel) -band [IO.FileAttributes]::ReparsePoint)) {
        throw 'A rooted operation reached the outside sentinel directory'
    }
    $expected = @{
        '.' = @('outside', 'R', 'R.1')
        'R.1' = @('C', 'C.2', 'S', 'S.1', 'peer-1')
        'R.1/S.1' = @()
        'R.1/C.2' = @('D', 'D.3', 'peer-2')
        'R.1/C.2/D.3' = @($file, $long, 'F.4', 'F.5', 'peer-3', 'peer-4', 'peer-5')
    }
    # The long name exceeds MAX_PATH, so list through \\?\ and split names
    # by hand instead of using Windows PowerShell 5.1 path cmdlets.
    $extended = '\\?\' + $root.TrimEnd('\')
    foreach ($directory in $expected.Keys) {
        $path = $extended
        if ($directory -ne '.') { $path += '\' + $directory.Replace('/', '\') }
        $names = @([IO.Directory]::GetFileSystemEntries($path) |
            ForEach-Object { $_.Substring($_.LastIndexOf('\') + 1) } | Sort-Object)
        if (($names -join '|') -cne ((@($expected[$directory]) | Sort-Object) -join '|')) {
            throw "Unexpected entries in ${directory}: $($names -join ', ')"
        }
    }
    if ([IO.File]::ReadAllText((Join-Path $root 'R.1\C.2\D.3\F.5')) -cne 'payload' -or
        [IO.File]::ReadAllText("$extended\R.1\C.2\D.3\$long") -cne 'payload') {
        throw 'Retained file handles did not write the renamed file and the long component'
    }
    Write-Output "Verified rooted creation across three junction and two file symbolic link boundaries in $Executable"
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
