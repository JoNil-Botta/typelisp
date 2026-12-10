;; The freestanding profile supplies named Win32 providers without SDK discovery.
;; Explicit short-import members retain the DLL, ordinal/name and code/data kind
;; validated by the COFF reader. Every row here was demanded by a live edge.
(import native_link_manifest_windows_imports as windows_imports)
(import native_link_manifest_types as native)
(import linker_coff_import_member_writer as imp)
(import linker_pe_input as input)
(import linker_static_graph as graph)
(import linker_gc_core as gc)
(import stdlib.vector)
(import stdlib.hashmap)
(import stdlib.byte_le as le)
(import stdlib.string)
(import stdlib.str_cat_runtime as cat)
(import stdlib.iterator)
(cfg test (import stdlib.test))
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
  (ordinal i64)
  (hint i64))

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
        plan.ordinal
        plan.hint))
    (Ok)))

(define (builtin! [g : (&mut graph.Graph)] [s : (&mut State)] [name : (& str)]) : graph.Status
  (let
    [base
      (if (string.is-string-prefix-at name "__imp_" 0)
        (string.substring name 6 (- (string.string-length name) 6))
        (string.copy name))]
    [d (names.lookup-value-or (names.get-borrowed (& s.providers) (& base)) -1)]
    [dll : String
      (match d
        [0 "kernel32.dll"]
        [1 "ntdll.dll"]
        [_
          (set! s.needs-host true)
          (return
            (Err
              (graph.fail!
                g
                (graph.UndefinedSymbol)
                (cat.str-cat "unresolved external: " (string.copy name)))))])]
    (add!
      g
      s
      (& dll)
      (& (imp.CoffImportPlan (string.copy (& base)) base 0 0 0 1)))))

(define (align [n : i64] [a : i64]) : i64
  (bit-and (+ n (- a 1)) (- 0 a)))

(define (section!
  [g : (&mut graph.Graph)]
  [name : String]
  [class : i64]
  [alignment : i64]
  [size : i64]
  [root : gc.Root]) : unit
  (graph.add-synthetic-section!
    g
    (graph.LinkSection
      name
      class
      alignment
      size
      (__tl_make-array u8 size)
      -1
      -1
      0)
    root))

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
    (section! g ".idata" input.idata 8 total (gc.TargetRuntime))
    ;; Only public code bindings need thunks; without one there is no
    ;; executable contribution at all.
    (when
      (> codes 0)
      (section! g ".text" input.code 2 (* codes 6) (gc.TargetRuntime)))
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
              (le.set-u16!
                (&mut (array-ref g.sections.slots id).bytes)
                strings
                r.hint)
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
    (Ok
      (Directory
        (if (> codes 0)
          text
          -1)
        desc
        iat
        table-size))))

(define (new-with-providers
  [imports : (& (__tl_dyn-array native.SystemImport))]) : State
  (let
    [s
      (State
        (rows.new)
        (dlls.new)
        (names.with-capacity 4)
        (names.with-capacity 128)
        false)]
    (for [i (iterator.range 0 (array-length imports))]
      (let
        [provider : i64
          (cond
            [(string.eq (& (array-ref imports i).dll) "kernel32.dll") 0]
            [(string.eq (& (array-ref imports i).dll) "ntdll.dll") 1]
            [else -1])]
        (when
          (and
            (>= provider 0)
            (not (string.eq (& (array-ref imports i).symbol) "")))
          (names.insert-ref!
            (&mut s.providers)
            (string.copy (& (array-ref imports i).symbol))
            provider))))
    s))

(define (new) : State
  (new-with-providers (& (windows_imports.windows-system-imports))))

(cfg
  test
  (define (plan-of
    [public : (& str)]
    [name : (& str)]
    [ordinal : i64]
    [hint : i64]
    [kind : i64]) : imp.CoffImportPlan
    (imp.CoffImportPlan
      (string.copy public)
      (string.copy name)
      ordinal
      hint
      kind
      (if (> ordinal 0)
        0
        1))))

(cfg
  test
  (define (ok [status : graph.Status]) : unit
    (match status
      [(Ok) unit]
      [(Err why) (test.assert-true false why)])))

(cfg
  test
  (define (bound
    [g : (& graph.Graph)]
    [name : (& str)]
    [section : i64]
    [value : i64]) : unit
    (let
      [sym (graph.global g name)]
      (test.assert-true (>= sym 0) "symbol defined")
      (test.assert-i64-eq
        (array-ref g.symbols.slots sym).section
        section
        "symbol section")
      (test.assert-i64-eq
        (array-ref g.symbols.slots sym).value
        value
        "symbol slot"))))

(test
  import-tables-empty
  ;; No live import: no `.idata`, no thunk section, zero directories.
  (let
    [g (graph.new)]
    [s (new)]
    (match (layout! (&mut g) (& s))
      [(Ok d)
        (test.assert-i64-eq d.thunks -1 "no thunk section")
        (test.assert-i64-eq d.descriptors 0 "no descriptors")
        (test.assert-i64-eq d.iat-size 0 "no IAT")
        (test.assert-i64-eq g.sections.len 0 "no contribution")]
      [(Err why) (test.assert-true false why)])))

(test
  import-tables-layout
  ;; Two DLLs in first-selection order; code (thunked), ordinal, data and
  ;; const imports; hints and even-aligned hint/name records.
  (let
    [g (graph.new)]
    [s (new)]
    (ok
      (add!
        (&mut g)
        (&mut s)
        "kernel32.dll"
        (& (plan-of "ExitProcess" "ExitProcess" 0 5 0))))
    (ok (add! (&mut g) (&mut s) "example.dll" (& (plan-of "ByOrd" "" 7 0 0))))
    (ok (add! (&mut g) (&mut s) "kernel32.dll" (& (plan-of "Var" "Var" 0 2 1))))
    (ok
      (add! (&mut g) (&mut s) "example.dll" (& (plan-of "Const" "Const" 0 3 2))))
    ;; Resolution marks the public code reference that needs a thunk.
    (set! (array-ref s.rows.slots 0).needs-thunk true)
    (test.assert-i64-eq s.dlls.len 2 "one descriptor per DLL")
    (test.assert-true
      (< (graph.global (& g) "Var") 0)
      "a data import has no public symbol")
    (match (layout! (&mut g) (& s))
      [(Err why) (test.assert-true false why)]
      [(Ok d)
        (let
          [id (- g.sections.len 2)]
          [text (- g.sections.len 1)]
          [out : (& g (__tl_dyn-array u8))
            (& (array-ref g.sections.slots id).bytes)]
          [code : (& g (__tl_dyn-array u8))
            (& (array-ref g.sections.slots text).bytes)]
          (test.assert-i64-eq d.thunks text "thunk section")
          (test.assert-i64-eq d.descriptors 60 "two descriptors and null")
          (test.assert-i64-eq d.iat 112 "IAT after the 8-aligned ILT")
          (test.assert-i64-eq d.iat-size 48 "four entries, two terminators")
          (test.assert-i64-eq
            (array-ref g.sections.slots id).size
            214
            ".idata size")
          ;; Descriptors: ILT, zero TimeDateStamp/ForwarderChain, DLL name,
          ;; IAT; then the null descriptor.
          (test.assert-i64-eq (le.read-u32 out 0) 64 "kernel32 ILT")
          (test.assert-i64-eq (le.read-u64 out 4) 0 "kernel32 stamp/chain")
          (test.assert-i64-eq (le.read-u32 out 12) 160 "kernel32 name")
          (test.assert-i64-eq (le.read-u32 out 16) 112 "kernel32 IAT")
          (test.assert-i64-eq (le.read-u32 out 20) 88 "example ILT")
          (test.assert-i64-eq (le.read-u32 out 32) 173 "example name")
          (test.assert-i64-eq (le.read-u32 out 36) 136 "example IAT")
          (for [i (iterator.range 40 60)]
            (test.assert-i64-eq (le.byte-le-at out i) 0 "null descriptor"))
          (test.assert-i64-eq (le.byte-le-at out 172) 0 "DLL name NUL")
          ;; ILT and IAT agree entry for entry; each DLL table ends in zero.
          (for [i (iterator.range 0 6)]
            (test.assert-i64-eq
              (le.read-u64 out (+ 64 (* 8 i)))
              (le.read-u64 out (+ 112 (* 8 i)))
              "ILT equals IAT"))
          (test.assert-i64-eq (le.read-u64 out 112) 186 "ExitProcess hint/name")
          (test.assert-i64-eq (le.read-u64 out 120) 200 "Var hint/name")
          (test.assert-i64-eq (le.read-u64 out 128) 0 "kernel32 terminator")
          (test.assert-i64-eq
            (le.read-u64 out 136)
            (bit-or (shl (cast 1 : i64) 63) 7)
            "ordinal entry")
          (test.assert-i64-eq (le.read-u64 out 144) 206 "Const hint/name")
          (test.assert-i64-eq (le.read-u64 out 152) 0 "example terminator")
          (test.assert-i64-eq (le.read-u16 out 186) 5 "ExitProcess hint")
          (test.assert-i64-eq (le.read-u16 out 200) 2 "Var hint")
          (test.assert-i64-eq (le.read-u16 out 206) 3 "Const hint")
          (test.assert-i64-eq (le.byte-le-at out 188) 69 "name follows hint")
          ;; One six-byte `jmp qword ptr [rip+disp32]` for the code binding.
          (test.assert-i64-eq (array-length code) 6 "one thunk")
          (test.assert-i64-eq (le.read-u16 code 0) 0x25ff "indirect jump")
          (bound (& g) "__imp_ExitProcess" id 112)
          (bound (& g) "ExitProcess" text 0)
          (bound (& g) "__imp_Var" id 120)
          (bound (& g) "__imp_ByOrd" id 136)
          (bound (& g) "__imp_Const" id 144)
          (bound (& g) "Const" id 144))])))

(test
  import-tables-without-thunks
  ;; Direct IAT references alone add no executable contribution.
  (let
    [g (graph.new)]
    [s (new)]
    (match (add!
      (&mut g)
      (&mut s)
      "kernel32.dll"
      (& (plan-of "GetTickCount" "GetTickCount" 0 0 0)))
      [(Ok) unit]
      [(Err why) (test.assert-true false why)])
    (match (layout! (&mut g) (& s))
      [(Ok d)
        (test.assert-i64-eq d.thunks -1 "no thunk section")
        (test.assert-i64-eq
          (array-ref g.sections.slots (- g.sections.len 1)).class
          input.idata
          "only .idata")]
      [(Err why) (test.assert-true false why)])))