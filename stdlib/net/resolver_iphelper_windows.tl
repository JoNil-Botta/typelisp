;# Process-lifetime IP Helper capability. System32-only loading and identity
;# verification precede the same-symbol integer and typed lookups.
(cfg windows (import stdlib.ffi))
(cfg windows (import stdlib.net.resolver_hosts_windows as hosts))
(import stdlib.string)

;: The module reference and exactly typed entry travel together.
(defstruct Capability
  (module u64 (:opaque))
  (entry
    (CFunc unsafe-non-null (-> u32 u32 (Ptr u8) (MutPtr u64) (MutPtr u32) u32))
    (:opaque)))

;: Unpublished errors retain only the loader's bounded status.
(defenum LoadResult
  (:must-use)
  (Unavailable u32)
  (Loaded Capability))

;: Use value-level hooks; only the native wrappers cross the pointer boundary.
(defstruct Loader
  (load (-> (& (Array u16 13)) u64 u32 u64))
  (identity (-> u64 bool))
  (address (-> u64 (& str) u64))
  (typed
    (->
      u64
      (& str)
      (CFunc
        unsafe-nullable
        (-> u32 u32 (Ptr u8) (MutPtr u64) (MutPtr u32) u32))))
  (release (-> u64 unit))
  (error (-> u32)))

;: A rejected module is released exactly once after saving GetLastError.
(define (reject [ops : (& Loader)] [module : u64] [code : u32]) : LoadResult
  (ops.release module)
  (Unavailable code))

;: Construct privately; neither a failed lookup nor a rejected path escapes.
(unsafe
  (define (candidate [ops : (& Loader)]) : LoadResult
    (let
      [name : (Array u16 13) (make-array u16 13)]
      [dll : String "Iphlpapi.dll"]
      [i : i64 0]
      (while (< i 12)
        (set! (array-ref name i) (cast (string.string-ref (& dll) i) : u16))
        (set! i (+ i 1)))
      (let
        [module : u64 (ops.load (& name) (cast 0 : u64) (cast 0x800 : u32))]
        (when (= module 0) (return (Unavailable (ops.error))))
        (when
          (not (ops.identity module))
          (return (reject ops module (cast 13 : u32))))
        (when
          (= (ops.address module "GetAdaptersAddresses") 0)
          (return (reject ops module (ops.error))))
        (let
          [entry : (CFunc
            unsafe-nullable
            (-> u32 u32 (Ptr u8) (MutPtr u64) (MutPtr u32) u32))
            (ops.typed module "GetAdaptersAddresses")]
          (if (ptr-null? entry)
            (reject ops module (ops.error))
            (Loaded (Capability module (c-fn-check entry)))))))))

;: State and slot occupy static storage. No arena lifetime is involved.
(defstruct Publication
  (:opaque)
  (state i64)
  (slot LoadResult))

;: One process-wide slot retains the validated module and callable entry.
(define published : Publication
  (Publication 0 (Unavailable (cast 0 : u32))))

;: The CAS winner alone builds a candidate. Ready is the last seq-cst write.
;: Host injection is unsafe because it selects the DLL and the code to execute.
(unsafe
  (define (ensure-with [ops : (& Loader)]) : LoadResult
    (while true
      (let
        [state : i64
          (unsafe
            (atomic-load (ptr-addr-of published.state)))]
        (cond
          [(= state 2) (return published.slot)]
          [(= state 0)
            (when
              (=
                (unsafe
                  (atomic-cas! (ptr-addr-of published.state) 0 1))
                0)
              (match (unsafe
                (candidate ops))
                [(Unavailable code)
                  (unsafe
                    (atomic-store! (ptr-addr-of published.state) 0))
                  (return (Unavailable code))]
                [(Loaded cap)
                  (set! published.slot (Loaded cap))
                  (unsafe
                    (atomic-store! (ptr-addr-of published.state) 2))
                  (return published.slot)]))]
          [else unit])))
    (Unavailable (cast 13 : u32))))

(cfg
  windows
  (unsafe
    (extern (load-w [name : (Ptr u16)] [file : u64] [flags : u32]) : u64 (:symbol "LoadLibraryExW"))))

(cfg
  windows
  (unsafe
    (extern (module-path-w [module : u64] [name : (MutPtr u16)] [size : u32]) : u32 (:symbol "GetModuleFileNameW"))))

(cfg
  windows
  (unsafe
    (extern (compare-w
      [a : (Ptr u16)]
      [n : i32]
      [b : (Ptr u16)]
      [m : i32]
      [ignore-case : i32]) : i32 (:symbol "CompareStringOrdinal"))))

(cfg
  windows
  (unsafe
    (extern (lookup-address [module : u64] [name : (Ptr u8)]) : u64 (:symbol "GetProcAddress"))))

(cfg
  windows
  (unsafe
    (extern (lookup-entry [module : u64] [name : (Ptr u8)]) : (CFunc
      unsafe-nullable
      (-> u32 u32 (Ptr u8) (MutPtr u64) (MutPtr u32) u32)) (:symbol "GetProcAddress"))))

(cfg
  windows
  (unsafe
    (extern (free-module [module : u64]) : i32 (:symbol "FreeLibrary"))))

;: A preloaded basename can take precedence over a filesystem search.
(cfg
  windows
  (define (identity? [module : u64]) : bool
    (match (hosts.system-path
      "\\Iphlpapi.dll"
      hosts.system-directory
      hosts.last-error)
      [(PathError _) false]
      [(PathOk expected)
        (let
          [n : i64 (array-length expected)]
          [actual : (__tl_dyn-array u16) (__tl_make-array u16 n)]
          [got : i64
            (cast
              (unsafe
                (module-path-w module (__tl_array-data actual) (cast n : u32)))
              : i64)]
          (and
            (= got (- n 1))
            (= (array-ref actual got) 0)
            (=
              (unsafe
                (compare-w
                  (ptr-cast (__tl_array-data expected) : (Ptr u16))
                  (cast got : i32)
                  (ptr-cast (__tl_array-data actual) : (Ptr u16))
                  (cast got : i32)
                  (cast 1 : i32)))
              2)))])))

(cfg
  windows
  (define (ensure-system) : LoadResult
    (let
      [ops : Loader
        (Loader
          (lambda ([name : (& (Array u16 13))] [file : u64] [flags : u32]) : u64
            (unsafe
              (load-w
                (ptr-cast (__tl_array-data (deref name)) : (Ptr u16))
                file
                flags)))
          identity?
          (lambda ([module : u64] [name : (& str)]) : u64
            (unsafe
              (lookup-address module (ffi.cstr name))))
          (lambda ([module : u64] [name : (& str)]) : (CFunc
              unsafe-nullable
              (-> u32 u32 (Ptr u8) (MutPtr u64) (MutPtr u32) u32))
            (unsafe
              (lookup-entry module (ffi.cstr name))))
          (lambda ([module : u64]) : unit
            (unsafe
              (free-module module))
            unit)
          hosts.last-error)]
      (unsafe
        (ensure-with (& ops))))))

;: The caller owns aligned words and an addressable size cell. Check their
;: relationship before passing either to the native implementation.
(define (query
  [cap : Capability]
  [words : (&mut (__tl_dyn-array u64))]
  [size : (&mut u32)]) : u32
  (let
    [count : u32 (deref size)]
    (when
      (or
        (= count 0)
        (> count 1048576)
        (< (array-length (deref words)) (/ (+ (cast count : i64) 7) 8)))
      (return (cast 87 : u32)))
    (let
      [status : u32
        (unsafe
          (cap.entry
            (cast 0 : u32)
            (cast 0x26 : u32)
            (ptr-null : (Ptr u8))
            (__tl_array-data (deref words))
            (ptr-addr-of count)))]
      (set! (deref size) count)
      status)))