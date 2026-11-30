;; Arena lender lane (#9256 G1): typing counts the three committed lender
;; sites, the normalizer mints only in a body with a counted site, and each
;; lane use demands the lenders its value may hold. The R-predicate cases
;; are the p0 witnesses (#9503/#9508): with owner loans (G4) the graph rejects
;; them from these rows, at the end of the arena the read value holds.
(import compiler_typecheck_api as tc_api)
(import compiler_diagnostic as cdiag)
(import stdlib.io)
(import stdlib.string)
(import stdlib.str_cat_runtime as str_cat)
(cfg test (import compiler_typecheck_core as tc_core))
(cfg test (import compiler_ownership_normalize as norm))
(cfg test (import compiler_typed_occurrence as typed))
(cfg test (import compiler_typed_occurrence_tests as fixture))
(cfg test (import compiler_intern as ci))
(cfg test (import stdlib.test))

;; Lender kinds (`OwnershipArenaLender.kind`).
(define lender-test-owner : i64
  0)
(define lender-test-scope : i64
  1)
(define lender-test-brand : i64
  2)

;; Typechecks `src`, which must be accepted, and returns the lanes its own
;; bodies logged (`normalize-lender-test-record!`).
(define (lender-test-log [src : String]) : (__tl_dyn-array i64)
  (lender-test-verdict-log src ""))

;; As `lender-test-log`, for an R-predicate witness: with the #9612 ordering
;; lifted the graph itself must reject `src`, at the end of the arena `name`
;; holds, by the lender loan that end retires (#9256 G4). The lanes of the
;; bodies up to the rejected one are logged.
(define (lender-test-ended-log [src : String] [name : String]) : (__tl_dyn-array
    i64)
  (lender-test-verdict-log
    src
    (str_cat.str-cat
      "typecheck: arena `"
      name
      "` ends here while a value allocated in it is used later")))

;; Typechecks `src`, whose first diagnostic must be `want` ("" for none).
(define (lender-test-verdict-log [src : String] [want : String]) : (__tl_dyn-array
    i64)
  (cfg test (norm.normalize-lender-test-take!))
  ;; The R-predicate witnesses are typed without the #9612 invalidated-brand
  ;; ordering, which the public checker applies first, so that the graph's
  ;; own verdict on them is the one asserted.
  (cfg test (tc_core.tc-invalidated-brand-test-bypass-set! true))
  (let
    [verdict : String
      (match (tc_api.typecheck-compiler-source src)
        [(Ok _) ""]
        [(Err diag)
          (let
            [first : cdiag.CompilerDiagnostic
              (cdiag.compiler-diagnostic-list-first (deref diag))]
            (cdiag.compiler-diagnostic-message (& first)))])]
    (cfg test (tc_core.tc-invalidated-brand-test-bypass-set! false))
    (unless
      (string.eq (& verdict) (& want))
      (io.panic "arena lender test source: unexpected verdict")))
  (let
    [all : (__tl_dyn-array i64) (__tl_make-array i64 0)]
    (cfg test (set! all (norm.normalize-lender-test-take!)))
    all))

;; The lines of the uses that demand a `kind` lender, into `lines`; returns
;; the number of logged bodies.
(define (lender-test-uses
  [log : (& log (__tl_dyn-array i64))]
  [kind : i64]
  [lines : (&mut lines (__tl_dyn-array i64))]) : i64
  (let
    [at : i64 0]
    [bodies : i64 0]
    (while (< at (array-length log))
      (let
        [count : i64 (array-ref log (+ at 1))]
        [first : i64 (+ at 2)]
        [mask : i64 0]
        [index : i64 0]
        (while (< index count)
          (when
            (= (array-ref log (+ first index)) kind)
            (set! mask (bit-or mask (shl 1 index))))
          (set! index (+ index 1)))
        (set! bodies (+ bodies 1))
        (set! at (+ first count))
        (while (and (< at (array-length log)) (>= (array-ref log at) 0))
          (when
            (and
              (>= (array-ref log (+ at 1)) 0)
              (!= (bit-and (array-ref log (+ at 1)) mask) 0))
            (__tl_array-push! lines (array-ref log at)))
          (set! at (+ at 6)))))
    bodies))

;; The number of `kind` lenders minted.
(define (lender-test-minted [log : (& log (__tl_dyn-array i64))] [kind : i64]) : i64
  (let
    [at : i64 0]
    [minted : i64 0]
    (while (< at (array-length log))
      (let
        [count : i64 (array-ref log (+ at 1))]
        [index : i64 0]
        (while (< index count)
          (when
            (= (array-ref log (+ at 2 index)) kind)
            (set! minted (+ minted 1)))
          (set! index (+ index 1)))
        (set! at (+ at 2 count))
        (while (and (< at (array-length log)) (>= (array-ref log at) 0))
          (set! at (+ at 6)))))
    minted))

;; Whether a use on `line` demands a `kind` lender.
(define (lender-test-demands?
  [log : (& log (__tl_dyn-array i64))]
  [line : i64]
  [kind : i64]) : bool
  (let
    [lines : (__tl_dyn-array i64) (__tl_make-array i64 0)]
    [index : i64 0]
    (lender-test-uses log kind (&mut lines))
    (while (< index (array-length lines))
      (when (= (array-ref lines index) line) (return true))
      (set! index (+ index 1)))
    false))

;; Whether a use after `line` (a lender's end) demands a `kind` lender.
(define (lender-test-demands-after?
  [log : (& log (__tl_dyn-array i64))]
  [line : i64]
  [kind : i64]) : bool
  (let
    [lines : (__tl_dyn-array i64) (__tl_make-array i64 0)]
    [index : i64 0]
    (lender-test-uses log kind (&mut lines))
    (while (< index (array-length lines))
      (when (> (array-ref lines index) line) (return true))
      (set! index (+ index 1)))
    false))

(define (lender-test-bodies [log : (& log (__tl_dyn-array i64))]) : i64
  (let
    [lines : (__tl_dyn-array i64) (__tl_make-array i64 0)]
    (lender-test-uses log lender-test-owner (&mut lines))))

;; The lenders demanded by the uses on `line` (lender `i` is bit `i`).
(define (lender-test-mask-at [log : (& log (__tl_dyn-array i64))] [line : i64]) : i64
  (let
    [at : i64 0]
    [mask : i64 0]
    (while (< at (array-length log))
      (set! at (+ at 2 (array-ref log (+ at 1))))
      (while (and (< at (array-length log)) (>= (array-ref log at) 0))
        (when
          (and (= (array-ref log at) line) (>= (array-ref log (+ at 1)) 0))
          (set! mask (bit-or mask (array-ref log (+ at 1)))))
        (set! at (+ at 6))))
    mask))

;; The log offset of the first body with a `kind` lender, or -1.
(define (lender-test-body [log : (& log (__tl_dyn-array i64))] [kind : i64]) : i64
  (let
    [at : i64 0]
    (while (< at (array-length log))
      (let
        [count : i64 (array-ref log (+ at 1))]
        [index : i64 0]
        (while (< index count)
          (when (= (array-ref log (+ at 2 index)) kind) (return at))
          (set! index (+ index 1)))
        (set! at (+ at 2 count))
        (while (and (< at (array-length log)) (>= (array-ref log at) 0))
          (set! at (+ at 6)))))
    -1))

;; The mask of body `body`'s `kind` lenders (lender `i` is bit `i`).
(define (lender-test-kind-mask
  [log : (& log (__tl_dyn-array i64))]
  [body : i64]
  [kind : i64]) : i64
  (let
    [mask : i64 0]
    [index : i64 0]
    (while (< index (array-ref log (+ body 1)))
      (when
        (= (array-ref log (+ body 2 index)) kind)
        (set! mask (bit-or mask (shl 1 index))))
      (set! index (+ index 1)))
    mask))

;; The offset of body `body`'s first use or end record.
(define (lender-test-records [log : (& log (__tl_dyn-array i64))] [body : i64]) : i64
  (+ body 2 (array-ref log (+ body 1))))

;; The index in block 0 of body `body`'s first Invalidate after instruction
;; `from` whose place holds a lender of `mask`, or -1.
(define (lender-test-end
  [log : (& log (__tl_dyn-array i64))]
  [body : i64]
  [mask : i64]
  [from : i64]) : i64
  (let
    [at : i64 (lender-test-records log body)]
    (while (and (< at (array-length log)) (>= (array-ref log at) 0))
      (when
        (and
          (< (array-ref log (+ at 1)) 0)
          (= (array-ref log (+ at 2)) 0)
          (> (array-ref log (+ at 3)) from)
          (!= (bit-and (- -2 (array-ref log (+ at 1))) mask) 0))
        (return (array-ref log (+ at 3))))
      (set! at (+ at 6)))
    -1))

;; Lenders demanded by the consumed operands of this source operation, or
;; -1 if the operation has no logged Consume operand.
(define (lender-test-consume-mask
  [log : (& log (__tl_dyn-array i64))]
  [body : i64]
  [line : i64]) : i64
  (let
    [at : i64 (lender-test-records log body)]
    [mask : i64 -1]
    (while (and (< at (array-length log)) (>= (array-ref log at) 0))
      (when
        (and (= (array-ref log at) line) (= (array-ref log (+ at 5)) 1))
        (set!
          mask
          (bit-or
            (if (< mask 0)
              0
              mask)
            (array-ref log (+ at 1)))))
      (set! at (+ at 6)))
    mask))

;; The number of body `body`'s uses that demand a lender of `mask` in block 0
;; at an index in [`from`, `to`), or in any other block when `other?`.
(define (lender-test-demands-between
  [log : (& log (__tl_dyn-array i64))]
  [body : i64]
  [mask : i64]
  [from : i64]
  [to : i64]
  [other? : bool]) : i64
  (let
    [at : i64 (lender-test-records log body)]
    [count : i64 0]
    (while (and (< at (array-length log)) (>= (array-ref log at) 0))
      (when
        (and
          (>= (array-ref log (+ at 1)) 0)
          (!= (bit-and (array-ref log (+ at 1)) mask) 0)
          (if (= (array-ref log (+ at 2)) 0)
            (and
              (>= (array-ref log (+ at 3)) from)
              (< (array-ref log (+ at 3)) to))
            other?))
        (set! count (+ count 1)))
      (set! at (+ at 6)))
    count))

;; The place root of body `body`'s Invalidate at block-0 index `index`, or -1.
(define (lender-test-end-place
  [log : (& log (__tl_dyn-array i64))]
  [body : i64]
  [index : i64]) : i64
  (let
    [at : i64 (lender-test-records log body)]
    (while (and (< at (array-length log)) (>= (array-ref log at) 0))
      (when
        (and
          (< (array-ref log (+ at 1)) 0)
          (= (array-ref log (+ at 2)) 0)
          (= (array-ref log (+ at 3)) index))
        (return (array-ref log (+ at 4))))
      (set! at (+ at 6)))
    -1))

;; The number of body `body`'s uses of place root `place` on `line` that
;; demand exactly `mask` in block 0 before instruction `end`.
(define (lender-test-place-uses
  [log : (& log (__tl_dyn-array i64))]
  [body : i64]
  [place : i64]
  [line : i64]
  [mask : i64]
  [end : i64]) : i64
  (let
    [at : i64 (lender-test-records log body)]
    [count : i64 0]
    (while (and (< at (array-length log)) (>= (array-ref log at) 0))
      (when
        (and
          (= (array-ref log at) line)
          (= (array-ref log (+ at 1)) mask)
          (= (array-ref log (+ at 2)) 0)
          (< (array-ref log (+ at 3)) end)
          (= (array-ref log (+ at 4)) place))
        (set! count (+ count 1)))
      (set! at (+ at 6)))
    count))

;; The block-0 index of body `body`'s first use on `line` that demands exactly
;; `mask`, or -1.
(define (lender-test-use-index
  [log : (& log (__tl_dyn-array i64))]
  [body : i64]
  [line : i64]
  [mask : i64]) : i64
  (let
    [at : i64 (lender-test-records log body)]
    (while (and (< at (array-length log)) (>= (array-ref log at) 0))
      (when
        (and
          (= (array-ref log at) line)
          (= (array-ref log (+ at 1)) mask)
          (= (array-ref log (+ at 2)) 0))
        (return (array-ref log (+ at 3))))
      (set! at (+ at 6)))
    -1))

;; Whether typing `src` fails with `want`.
(define (lender-test-error? [src : String] [want : String]) : bool
  (match (tc_api.typecheck-compiler-source src)
    [(Err diag)
      (let
        [first : cdiag.CompilerDiagnostic
          (cdiag.compiler-diagnostic-list-first (deref diag))]
        (string.eq (cdiag.compiler-diagnostic-message (& first)) want))]
    [(Ok _) false]))

;; With the #9612 ordering on, as the public checker runs it: whether `src` is
;; rejected first with E0210 at `line`:`col`.
(define (lender-test-public-e0210-at? [src : String] [line : i64] [col : i64]) : bool
  (match (tc_api.typecheck-compiler-source src)
    [(Err diag)
      (let
        [first : cdiag.CompilerDiagnostic
          (cdiag.compiler-diagnostic-list-first (deref diag))]
        (and
          (match (cdiag.compiler-diagnostic-code (& first))
            [(cdiag.CompilerDiagnosticSomeString code) (string.eq code "E0210")]
            [_ false])
          (= (cdiag.compiler-diagnostic-line (& first)) line)
          (= (cdiag.compiler-diagnostic-col (& first)) col)))]
    [(Ok _) false]))

;; Whether the public checker accepts `src`.
(define (lender-test-public-accepts? [src : String]) : bool
  (match (tc_api.typecheck-compiler-source src)
    [(Ok _) true]
    [(Err _) false]))

;; x1: a brand reference passes through a named call; its alias is read
;; after `destroy-safe!` ends the brand (`read` is `(deref alias)`; the safe
;; twin reads `k`, so that `main` is checked too).
(define (lender-test-x1-source [read : String]) : String
  (str_cat.str-cat
    "(import stdlib.arena)
(import stdlib.string)
(define (id [p : (& a i64)]) : (& a i64)
  p)
(define (exercise [owner : (arena.Arena r) (:invalidate r)] [x : (& r i64)]) : i64
  (let
    [k : i64 5]
    (let [alias : (& k i64) (id x)]
      (begin
        (arena.destroy-safe! owner)
        (let [fresh : arena.Arena (arena.make)]
          [junk : (Box i64) (in-arena fresh (box 1000))]
          "
    read
    ")))))
(define (main) : i64
  (let [seed : i64 41] [owner (arena.make)]
    [b (in-arena owner (box seed))]
    (exercise owner (& (deref b)))))"))

;; x2: a direct shortened alias, read after the end.
(define (lender-test-x2-source) : String
  "(import stdlib.arena)
(define (exercise [owner : (arena.Arena r) (:invalidate r)] [x : (& r i64)]) : i64
  (let
    [k : i64 5]
    (let [alias : (& k i64) x]
      (begin
        (arena.destroy-safe! owner)
        (let [fresh : arena.Arena (arena.make)]
          [junk : (Box i64) (in-arena fresh (box 1000))]
          (deref alias))))))
(define (main) : i64 0)")

;; x4n: a mutable shortened alias, read after the end.
(define (lender-test-x4n-source) : String
  "(import stdlib.arena)
(define (exercise [owner : (arena.Arena r) (:invalidate r)] [x : (&mut r i64)]) : i64
  (let
    [k : i64 5]
    (let [alias : (&mut k i64) x]
      (begin
        (arena.destroy-safe! owner)
        (deref alias)))))
(define (main) : i64 0)")

;; x6n: a join of the brand reference, read after the end.
(define (lender-test-x6n-source) : String
  "(import stdlib.arena)
(define (exercise [owner : (arena.Arena r) (:invalidate r)] [x : (& r i64)] [c : bool]) : i64
  (let
    [k : i64 5]
    (let [alias : (& k i64) (if c x x)]
      (begin
        (arena.destroy-safe! owner)
        (deref alias)))))
(define (main) : i64 0)")

;; p1: a callable result, read after the end.
(define (lender-test-p1-source) : String
  "(import stdlib.arena)
(define (exercise [owner : (arena.Arena r) (:invalidate r)] [x : (& r i64)] [f : (-> (& a i64) (& a i64))]) : i64
  (let
    [k : i64 5]
    [alias : (& k i64) (f x)]
    (begin
      (arena.destroy-safe! owner)
      (deref alias))))
(define (main) : i64 0)")

;; f1: a tuple projection of an arena value, read after the end.
(define (lender-test-f1-source) : String
  "(import stdlib.arena)
(define (exercise
  [owner : (arena.Arena r) (:invalidate r)]
  [x : (in r (Tuple (& r i64) i64))]) : i64
  (let
    [k : i64 5]
    [alias : (& k i64) (tuple-ref x 0)]
    (begin
      (arena.destroy-safe! owner)
      (deref alias))))
(define (main) : i64 0)")

;; f2: a field projection, read after the end.
(define (lender-test-f2-source) : String
  "(import stdlib.arena)
(defstruct View
  (:lifetimes a)
  (p (& a i64)))
(define (exercise [owner : (arena.Arena r) (:invalidate r)] [x : (in r (View r))]) : i64
  (let
    [k : i64 5]
    [alias : (& k i64) x.p]
    (begin
      (arena.destroy-safe! owner)
      (deref alias))))
(define (main) : i64 0)")

;; f4: a dereferenced arena reference, read after the end.
(define (lender-test-f4-source) : String
  "(import stdlib.arena)
(define (exercise [owner : (arena.Arena r) (:invalidate r)] [x : (in r (& r (& r i64)))]) : i64
  (let
    [k : i64 5]
    [alias : (& k i64) (deref x)]
    (begin
      (arena.destroy-safe! owner)
      (deref alias))))
(define (main) : i64 0)")

;; f5: a constructed view, read after the end.
(define (lender-test-f5-source) : String
  "(import stdlib.arena)
(defstruct Cell
  (:lifetimes a)
  (p (& a i64)))
(define (exercise [owner : (arena.Arena r) (:invalidate r)] [x : (in r (& r i64))]) : i64
  (let
    [k : i64 5]
    [c : (Cell k) (Cell x)]
    (begin
      (arena.destroy-safe! owner)
      (deref c.p))))
(define (main) : i64 0)")

;; p3: safe: the callable result is read before the end.
(define (lender-test-p3-source) : String
  "(import stdlib.arena)
(define (exercise [owner : (arena.Arena r) (:invalidate r)] [x : (& r i64)] [f : (-> (& a i64) (& a i64))]) : i64
  (let
    [k : i64 5]
    [alias : (& k i64) (f x)]
    [v : i64 (deref alias)]
    (begin
      (arena.destroy-safe! owner)
      v)))
(define (main) : i64 0)")

;; b2s: safe: only a phantom position names the ended brand.
(define (lender-test-b2s-source) : String
  "(import stdlib.arena)
(defstruct Phantom (:lifetimes p) (n i64))
(define (exercise
  [owner : (arena.Arena r) (:invalidate r)]
  [x : (& a (Phantom r))]) : i64
  (let
    [k : i64 0]
    [alias : (& k (Phantom k)) x]
    (arena.destroy-safe! owner)
    (deref alias).n))
(define (main) : i64 0)")

;; b2m: safe: `first` names only a phantom position and ends first; `second`
;; ends after the read.
(define (lender-test-b2m-source) : String
  "(import stdlib.arena)
(defstruct View
  (:lifetimes phantom stored)
  (p (& stored i64)))
(define (exercise
  [first : (arena.Arena r) (:invalidate r)]
  [second : (arena.Arena s) (:invalidate s)]
  [x : (& a (View r s))]) : i64
  (let
    [k : i64 0]
    [alias : (& k (View k s)) x]
    (arena.destroy-safe! first)
    (deref alias).p
    (arena.destroy-safe! second)
    0))
(define (main) : i64 0)")

;; n1: safe: every alias is read before the end.
(define (lender-test-n1-source) : String
  "(import stdlib.arena)
(define (exercise [owner : (arena.Arena r) (:invalidate r)] [x : (& r i64)] [c : bool]) : i64
  (let
    [k : i64 5]
    [a1 : (& k i64) x]
    [a2 : (& k i64) (if c x (& k))]
    [a3 : (& k i64) (match c [true x] [false x])]
    [v : i64 (+ (deref a1) (+ (deref a2) (deref a3)))]
    (arena.destroy-safe! owner)
    v))
(define (main) : i64 0)")

;; scope: the three scoped forms: with-arena, with-scratch and with-escape, whose body may also exit through `return`.
(define (lender-test-scope-source) : String
  "(import stdlib.arena)
(define (scoped) : i64
  (with-arena r
    (let [b : (Box i64) (box 41)]
      (deref b))))
(define (scratch) : i64
  (with-scratch
    (let [b : (Box i64) (box 41)]
      (deref b))))
(define (escape [home : arena.Arena] [stop : bool]) : i64
  (with-escape home
    (let [b : (Box i64) (box 41)]
      (if stop (return 0) (deref b)))))
(define (main) : i64 0)")

;; nested: nested scopes mint two scope lenders. (A nested arena may not reuse
;; the outer one's name; SPEC 5.16.)
(define (lender-test-nested-source) : String
  "(define (main) : i64
  (with-arena r
    (let [outer : (Box i64) (box 1)]
      (with-arena q
        (let [inner : (Box i64) (box 41)]
          (+ (deref inner) (deref outer)))))))")

;; owner: an owner moved to another binding (bare-owner transport).
(define (lender-test-owner-source) : String
  "(import stdlib.arena)
(define (main) : i64
  (let [owner : arena.Arena (arena.make)]
    [moved : arena.Arena owner]
    [b : (Box i64) (in-arena moved (box 41))]
    (deref b)))")

;; k9: a lambda defined outside `in-arena` and called inside it (K9).
(define (lender-test-k9-source) : String
  "(import stdlib.arena)
(define (main) : i64
  (let [owner : arena.Arena (arena.make)]
    [mk : (-> i64 (Box i64)) (lambda ([n : i64]) : (Box i64) (box n))]
    [b : (Box i64) (in-arena owner (mk 41))]
    (deref b)))")

;; lambda: a lambda store: the lambda body inside the scope mints nothing of its own.
(define (lender-test-lambda-source) : String
  "(define (main) : i64
  (with-arena r
    (let [f : (-> i64 i64) (lambda ([n : i64]) : i64 (+ n 1))]
      (f 41))))")

;; lambda2: a lambda whose own body has a scoped arena mints in its own store.
(define (lender-test-lambda2-source) : String
  "(define (main) : i64
  (let [f : (-> i64 i64)
    (lambda ([n : i64]) : i64
      (with-arena r (let [b : (Box i64) (box n)] (deref b))))]
    (f 41)))")

;; plain: zero-lender control: no lender site, so no lane.
(define (lender-test-plain-source) : String
  "(define (main) : i64
  (let [b : (Box i64) (box 41)] [r : (& b i64) (& (deref b))]
    (deref r)))")

;; The three lender kinds are minted where typing published a site, and a
;; body without one has no lane (zero-lender control).
(cfg
  test
  (test
    arena-lender-mint-kinds
    (let
      [x1 : (__tl_dyn-array i64)
        (lender-test-ended-log (lender-test-x1-source "(deref alias)") "owner")]
      [x1-safe : (__tl_dyn-array i64)
        (lender-test-log (lender-test-x1-source "k"))]
      [scope : (__tl_dyn-array i64)
        (lender-test-log (lender-test-scope-source))]
      [plain : (__tl_dyn-array i64)
        (lender-test-log (lender-test-plain-source))]
      (test.assert-i64-eq
        (lender-test-minted (& x1) lender-test-brand)
        1
        "brand")
      (test.assert-i64-eq
        (lender-test-minted (& x1-safe) lender-test-owner)
        2
        "owners")
      (test.assert-i64-eq
        (lender-test-minted (& scope) lender-test-scope)
        3
        "with-arena, with-scratch and with-escape scopes")
      (test.assert-i64-eq (array-length plain) 0 "no lane without a site"))))

;; D-C62: "For every R-predicate class, assert that the ended lender reaches
;; the specified unsafe post-end use. For safe controls, assert the expected
;; lender sets and use locations, with no demand on an ended lender after its
;; end."
(cfg
  test
  (test
    arena-lender-r-predicate
    (begin
      (test.assert-true
        (lender-test-demands?
          (&
            (lender-test-ended-log
              (lender-test-x1-source "(deref alias)")
              "owner"))
          13
          lender-test-brand)
        "x1 named call")
      (test.assert-true
        (lender-test-demands?
          (& (lender-test-ended-log (lender-test-x2-source) "owner"))
          10
          lender-test-brand)
        "x2 direct")
      (test.assert-true
        (lender-test-demands?
          (& (lender-test-ended-log (lender-test-x4n-source) "owner"))
          8
          lender-test-brand)
        "x4n mutable")
      (test.assert-true
        (lender-test-demands?
          (& (lender-test-ended-log (lender-test-x6n-source) "owner"))
          8
          lender-test-brand)
        "x6n join")
      (test.assert-true
        (lender-test-demands?
          (& (lender-test-ended-log (lender-test-p1-source) "owner"))
          8
          lender-test-brand)
        "p1 callable result")
      (test.assert-true
        (lender-test-demands?
          (& (lender-test-ended-log (lender-test-f1-source) "owner"))
          10
          lender-test-brand)
        "f1 tuple projection")
      (test.assert-true
        (lender-test-demands?
          (& (lender-test-ended-log (lender-test-f2-source) "owner"))
          11
          lender-test-brand)
        "f2 field projection")
      (test.assert-true
        (lender-test-demands?
          (& (lender-test-ended-log (lender-test-f4-source) "owner"))
          8
          lender-test-brand)
        "f4 deref")
      (test.assert-true
        (lender-test-demands?
          (& (lender-test-ended-log (lender-test-f5-source) "owner"))
          11
          lender-test-brand)
        "f5 constructor")
      ;; An interior scalar borrow of an arena value, `(& (deref b))`.
      (test.assert-true
        (lender-test-demands?
          (& (lender-test-log (lender-test-x1-source "k")))
          17
          lender-test-owner)
        "interior scalar borrow"))))

(cfg
  test
  (test
    arena-lender-safe-controls
    (let
      [p3 : (__tl_dyn-array i64) (lender-test-log (lender-test-p3-source))]
      [b2s : (__tl_dyn-array i64) (lender-test-log (lender-test-b2s-source))]
      [b2m : (__tl_dyn-array i64) (lender-test-log (lender-test-b2m-source))]
      [n1 : (__tl_dyn-array i64) (lender-test-log (lender-test-n1-source))]
      (test.assert-true
        (lender-test-demands? (& p3) 6 lender-test-brand)
        "p3 reads the brand before its end")
      (test.assert-false
        (lender-test-demands-after? (& p3) 8 lender-test-brand)
        "p3 no demand after the end")
      (test.assert-i64-eq
        (lender-test-mask-at (& b2s) 10)
        0
        "b2s phantom brand not demanded")
      (test.assert-false
        (lender-test-demands-after? (& b2s) 9 lender-test-brand)
        "b2s no demand after the end")
      ;; Lender 0 is `first`, lender 1 `second`.
      (test.assert-i64-eq
        (lender-test-mask-at (& b2m) 13)
        2
        "b2m reads only the live brand")
      (test.assert-false
        (lender-test-demands-after? (& b2m) 14 lender-test-brand)
        "b2m no demand after the last end")
      (test.assert-true
        (lender-test-demands? (& n1) 8 lender-test-brand)
        "n1 reads before the end")
      (test.assert-false
        (lender-test-demands-after? (& n1) 9 lender-test-brand)
        "n1 no demand after the end"))))

;; Each scoped form's body demands its scope; nested scopes are two lenders,
;; each demanded by its own allocation.
(cfg
  test
  (test
    arena-lender-scopes
    (let
      [scope : (__tl_dyn-array i64)
        (lender-test-log (lender-test-scope-source))]
      [nested : (__tl_dyn-array i64)
        (lender-test-log (lender-test-nested-source))]
      (test.assert-true
        (lender-test-demands? (& scope) 5 lender-test-scope)
        "with-arena body")
      (test.assert-true
        (lender-test-demands? (& scope) 9 lender-test-scope)
        "with-scratch body")
      (test.assert-true
        (lender-test-demands? (& scope) 13 lender-test-scope)
        "with-escape body with a diverging exit")
      (test.assert-i64-eq
        (lender-test-minted (& nested) lender-test-scope)
        2
        "nested scopes")
      (test.assert-i64-eq
        (lender-test-mask-at (& nested) 6)
        3
        "both scopes read"))))

(cfg
  test
  (test
    arena-lender-owner-transport
    (begin
      (test.assert-true
        (lender-test-demands?
          (& (lender-test-log (lender-test-owner-source)))
          5
          lender-test-owner)
        "a moved bare owner keeps its lender")
      (test.assert-true
        (lender-test-demands?
          (& (lender-test-log (lender-test-k9-source)))
          6
          lender-test-owner)
        "K9: a call result inside `in-arena`"))))

;; A lambda has its own store: copied regions mint nothing, its own scope does.
(cfg
  test
  (test
    arena-lender-lambda-stores
    (let
      [outer : (__tl_dyn-array i64)
        (lender-test-log (lender-test-lambda-source))]
      [inner : (__tl_dyn-array i64)
        (lender-test-log (lender-test-lambda2-source))]
      (test.assert-i64-eq
        (lender-test-bodies (& outer))
        1
        "only the scope's body")
      ;; Each lane logged is the lambda body's (typing may normalize it more
      ;; than once), with its one scope; `main` has none.
      (test.assert-i64-eq
        (lender-test-minted (& inner) lender-test-scope)
        (lender-test-bodies (& inner))
        "the lambda's own scope")
      (test.assert-i64-eq (lender-test-mask-at (& inner) 4) 1 "the lambda body")
      (test.assert-i64-eq (lender-test-mask-at (& inner) 5) 0 "not `main`"))))

;; The normalizer's test-build assertion: a mint without a counted site fails.
(cfg
  test
  (test
    arena-lender-mint-implies-site
    (begin
      (tc_core.tc-lender-test-drop-sites! true)
      (let
        [failed : bool
          (lender-test-error?
            (lender-test-scope-source)
            "typecheck: ownership normalization: an arena lender without a lender site")]
        [plain : bool
          (match (tc_api.typecheck-compiler-source (lender-test-plain-source))
            [(Ok _) true]
            [(Err _) false])]
        (tc_core.tc-lender-test-drop-sites! false)
        (test.assert-true failed "a dropped site is caught")
        (test.assert-true plain "no mint, no failure")))))

;; `lender-sites` starts at zero and survives a rolled-back attempt.
(cfg
  test
  (test
    arena-lender-store-rollback
    (let
      [intern : ci.InternCompatState (ci.intern-compat-state-capture-active)]
      [lease : (typed.TypedBodyLease intern)
        (fixture.typed-test-lease (& intern) (cast 4500 : u64))]
      [store : typed.TypedStore (fixture.typed-test-store (& lease))]
      [fresh : i64 store.lender-sites]
      [attempt : typed.TypedAttemptId
        (fixture.typed-test-attempt!
          (&mut store)
          (& lease)
          typed.TypedMode.Executable)]
      (set! store.lender-sites (+ store.lender-sites 1))
      (fixture.typed-test-finish! (&mut store) (& lease) attempt false)
      (test.assert-i64-eq fresh 0 "a fresh store has no site")
      (test.assert-i64-eq store.lender-sites 1 "rollback keeps the site"))))

;; e1: safe, straight-line: the brand reference is read before the end; a
;; reference parameter's entry loan pairs with no body Assign.
(define (lender-test-e1-source) : String
  "(import stdlib.arena)
(define (exercise [owner : (arena.Arena r) (:invalidate r)] [x : (& r i64)]) : i64
  (let
    [k : i64 5]
    [v : i64 (+ k (deref x))]
    (arena.destroy-safe! owner)
    v))
(define (main) : i64 0)")

;; mb: two brands; the live one is read after the other ends, the ended one
;; after its own end.
(define (lender-test-mb-source) : String
  "(import stdlib.arena)
(define (exercise
  [first : (arena.Arena r) (:invalidate r)]
  [second : (arena.Arena s) (:invalidate s)]
  [x : (& r i64)]
  [y : (& s i64)]) : i64
  (let
    [k : i64 0]
    [ax : (& k i64) x]
    [ay : (& k i64) y]
    (arena.destroy-safe! first)
    (let
      [v : i64 (deref ay)]
      [w : i64 (deref ax)]
      (arena.destroy-safe! second)
      (+ v w))))
(define (main) : i64 0)")

;; ob: an aggregate owner of two brands (owner_secondary_brand).
(define (lender-test-ob-source) : String
  "(import stdlib.arena)
(defstruct Owner
  (:lifetimes a b)
  (arena (arena.Arena a))
  (p (& b i64)))
(define (exercise
  [o : (Owner r s) (:invalidate r)]
  [other : (arena.Arena s) (:invalidate s)]) : i64
  (let
    [k : i64 0]
    [moved : (Owner r k) o]
    (arena.destroy-safe! other)
    (let
      [n : i64 (deref moved.p)]
      (arena.destroy-safe! moved.arena)
      n)))
(define (main) : i64 0)")

;; oc: an owner-arena box borrowed into a call that invalidates the owner.
(define (lender-test-oc-source) : String
  "(import stdlib.arena)
(define (take [owner : (arena.Arena r) (:invalidate r)] [x : (&mut r i64)]) : i64
  (let [v : i64 (deref x)] (arena.destroy-safe! owner) v))
(define (main) : i64
  (let [seed : i64 41] [owner (arena.make)]
    [b (in-arena owner (box seed))]
    (take owner (&mut (deref b)))))")

;; Both fixtures use the same enum representation and generated clone.
(define (lender-test-kd-source [copy? : bool]) : String
  (str_cat.str-cat
    "(import stdlib.arena)
(import stdlib.clone as clone_gen)
(import stdlib.string)
(defenum Outcome (Fail String) (Done String))
(clone_gen.gen-clone Outcome)
(define (mk [n : i64]) : Outcome
  (if (> n 0) (Outcome.Done (string.int->string n)) (Outcome.Fail (string.int->string n))))
(define (pick [n : i64]) : Outcome
  (let [home : arena.Arena (arena.current)]
    (let [kept
      (with-scratch
        (match (mk n)
"
    (if copy?
      "          [(Outcome.Fail message) (in-arena home (Outcome.Fail
            (string.copy message)))]
          [(Outcome.Done text) (in-arena home (Outcome.Done
            (string.copy text)))]))]
      (in-arena home (string.int->string n))
      kept)))
(define (main) : i64 0)"
      "          [(Outcome.Fail message) (Outcome.Fail message)]
          [(Outcome.Done text) (Outcome.Done text)]))]
      kept)))
(define (main) : i64 0)")))

;; A reference parameter's entry loan pairs with no body Assign, so the entry
;; makes no use of its referent; the read before the end demands the brand,
;; and nothing demands it after the end (instruction order, block 0).
(cfg
  test
  (test
    arena-lender-parameter-entry-loan
    (let
      [log : (__tl_dyn-array i64) (lender-test-log (lender-test-e1-source))]
      [body : i64 (lender-test-body (& log) lender-test-brand)]
      [brand : i64 (lender-test-kind-mask (& log) body lender-test-brand)]
      [end : i64 (lender-test-end (& log) body brand -1)]
      [read : i64 (lender-test-use-index (& log) body 5 brand)]
      (test.assert-i64-eq
        (lender-test-demands-between (& log) body brand 0 3 false)
        0
        "no entry use of the referent")
      (test.assert-true (> end 0) "destroy-safe! ends the brand")
      (test.assert-true (and (>= read 0) (< read end)) "read before the end")
      (test.assert-i64-eq
        (lender-test-demands-between (& log) body brand (+ end 1) 65536 true)
        0
        "no demand after the end"))))

;; Two brands: after `first` (lender 0) ends, the read of the live brand
;; demands exactly `second` (lender 1), and the shortened `first` alias
;; demands exactly `first`; nothing demands `second` after its own end.
(cfg
  test
  (test
    arena-lender-two-brands
    (let
      [log : (__tl_dyn-array i64)
        (lender-test-ended-log (lender-test-mb-source) "first")]
      [body : i64 (lender-test-body (& log) lender-test-brand)]
      [first : i64 (lender-test-end (& log) body 1 -1)]
      [second : i64 (lender-test-end (& log) body 2 -1)]
      [live : i64 (lender-test-use-index (& log) body 13 2)]
      [ended : i64 (lender-test-use-index (& log) body 14 1)]
      (test.assert-true (and (> first 0) (> second first)) "end order")
      (test.assert-true
        (and (> live first) (< live second))
        "the live brand alone, between the ends")
      (test.assert-true (> ended first) "the ended brand at its post-end use")
      (test.assert-i64-eq
        (lender-test-demands-between (& log) body 2 (+ second 1) 65536 true)
        0
        "nothing demands the second brand after its end"))))

;; An owner aggregate of two brands (lender 0 `r`, lender 1 `s`), shortened
;; in `s`: the field read after `other` ends `s` demands exactly both.
(cfg
  test
  (test
    arena-lender-owner-aggregate
    (let
      [log : (__tl_dyn-array i64)
        (lender-test-ended-log (lender-test-ob-source) "other")]
      [body : i64 (lender-test-body (& log) lender-test-brand)]
      [s : i64 (lender-test-end (& log) body 2 -1)]
      [read : i64 (lender-test-use-index (& log) body 14 3)]
      [r : i64 (lender-test-end (& log) body 1 read)]
      (test.assert-true (and (> s 0) (> read s)) "both brands after `s` ends")
      (test.assert-true (> r read) "`r` ends after the read")
      (test.assert-i64-eq
        (lender-test-demands-between (& log) body 3 (+ r 1) 65536 true)
        0
        "nothing demands either brand after the last end"))))

;; An owner-arena box borrowed into a call that invalidates the owner: the
;; call invalidates the owner, then the box. The borrow `(&mut (deref b))`
;; uses the box itself, demanding exactly the owner lender, before the
;; first of those ends (the box's own place, not another use on its line).
(cfg
  test
  (test
    arena-lender-owner-borrow-call
    (let
      [log : (__tl_dyn-array i64) (lender-test-log (lender-test-oc-source))]
      [body : i64 (lender-test-body (& log) lender-test-owner)]
      [owner : i64 (lender-test-kind-mask (& log) body lender-test-owner)]
      [end : i64 (lender-test-end (& log) body owner -1)]
      [box-end : i64 (lender-test-end (& log) body owner end)]
      [box : i64 (lender-test-end-place (& log) body box-end)]
      (test.assert-true (> end 0) "the call ends the owner")
      (test.assert-true (and (> box-end end) (>= box 0)) "then the box")
      (test.assert-i64-eq
        (lender-test-place-uses (& log) body box 7 owner end)
        1
        "the borrow uses the box, demanding exactly the owner, first")
      (test.assert-i64-eq
        (lender-test-demands-between (& log) body owner (+ end 1) 65536 true)
        0
        "no demand after the end"))))

;; Each copy reads scratch bytes. The clone-out consumes the joined value
;; inside the scope: copied bytes belong to home, moved bytes to scratch.
(cfg
  test
  (test
    arena-lender-definition-value
    (let
      [copied : (__tl_dyn-array i64)
        (lender-test-log (lender-test-kd-source true))]
      [moved : (__tl_dyn-array i64)
        (lender-test-log (lender-test-kd-source false))]
      [a : i64 (lender-test-body (& copied) lender-test-scope)]
      [b : i64 (lender-test-body (& moved) lender-test-scope)]
      (test.assert-i64-eq
        (lender-test-consume-mask (& copied) a 14)
        1
        "copy reads the Fail payload from scratch")
      (test.assert-i64-eq
        (lender-test-consume-mask (& copied) a 16)
        1
        "copy reads the Done payload from scratch")
      (test.assert-i64-eq
        (lender-test-consume-mask (& copied) a 11)
        0
        "clone-out reads the joined home value")
      (test.assert-i64-eq
        (lender-test-consume-mask (& moved) b 11)
        1
        "clone-out reads the joined scratch value"))))

;; A deep clone into a lexical arena reads the scratch operand before the
;; reset. Both resulting strings then depend on the enclosing arena.
(cfg
  test
  (test
    arena-lender-nested-clone-out
    (let
      [log : (__tl_dyn-array i64)
        (lender-test-log
          "(import stdlib.arena)
(import stdlib.string)
(define (measure [home : arena.Arena] [n : i64]) : i64
  (with-arena outer
    (let [first
      (with-scratch
        (string.int->string n))]
      [second
        (with-escape home
          (string.int->string n))]
      (+ (string.string-length first)
         (string.string-length second)))))
(define (main) : i64 0)")]
      [body : i64 (lender-test-body (& log) lender-test-scope)]
      ;; Scope lenders are minted inside out, in evaluation order.
      (test.assert-i64-eq
        (lender-test-consume-mask (& log) body 6)
        1
        "with-scratch clone input")
      (test.assert-i64-eq
        (lender-test-consume-mask (& log) body 9)
        2
        "with-escape clone input")
      (test.assert-i64-eq
        (lender-test-mask-at (& log) 11)
        4
        "first clone lives in outer")
      (test.assert-i64-eq
        (lender-test-mask-at (& log) 12)
        4
        "second clone lives in outer"))))

;; The two callees borrow the same text. One returns the borrow, the
;; other allocates an owned string in the selected destination.
(cfg
  test
  (test
    arena-lender-call-result-allocation
    (let
      [source : String
        "(import stdlib.arena)
(import stdlib.string)
(define (duplicate [s : (& a str)]) : String (string.copy s))
(define (view [s : (& a str)]) : (& a str) s)
(define (measure [n : i64]) : i64
  (let [destination (arena.make)]
    [copy
      (with-arena scratch
        (let [source (string.int->string n)]
          [borrowed (view source)]
          (string.string-length borrowed)
          (in-arena destination
            (duplicate source))))]
    [length (string.string-length copy)]
    (arena.destroy-safe! destination)
    length))
(define (main) : i64 0)"]
      [log : (__tl_dyn-array i64) (lender-test-log (string.copy (& source)))]
      [body : i64 (lender-test-body (& log) lender-test-scope)]
      (test.assert-true
        (lender-test-public-accepts? source)
        "copy survives scratch")
      (test.assert-i64-eq
        (lender-test-consume-mask (& log) body 11)
        2
        "returned view demands scratch")
      (test.assert-i64-eq
        (lender-test-consume-mask (& log) body 13)
        2
        "copy input demands scratch")
      (test.assert-i64-eq
        (lender-test-consume-mask (& log) body 14)
        1
        "owned copy demands destination"))))

;; Each trip rebinds its own box before reading through it.
(cfg
  test
  (test
    arena-lender-loop-local-referent
    (test.assert-true
      (lender-test-public-accepts?
        "(define (sum [n : i64]) : i64
  (let [i : i64 0] [total : i64 0]
    (while (< i n)
      (with-arena iteration
        (let [b (box i)]
          (set! total (+ total (deref b)))))
      (set! i (+ i 1)))
    total))
(define (main) : i64 0)")
      "the box read uses this iteration's authority")))

;; #9612 interim (D-C124): the public checker shortens no invalidated brand to
;; a body-local lifetime. Each unsafe R-predicate row is rejected with a
;; located E0210. p3 and n1 are sound and are temporary restrictions that
;; #9256 G2 restores; b2s and b2m, which name the brand only in a phantom
;; position, stay accepted.
(cfg
  test
  (test
    arena-lender-public-interim-rule
    (begin
      (test.assert-true
        (lender-test-public-e0210-at?
          (lender-test-x1-source "(deref alias)")
          8
          29)
        "x1")
      (test.assert-true
        (lender-test-public-e0210-at? (lender-test-x2-source) 5 29)
        "x2")
      (test.assert-true
        (lender-test-public-e0210-at? (lender-test-x4n-source) 5 32)
        "x4n")
      (test.assert-true
        (lender-test-public-e0210-at? (lender-test-x6n-source) 5 29)
        "x6n")
      (test.assert-true
        (lender-test-public-e0210-at? (lender-test-p1-source) 5 24)
        "p1")
      (test.assert-true
        (lender-test-public-e0210-at? (lender-test-f1-source) 7 24)
        "f1")
      (test.assert-true
        (lender-test-public-e0210-at? (lender-test-f2-source) 8 24)
        "f2")
      (test.assert-true
        (lender-test-public-e0210-at? (lender-test-f4-source) 5 24)
        "f4")
      (test.assert-true
        (lender-test-public-e0210-at? (lender-test-f5-source) 8 19)
        "f5")
      (test.assert-true
        (lender-test-public-e0210-at? (lender-test-mb-source) 9 21)
        "mb")
      (test.assert-true
        (lender-test-public-e0210-at? (lender-test-ob-source) 11 26)
        "ob")
      ;; Temporary restrictions (sound; restored by #9256 G2).
      (test.assert-true
        (lender-test-public-e0210-at? (lender-test-p3-source) 5 24)
        "p3 (temporary restriction)")
      (test.assert-true
        (lender-test-public-e0210-at? (lender-test-n1-source) 5 21)
        "n1 (temporary restriction)")
      (test.assert-true
        (lender-test-public-accepts? (lender-test-b2s-source))
        "b2s")
      (test.assert-true
        (lender-test-public-accepts? (lender-test-b2m-source))
        "b2m"))))

;; A direct call inside `with-arena`: typing tags the result with the
;; caller's arena, a position the callee's signature does not have. The
;; scope lends to the tagged result only. The lifetime the signature names
;; keeps the caller's region, so the borrowed payload leaves the scope by
;; `try`, as a tail value or by `return`, while an owned payload cannot.
(define (lender-test-tagged-try-source) : String
  "(defenum RefResult
  (:lifetimes a)
  (Ok i64)
  (Err (& a str)))
(define (check-text [text : (& a str)] [n : i64]) : (RefResult a)
  (if (> n 0)
    (RefResult.Ok n)
    (RefResult.Err text)))
(define (reference-try [text : (& a str)] [n : i64]) : (RefResult a)
  (let
    [value : i64
      (with-arena phase
        (try
          (check-text
            text
            n)))]
    (RefResult.Ok (+ value 1))))
(define (main) : i64 0)")

(define (lender-test-tagged-payload-source [result : String] [tail : String]) : String
  (str_cat.str-cat
    "(import stdlib.string)
(defstruct Wrap
  (:lifetimes a)
  (text String)
  (view (& a str)))
(define (wrap [view : (& a str)] [n : i64]) : (Wrap a)
  (Wrap (string.int->string n) view))
(define (measure [view : (& a str)] [n : i64]) : "
    result
    "
  (with-arena phase
    (let [w
      (wrap view n)]
      "
    tail
    ")))
(define (main) : i64 0)"))

(cfg
  test
  (test
    arena-lender-tagged-call-reference
    (let
      [escape : String
        "typecheck: region-tagged value cannot escape with-arena 'phase'"]
      [tried : (__tl_dyn-array i64)
        (lender-test-log (lender-test-tagged-try-source))]
      [read : (__tl_dyn-array i64)
        (lender-test-log
          (lender-test-tagged-payload-source
            "i64"
            "(string.string-length
        w.text)"))]
      [scope : i64
        (lender-test-kind-mask
          (& tried)
          (lender-test-body (& tried) lender-test-scope)
          lender-test-scope)]
      (test.assert-true
        (lender-test-public-accepts? (lender-test-tagged-try-source))
        "the borrowed payload propagates past the scope")
      (test.assert-i64-eq
        (lender-test-mask-at (& tried) 13)
        scope
        "the tagged result demands the scope")
      (test.assert-i64-eq
        (lender-test-mask-at (& tried) 15)
        0
        "the caller's reference does not")
      (test.assert-true
        (lender-test-public-accepts?
          (lender-test-tagged-payload-source "(& a str)" "w.view"))
        "the borrowed field leaves as the tail value")
      (test.assert-true
        (lender-test-public-accepts?
          (lender-test-tagged-payload-source "(& a str)" "(return w.view)"))
        "the borrowed field returns")
      (test.assert-i64-eq
        (lender-test-mask-at (& read) 13)
        (lender-test-kind-mask
          (& read)
          (lender-test-body (& read) lender-test-scope)
          lender-test-scope)
        "a field read through the tagged result demands the scope")
      (test.assert-true
        (lender-test-error?
          (lender-test-tagged-payload-source "String" "w.text")
          (string.copy (& escape)))
        "the owned field cannot leave as the tail value")
      (test.assert-true
        (lender-test-error?
          (lender-test-tagged-payload-source "String" "(return w.text)")
          (string.copy (& escape)))
        "the owned field cannot return")
      (test.assert-true
        (lender-test-error?
          (lender-test-tagged-payload-source "(Wrap a)" "(return w)")
          escape)
        "the tagged result cannot return"))))

;; The callee's own result is region-headed: `(in storage String)`, under the
;; caller's tag. The scope still lends to the result, and the callee's region
;; still relates to its argument arena.
(define (lender-test-tagged-region-source [tail : String]) : String
  (str_cat.str-cat
    "(import stdlib.arena)
(import stdlib.string)
(define (make-in [target : (& loan (arena.Arena storage))] [n : i64]) : (in storage String)
  (in-arena target (string.int->string n)))
(define (measure [n : i64]) : i64
  (let [home (arena.make)]
    [length : i64
      (with-arena phase
        (let [text
          (make-in (& home) n)]
          "
    tail
    "))]
    (arena.destroy-safe! home)
    length))
(define (main) : i64 0)"))

(cfg
  test
  (test
    arena-lender-tagged-call-region-result
    (let
      [log : (__tl_dyn-array i64)
        (lender-test-log
          (lender-test-tagged-region-source
            "(string.string-length
            text)"))]
      [body : i64 (lender-test-body (& log) lender-test-scope)]
      [scope : i64 (lender-test-kind-mask (& log) body lender-test-scope)]
      [owner : i64 (lender-test-kind-mask (& log) body lender-test-owner)]
      (test.assert-true (and (> scope 0) (> owner 0)) "a scope and an owner")
      (test.assert-i64-eq
        (lender-test-mask-at (& log) 12)
        (bit-or scope owner)
        "the result demands the caller's scope and the argument arena")
      (test.assert-true
        (lender-test-error?
          (lender-test-tagged-region-source
            "(begin (arena.destroy-safe! home) (string.string-length text))")
          "typecheck: use of moved value `text`")
        "the result does not outlive the argument arena"))))

;; #9256's first hole: a nested `with-arena` spelled like the outer one. A
;; borrow of the inner arena's box is stored into a field of the outer
;; region's holder and read after the inner arena resets. Typing sees one
;; name; the graph sees two lenders.
(define (lender-test-same-name-source [stored : String] [tail : String]) : String
  (str_cat.str-cat
    "(defstruct Holder (:lifetimes a) (value (& a i64)))
(define (main) : i64
  (with-arena phase
    (let [keep : (Box i64) (box 1)]
      [holder : (Holder phase) (Holder (& (deref keep)))]
      (with-arena phase
        (let [fresh : (Box i64) (box 41)]
          (set! holder.value (& (deref "
    stored
    ")))
          (deref
            holder.value)))
      "
    tail
    ")))"))

;; Run `check` with typing's ban on a nested arena reusing a visible name
;; (#9593) lifted, so that the graph alone decides the program.
(define (lender-test-same-name-log [src : String]) : (__tl_dyn-array i64)
  (cfg test (tc_core.tc-with-region-collision-test-bypass-set! true))
  (let
    [log : (__tl_dyn-array i64) (lender-test-log src)]
    (cfg test (tc_core.tc-with-region-collision-test-bypass-set! false))
    log))

(define (lender-test-same-name-error? [src : String] [want : String]) : bool
  (cfg test (tc_core.tc-with-region-collision-test-bypass-set! true))
  (let
    [found? : bool (lender-test-error? src want)]
    (cfg test (tc_core.tc-with-region-collision-test-bypass-set! false))
    found?))

(cfg
  test
  (test
    arena-lender-same-name-field-store
    (let
      [read : String "(deref
        holder.value)"]
      [kept : (__tl_dyn-array i64)
        (lender-test-same-name-log
          (lender-test-same-name-source "keep" (string.copy (& read))))]
      [unread : (__tl_dyn-array i64)
        (lender-test-same-name-log (lender-test-same-name-source "fresh" "7"))]
      [inner : i64 (lender-test-mask-at (& kept) 7)]
      [outer : i64 (lender-test-mask-at (& kept) 4)]
      (test.assert-i64-eq
        (lender-test-minted (& kept) lender-test-scope)
        2
        "one lender per scope")
      (test.assert-true
        (and (> inner 0) (> outer 0) (!= inner outer))
        "each box demands its own scope")
      (test.assert-true
        (lender-test-same-name-error?
          (lender-test-same-name-source "fresh" (string.copy (& read)))
          "typecheck: ownership check failed: access conflicts with a live loan")
        "the inner arena's borrow is read after its reset")
      (test.assert-i64-eq
        (lender-test-mask-at (& unread) 9)
        (bit-or inner outer)
        "the holder demands the inner scope while it holds its borrow")
      (test.assert-i64-eq
        (lender-test-mask-at (& kept) 11)
        outer
        "twin: the outer arena's borrow is read after the inner reset")
      (test.assert-true
        (lender-test-error?
          (lender-test-same-name-source "fresh" read)
          "typecheck: with-arena 'phase' reuses the name of a visible lifetime or owner; rename the arena")
        "the public checker still rejects the reused name"))))

;; Owner loans (#9256 G4): a call that takes a value of arena `a` for a
;; parameter its signature brands with `b`'s arena.
(define (lender-test-cross-arena-source [setup : String] [tail : String]) : String
  (str_cat.str-cat
    "(import stdlib.arena)
(import stdlib.string)
(define (keep [_o : (& x (arena.Arena r))] [t : (in r String)]) : (in r String)
  t)
(define (main) : i64
  (let
    [a (arena.make)]
    [b (arena.make)]
    "
    setup
    "
    [text (in-arena a (string.int->string 42))]
    [kept (keep (& b) text)]
    [n : i64 (string.string-length kept)]
    (begin
      "
    tail
    ")))"))

;; Run `check` with typing's refusal to represent a cross-arena call
;; (`tc-selected-arena-brand-exact?`) lifted, so that the graph alone decides
;; the program: the first diagnostic's message, or "" when it is accepted.
(define (lender-test-cross-arena-verdict [src : String]) : String
  (cfg test (tc_core.tc-selected-arena-brand-exact-test-bypass-set! true))
  (let
    [verdict : String
      (match (tc_api.typecheck-compiler-source src)
        [(Err diag)
          (let
            [first : cdiag.CompilerDiagnostic
              (cdiag.compiler-diagnostic-list-first (deref diag))]
            (cdiag.compiler-diagnostic-message (& first)))]
        [(Ok _) ""])]
    (cfg test (tc_core.tc-selected-arena-brand-exact-test-bypass-set! false))
    verdict))

(cfg
  test
  (test
    arena-lender-owner-loans
    (let
      [unsupported : String
        "typecheck: the ownership checker does not support a construct in this function body"]
      [unsound : String
        (lender-test-cross-arena-source
          ""
          "(arena.destroy-safe! a)
      (string.string-length kept)")]
      [harmless : String
        (lender-test-cross-arena-source
          ""
          "(arena.destroy-safe! a)
      (arena.destroy-safe! b)
      (+ n 40)")]
      [rewound : String
        (lender-test-cross-arena-source
          "[phase (arena.phase a)]"
          "(arena.rewind-safe! phase)
      (string.string-length kept)")]
      (test.assert-true
        (string.eq
          (lender-test-cross-arena-verdict (string.copy (& unsound)))
          "typecheck: arena `a` ends here while a value allocated in it is used later")
        "the value of `a` is used after `a` is destroyed, whatever its brand")
      (test.assert-true
        (string.eq
          (lender-test-cross-arena-verdict (string.copy (& harmless)))
          "")
        "twin: every use comes before the arena's end")
      (test.assert-true
        (string.eq
          (lender-test-cross-arena-verdict (string.copy (& rewound)))
          "")
        "open: a rewind ends no lender loan, so the graph accepts the rewound value")
      (test.assert-true
        (and
          (lender-test-error? unsound (string.copy (& unsupported)))
          (lender-test-error? harmless (string.copy (& unsupported)))
          (lender-test-error? rewound unsupported))
        "so the public checker still does not represent the call"))))