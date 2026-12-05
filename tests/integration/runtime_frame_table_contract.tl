(cfg compiler-backtrace (import stdlib.ffi))
(cfg compiler-backtrace (import stdlib.runtime))
(cfg (all linux compiler-backtrace) (import stdlib.thread))

;; Debug map words use a half-open PC interval and a pair of (address,length)
;; fields referencing the string section. All table reads use live storage.
(cfg
  compiler-backtrace
  (define (records-ok?) : bool
    (let
      [words : (__tl_dyn-array i64) (__tl_make-array i64 16)]
      [name : (Ptr u8) (ffi.cstr "sample")]
      [start : i64
        (unsafe
          (runtime.ptr-arg name))]
      [end : i64 (+ start 6)]
      (set! (array-ref words 0) 100)
      (set! (array-ref words 1) 200)
      (set! (array-ref words 2) start)
      (set! (array-ref words 3) 6)
      (set! (array-ref words 4) end)
      (set! (array-ref words 5) 0)
      (set! (array-ref words 8) 200)
      (set! (array-ref words 9) 300)
      (unsafe
        (let
          [row : (Ptr i64) (ptr-cast (__tl_array-data words) : (Ptr i64))]
          [next : (Ptr i64) (runtime.backtrace-map-find 200 row 2)]
          (when (ptr-null? next) (return false))
          (unless (= (runtime.backtrace-map-word next 0) 200) (return false))
          (unless (= (runtime.backtrace-map-word row 1) 200) (return false))
          (unless
            (ptr-null? (runtime.backtrace-map-find 300 row 2))
            (return false))
          (unless (runtime.backtrace-row-valid? row start end) (return false))
          (set! (array-ref words 5) 1)
          (when (runtime.backtrace-row-valid? row start end) (return false))
          (unless
            (runtime.backtrace-string-range-valid? end 0 start end)
            (return false))
          (when
            (runtime.backtrace-string-range-valid? start 7 start end)
            (return false))
          (let
            [path : (Ptr u8) (ffi.cstr "a/stdlib/runtime.tl")]
            (set! (array-ref words 4) (runtime.ptr-arg path))
            (set! (array-ref words 5) 19)
            (unless (runtime.backtrace-runtime-path? row) (return false))
            (set! (array-ref words 5) 16)
            (when (runtime.backtrace-runtime-path? row) (return false)))
          true)))))

(cfg
  compiler-backtrace
  (define (entry-ok?) : bool
    (let
      [lower : (Ptr u8) (ffi.cstr "typelisp_backtrace=x")]
      [empty : (Ptr u8) (ffi.cstr "TYPELISP_BACKTRACE=")]
      (unsafe
        (let
          [folded : (Ptr u8) (runtime.backtrace-env-entry-value lower true)]
          [value : (Ptr u8) (runtime.backtrace-env-entry-value empty false)]
          (when (ptr-null? folded) (return false))
          (when (ptr-null? value) (return false))
          (and
            (= (runtime.ptr-arg folded) (+ (runtime.ptr-arg lower) 19))
            (= (ptr-read folded) (cast 'x' : u8))
            (= (ptr-read value) (cast 0 : u8))
            (ptr-null? (runtime.backtrace-env-entry-value lower false))))))))

;; The linked image owns both sections. Compare scalar bounds and inspect
;; a complete record only after checking its stride and the section length.
(cfg
  compiler-backtrace
  (define (linked-sections?) : bool
    (unsafe
      (let
        [rows : (Ptr i64) (runtime.runtime-backtrace-map-begin)]
        [lo : i64 (runtime.ptr-arg (ptr-cast rows : (Ptr u8)))]
        [hi : i64
          (runtime.ptr-arg
            (ptr-cast (runtime.runtime-backtrace-map-end) : (Ptr u8)))]
        [start : i64 (runtime.ptr-arg (runtime.runtime-backtrace-string-begin))]
        [end : i64 (runtime.ptr-arg (runtime.runtime-backtrace-string-end))]
        (unless (and (> hi lo) (= (% (- hi lo) 64) 0)) (return false))
        (unless (> end start) (return false))
        (unless (runtime.backtrace-row-valid? rows start end) (return false))
        (unless
          (runtime.backtrace-string-range-valid? end 0 start end)
          (return false))
        true))))

(cfg
  (all linux compiler-backtrace)
  (define (entry-stack?) : bool
    (unsafe
      (let
        [frame : i64
          (runtime.ptr-arg
            (ptr-cast (runtime.runtime-backtrace-frame-pointer) : (Ptr u8)))]
        [low : i64 (runtime.runtime-backtrace-stack-low)]
        [high : i64 (runtime.runtime-backtrace-stack-high)]
        [argc : i64 (program-argc)]
        [argv : (Ptr (Ptr u8)) (program-argv)]
        (and
          (> low 0)
          (>= frame low)
          (<= frame (- high 16))
          (= (% frame 8) 0)
          (> argc 0)
          (not (ptr-null? argv))
          (ptr-null? (ptr-read (ptr-offset argv argc)))
          (not (ptr-null? (program-envp))))))))

(cfg
  (all linux compiler-backtrace)
  (define (worker-stack [_arg : i64]) : i64
    (if (entry-stack?)
      (runtime.runtime-backtrace-stack-low)
      0)))

(cfg
  (all linux compiler-backtrace)
  (define (stacks-ok?) : bool
    (unless (entry-stack?) (return false))
    (let
      [main-low : i64 (runtime.runtime-backtrace-stack-low)]
      [main-high : i64 (runtime.runtime-backtrace-stack-high)]
      (match (unsafe
        (thread.spawn worker-stack 0))
        [(ThreadSpawnErr _) false]
        [(ThreadSpawnOk worker)
          (let
            [other : i64
              (thread.join-result-value-or
                (unsafe
                  (thread.join worker))
                0)]
            (and (> other 0) (or (< other main-low) (>= other main-high))))]))))

(define (main) : i64
  (cfg
    compiler-backtrace
    (if (and
      (records-ok?)
      (entry-ok?)
      (linked-sections?)
      (cfg linux (stacks-ok?) true))
      42
      1)
    42))