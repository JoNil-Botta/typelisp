;; The freestanding profile supplies named Win32 providers without SDK discovery.
;; Explicit short-import members retain the DLL, ordinal/name and code/data kind
;; validated by the COFF reader. Every row here was demanded by a live edge.
(import compiler_runtime_bindings as runtime)
(import linker_coff_import_member_writer as imp)
(import linker_pe_input as input)
(import linker_static_graph as graph)
(import stdlib.vector)
(import stdlib.hashmap)
(import stdlib.byte_le as le)
(import stdlib.string)
(import stdlib.str_cat_runtime as cat)
(import stdlib.iterator)
(import (hashmap.hashmap String i64) as names)
(import (vector.vector Row core) as rows)
(import (vector.vector String core) as dlls)

(defstruct Row
  (dll i64)
  (iat i64)
  (public-symbol i64)
  (kind i64)
  (needs-thunk bool)
  (name String)
  (ordinal i64))

(defstruct State
  (rows rows.Vec)
  (dlls dlls.Vec)
  (dll-index names.Map)
  (providers names.Map)
  (needs-host bool))

(defstruct Directory
  (thunks i64)
  (descriptors i64)
  (iat i64)
  (iat-size i64))

;; Additional kernel32 functions declared by the Windows stdlib, CLI and TLCI runtime.
(define stdlib-kernel-functions : (Array String 85)
  (array
    "AreFileApisANSI"
    "CloseHandle"
    "CompareStringOrdinal"
    "CreateDirectoryA"
    "CreateFileA"
    "CreateFileW"
    "CreateFileMappingW"
    "CreateJobObjectA"
    "CreatePipe"
    "CreateProcessA"
    "CreateSemaphoreA"
    "CreateThread"
    "DeleteFileA"
    "DeleteProcThreadAttributeList"
    "DuplicateHandle"
    "FindClose"
    "FindFirstFileA"
    "FindNextFileA"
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
    "GetFileInformationByHandle"
    "GetFileSizeEx"
    "GetFileType"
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
    "HeapAlloc"
    "HeapFree"
    "InitializeProcThreadAttributeList"
    "IsProcessInJob"
    "LoadLibraryA"
    "LoadLibraryExW"
    "LockFileEx"
    "MapViewOfFile"
    "MoveFileExA"
    "MultiByteToWideChar"
    "OpenProcess"
    "QueryInformationJobObject"
    "QueryPerformanceFrequency"
    "ReOpenFile"
    "ReadFile"
    "ReleaseSemaphore"
    "RemoveDirectoryA"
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

;; Additional ntdll functions declared by the Windows stdlib and test harness.
(define stdlib-ntdll-functions : (Array String 1)
  (array "NtMapViewOfSection"))

(define (profile [text : (& str)]) : State
  (let
    [s
      (State
        (rows.new)
        (dlls.new)
        (names.with-capacity 4)
        (names.with-capacity 128)
        false)]
    [at : i64 0]
    (while (< at (string.string-length text))
      (let
        [end (runtime.compiler-runtime-binding-line-end text at)]
        [target (runtime.compiler-runtime-binding-field text at end 0)]
        (when
          (string.eq (& target) "windows-x86_64")
          (let
            [provider (runtime.compiler-runtime-binding-field text at end 3)]
            (names.insert-ref!
              (&mut s.providers)
              (runtime.compiler-runtime-binding-field text at end 1)
              (match provider
                ["kernel32.lib" 0]
                ["ntdll.lib" 1]
                [_ -1]))))
        (set! at (+ end 1))))
    (for [i (iterator.range 0 (array-length stdlib-kernel-functions))]
      (names.insert-ref!
        (&mut s.providers)
        (string.copy (& (array-ref stdlib-kernel-functions i)))
        0))
    (for [i (iterator.range 0 (array-length stdlib-ntdll-functions))]
      (names.insert-ref!
        (&mut s.providers)
        (string.copy (& (array-ref stdlib-ntdll-functions i)))
        1))
    s))

(define (symbol!
  [g : (&mut graph.Graph)]
  [name : String]
  [section : i64]
  [offset : i64]
  [global? : bool]) : graph.Status
  (graph.add-symbol!
    g
    (graph.LinkSymbol name section offset global? false false false 0 0 0)))

(define (add!
  [g : (&mut graph.Graph)]
  [s : (&mut State)]
  [dll : (& str)]
  [plan : (& imp.CoffImportPlan)]) : graph.Status
  (let
    [d (names.lookup-value-or (names.get-borrowed (& s.dll-index) dll) -1)]
    [iat-name (cat.str-cat "__imp_" (string.copy (& plan.public-name)))]
    [iat g.symbols.len]
    [public : i64 -1]
    (when
      (< d 0)
      (set! d s.dlls.len)
      (dlls.push-ref! (&mut s.dlls) (string.copy dll))
      (names.insert-ref! (&mut s.dll-index) (string.copy dll) d))
    (try (symbol! g iat-name graph.absolute 0 true))
    (when
      (!= plan.kind 1)
      (set! public g.symbols.len)
      (try (symbol! g (string.copy (& plan.public-name)) graph.absolute 0 true))
      ;; Only direct references to a code import require an executable thunk.
      (when
        (= plan.kind 0)
        (set! (array-ref g.symbols.slots public).info (+ s.rows.len 1))))
    (rows.push-ref!
      (&mut s.rows)
      (Row
        d
        iat
        public
        plan.kind
        false
        (string.copy (& plan.import-name))
        plan.ordinal))
    (Ok)))

(define (builtin! [g : (&mut graph.Graph)] [s : (&mut State)] [name : (& str)]) : graph.Status
  (let
    [base
      (if (string.is-string-prefix-at name "__imp_" 0)
        (string.substring name 6 (- (string.string-length name) 6))
        (string.copy name))]
    [d (names.lookup-value-or (names.get-borrowed (& s.providers) (& base)) -1)]
    (when
      (< d 0)
      (set! s.needs-host true)
      (return (Err (cat.str-cat "unresolved external: " (string.copy name)))))
    (add!
      g
      s
      (if (= d 0)
        "kernel32.dll"
        "ntdll.dll")
      (& (imp.CoffImportPlan (string.copy (& base)) base 0 0 0 1)))))

(define (align [n : i64] [a : i64]) : i64
  (bit-and (+ n (- a 1)) (- 0 a)))

(define (section!
  [g : (&mut graph.Graph)]
  [name : String]
  [class : i64]
  [alignment : i64]
  [size : i64]) : unit
  (graph.add-section!
    g
    (graph.LinkSection
      name
      class
      alignment
      size
      (__tl_make-array u8 size)
      -1
      -1
      -1
      -1
      true
      0)))

(define (edge!
  [g : (&mut graph.Graph)]
  [source : i64]
  [site : i64]
  [target : i64]
  [kind : i64]) : unit
  (graph.add-edge! g source (graph.LinkEdge target site kind 0 -1)))

(define (text!
  [out : (&mut (__tl_dyn-array u8))]
  [offset : i64]
  [value : (& str)]) : unit
  (for [j (iterator.range 0 (string.string-length value))]
    (set!
      (array-ref (deref out) (+ offset j))
      (cast (string.string-ref value j) : u8))))

(defenum ResultDirectory
  (Ok Directory)
  (Err String))

(define (layout! [g : (&mut bytes graph.Graph)] [s : (& row State)]) : ResultDirectory
  (let
    [n s.rows.len]
    [ds s.dlls.len]
    [desc (* 20 (+ ds 1))]
    [ilt (align desc 8)]
    [table-size (* 8 (+ n ds))]
    [iat (+ ilt table-size)]
    [strings (+ iat table-size)]
    [total strings]
    [codes : i64 0]
    [slots (__tl_make-array i64 ds)]
    [id g.sections.len]
    [text (+ id 1)]
    [base g.symbols.len]
    (when (= n 0) (return (Ok (Directory -1 0 0 0))))
    (for [d (iterator.range 0 ds)]
      (+= total (+ 1 (string.string-length (& (array-ref s.dlls.slots d))))))
    (for [i (iterator.range 0 n)]
      (let
        [r : (& row Row) (& (array-ref s.rows.slots i))]
        (+= (array-ref slots r.dll) 1)
        (when r.needs-thunk (+= codes 1))
        (when
          (= r.ordinal 0)
          (set! total (+ (align total 2) 3 (string.string-length (& r.name)))))))
    (when
      (> total input.max-bytes)
      (return (Err "import directory exceeds image capacity")))
    (section! g ".idata" input.idata 8 total)
    (section! g ".text" input.code 2 (* codes 6))
    (try (symbol! g "" id 0 false))
    (let
      [next : i64 0]
      (for [d (iterator.range 0 ds)]
        (let
          [p (* 20 d)]
          [len (array-ref slots d)]
          [name : (& row str) (& (array-ref s.dlls.slots d))]
          (set! (array-ref slots d) next)
          (let
            [out : (&mut bytes (__tl_dyn-array u8))
              (&mut (array-ref g.sections.slots id).bytes)]
            (le.set-u32! out p (+ ilt (* next 8)))
            (le.set-u32! out (+ p 12) strings)
            (le.set-u32! out (+ p 16) (+ iat (* next 8)))
            (text! out strings name))
          (edge! g id p base 3)
          (edge! g id (+ p 12) base 3)
          (edge! g id (+ p 16) base 3)
          (+= strings (+ 1 (string.string-length name)))
          (+= next (+ len 1)))))
    (let
      [code-pos : i64 0]
      (for [i (iterator.range 0 n)]
        (let
          [r : (& row Row) (& (array-ref s.rows.slots i))]
          [delta (* 8 (array-ref slots r.dll))]
          [slot (+ iat delta)]
          [lookup (+ ilt delta)]
          (+= (array-ref slots r.dll) 1)
          (set! (array-ref g.symbols.slots r.iat).section id)
          (set! (array-ref g.symbols.slots r.iat).value slot)
          (cond
            [r.needs-thunk
              (set! (array-ref g.symbols.slots r.public-symbol).section text)
              (set! (array-ref g.symbols.slots r.public-symbol).value code-pos)
              (le.set-u16!
                (&mut (array-ref g.sections.slots text).bytes)
                code-pos
                0x25ff)
              (edge! g text (+ code-pos 2) r.iat 4)
              (+= code-pos 6)]
            [(= r.kind 2)
              (let
                [sym r.public-symbol]
                (set! (array-ref g.symbols.slots sym).section id)
                (set! (array-ref g.symbols.slots sym).value slot))]
            [else unit])
          (if (> r.ordinal 0)
            (let
              [v (bit-or (shl (cast 1 : i64) 63) r.ordinal)]
              (le.set-u64! (&mut (array-ref g.sections.slots id).bytes) slot v)
              (le.set-u64!
                (&mut (array-ref g.sections.slots id).bytes)
                lookup
                v))
            (begin
              (set! strings (align strings 2))
              (le.set-u32!
                (&mut (array-ref g.sections.slots id).bytes)
                slot
                strings)
              (le.set-u32!
                (&mut (array-ref g.sections.slots id).bytes)
                lookup
                strings)
              (text!
                (&mut (array-ref g.sections.slots id).bytes)
                (+ strings 2)
                (& r.name))
              (edge! g id slot base 3)
              (edge! g id lookup base 3)
              (+= strings (+ 3 (string.string-length (& r.name)))))))))
    (Ok (Directory text desc iat table-size))))

(define (new) : State
  (profile (& runtime.compiler-runtime-bindings-text)))