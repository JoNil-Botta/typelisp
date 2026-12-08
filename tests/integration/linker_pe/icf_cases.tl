;; Identical COMDAT folding over synthetic PE link graphs: equal twins fold
;; with their `.pdata`, mutually recursive twins fold through the fixpoint,
;; pinned (rooted or address-taken) sections stay and keep their class,
;; differing rows or targets and a hash collision keep both sections, and
;; equal inputs fold identically.
(import linker_static_graph as graph)
(import linker_gc_core as gc)
(import linker_pe_input as input)
(import linker_pe_icf as icf)
(import linker_explain_render as render)
(import stdlib.iterator)
(import stdlib.string)
(import stdlib.test)

(defstruct Fn
  (section i64)
  (symbol i64)
  (pdata i64))

(define (ok? [status : graph.Status]) : bool
  (match status
    [(Ok) true]
    [(Err _) false]))

(define (bytes-of [values : (& (Slice i64))]) : (__tl_dyn-array u8)
  (let
    [out (__tl_make-array u8 (length values))]
    (for [i (iterator.range 0 (length values))]
      (set! (array-ref out i) (cast (array-ref values i) : u8)))
    out))

;; `call rel32; ret`: one REL32 at offset 1 after E8.
(define (call-ret) : (__tl_dyn-array u8)
  (let
    [b : (Array i64 6) (array 0xe8 0 0 0 0 0xc3)]
    (bytes-of (& b))))

;; `xor eax, eax; ret`.
(define (leaf) : (__tl_dyn-array u8)
  (let
    [b : (Array i64 3) (array 0x31 0xc0 0xc3)]
    (bytes-of (& b))))

(define (zeros [n : i64]) : (__tl_dyn-array u8)
  (__tl_make-array u8 n))

(define (start) : graph.Graph
  (let
    [g (graph.new)]
    (graph.add-section!
      (&mut g)
      (graph.LinkSection "" 0 1 0 (__tl_make-array u8 0) -1 -1 0))
    g))

(define (section!
  [g : (&mut graph.Graph)]
  [name : String]
  [class : i64]
  [content : (__tl_dyn-array u8)]) : i64
  (let
    [id g.sections.len]
    [size (array-length content)]
    (graph.add-section!
      g
      (graph.LinkSection name class 16 size content -1 -1 0))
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

(define (child!
  [g : (&mut graph.Graph)]
  [owner : i64]
  [name : String]
  [class : i64]
  [content : (__tl_dyn-array u8)]) : i64
  (let
    [id (section! g name class content)]
    (test.assert-true
      (ok? (graph.link! g owner id (gc.Associative)))
      "child associated")
    (test.assert-true
      (ok? (graph.link! g id owner (gc.GroupMember)))
      "child is a group member")
    id))

;; A one_only code COMDAT with its associative `.pdata` row.
(define (function!
  [g : (&mut graph.Graph)]
  [name : String]
  [content : (__tl_dyn-array u8)]) : Fn
  (let
    [section (section! g ".text" input.code content)]
    [symbol (symbol! g name section)]
    [pdata (child! g section ".pdata" input.pdata (zeros 12))]
    (reloc! g pdata symbol 0 3)
    (reloc! g pdata symbol 4 3)
    (graph.foldable! g section)
    (Fn section symbol pdata)))

(define (calls! [g : (&mut graph.Graph)] [from : (& Fn)] [to : (& Fn)]) : unit
  (reloc! g from.section to.symbol 1 4))

;; Plain code that calls each function in turn, as the entry root.
(define (entry! [g : (&mut graph.Graph)] [targets : i64]) : i64
  (let
    [section (section! g ".text" input.code (zeros (* 5 targets)))]
    (graph.root! g section (gc.Entry))
    section))

(define (enter! [g : (&mut graph.Graph)] [entry : i64] [k : i64] [to : (& Fn)]) : unit
  (set!
    (array-ref (array-ref g.sections.slots entry).bytes (* 5 k))
    (cast 0xe8 : u8))
  (reloc! g entry to.symbol (+ (* 5 k) 1) 4))

(define (link! [g : (&mut graph.Graph)]) : unit
  (test.assert-true (ok? (graph.mark! g)) "marked")
  (test.assert-true (ok? (icf.fold! g)) "folded"))

(define (outcome [g : (& graph.Graph)] [section : i64]) : i64
  (gc.outcome (& g.gc) (graph.node g section)))

(define (assert-folded
  [g : (& graph.Graph)]
  [from : (& Fn)]
  [to : (& Fn)]
  [message : String]) : unit
  (test.assert-i64-eq
    (outcome g from.section)
    gc.folded
    (string.copy (& message)))
  (test.assert-i64-eq
    (gc.witness (& g.gc) (graph.node g from.section))
    (graph.node g to.section)
    (string.copy (& message)))
  (test.assert-i64-eq
    (gc.reason (& g.gc) (graph.node g from.section))
    gc.folded-id
    (string.copy (& message)))
  (test.assert-i64-eq
    (gc.witness (& g.gc) (graph.node g from.pdata))
    (graph.node g to.pdata)
    (string.copy (& message)))
  (test.assert-i64-eq
    (outcome g from.pdata)
    gc.folded
    (string.copy (& message)))
  (test.assert-i64-eq
    (array-ref g.symbols.slots from.symbol).section
    to.section
    message))

(define (assert-kept [g : (& graph.Graph)] [f : (& Fn)] [message : String]) : unit
  (test.assert-i64-eq (outcome g f.section) gc.live (string.copy (& message)))
  (test.assert-i64-eq (outcome g f.pdata) gc.live (string.copy (& message)))
  (test.assert-i64-eq
    (array-ref g.symbols.slots f.symbol).section
    f.section
    message))

(define (assert-twins) : unit
  (let
    [g (start)]
    [a (function! (&mut g) "a" (leaf))]
    [b (function! (&mut g) "b" (leaf))]
    [e (entry! (&mut g) 2)]
    (enter! (&mut g) e 0 (& a))
    (enter! (&mut g) e 1 (& b))
    (link! (&mut g))
    (assert-kept (& g) (& a) "first twin is kept")
    (assert-folded (& g) (& b) (& a) "second twin folds with its row")
    (let
      [s (gc.summary (& g.gc) 0 0)]
      (test.assert-i64-eq s.sections-live 3 "folded sections leave the image")
      (test.assert-i64-eq s.sections-dead 3 "folded sections count as dead"))
    (let
      [text (render.render (& g) render.default-max-rows)]
      (test.assert-true
        (string.contains (& text) ", folded 2, ")
        "the explanation counts both folded sections")
      (test.assert-true
        (string.contains (& text) "\n  folded ")
        "the explanation lists each fold")
      (test.assert-true
        (string.contains (& text) ": identical to ")
        "a fold names its keeper"))))

;; a <-> b and c <-> d call each other; a = c and b = d byte for byte.
(define (assert-recursive) : unit
  (let
    [g (start)]
    [a (function! (&mut g) "a" (call-ret))]
    [b (function! (&mut g) "b" (call-ret))]
    [c (function! (&mut g) "c" (call-ret))]
    [d (function! (&mut g) "d" (call-ret))]
    [e (entry! (&mut g) 2)]
    (calls! (&mut g) (& a) (& b))
    (calls! (&mut g) (& b) (& a))
    (calls! (&mut g) (& c) (& d))
    (calls! (&mut g) (& d) (& c))
    (enter! (&mut g) e 0 (& a))
    (enter! (&mut g) e 1 (& c))
    (link! (&mut g))
    (assert-kept (& g) (& a) "cycle keeps its first member")
    (assert-folded (& g) (& b) (& a) "the whole cycle is one class")
    (assert-folded (& g) (& c) (& a) "equal cycle folds")
    (assert-folded (& g) (& d) (& a) "equal cycle folds through the fixpoint")))

;; Calls to different, unequal leaves keep the callers apart.
(define (assert-targets) : unit
  (let
    [g (start)]
    [x (function! (&mut g) "x" (leaf))]
    [y (function! (&mut g) "y" (zeros 3))]
    [a (function! (&mut g) "a" (call-ret))]
    [b (function! (&mut g) "b" (call-ret))]
    [e (entry! (&mut g) 2)]
    (calls! (&mut g) (& a) (& x))
    (calls! (&mut g) (& b) (& y))
    (enter! (&mut g) e 0 (& a))
    (enter! (&mut g) e 1 (& b))
    (link! (&mut g))
    (assert-kept (& g) (& a) "caller of x stays")
    (assert-kept (& g) (& b) "caller of y stays")))

;; An address from data or from `lea` pins; a pinned member keeps its class.
(define (assert-pinned) : unit
  (let
    [g (start)]
    [r (function! (&mut g) "r" (leaf))]
    [p (function! (&mut g) "p" (leaf))]
    [q (function! (&mut g) "q" (leaf))]
    [t (function! (&mut g) "t" (call-ret))]
    [s (function! (&mut g) "s" (call-ret))]
    [table (section! (&mut g) ".data" input.data (zeros 16))]
    [lea : (Array i64 8) (array 0x48 0x8d 0x05 0 0 0 0 0xc3)]
    [taker (section! (&mut g) ".text" input.code (bytes-of (& lea)))]
    [e (entry! (&mut g) 4)]
    (graph.root! (&mut g) table (gc.Forced))
    (reloc! (&mut g) table p.symbol 0 1)
    (reloc! (&mut g) table q.symbol 8 1)
    (graph.root! (&mut g) taker (gc.Forced))
    (reloc! (&mut g) taker s.symbol 3 4)
    (calls! (&mut g) (& t) (& r))
    (calls! (&mut g) (& s) (& r))
    (enter! (&mut g) e 0 (& r))
    (enter! (&mut g) e 1 (& p))
    (enter! (&mut g) e 2 (& t))
    (enter! (&mut g) e 3 (& s))
    (link! (&mut g))
    (assert-kept (& g) (& p) "first address-taken twin keeps the class")
    (assert-kept (& g) (& q) "second address-taken twin stays")
    (assert-folded (& g) (& r) (& p) "called twin folds into the pinned keeper")
    (assert-kept (& g) (& s) "a lea pins its target")
    (assert-folded (& g) (& t) (& s) "called twin folds into the lea target")))

;; `lea rax, [rip + target]; ret`: one REL32 at offset 3 that is no branch.
(define (lea-ret) : (__tl_dyn-array u8)
  (let
    [b : (Array i64 8) (array 0x48 0x8d 0x05 0 0 0 0 0xc3)]
    (bytes-of (& b))))

;; Code that returns its own address, or the address of a distinct twin, keeps
;; that address unique: neither pair folds.
(define (assert-address-identity) : unit
  (let
    [g (start)]
    [f (function! (&mut g) "f" (lea-ret))]
    [h (function! (&mut g) "h" (lea-ret))]
    [p (function! (&mut g) "p" (leaf))]
    [q (function! (&mut g) "q" (leaf))]
    [get-p (function! (&mut g) "get_p" (lea-ret))]
    [get-q (function! (&mut g) "get_q" (lea-ret))]
    [table (section! (&mut g) ".data" input.data (zeros 16))]
    [e (entry! (&mut g) 4)]
    (reloc! (&mut g) f.section f.symbol 3 4)
    (reloc! (&mut g) h.section h.symbol 3 4)
    (reloc! (&mut g) get-p.section p.symbol 3 4)
    (reloc! (&mut g) get-q.section q.symbol 3 4)
    (graph.root! (&mut g) table (gc.Forced))
    (reloc! (&mut g) table p.symbol 0 1)
    (reloc! (&mut g) table q.symbol 8 1)
    (enter! (&mut g) e 0 (& f))
    (enter! (&mut g) e 1 (& h))
    (enter! (&mut g) e 2 (& get-p))
    (enter! (&mut g) e 3 (& get-q))
    (link! (&mut g))
    (assert-kept (& g) (& f) "code taking its own address stays")
    (assert-kept (& g) (& h) "its self-addressing twin stays")
    (assert-kept (& g) (& p) "address-taken p stays")
    (assert-kept (& g) (& q) "address-taken q stays")
    (assert-kept (& g) (& get-p) "the getter of p stays")
    (assert-kept (& g) (& get-q) "the getter of q is not the getter of p")))

;; A rooted section (the entry) keeps its class even after a lower twin.
(define (assert-rooted) : unit
  (let
    [g (start)]
    [k (function! (&mut g) "k" (call-ret))]
    [e (function! (&mut g) "e" (call-ret))]
    (calls! (&mut g) (& k) (& k))
    (calls! (&mut g) (& e) (& k))
    (graph.root! (&mut g) e.section (gc.Entry))
    (link! (&mut g))
    (assert-kept (& g) (& e) "the entry stays")
    (assert-folded (& g) (& k) (& e) "its twin folds into the entry")))

;; Rows with different contents (abort locations) keep both functions; so do
;; bytes whose bucket hashes collide.
(define (assert-different) : unit
  (let
    [g (start)]
    [a (function! (&mut g) "a" (leaf))]
    [b (function! (&mut g) "b" (leaf))]
    [one : (Array i64 2) (array 1 0)]
    [other : (Array i64 2) (array 0 31)]
    [c (function! (&mut g) "c" (bytes-of (& one)))]
    [d (function! (&mut g) "d" (bytes-of (& other)))]
    [row (zeros 4)]
    [e (entry! (&mut g) 4)]
    (set! (array-ref row 0) (cast 7 : u8))
    (child! (&mut g) a.section ".rdata$TLAS" input.rodata row)
    (child! (&mut g) b.section ".rdata$TLAS" input.rodata (zeros 4))
    (enter! (&mut g) e 0 (& a))
    (enter! (&mut g) e 1 (& b))
    (enter! (&mut g) e 2 (& c))
    (enter! (&mut g) e 3 (& d))
    (link! (&mut g))
    (assert-kept (& g) (& a) "row a stays")
    (assert-kept (& g) (& b) "row b stays")
    (assert-kept (& g) (& c) "colliding c stays")
    (assert-kept (& g) (& d) "colliding d stays")))

(define (ledger) : (__tl_dyn-array i64)
  (let
    [g (start)]
    [a (function! (&mut g) "a" (call-ret))]
    [b (function! (&mut g) "b" (call-ret))]
    [c (function! (&mut g) "c" (leaf))]
    [d (function! (&mut g) "d" (leaf))]
    [e (entry! (&mut g) 2)]
    (calls! (&mut g) (& a) (& c))
    (calls! (&mut g) (& b) (& d))
    (enter! (&mut g) e 0 (& a))
    (enter! (&mut g) e 1 (& b))
    (link! (&mut g))
    (let
      [n (gc.count (& g.gc))]
      [out (__tl_make-array i64 (* 3 n))]
      (for [i (iterator.range 0 n)]
        (set! (array-ref out (* 3 i)) (gc.outcome (& g.gc) i))
        (set! (array-ref out (+ (* 3 i) 1)) (gc.reason (& g.gc) i))
        (set! (array-ref out (+ (* 3 i) 2)) (gc.witness (& g.gc) i)))
      out)))

(define (assert-deterministic) : unit
  (let
    [first (ledger)]
    [second (ledger)]
    (test.assert-i64-eq (array-length first) (array-length second) "same size")
    (for [i (iterator.range 0 (array-length first))]
      (test.assert-i64-eq
        (array-ref first i)
        (array-ref second i)
        "equal inputs fold identically"))))

(define (main) : i64
  (assert-twins)
  (assert-recursive)
  (assert-targets)
  (assert-pinned)
  (assert-address-identity)
  (assert-rooted)
  (assert-different)
  (assert-deterministic)
  42)