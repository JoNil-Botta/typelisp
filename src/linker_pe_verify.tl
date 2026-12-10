;; Re-read the serialized PE. All file extents and address translations below
;; come from its final headers, independently of the linker's contribution map.
(import compiler_runtime_bindings as runtime)
(import linker_pe_input as input)
(import linker_pe_layout as layout)
(import linker_pe_imports as imp)
(import linker_pe_base_reloc as reloc)
(import stdlib.format)
(import linker_pe_exports as ex)
(import linker_static_graph as graph)
(import stdlib.byte_le as le)
(import stdlib.byte_reader as reader)
(import stdlib.iterator)
(import stdlib.string)
(import stdlib.sort)
(import stdlib.vector)
(import (vector.vector i64) as ints)
(import (sort.vec i64) as sorted)

(define (sort-functions!
  [out : (&mut (__tl_dyn-array u8))]
  [start : i64]
  [size : i64]) : unit
  (let
    [keys (ints.new)]
    [n (/ size 12)]
    [copy (__tl_make-array i64 (* n 2))]
    (for [i (iterator.range 0 n)]
      (let
        [at (+ start (* i 12))]
        [begin (le.read-u32 out at)]
        (ints.push-ref! (&mut keys) (bit-or (shl begin 32) i))
        (set! (array-ref copy (* i 2)) (le.read-u64 out at))
        (set! (array-ref copy (+ (* i 2) 1)) (le.read-u32 out (+ at 8)))))
    (sorted.sort! (&mut keys))
    (for [i (iterator.range 0 n)]
      (let
        [source (* 2 (bit-and (array-ref keys.slots i) 0xffffffff))]
        [at (+ start (* 12 i))]
        (le.set-u64! out at (array-ref copy source))
        (le.set-u32! out (+ at 8) (array-ref copy (+ source 1)))))))

(define (contains? [s : (& layout.Span)] [rva : i64] [width : i64]) : bool
  (and
    (> s.size 0)
    (>= rva s.rva)
    (reader.range-present? s.size (- rva s.rva) width)))

(define (file-at [s : (& layout.Span)] [rva : i64]) : i64
  (+ s.file (- rva s.rva)))

(define (nonvolatile? [reg : i64]) : bool
  (or (= reg 3) (and (>= reg 5) (<= reg 7)) (>= reg 12)))

;; Chained UNWIND_INFO links followed before a record is rejected as cyclic.
(define max-chain : i64
  32)

;; Why the UNWIND_INFO at `address` in `xdata` cannot describe a
;; `length`-byte function, or "". Version 1 only. EHANDLER/UHANDLER name a
;; handler in `code`; CHAININFO a chained RUNTIME_FUNCTION in `code` whose own
;; record is valid, at most `depth` links deep. Unknown forms are rejected.
(define (unwind-failure
  [out : (& (__tl_dyn-array u8))]
  [xdata : (& layout.Span)]
  [code : (& layout.Span)]
  [address : i64]
  [length : i64]
  [depth : i64]) : String
  (unless
    (and (= (% address 4) 0) (contains? xdata address 4))
    (return "UNWIND_INFO outside .xdata"))
  (let
    [at (file-at xdata address)]
    [head (le.byte-le-at out at)]
    [flags (shr head 3)]
    [prolog (le.byte-le-at out (+ at 1))]
    [count (le.byte-le-at out (+ at 2))]
    [frame (le.byte-le-at out (+ at 3))]
    [frame-reg (bit-and frame 15)]
    [tail (+ address 4 (imp.align (* count 2) 4))]
    [i : i64 0]
    [prior prolog]
    [set-frame? false]
    (unless
      (and (= (bit-and head 7) 1) (or (<= flags 3) (= flags 4)))
      (return "unsupported UNWIND_INFO version or flags"))
    (unless (<= prolog length) (return "prolog longer than the function"))
    (unless
      (or (= frame 0) (nonvolatile? frame-reg))
      (return "invalid frame register"))
    (unless
      (contains? xdata address (- tail address))
      (return "unwind codes outside .xdata"))
    (while (< i count)
      (let
        [slot (+ at 4 (* i 2))]
        [position (le.byte-le-at out slot)]
        [op (bit-and (le.byte-le-at out (+ slot 1)) 15)]
        [reg (shr (le.byte-le-at out (+ slot 1)) 4)]
        [extra : i64 0]
        (when (> position prior) (return "unwind codes out of prolog order"))
        (set! prior position)
        (cond
          [(= op 0)
            (unless (nonvolatile? reg) (return "volatile register push"))]
          [(= op 1)
            (when (> reg 1) (return "invalid UWOP_ALLOC_LARGE"))
            (set! extra (+ reg 1))]
          [(= op 2) unit]
          [(= op 3)
            (unless
              (and (= reg 0) (> frame-reg 0) (not set-frame?))
              (return "invalid UWOP_SET_FPREG"))
            (set! set-frame? true)]
          [(or (= op 4) (= op 5))
            (unless (nonvolatile? reg) (return "volatile register save"))
            (set! extra (- op 3))]
          [(or (= op 8) (= op 9))
            (when (< reg 6) (return "volatile XMM register save"))
            (set! extra (- op 7))]
          [(= op 10) (when (> reg 1) (return "invalid UWOP_PUSH_MACHFRAME"))]
          [else (return "unknown unwind code")])
        (when (>= (+ i extra) count) (return "truncated unwind code"))
        (when
          (= op 1)
          (let
            [size
              (if (= reg 0)
                (* 8 (le.read-u16 out (+ slot 2)))
                (le.read-u32 out (+ slot 2)))]
            (when
              (or (= size 0) (!= (% size 8) 0))
              (return "unaligned stack allocation"))))
        (when
          (or (= op 5) (= op 9))
          (unless
            (=
              (%
                (le.read-u32 out (+ slot 2))
                (if (= op 5)
                  8
                  16))
              0)
            (return "unaligned register save")))
        (+= i (+ 1 extra))))
    (unless
      (= set-frame? (> frame-reg 0))
      (return "frame register without UWOP_SET_FPREG"))
    (cond
      [(= flags 0) ""]
      [(< flags 4)
        (if (and
          (contains? xdata tail 4)
          (contains? code (le.read-u32 out (file-at xdata tail)) 1))
          ""
          "exception handler outside .text")]
      [else
        (unless (contains? xdata tail 12) (return "truncated chained entry"))
        (let
          [link (file-at xdata tail)]
          [begin (le.read-u32 out link)]
          [end (le.read-u32 out (+ link 4))]
          (unless
            (and (< begin end) (contains? code begin (- end begin)))
            (return "chained function outside .text"))
          (when (= depth 0) (return "chained UNWIND_INFO too deep or cyclic"))
          (let
            [why
              (unwind-failure
                out
                xdata
                code
                (le.read-u32 out (+ link 8))
                (- end begin)
                (- depth 1))]
            (if (string.eq (& why) "")
              ""
              (if (string.is-string-prefix-at (& why) "chained " 0)
                why
                (format.format "chained {}" why)))))])))

(define (directory?
  [out : (& (__tl_dyn-array u8))]
  [slot : i64]
  [rva : i64]
  [size : i64]) : bool
  (let
    [at (+ layout.optional 112 (* slot 8))]
    (and (= (le.read-u32 out at) rva) (= (le.read-u32 out (+ at 4)) size))))

(define (text? [out : (& (__tl_dyn-array u8))] [at : i64] [text : (& str)]) : bool
  (let
    [n (string.string-length text)]
    (unless
      (reader.range-present? (array-length out) at (+ n 1))
      (return false))
    (for [i (iterator.range 0 n)]
      (when
        (!=
          (le.byte-le-at out (+ at i))
          (cast (string.string-ref text i) : i64))
        (return false)))
    (= (le.byte-le-at out (+ at n)) 0)))

;; Every failure names the field and the RVA it was read at.
(define (import-failure [field : (& str)] [rva : i64]) : graph.Status
  (Err
    (format.format "invalid PE import {} at RVA {:#x}" (string.copy field) rva)))

(define (import-table
  [out : (& (__tl_dyn-array u8))]
  [r : (& layout.Span)]
  [s : (& s imp.State)]
  [code : (& layout.Span)]
  [thunk : i64]) : graph.Status
  (when
    (= s.rows.len 0)
    (unless
      (and (= r.size 0) (directory? out 1 0 0) (directory? out 12 0 0))
      (return (import-failure "directory without imports" r.rva)))
    (return (Ok)))
  (let
    [ds s.dlls.len]
    [size (* (+ ds 1) 20)]
    [table-size (* (+ ds s.rows.len) 8)]
    [lookup (+ r.rva (imp.align size 8))]
    [iat (+ lookup table-size)]
    [indices (__tl_make-array i64 ds)]
    [counts (__tl_make-array i64 ds)]
    (unless
      (and
        (contains? r r.rva size)
        (contains? r lookup (* table-size 2))
        (directory? out 1 r.rva size)
        (directory? out 12 iat table-size))
      (return (import-failure "directory or IAT span" r.rva)))
    (for [i (iterator.range 0 s.rows.len)]
      (+= (array-ref counts (array-ref s.rows.slots i).dll) 1))
    (let
      [next : i64 0]
      (for [d (iterator.range 0 ds)]
        (let
          [at (+ r.file (* 20 d))]
          [rva (+ r.rva (* 20 d))]
          [dll (le.read-u32 out (+ at 12))]
          [name : (& s str) (& (array-ref s.dlls.slots d))]
          (set! (array-ref indices d) next)
          (unless
            (= (le.read-u32 out at) (+ lookup (* 8 next)))
            (return (import-failure "descriptor lookup table" rva)))
          (unless
            (= (le.read-u64 out (+ at 4)) 0)
            (return
              (import-failure "descriptor TimeDateStamp or ForwarderChain" rva)))
          (unless
            (= (le.read-u32 out (+ at 16)) (+ iat (* 8 next)))
            (return (import-failure "descriptor address table" rva)))
          (unless
            (and
              (contains? r dll (+ 1 (string.string-length name)))
              (text? out (file-at r dll) name))
            (return (import-failure "DLL name" dll)))
          (+= next (array-ref counts d))
          (unless
            (= (le.read-u64 out (file-at r (+ lookup (* 8 next)))) 0)
            (return
              (import-failure "lookup table terminator" (+ lookup (* 8 next)))))
          (unless
            (= (le.read-u64 out (file-at r (+ iat (* 8 next)))) 0)
            (return
              (import-failure "address table terminator" (+ iat (* 8 next)))))
          (+= next 1))))
    (for [j (iterator.range (- size 20) size)]
      (unless
        (= (le.byte-le-at out (+ r.file j)) 0)
        (return (import-failure "null descriptor" (+ r.rva (- size 20))))))
    (for [i (iterator.range 0 s.rows.len)]
      (let
        [row : (& s imp.Row) (& (array-ref s.rows.slots i))]
        [delta (* 8 (array-ref indices row.dll))]
        [address (le.read-u64 out (file-at r (+ lookup delta)))]
        (when
          row.needs-thunk
          (unless
            (contains? code thunk 6)
            (return (import-failure "thunk extent" thunk)))
          (let
            [p (file-at code thunk)]
            (unless
              (and
                (= (le.read-u16 out p) 0x25ff)
                (=
                  (+
                    thunk
                    6
                    (cast (cast (le.read-u32 out (+ p 2)) : i32) : i64))
                  (+ iat delta)))
              (return (import-failure "thunk jump" thunk))))
          (+= thunk 6))
        (+= (array-ref indices row.dll) 1)
        (unless
          (= address (le.read-u64 out (file-at r (+ iat delta))))
          (return (import-failure "address table entry" (+ iat delta))))
        (if (> row.ordinal 0)
          (unless
            (= address (bit-or (shl (cast 1 : i64) 63) row.ordinal))
            (return (import-failure "ordinal entry" (+ lookup delta))))
          (begin
            (unless
              (and
                (= (% address 2) 0)
                (contains? r address (+ 3 (string.string-length (& row.name))))
                (text? out (+ 2 (file-at r address)) (& row.name)))
              (return (import-failure "hint/name record" address)))
            (unless
              (= (le.read-u16 out (file-at r address)) row.hint)
              (return (import-failure "hint" address)))))))
    (Ok)))

;; Every failure names the field and the RVA it was read at.
(define (export-failure [field : (& str)] [rva : i64]) : graph.Status
  (Err
    (format.format "invalid PE export {} at RVA {:#x}" (string.copy field) rva)))

;; `text` and its NUL in `[from, limit)` of `r`.
(define (export-text?
  [out : (& (__tl_dyn-array u8))]
  [r : (& layout.Span)]
  [rva : i64]
  [text : (& str)]
  [from : i64]
  [limit : i64]) : bool
  (and
    (>= rva from)
    (<= (+ rva (string.string-length text) 1) limit)
    (text? out (file-at r rva) text)))

;; The section class whose span holds `rva`, or 0.
(define (class-at [ss : (& ss (Array layout.Span 12))] [rva : i64]) : i64
  (for [c (iterator.range 1 (+ layout.class-count 1))]
    (when (contains? (& (array-ref (deref ss) c)) rva 1) (return c)))
  0)

;; Data directory 0 against the export table: zero reserved fields, the
;; ordinal base and counts, tables inside the directory and apart, the DLL
;; name, every address slot (a forwarder string inside the directory, a local
;; RVA outside it in a section of the export's kind, or empty), and the
;; strictly ascending name table with its unbiased ordinals.
(define (export-table
  [out : (& (__tl_dyn-array u8))]
  [ss : (& ss (Array layout.Span 12))]
  [x : (& x ex.ImageExports)]) : graph.Status
  (let
    [n (array-length x.expected)]
    [names (array-length x.named)]
    [r : (& ss layout.Span) (& (array-ref (deref ss) input.rodata))]
    [dir x.rva]
    [limit (+ x.rva x.size)]
    (when
      (= n 0)
      (unless (directory? out 0 0 0) (return (export-failure "directory" dir)))
      (return (Ok)))
    (unless
      (and
        (>= x.size 40)
        (directory? out 0 dir x.size)
        (contains? r dir x.size))
      (return (export-failure "directory span" dir)))
    (let
      [h (file-at r dir)]
      [base (array-ref x.expected 0).ordinal]
      [slots (+ (- (array-ref x.expected (- n 1)).ordinal base) 1)]
      [eat (le.read-u32 out (+ h 28))]
      [npt (le.read-u32 out (+ h 32))]
      [ords (le.read-u32 out (+ h 36))]
      [tables (+ dir 40)]
      [inside?
        (and
          (>= eat tables)
          (<= (+ eat (* 4 slots)) limit)
          (or
            (and (= names 0) (= npt 0) (= ords 0))
            (and
              (>= npt tables)
              (>= ords tables)
              (<= (+ npt (* 4 names)) limit)
              (<= (+ ords (* 2 names)) limit)
              (or (<= (+ npt (* 4 names)) ords) (<= (+ ords (* 2 names)) npt))
              (or (<= (+ npt (* 4 names)) eat) (<= (+ eat (* 4 slots)) npt))
              (or (<= (+ ords (* 2 names)) eat) (<= (+ eat (* 4 slots)) ords)))))]
      ;; Strings follow every table, whichever ends last.
      [strings (+ eat (* 4 slots))]
      [next : i64 0]
      (unless
        (and
          (= (le.read-u64 out h) 0)
          (= (le.read-u32 out (+ h 8)) 0)
          (= (le.read-u32 out (+ h 16)) base)
          (= (le.read-u32 out (+ h 20)) slots)
          (= (le.read-u32 out (+ h 24)) names))
        (return (export-failure "header" dir)))
      (when
        (> names 0)
        (when
          (> (+ npt (* 4 names)) strings)
          (set! strings (+ npt (* 4 names))))
        (when
          (> (+ ords (* 2 names)) strings)
          (set! strings (+ ords (* 2 names)))))
      (unless inside? (return (export-failure "table span" dir)))
      (unless
        (export-text? out r (le.read-u32 out (+ h 12)) (& x.name) strings limit)
        (return (export-failure "DLL name" dir)))
      (for [i (iterator.range 0 slots)]
        (let
          [at (+ eat (* 4 i))]
          [value (le.read-u32 out (file-at r at))]
          (if (and
            (< next n)
            (= (array-ref x.expected next).ordinal (+ base i)))
            (let
              [e : (& x ex.Expected) (& (array-ref x.expected next))]
              [class (class-at ss value)]
              (+= next 1)
              (if (> (string.string-length (& e.forward)) 0)
                (unless
                  (export-text? out r value (& e.forward) strings limit)
                  (return (export-failure "forwarder" at)))
                (unless
                  (and
                    (= value e.rva)
                    (or (< value dir) (>= value limit))
                    (> class 0)
                    (= (= class input.code) (= e.kind ex.code-kind))
                    (or (!= e.kind ex.const-kind) (= class input.rodata)))
                  (return (export-failure "address" at)))))
            (unless
              (= value 0)
              (return (export-failure "empty address slot" at))))))
      (for [k (iterator.range 0 names)]
        (let
          [e : (& x ex.Expected)
            (& (array-ref x.expected (array-ref x.named k)))]
          [at (+ npt (* 4 k))]
          (unless
            (and
              (or
                (= k 0)
                (sort.string-less-borrowed?
                  (& (array-ref x.expected (array-ref x.named (- k 1))).name)
                  (& e.name)))
              (export-text?
                out
                r
                (le.read-u32 out (file-at r at))
                (& e.name)
                strings
                limit)
              (=
                (le.read-u16 out (file-at r (+ ords (* 2 k))))
                (- e.ordinal base)))
            (return (export-failure "name" at)))))
      (Ok))))

(define utf8-manifest : String
  "<?xml version=\"1.0\" encoding=\"UTF-8\" standalone=\"yes\"?>\r\n<assembly xmlns=\"urn:schemas-microsoft-com:asm.v1\" manifestVersion=\"1.0\">\r\n  <application xmlns=\"urn:schemas-microsoft-com:asm.v3\">\r\n    <windowsSettings>\r\n      <activeCodePage xmlns=\"http://schemas.microsoft.com/SMI/2019/WindowsSettings\">UTF-8</activeCodePage>\r\n    </windowsSettings>\r\n  </application>\r\n</assembly>\r\n")

(define (manifest? [out : (& (__tl_dyn-array u8))] [r : (& layout.Span)]) : bool
  (when (= r.size 0) (return true))
  (let
    [offset : i64 0]
    [keys : (Array i64 3) (array 24 1 1033)]
    (for [i (iterator.range 0 3)]
      (unless (reader.range-present? r.size offset 24) (return false))
      (let
        [at (+ r.file offset)]
        [next (le.read-u32 out (+ at 20))]
        (unless
          (and
            (= (le.read-u32 out (+ at 12)) 65536)
            (= (le.read-u32 out (+ at 16)) (array-ref keys i))
            (=
              (shr next 31)
              (if (< i 2)
                1
                0)))
          (return false))
        (set! offset (bit-and next 0x7fffffff))))
    (unless (reader.range-present? r.size offset 16) (return false))
    (let
      [address (le.read-u32 out (+ r.file offset))]
      [size (le.read-u32 out (+ r.file offset 4))]
      (unless
        (and
          (= size (string.string-length (& utf8-manifest)))
          (contains? r address size))
        (return false))
      (let
        [at (file-at r address)]
        (for [i (iterator.range 0 size)]
          (unless
            (=
              (le.byte-le-at out (+ at i))
              (cast (string.string-ref (& utf8-manifest) i) : i64))
            (return false)))
        true))))

(define (read-layout!
  [out : (& out (__tl_dyn-array u8))]
  [entry : i64]
  [sections : (&mut (Array layout.Span 12))]) : graph.Status
  (let
    [n (array-length out)]
    [o layout.optional]
    (unless
      (and
        (>= n layout.table)
        (= (le.read-u16 out 0) 0x5a4d)
        (= (le.read-u32 out 60) layout.pe)
        (= (le.read-u32 out layout.pe) 0x4550)
        (= (le.read-u16 out (+ layout.pe 4)) 0x8664)
        (= (le.read-u16 out (+ layout.pe 20)) 240)
        ;; One coherent rebasing profile: `verify` checks which one, and
        ;; IMAGE_FILE_DLL against the export table.
        (or
          (and
            (= (bit-and (le.read-u16 out (+ layout.pe 22)) 0xdfff) 0x22)
            (= (le.read-u16 out (+ o 70)) 0x160))
          (and
            (= (bit-and (le.read-u16 out (+ layout.pe 22)) 0xdfff) 0x23)
            (= (le.read-u16 out (+ o 70)) 0x100)))
        (= (le.read-u32 out (+ layout.pe 8)) 0)
        (= (le.read-u64 out (+ layout.pe 12)) 0)
        (= (le.read-u16 out (+ o 2)) 0)
        (= (le.read-u32 out (+ o 40)) 6)
        (= (le.read-u32 out (+ o 44)) 0)
        (= (le.read-u32 out (+ o 48)) 6)
        (= (le.read-u32 out (+ o 52)) 0)
        (= (le.read-u32 out (+ o 64)) 0)
        (= (le.read-u64 out (+ o 80)) 4096)
        (= (le.read-u64 out (+ o 88)) 1048576)
        (= (le.read-u64 out (+ o 96)) 4096)
        (= (le.read-u32 out (+ o 104)) 0)
        (= (le.read-u16 out o) 0x20b)
        (= (le.read-u64 out (+ o 24)) layout.base-va)
        (= (le.read-u32 out (+ o 32)) 4096)
        (= (le.read-u32 out (+ o 36)) 512)
        (= (le.read-u16 out (+ o 68)) 3)
        (= (le.read-u64 out (+ o 72)) runtime.windows-stack-reserve)
        (= (le.read-u32 out (+ o 108)) 16))
      (return (Err "invalid PE32+ console headers")))
    (let
      [count (le.read-u16 out (+ layout.pe 6))]
      [image : i64 4096]
      [file (imp.align (+ layout.table (* count 40)) 512)]
      [previous : i64 0]
      (unless
        (and
          (<= count layout.class-count)
          (<= file n)
          (= file (le.read-u32 out (+ o 60))))
        (return (Err "invalid PE section table")))
      (for [i (iterator.range 0 count)]
        (let
          [at (+ layout.table (* 40 i))]
          [size (le.read-u32 out (+ at 8))]
          [c (+ previous 1)]
          (while (and
            (<= c layout.class-count)
            (not (text? out at (& (array-ref layout.section-names c)))))
            (+= c 1))
          (when
            (> c layout.class-count)
            (return (Err "unknown or unordered PE section")))
          (let
            [raw
              (if (= c input.bss)
                0
                (imp.align size 512))]
            [pos
              (if (= c input.bss)
                0
                file)]
            (unless
              (and
                (> size 0)
                (= (le.read-u32 out (+ at 12)) image)
                (= (le.read-u32 out (+ at 16)) raw)
                (= (le.read-u32 out (+ at 20)) pos)
                (= (le.read-u64 out (+ at 24)) 0)
                (= (le.read-u32 out (+ at 32)) 0)
                (= (le.read-u32 out (+ at 36)) (array-ref layout.permissions c))
                (reader.range-present? n pos raw))
              (return (Err "invalid PE section extent or permissions")))
            (set!
              (array-ref (deref sections) c)
              (layout.Span size image pos raw (+ 1 i) 0))
            (+= image (imp.align size 4096))
            (+= file raw)
            (set! previous c))))
      (unless
        (and
          (= file n)
          (=
            (le.read-u32 out (+ o 4))
            (array-ref (deref sections) input.code).raw-size)
          (=
            (le.read-u32 out (+ o 8))
            (-
              n
              (+
                (le.read-u32 out (+ o 60))
                (array-ref (deref sections) input.code).raw-size)))
          (=
            (le.read-u32 out (+ o 12))
            (array-ref (deref sections) input.bss).size)
          (=
            (le.read-u32 out (+ o 20))
            (array-ref (deref sections) input.code).rva)
          (= image (le.read-u32 out (+ o 56)))
          (= entry (le.read-u32 out (+ o 16)))
          (contains? (& (array-ref (deref sections) input.code)) entry 1))
        (return (Err "invalid image length or entry RVA"))))
    (Ok)))

(define (verify
  [out : (& out (__tl_dyn-array u8))]
  [imports : (& imp.State)]
  [entry : i64]
  [tls : (& layout.TlsClaim)]
  [thunk : i64]
  [relocations : (& reloc.Table)]
  [exports : (& ex.ImageExports)]) : graph.Status
  (let
    [sections (layout.spans)]
    (try (read-layout! out entry (&mut sections)))
    (let
      [pdata : (& sections layout.Span) (& (array-ref sections input.pdata))]
      [xdata : (& sections layout.Span) (& (array-ref sections input.xdata))]
      [code : (& sections layout.Span) (& (array-ref sections input.code))]
      [resource : (& sections layout.Span)
        (& (array-ref sections input.resource))]
      [prior : i64 0]
      (unless
        (and (= (% pdata.size 12) 0) (directory? out 3 pdata.rva pdata.size))
        (return (Err "invalid exception directory")))
      (for [i (iterator.range 0 (/ pdata.size 12))]
        (let
          [at (+ pdata.file (* i 12))]
          [begin (le.read-u32 out at)]
          [end (le.read-u32 out (+ at 4))]
          [why
            (cond
              [(< begin prior) "unsorted or overlapping"]
              [(or (<= end begin) (not (contains? code begin (- end begin))))
                "range outside .text"]
              [else
                (unwind-failure
                  out
                  xdata
                  code
                  (le.read-u32 out (+ at 8))
                  (- end begin)
                  max-chain)])]
          (unless
            (string.eq (& why) "")
            (return
              (Err
                (format.format
                  "invalid runtime function {} at RVA {:#x}: {}"
                  i
                  begin
                  why))))
          (set! prior end)))
      (unless
        (and
          (directory? out 2 resource.rva resource.size)
          (manifest? out resource))
        (return (Err "invalid UTF-8 manifest resource directory")))
      (try
        (import-table
          out
          (& (array-ref sections input.idata))
          imports
          code
          thunk))
      (try (relocations? out (& sections) relocations))
      (unless
        (tls? out (& sections) tls)
        (return (Err "invalid PE static TLS directory")))
      (unless
        (=
          (!= (bit-and (le.read-u16 out (+ layout.pe 22)) 0x2000) 0)
          exports.dll)
        (return (Err "IMAGE_FILE_DLL differs from the link kind")))
      (try (export-table out (& sections) exports))
      (for [i (iterator.range 0 16)]
        (unless
          (or
            (= i 0)
            (= i 1)
            (= i 2)
            (= i 3)
            (= i reloc.directory)
            (= i 9)
            (= i 12)
            (directory? out i 0 0))
          (return (Err "unsupported PE directory claim")))))
    (Ok)))

;; The headers claim exactly the planned rebasing profile; a dynamic base with
;; sites has one `.reloc` section that the directory spans exactly and whose
;; re-parsed blocks cover exactly the registered sites.
(define (relocations?
  [out : (& (__tl_dyn-array u8))]
  [ss : (& ss (Array layout.Span 12))]
  [planned : (& reloc.Table)]) : graph.Status
  (let
    [r : (& ss layout.Span) (& (array-ref (deref ss) input.reloc))]
    (unless
      (and
        ;; IMAGE_FILE_DLL is the export table's, checked in `verify`.
        (=
          (bit-and (le.read-u16 out (+ layout.pe 22)) 0xdfff)
          (reloc.file-characteristics (& planned.rebase)))
        (=
          (le.read-u16 out (+ layout.optional 70))
          (reloc.dll-characteristics (& planned.rebase))))
      (return (Err "PE characteristics disagree with the rebasing profile")))
    (unless
      (and
        (= r.size (reloc.size planned))
        (directory? out reloc.directory r.rva r.size))
      (return (Err "invalid PE base relocation directory")))
    (reloc.verify out r.file r.size (& (layout.extents ss)) planned)))

(define (tls?
  [out : (& (__tl_dyn-array u8))]
  [ss : (& ss (Array layout.Span 12))]
  [claim : (& layout.TlsClaim)]) : bool
  (let
    [address claim.address]
    [t : (& ss layout.Span) (& (array-ref (deref ss) input.tls))]
    [cb : (& ss layout.Span) (& (array-ref (deref ss) input.callbacks))]
    [ro : (& ss layout.Span) (& (array-ref (deref ss) input.rodata))]
    (when
      (= address 0)
      (return (and (= t.size 0) (= cb.size 0) (directory? out 9 0 0))))
    (unless
      (and (directory? out 9 address 40) (contains? ro address 40))
      (return false))
    (let
      [at (file-at ro address)]
      [index (- (le.read-u64 out (+ at 16)) layout.base-va)]
      [callbacks (le.read-u64 out (+ at 24))]
      (unless
        (and
          (> t.size 0)
          (= (le.read-u64 out at) (+ layout.base-va t.rva))
          (= (le.read-u64 out (+ at 8)) (+ layout.base-va t.rva t.size))
          (= (le.read-u32 out (+ at 32)) 0)
          (= (le.read-u32 out (+ at 36)) claim.alignment)
          (= callbacks claim.first-callback)
          (= index claim.index)
          (= (% index 4) 0)
          (or
            (contains? (& (array-ref (deref ss) input.data)) index 4)
            (contains? (& (array-ref (deref ss) input.bss)) index 4)))
        (return false))
      (if (= cb.size 0)
        (= callbacks 0)
        (let
          [rva (- callbacks layout.base-va)]
          (unless (and (= (% rva 8) 0) (contains? cb rva 8)) (return false))
          (while (contains? cb rva 8)
            (let
              [v (le.read-u64 out (file-at cb rva))]
              (when (= v 0) (return (= (+ rva 8) (+ cb.rva cb.size))))
              (unless
                (contains?
                  (& (array-ref (deref ss) input.code))
                  (- v layout.base-va)
                  1)
                (return false))
              (+= rva 8)))
          false)))))