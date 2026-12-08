;; PE marking over a synthetic object: dead code leaves no import row, no
;; `.pdata` and no `.xdata`, while the entry keeps its own.
(import linker_static_graph as graph)
(import linker_gc_core as gc)
(import linker_pe_input as input)
(import linker_pe_imports as imp)
(import linker_pe_resolve as resolve)
(import stdlib.string)
(import stdlib.test)

(define (ok? [status : graph.Status]) : bool
  (match status
    [(Ok) true]
    [(Err _) false]))

(define (section!
  [g : (&mut graph.Graph)]
  [name : String]
  [class : i64]
  [size : i64]) : i64
  (let
    [id g.sections.len]
    (graph.add-section!
      g
      (graph.LinkSection name class 16 size (__tl_make-array u8 size) -1 -1 0))
    id))

(define (symbol! [g : (&mut graph.Graph)] [name : String] [section : i64]) : i64
  (let
    [id g.symbols.len]
    (test.assert-true
      (ok?
        (graph.add-symbol!
          g
          (graph.LinkSymbol name section 0 true false false false 0 0 0)))
      "symbol admitted")
    id))

(define (reloc!
  [g : (&mut graph.Graph)]
  [section : i64]
  [symbol : i64]
  [offset : i64]
  [kind : i64]) : unit
  (graph.add-edge! g section (graph.LinkEdge symbol offset kind 0 -1)))

;; Code that calls `import` and its `.pdata` row naming its own `.xdata`.
(define (function!
  [g : (&mut graph.Graph)]
  [name : String]
  [import : String]
  [xdata : String]) : i64
  (let
    [code (section! g ".text" input.code 6)]
    [self (symbol! g name code)]
    [callee (symbol! g import graph.undefined)]
    [unwind (section! g ".xdata" input.xdata 8)]
    [record (symbol! g xdata unwind)]
    [pdata (section! g ".pdata" input.pdata 12)]
    (set!
      (array-ref (array-ref g.sections.slots code).bytes 0)
      (cast 0xe8 : u8))
    (reloc! g code callee 1 4)
    (reloc! g pdata self 0 3)
    (reloc! g pdata self 4 3)
    (reloc! g pdata record 8 3)
    (test.assert-true
      (ok? (graph.link! g code pdata (gc.Associative)))
      "row associated")
    (test.assert-true
      (ok? (graph.link! g pdata code (gc.GroupMember)))
      "row is a group member")
    code))

(define (main) : i64
  (let
    [g (graph.new)]
    [s (imp.new)]
    [libs (resolve.new)]
    [inspect (resolve.inspection false)]
    (section! (&mut g) "" 0 0)
    (let
      [entry (function! (&mut g) "_tl_start" "ExitProcess" "xdata_live")]
      [dead (function! (&mut g) "dead" "GetStdHandle" "xdata_dead")]
      (test.assert-true
        (ok? (resolve.select! (&mut g) (&mut libs) (&mut s) (&mut inspect)))
        "selected")
      (test.assert-true (graph.live? (& g) entry) "entry is live")
      (test.assert-true (graph.live? (& g) (+ entry 1)) "entry keeps .xdata")
      (test.assert-true (graph.live? (& g) (+ entry 2)) "entry keeps .pdata")
      (test.assert-false (graph.live? (& g) dead) "dead code drops")
      (test.assert-false (graph.live? (& g) (+ dead 1)) "dead .xdata drops")
      (test.assert-false (graph.live? (& g) (+ dead 2)) "dead .pdata drops")
      (test.assert-i64-eq s.rows.len 1 "one import row")
      (test.assert-true
        (string.eq (& (array-ref s.rows.slots 0).name) "ExitProcess")
        "only the live import")
      (test.assert-true
        (array-ref s.rows.slots 0).needs-thunk
        "a direct call needs a thunk")))
  42)