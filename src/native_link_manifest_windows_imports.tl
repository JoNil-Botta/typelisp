;# System import providers shared by the Windows profile and PE resolver.
(import native_link_manifest_types as n)
(import compiler_runtime_bindings as runtime)
(import stdlib.iterator)
(import stdlib.string)

;; Additional kernel32 functions declared by the Windows stdlib, CLI and TLCI runtime.
(define stdlib-kernel-functions : (Array String 96)
  (array
    "AreFileApisANSI"
    "CloseHandle"
    "CompareStringOrdinal"
    "CreateDirectoryA"
    "CreateDirectoryW"
    "CreateFileA"
    "CreateFileW"
    "CreateFileMappingW"
    "CreateJobObjectA"
    "CreatePipe"
    "CreateProcessA"
    "CreateSemaphoreA"
    "CreateThread"
    "DeleteFileA"
    "DeleteFileW"
    "DeleteProcThreadAttributeList"
    "DuplicateHandle"
    "FindClose"
    "FindFirstFileA"
    "FindFirstFileW"
    "FindNextFileA"
    "FindNextFileW"
    "FlushFileBuffers"
    "FreeEnvironmentStringsA"
    "FreeLibrary"
    "GetActiveProcessorCount"
    "GetConsoleCP"
    "GetCurrentDirectoryA"
    "GetCurrentProcess"
    "GetCurrentProcessId"
    "GetCurrentThreadId"
    "GetEnvironmentStringsA"
    "GetExitCodeProcess"
    "GetFileAttributesA"
    "GetFileAttributesExA"
    "GetFileAttributesExW"
    "GetFileAttributesW"
    "GetFileInformationByHandle"
    "GetFileInformationByHandleEx"
    "GetFileSizeEx"
    "GetFileType"
    "GetFinalPathNameByHandleW"
    "GetFullPathNameW"
    "GetHandleInformation"
    "GetModuleFileNameW"
    "GetProcAddress"
    "GetProcessHeap"
    "GetSystemDirectoryW"
    "GetSystemTimeAsFileTime"
    "GetTempFileNameA"
    "GetTempPathA"
    "GetTickCount64"
    "GetVolumeInformationByHandleW"
    "HeapAlloc"
    "HeapFree"
    "InitializeProcThreadAttributeList"
    "IsProcessInJob"
    "LoadLibraryA"
    "LoadLibraryExW"
    "LockFileEx"
    "MapViewOfFile"
    "MoveFileExA"
    "MoveFileExW"
    "MultiByteToWideChar"
    "OpenProcess"
    "QueryInformationJobObject"
    "QueryPerformanceFrequency"
    "ReOpenFile"
    "ReadFile"
    "ReleaseSemaphore"
    "RemoveDirectoryA"
    "RemoveDirectoryW"
    "ResumeThread"
    "RtlCaptureStackBackTrace"
    "SetConsoleCtrlHandler"
    "SetEnvironmentVariableA"
    "SetFileInformationByHandle"
    "SetFilePointerEx"
    "SetHandleInformation"
    "SetInformationJobObject"
    "SetLastError"
    "SetNamedPipeHandleState"
    "Sleep"
    "SwitchToThread"
    "TerminateJobObject"
    "TerminateProcess"
    "TlsAlloc"
    "TlsGetValue"
    "TlsSetValue"
    "UnlockFileEx"
    "UnmapViewOfFile"
    "UpdateProcThreadAttribute"
    "VirtualProtect"
    "VirtualQuery"
    "WaitForSingleObject"
    "WideCharToMultiByte"))
(define stdlib-ntdll-functions
  (array
    "NtClose"
    "NtEnumerateKey"
    "NtMapViewOfSection"
    "NtOpenKeyEx"
    "NtQueryValueKey"
    "NtSetInformationFile"
    "RtlFormatCurrentUserKeyPath"
    "RtlFreeUnicodeString"))

(define (binding-dll [text : (& str)] [at : i64] [end : i64]) : String
  (unless
    (string.eq
      (runtime.compiler-runtime-binding-field text at end 0)
      "windows-x86_64")
    (return ""))
  (match (runtime.compiler-runtime-binding-field text at end 3)
    ["kernel32.lib" "kernel32.dll"]
    ["ntdll.lib" "ntdll.dll"]
    [_ ""]))

(define (windows-system-imports-from-bindings [text : (& str)]) : (__tl_dyn-array
    n.SystemImport)
  (let
    [length (string.string-length text)]
    [count
      (+
        (array-length stdlib-kernel-functions)
        (array-length stdlib-ntdll-functions))]
    [at : i64 0]
    (while (< at length)
      (let
        [end (runtime.compiler-runtime-binding-line-end text at)]
        [dll (binding-dll text at end)]
        (when (not (string.eq (& dll) "")) (+= count 1))
        (set! at (+ end 1))))
    (let
      [imports (__tl_make-array n.SystemImport count)]
      [index : i64 0]
      (set! at 0)
      (while (< at length)
        (let
          [end (runtime.compiler-runtime-binding-line-end text at)]
          [dll (binding-dll text at end)]
          (when
            (not (string.eq (& dll) ""))
            (set!
              (array-ref imports index)
              (n.SystemImport
                (runtime.compiler-runtime-binding-field text at end 1)
                dll))
            (+= index 1))
          (set! at (+ end 1))))
      (for [i (iterator.range 0 (array-length stdlib-kernel-functions))]
        (set!
          (array-ref imports (+ index i))
          (n.SystemImport
            (string.copy (& (array-ref stdlib-kernel-functions i)))
            "kernel32.dll")))
      (+= index (array-length stdlib-kernel-functions))
      (for [i (iterator.range 0 (array-length stdlib-ntdll-functions))]
        (set!
          (array-ref imports (+ index i))
          (n.SystemImport
            (string.copy (& (array-ref stdlib-ntdll-functions i)))
            "ntdll.dll")))
      imports)))

(define (windows-system-imports) : (__tl_dyn-array n.SystemImport)
  (windows-system-imports-from-bindings
    (& runtime.compiler-runtime-bindings-text)))