#!/usr/bin/env sh
set -eu

# CSIDL_PROGRAM_FILESX86 includes the Visual Studio Installer on x64 Windows.
vswhere="$(cygpath -F 42)/Microsoft Visual Studio/Installer/vswhere.exe"
setup=$("$vswhere" -latest -products '*' -requires Microsoft.VisualStudio.Component.VC.Tools.x86.x64 \
    -utf8 -find 'VC\Auxiliary\Build\vcvars64.bat')
setup=$(printf '%s' "$setup" | tr -d '\r')
if [ -z "$setup" ]; then
    echo "Could not find the Visual Studio x64 C++ tools with vswhere." >&2
    exit 1
fi

setup=$(cygpath -u "$setup")
cd "$(dirname "$setup")"
# Only the two environment settings go to the caller. Keep the vendor
# setup diagnostics on stderr so failures remain visible in the gate log.
settings=$(MSYS2_ARG_CONV_EXCL='*' cmd.exe /d /c 'call vcvars64.bat 1>&2 && (set VCToolsInstallDir) && set LIB')
settings=$(printf '%s\n' "$settings" | tr -d '\r')
tools=$(printf '%s\n' "$settings" | sed -n 's/^VCToolsInstallDir=//p')
lib=$(printf '%s\n' "$settings" | sed -n 's/^LIB=//p')
if [ -z "$tools" ] || [ -z "$lib" ]; then
    echo "The Visual Studio x64 environment must set VCToolsInstallDir and LIB." >&2
    exit 1
fi

linker="$(cygpath -u "$tools")/bin/Hostx64/x64/link.exe"
if [ ! -f "$linker" ]; then
    echo "Missing MSVC linker $linker." >&2
    exit 1
fi
printf 'TYPELISP_WINDOWS_LINK=%s\nLIB=%s\n' "$(cygpath -m "$linker")" "$lib"
