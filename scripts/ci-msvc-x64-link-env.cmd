@echo off
setlocal
rem The archive smoke reads the two assignments on stdout. Send setup diagnostics to stderr.
set "vcvars="
pushd "%ProgramFiles(x86)%\Microsoft Visual Studio\Installer" || exit /b 1
for /f "usebackq delims=" %%i in (`.\vswhere.exe -latest -products * -requires Microsoft.VisualStudio.Component.VC.Tools.x86.x64 -find VC\Auxiliary\Build\vcvars64.bat`) do set "vcvars=%%i"
popd
if not defined vcvars (
    echo Could not find the Visual Studio x64 C++ tools with vswhere. 1>&2
    exit /b 1
)
call "%vcvars%" 1>&2
if errorlevel 1 exit /b 1
set "TYPELISP_WINDOWS_LINK=%VCToolsInstallDir%bin\Hostx64\x64\link.exe"
if not exist "%TYPELISP_WINDOWS_LINK%" (
    echo Missing MSVC linker "%TYPELISP_WINDOWS_LINK%". 1>&2
    exit /b 1
)
if not defined LIB (
    echo The Visual Studio x64 environment did not set LIB. 1>&2
    exit /b 1
)
setlocal EnableDelayedExpansion
echo TYPELISP_WINDOWS_LINK=!TYPELISP_WINDOWS_LINK!
echo LIB=!LIB!
