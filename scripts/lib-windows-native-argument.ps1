# lib-windows-native-argument.ps1 - Windows command-line quoting, dot-sourced.

# Quote arguments with the standard Windows rules so the command line survives
# Windows PowerShell 5.1, which lacks ProcessStartInfo.ArgumentList.
function Format-NativeArgument([string]$Value) {
    if ($Value.Length -gt 0 -and $Value -notmatch '[\s"]') { return $Value }
    $escaped = $Value -replace '(\\*)"', '$1$1\"'
    $escaped = $escaped -replace '(\\+)$', '$1$1'
    return '"' + $escaped + '"'
}
