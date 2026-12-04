# verify-windows-memory-limit.ps1 - Job Object wrapper regression coverage.

$ErrorActionPreference = 'Stop'

if (-not $IsWindows -and $PSVersionTable.PSEdition -eq 'Core') {
    [Console]::Error.WriteLine('Windows memory-limit verification is unsupported on this host')
    exit 1
}

$Root = [IO.Path]::GetFullPath((Join-Path $PSScriptRoot '..'))
$Wrapper = Join-Path $Root 'scripts\run-bounded-process.ps1'
. (Join-Path $PSScriptRoot 'lib-windows-native-argument.ps1')
$Workdir = Join-Path $Root 'target\windows-memory-limit-verify'
if (Test-Path -LiteralPath $Workdir) {
    Remove-Item -LiteralPath $Workdir -Recurse -Force
}
New-Item -ItemType Directory -Path $Workdir | Out-Null

function Fail([string]$Message, [object]$Case = $null) {
    [Console]::Error.WriteLine($Message)
    if ($null -ne $Case) {
        [Console]::Error.WriteLine("bounded case exit=$($Case.Status) report=$($Case.ReportPath)")
        if ($null -ne $Case.Report) {
            $Case.Report.GetEnumerator() | Sort-Object Name | ForEach-Object {
                [Console]::Error.WriteLine("report $($_.Name)=$($_.Value)")
            }
        }
        foreach ($path in @($Case.Stdout, $Case.Stderr) + @($Case.Evidence)) {
            [Console]::Error.WriteLine("--- $path (first 40 lines)")
            if (Test-Path -LiteralPath $path -PathType Leaf) {
                Get-Content -LiteralPath $path -TotalCount 40 | ForEach-Object {
                    [Console]::Error.WriteLine($_)
                }
            }
        }
    }
    exit 1
}

function Read-Report([object]$Case) {
    $Path = $Case.ReportPath
    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) {
        Fail "bounded wrapper did not write report: $Path" $Case
    }
    $values = @{}
    foreach ($line in Get-Content -LiteralPath $Path) {
        $parts = $line -split '=', 2
        if ($parts.Count -ne 2 -or $values.ContainsKey($parts[0])) {
            Fail "malformed or duplicate report row in ${Path}: $line" $Case
        }
        $values[$parts[0]] = $parts[1]
    }
    $expected = @(
        'schema_version', 'host', 'backend', 'reason', 'exit_code',
        'limit_bytes', 'peak_memory_bytes', 'wall_ms')
    if ($values.Count -ne $expected.Count) {
        Fail "bounded report $Path has $($values.Count) fields, expected $($expected.Count)" $Case
    }
    foreach ($key in $expected) {
        if (-not $values.ContainsKey($key)) { Fail "bounded report $Path is missing $key" $Case }
    }
    if ($values.schema_version -ne '1' -or $values.host -ne 'windows' -or
        $values.backend -ne 'job-object') {
        Fail "bounded report $Path identity fields are incorrect" $Case
    }
    return $values
}

function Invoke-BoundedCase(
    [string]$Name,
    [int]$LimitMiB,
    [int]$TimeoutSeconds,
    [string[]]$Command,
    [string[]]$Evidence = @()
) {
    $report = Join-Path $Workdir "$Name.report"
    $stdout = Join-Path $Workdir "$Name.stdout"
    $stderr = Join-Path $Workdir "$Name.stderr"
    # Capture the wrapper's streams as raw text. `& powershell.exe ... 2> file`
    # would let Windows PowerShell 5.1 parse any stream whose first line is
    # `#< CLIXML` (a descendant PowerShell's progress or crash record), and a
    # later plain-text line then aborts the parse and drops the wrapper's own
    # diagnostics.
    $arguments = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $Wrapper,
        '-LimitMiB', $LimitMiB, '-TimeoutSeconds', $TimeoutSeconds,
        '-ReportPath', $report, '-WorkingDirectory', $Root, '--') + $Command
    $start = New-Object Diagnostics.ProcessStartInfo 'powershell.exe'
    $start.Arguments = (@($arguments) | ForEach-Object { Format-NativeArgument ([string]$_) }) -join ' '
    $start.UseShellExecute = $false
    $start.RedirectStandardOutput = $true
    $start.RedirectStandardError = $true
    $process = [Diagnostics.Process]::Start($start)
    try {
        $stdoutText = $process.StandardOutput.ReadToEndAsync()
        $stderrText = $process.StandardError.ReadToEndAsync()
        $process.WaitForExit()
        [IO.File]::WriteAllText($stdout, $stdoutText.GetAwaiter().GetResult())
        [IO.File]::WriteAllText($stderr, $stderrText.GetAwaiter().GetResult())
        $status = $process.ExitCode
    } finally {
        $process.Dispose()
    }
    $case = [pscustomobject]@{
        Status = $status
        ReportPath = $report
        Report = $null
        Stdout = $stdout
        Stderr = $stderr
        Evidence = $Evidence
    }
    $case.Report = Read-Report $case
    return $case
}

$success = Invoke-BoundedCase 'success' 512 30 @(
    'powershell.exe', '-NoProfile', '-Command',
    'Write-Output bounded-child-ok; exit 0')
if ($success.Status -ne 0 -or $success.Report.reason -ne 'success' -or
    $success.Report.exit_code -ne '0') {
    Fail "under-limit command failed: exit=$($success.Status) reason=$($success.Report.reason)" $success
}
if (-not (Select-String -LiteralPath $success.Stdout -SimpleMatch 'bounded-child-ok' -Quiet)) {
    Fail 'bounded child stdout was not inherited live by the wrapper' $success
}

$forward = Invoke-BoundedCase 'exit-forward' 512 30 @(
    'powershell.exe', '-NoProfile', '-Command', 'exit 23')
if ($forward.Status -ne 23 -or $forward.Report.reason -ne 'command-failure' -or
    $forward.Report.exit_code -ne '23') {
    Fail "command exit was not forwarded: exit=$($forward.Status) reason=$($forward.Report.reason)" $forward
}

# The allocating process is a grandchild of the wrapper. Reaching the job-wide
# cap proves descendants inherit containment instead of escaping the limit.
# The intermediate parent must be tiny: two powershell.exe processes together
# exhaust the 96 MiB job during the grandchild's .NET startup (surfacing as a
# StackOverflowException, 0x800703E9) before any allocation runs, so the case
# would measure startup instead of retained descendant memory. cmd.exe /c keeps
# the allocator a real descendant and returns its exit code unchanged.
# The grandchild is a fresh session, so it sets Stop itself: a failed
# allocation must end it nonzero instead of looping until the deadline. A typed
# List[byte[]] keeps each 1 MiB array as its own root (`+=` on an object array
# would copy boxed bytes), and 1 MiB steps stay well inside the wrapper's 5%
# memory-limit window. The progress trace is evidence, never the oracle.
# cmd.exe sends the grandchild's stdout and stderr to their own evidence files:
# a PowerShell dying of memory exhaustion writes CLIXML and crash text, which
# must never interleave with the wrapper's diagnostics. The relative paths
# resolve against the wrapper's working directory and keep cmd.exe
# metacharacters out of the command line.
$memoryProgress = Join-Path $Workdir 'child-memory.progress'
$grandchildStdout = 'target\windows-memory-limit-verify\child-memory.grandchild.stdout'
$grandchildStderr = 'target\windows-memory-limit-verify\child-memory.grandchild.stderr'
$grandchildScript = @'
$ErrorActionPreference = 'Stop'
$progress = '__PROGRESS__'
[IO.File]::AppendAllText($progress, "grandchild-ready pid=$PID`n")
$chunks = New-Object 'System.Collections.Generic.List[byte[]]'
try {
    while ($true) {
        $x = New-Object byte[] (1MB)
        for ($i = 0; $i -lt $x.Length; $i += 4096) { $x[$i] = 1 }
        $chunks.Add($x)
        if ($chunks.Count % 8 -eq 0) {
            [IO.File]::AppendAllText($progress, "retained_bytes=$($chunks.Count * 1MB) arrays=$($chunks.Count)`n")
        }
    }
} catch {
    $x = $null
    $failure = "allocation-failure arrays=$($chunks.Count) error=$($_.Exception.GetBaseException().GetType().FullName)"
    [Console]::Error.WriteLine($failure)
    [IO.File]::AppendAllText($progress, "$failure`n")
    exit 3
}
'@
$grandchildScript = $grandchildScript.Replace('__PROGRESS__', $memoryProgress.Replace("'", "''"))
$encodedGrandchild = [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($grandchildScript))
$memory = Invoke-BoundedCase 'child-memory' 96 30 @(
    'cmd.exe', '/d', '/c', 'powershell.exe', '-NoProfile', '-NonInteractive',
    '-EncodedCommand', $encodedGrandchild, '1>', $grandchildStdout, '2>', $grandchildStderr) @(
    $memoryProgress, (Join-Path $Root $grandchildStdout), (Join-Path $Root $grandchildStderr))
if ($memory.Status -ne 137 -or $memory.Report.reason -ne 'memory-limit' -or
    [uint64]$memory.Report.peak_memory_bytes -lt 90000000) {
    Fail "child-process memory cap was not enforced: exit=$($memory.Status) reason=$($memory.Report.reason)" $memory
}
if (-not (Select-String -LiteralPath $memory.Stderr -SimpleMatch 'memory limit exceeded' -Quiet)) {
    Fail 'memory-limit rejection did not emit its specific diagnostic' $memory
}
if (-not (Test-Path -LiteralPath $memoryProgress -PathType Leaf) -or
    -not (Select-String -LiteralPath $memoryProgress -SimpleMatch 'grandchild-ready pid=' -Quiet)) {
    Fail 'child-memory allocation did not run in the grandchild' $memory
}

function Assert-Timeout([object]$Case) {
    if ($Case.Status -ne 124 -or $Case.Report.reason -ne 'timeout' -or
        $Case.Report.exit_code -ne '124') {
        Fail "timeout status was not distinguished: exit=$($Case.Status) reason=$($Case.Report.reason)" $Case
    }
}

# Keep the short deadline independent of PowerShell startup progress: timing
# out before the command initializes is still a valid timeout.
$shortTimeout = Invoke-BoundedCase 'timeout-classification' 512 1 @(
    'powershell.exe', '-NoProfile', '-Command', 'Start-Sleep -Seconds 30')
Assert-Timeout $shortTimeout

# Descendant cleanup needs an actual child to observe. Give this separate case
# a bounded startup allowance, and deliberately delay child creation beyond the
# short case's deadline. A one-second allowance can kill a cold PowerShell
# before it publishes its child PID.
# The child still outlives the cleanup deadline, so only job termination can
# satisfy the subsequent liveness assertion. There are no command retries.
$pidFile = Join-Path $Workdir 'timeout-child.pid'
$escapedPidFile = $pidFile.Replace("'", "''")
$timeoutScript = @"
Start-Sleep -Seconds 2
`$child = Start-Process powershell.exe -PassThru -ArgumentList @('-NoProfile','-Command','Start-Sleep -Seconds 30')
[IO.File]::WriteAllText('$escapedPidFile', [string]`$child.Id)
Wait-Process -Id `$child.Id
"@
$timeout = Invoke-BoundedCase 'timeout-cleanup' 512 10 @(
    'powershell.exe', '-NoProfile', '-Command', $timeoutScript)
Assert-Timeout $timeout
if (-not (Test-Path -LiteralPath $pidFile -PathType Leaf)) {
    Fail 'timeout fixture did not publish its child PID within the startup allowance' $timeout
}
$childPid = [int](Get-Content -LiteralPath $pidFile -Raw)
Start-Sleep -Milliseconds 100
if (Get-Process -Id $childPid -ErrorAction SilentlyContinue) {
    Fail "timed-out job left child process $childPid alive" $timeout
}

$wrapperFailure = Invoke-BoundedCase 'wrapper-failure' 512 30 @(
    (Join-Path $Workdir 'missing-command.exe'))
if ($wrapperFailure.Status -ne 2 -or
    $wrapperFailure.Report.reason -ne 'wrapper-failure') {
    Fail "wrapper/setup failure was not distinguished: exit=$($wrapperFailure.Status) reason=$($wrapperFailure.Report.reason)" $wrapperFailure
}

[Console]::Out.WriteLine('Windows memory-limit helper self-tests passed (short timeout and delayed descendant cleanup)')
