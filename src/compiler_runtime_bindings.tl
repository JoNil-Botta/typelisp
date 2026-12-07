;; compiler_runtime_bindings.tl - The external runtime bindings each target
;; declares, as one checked table (#8318).
;;
;; A row is one line of five tab-separated fields:
;; - target: `windows-x86_64` or `linux-x86_64`.
;; - name: the external symbol.
;; - kind: `function` or `data`, the object symbol kind it binds.
;; - provider: the import library that resolves it. Windows source builds link
;;   exactly the providers of the Windows rows (build_run_core); a Linux row
;;   would name none, `-`.
;; - feature: `always`; the runtime feature that adds it (`startup-profile`);
;;   or `abi-fixture` for a binding only the native ABI fixtures call.
;; A binding never names a compiler-owned runtime definition (`tl_`/`_tl_`):
;; the compiler owns their definitions and link names.
;; The Linux runtime text declares and calls no external symbol, so Linux has
;; no rows.
(import stdlib.iterator)
(import stdlib.string)

(define windows-process-entry : String
  "_tl_start")
(define windows-stack-reserve : i64
  268435456)
(define compiler-runtime-bindings-text : String
  "windows-x86_64\tConvertThreadToFiber\tfunction\tkernel32.lib\talways
windows-x86_64\tCreateFiberEx\tfunction\tkernel32.lib\talways
windows-x86_64\tExitProcess\tfunction\tkernel32.lib\talways
windows-x86_64\tGetCommandLineA\tfunction\tkernel32.lib\talways
windows-x86_64\tGetStdHandle\tfunction\tkernel32.lib\talways
windows-x86_64\tSetThreadStackGuarantee\tfunction\tkernel32.lib\talways
windows-x86_64\tSetUnhandledExceptionFilter\tfunction\tkernel32.lib\talways
windows-x86_64\tSwitchToFiber\tfunction\tkernel32.lib\talways
windows-x86_64\tVirtualAlloc\tfunction\tkernel32.lib\talways
windows-x86_64\tVirtualFree\tfunction\tkernel32.lib\talways
windows-x86_64\tWriteFile\tfunction\tkernel32.lib\talways
windows-x86_64\tGetLastError\tfunction\tkernel32.lib\talways
windows-x86_64\tQueryPerformanceCounter\tfunction\tkernel32.lib\tstartup-profile
windows-x86_64\tNtCreateFile\tfunction\tntdll.lib\tabi-fixture
")

;; The end of the line starting at `start`: its `\n`, or the end of `text`.
(define (compiler-runtime-binding-line-end [text : (& text str)] [start : i64]) : i64
  (let
    [end : i64 (string.index-of-byte text start (cast 10 : u8))]
    (if (< end 0)
      (string.string-length text)
      end)))

;; Field `field` (0-based) of the row in `start..end`, or "" past the last.
(define (compiler-runtime-binding-field
  [text : (& text str)]
  [start : i64]
  [end : i64]
  [field : i64]) : String
  (let
    [index : i64 start]
    [seen : i64 0]
    [field-start : i64 -1]
    [field-end : i64 -1]
    (when (= field 0) (set! field-start start))
    (while (and (< index end) (< field-end 0))
      (when
        (= (string.char-at text index) '\t')
        (cond
          [(= seen field) (set! field-end index)]
          [(= (+ seen 1) field) (set! field-start (+ index 1))]
          [else unit])
        (+= seen 1))
      (+= index 1))
    (cond
      [(< field-start 0) ""]
      [(< field-end 0) (string.substring text field-start (- end field-start))]
      [else (string.substring text field-start (- field-end field-start))])))

;; An upper bound on the rows of `text`, and so on its distinct providers:
;; its line breaks plus one.
(define (compiler-runtime-binding-row-bound [text : (& text str)]) : i64
  (let
    [count : i64 1]
    (for [index (iterator.range 0 (string.string-length text))]
      (when (= (string.char-at text index) '\n') (+= count 1)))
    count))

;: `target`'s providers in the table `text`, in first-use order, without
;: repeats.
(define (compiler-runtime-binding-providers-in
  [text : (& text str)]
  [target : (& target str)]) : (__tl_dyn-array String)
  (let
    [length : i64 (string.string-length text)]
    [out : (__tl_dyn-array String)
      (__tl_make-array String (compiler-runtime-binding-row-bound text))]
    [count : i64 0]
    [start : i64 0]
    (while (< start length)
      (let
        [end : i64 (compiler-runtime-binding-line-end text start)]
        [provider : String (compiler-runtime-binding-field text start end 3)]
        [seen : bool false]
        (when
          (string.eq (compiler-runtime-binding-field text start end 0) target)
          (for [index (iterator.range 0 count)]
            (when (string.eq (array-ref out index) provider) (set! seen true)))
          (unless seen (set! (array-ref out count) provider) (+= count 1)))
        (set! start (+ end 1))))
    (let
      [result : (__tl_dyn-array String) (__tl_make-array String count)]
      (for [index (iterator.range 0 count)]
        (set! (array-ref result index) (replace! (array-ref out index) "")))
      result)))

;: `target`'s providers in first-use order, without repeats.
(define (compiler-runtime-binding-providers [target : (& target str)]) : (__tl_dyn-array
    String)
  (compiler-runtime-binding-providers-in
    (& compiler-runtime-bindings-text)
    target))