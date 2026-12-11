;;; covered-match-arm: a default-on semantic lint that reports a match arm the
;;; earlier arms together already cover, such as `_` after every variant or an
;;; arm whose values several earlier arms split between them.
;;;
;;; The lint parse supplies the arms' patterns; the variants come from the one
;;; checked typecheck: the recorder resolves each candidate scrutinee's type to
;;; its enum and records the declared variants of that enum and of the payload
;;; enums it reaches. Pattern names are only compared with the variants of the
;;; enum their column has, never resolved by name, so a variant spelled like
;;; one of another enum cannot join the wrong enumeration. Any pattern this
;;; check cannot place makes the arm count as reachable.
(import stdlib.iterator)
(import stdlib.string)
(import stdlib.hashmap)
(import stdlib.clone)
(import stdlib.sort)
(import stdlib.vector)
(import (vector.vector i64) as position_vec)
(import stdlib.str_cat_runtime as str_cat)
(import (hashmap.hashmap (Tuple i64 i64) i64) as span_index)
(import (hashmap.hashmap String i64) as variant_index)
(import (sort.vec i64) as position_sort)
(import compiler_ast_types as ast)
(import compiler_intern as ci)
(import compiler_semantic_lint_facts as facts)
(import lint_core)
(import lint_manual_result)

;; Pattern node kinds. Node 0 of every scan is the shared wildcard.
(define coverage-wild : i64
  0)
(define coverage-ctor : i64
  1)
(define coverage-or : i64
  2)
(define coverage-opaque : i64
  3)

;; A `ctor` names a variant, after any qualifier, with its payload patterns as
;; children; an `or` has its alternatives as children. Children are the
;; `count` entries of `CoverageScan.children` from `first`.
(defstruct CoverageNode
  (kind i64)
  (name String)
  (qualifier String)
  (first i64)
  (count i64))

;; `target` marks an arm worth checking: it is not covered by one earlier arm,
;; and each of its alternatives is `_` or a variant an earlier arm names.
(defstruct CoverageArm
  (root i64)
  (span ast.AstSourceSpan)
  (target bool))

(defstruct CoverageCandidate
  (scrutinee ast.AstSourceSpan)
  (first-arm i64)
  (arm-count i64))

(defstruct CoverageScan
  (enabled bool)
  (nodes (__tl_dyn-array CoverageNode))
  (children (__tl_dyn-array i64))
  (arms (__tl_dyn-array CoverageArm))
  (candidates (__tl_dyn-array CoverageCandidate)))

(clone.gen-clone CoverageNode)

(clone.gen-clone CoverageArm)

(clone.gen-clone CoverageCandidate)

(clone.gen-clone CoverageScan)

(define (coverage-scan-disabled) : CoverageScan
  (CoverageScan
    false
    (__tl_make-array CoverageNode 0)
    (__tl_make-array i64 0)
    (__tl_make-array CoverageArm 0)
    (__tl_make-array CoverageCandidate 0)))

;; The scan is built in two walks of the file: the first counts its nodes,
;; children, arms and candidates, the second fills arrays of exactly those
;; lengths by index (`__tl_array-push!` copies its whole array). The cursors
;; are the counts so far; node 0 is the shared wildcard.
(defstruct CoverageBuild
  (fill? bool)
  (scan CoverageScan)
  (nodes i64)
  (children i64)
  (arms i64)
  (candidates i64))

(define (coverage-build-count) : CoverageBuild
  (CoverageBuild false (coverage-scan-disabled) 1 0 0 0))

(define (coverage-build-fill [counts : (& counts CoverageBuild)]) : CoverageBuild
  (let
    [nodes : (__tl_dyn-array CoverageNode)
      (__tl_make-array CoverageNode counts.nodes)]
    (set! (array-ref nodes 0) (CoverageNode coverage-wild "" "" 0 0))
    (CoverageBuild
      true
      (CoverageScan
        true
        nodes
        (__tl_make-array i64 counts.children)
        (__tl_make-array CoverageArm counts.arms)
        (__tl_make-array CoverageCandidate counts.candidates))
      1
      0
      0
      0)))

;; The segment before the variant spelling, or "" when it is unqualified.
(define (coverage-qualifier [text : (& text str)]) : String
  (let
    [last : i64 -1]
    [previous : i64 -1]
    (for [index (iterator.range 0 (string.string-length text))]
      (when
        (= (string.string-ref text index) '.')
        (set! previous last)
        (set! last index)))
    (if (< last 0)
      ""
      (string.substring text (+ previous 1) (- last (+ previous 1))))))

(define (coverage-push-node!
  [build : (&mut build CoverageBuild)]
  [kind : i64]
  [name : i64]
  [items : (__tl_dyn-array i64)]) : i64
  (let
    [first : i64 build.children]
    [id : i64 build.nodes]
    (when
      build.fill?
      (for [index (iterator.range 0 (array-length items))]
        (set!
          (array-ref build.scan.children (+ first index))
          (array-ref items index)))
      (set!
        (array-ref build.scan.nodes id)
        (if (< name 0)
          (CoverageNode kind "" "" first (array-length items))
          (CoverageNode
            kind
            (lint_manual_result.manual-result-last-segment (ci.intern-str name))
            (coverage-qualifier (ci.intern-str name))
            first
            (array-length items)))))
    (set! build.children (+ first (array-length items)))
    (set! build.nodes (+ id 1))
    id))

;; At the top of an arm a bare name is a nullary variant; below it, a binding.
(define (coverage-pattern!
  [build : (&mut build CoverageBuild)]
  [pattern : (& pattern ast.AstPattern)]
  [top? : bool]) : i64
  (match pattern
    [(Wildcard) coverage-wild]
    [(Var _ (ast.AstMaybeType.No)) coverage-wild]
    [(Binding name)
      (if top?
        (coverage-push-node! build coverage-ctor name (__tl_make-array i64 0))
        coverage-wild)]
    [(Variant name items)
      (let
        [ids : (__tl_dyn-array i64) (__tl_make-array i64 items.len)]
        (for [index (iterator.range 0 items.len)]
          (set!
            (array-ref ids index)
            (coverage-pattern! build (& (array-ref items.slots index)) false)))
        (coverage-push-node! build coverage-ctor name ids))]
    [(Or alternatives)
      (let
        [ids : (__tl_dyn-array i64) (__tl_make-array i64 alternatives.len)]
        (for [index (iterator.range 0 alternatives.len)]
          (set!
            (array-ref ids index)
            (coverage-pattern!
              build
              (& (array-ref alternatives.slots index))
              top?)))
        (coverage-push-node! build coverage-or -1 ids))]
    [_ (coverage-push-node! build coverage-opaque -1 (__tl_make-array i64 0))]))

(define (coverage-node [scan : (& scan CoverageScan)] [id : i64]) : (&
    scan
    CoverageNode)
  (& (array-ref scan.nodes id)))

(define (coverage-child [scan : (& scan CoverageScan)] [id : i64] [index : i64]) : i64
  (array-ref scan.children (+ (coverage-node scan id).first index)))

;; The number of top-level alternatives of an arm: its or-pattern's, or one.
(define (coverage-alternative-count [scan : (& scan CoverageScan)] [root : i64]) : i64
  (if (= (coverage-node scan root).kind coverage-or)
    (coverage-node scan root).count
    1))

;; Top-level alternative `index` of an arm: its or-pattern's, or itself.
(define (coverage-alternative
  [scan : (& scan CoverageScan)]
  [root : i64]
  [index : i64]) : i64
  (if (= (coverage-node scan root).kind coverage-or)
    (coverage-child scan root index)
    root))

;; Whether pattern name `id` spells variant `name` after any qualifier.
(define (coverage-spelled? [id : i64] [name : (& name str)]) : bool
  (let
    [spelling : String
      (lint_manual_result.manual-result-last-segment (ci.intern-str id))]
    (string.eq (& spelling) name)))

;; Whether an earlier top-level alternative names variant spelling `name`.
(define (coverage-named-earlier?
  [tops : (& tops ast.AstPatternList)]
  [later : i64]
  [name : (& name str)]) : bool
  (for [earlier (iterator.range 0 later)]
    (match (& (array-ref tops.slots earlier))
      [(Or alternatives)
        (for [index (iterator.range 0 alternatives.len)]
          (match (& (array-ref alternatives.slots index))
            [(Variant other _)
              (when (coverage-spelled? other name) (return true))]
            [_ unit]))]
      [(Variant other _) (when (coverage-spelled? other name) (return true))]
      [_ unit]))
  false)

(define (coverage-alternative-target?
  [tops : (& tops ast.AstPatternList)]
  [later : i64]
  [pattern : (& pattern ast.AstPattern)]) : bool
  (match pattern
    [(Wildcard) true]
    [(Variant name _)
      (coverage-named-earlier?
        tops
        later
        (& (lint_manual_result.manual-result-last-segment (ci.intern-str name))))]
    [_ false]))

;; Every top-level alternative of arm `later` is `_` or a variant an earlier
;; arm names; any other arm cannot be covered only by earlier arms together.
(define (coverage-target? [tops : (& tops ast.AstPatternList)] [later : i64]) : bool
  (match (& (array-ref tops.slots later))
    [(Or alternatives)
      (for [index (iterator.range 0 alternatives.len)]
        (unless
          (coverage-alternative-target?
            tops
            later
            (& (array-ref alternatives.slots index)))
          (return false)))
      true]
    [_
      (coverage-alternative-target? tops later (& (array-ref tops.slots later)))]))

;; Arms a match may have checked; later arms are never targets.
(define coverage-arm-limit : i64
  63)

;; The target arms of a match as bits (arm `i` at bit `i`). Called in a
;; scratch arena: the top patterns and spellings it builds are dropped.
(define (coverage-target-mask [arms : (& arms ast.AstMatchArmList)]) : i64
  (let
    [tops : ast.AstPatternList (ast.ast-pattern-list-with-capacity arms.len)]
    [mask : i64 0]
    (for [index (iterator.range 0 arms.len)]
      (match (& (array-ref arms.slots index))
        [(Arm pattern _)
          (ast.ast-pattern-list-push
            (&mut tops)
            (lint_core.lint-unreachable-arm-top-pattern pattern))]))
    (for [later
      (iterator.range
        1
        (if (< arms.len coverage-arm-limit)
          arms.len
          coverage-arm-limit))]
      (when
        (and
          (coverage-target? (& tops) later)
          (< (lint_core.lint-unreachable-arm-cover (& tops) later) 0))
        (set! mask (bit-or mask (shl 1 later)))))
    mask))

(define (coverage-scan-match!
  [build : (&mut build CoverageBuild)]
  [scrutinee : i64]
  [arms : (& arms ast.AstMatchArmList)]) : unit
  (when
    (>= arms.len 2)
    (let
      [mask : i64 (with-scratch (coverage-target-mask arms))]
      (when
        (!= mask 0)
        (let
          [first-arm : i64 build.arms]
          (for [index (iterator.range 0 arms.len)]
            (match (& (array-ref arms.slots index))
              [(Arm pattern body)
                (let
                  [root : i64 (coverage-pattern! build pattern true)]
                  (when
                    build.fill?
                    (let
                      [span : ast.AstSourceSpan
                        (lint_core.lint-no-effect-span-id body)]
                      (set!
                        (array-ref build.scan.arms build.arms)
                        (CoverageArm
                          root
                          span
                          (and
                            (< index coverage-arm-limit)
                            (!= (bit-and mask (shl 1 index)) 0)
                            (> (ast.ast-source-span-start-line span) 0))))))
                  (set! build.arms (+ build.arms 1)))]))
          (when
            build.fill?
            (set!
              (array-ref build.scan.candidates build.candidates)
              (CoverageCandidate
                (lint_manual_result.manual-result-span scrutinee)
                first-arm
                arms.len)))
          (set! build.candidates (+ build.candidates 1)))))))

(define (coverage-scan-expr!
  [build : (&mut build CoverageBuild)]
  [node-id : i64]) : unit
  (match (ast.ast-node-get node-id)
    [(or (Quote _) (Quasiquote _)) unit]
    [(Match match-box)
      (match (__tl-box-place match-box)
        [(Match scrutinee arms) (coverage-scan-match! build scrutinee (& arms))])
      (coverage-scan-children! build node-id)]
    [_ (coverage-scan-children! build node-id)]))

(define (coverage-scan-children!
  [build : (&mut build CoverageBuild)]
  [node-id : i64]) : unit
  (let
    [children : ast.AstExprList
      (ast.ast-expr-child-ids (ast.ast-node-get node-id))]
    (for [index (iterator.range 0 children.len)]
      (coverage-scan-expr! build (ast.ast-expr-list-get (& children) index 0)))))

(define (coverage-scan-decl!
  [build : (&mut build CoverageBuild)]
  [decl : (& decl ast.AstDecl)]) : unit
  (match decl
    [(or (Def _ _ _ body) (DefFn _ _ _ _ body _) (DefMacro _ _ _ _ body)
         (Test _ body _ _))
      (coverage-scan-expr! build body)]
    [(Unsafe inner) (coverage-scan-decl! build (& (deref inner)))]
    [(ModuleBody _ items) (coverage-scan-decls! build (& (deref items)))]
    [_ unit]))

(define (coverage-scan-decls!
  [build : (&mut build CoverageBuild)]
  [decls : (& decls ast.AstDeclList)]) : unit
  (for [index (iterator.range decls.offset (+ decls.offset decls.len))]
    (coverage-scan-decl! build (& (array-ref decls.slots index)))))

;; Walk one parsed file for its candidate matches.
(define (coverage-scan-walk!
  [build : (&mut build CoverageBuild)]
  [program : (& program ast.AstProgram)]) : unit
  (match program
    [(Program decls-box) (coverage-scan-decls! build (& (deref decls-box)))]))

(define (coverage-scan-build [program : (& program ast.AstProgram)]) : CoverageScan
  (let
    [counts : CoverageBuild (coverage-build-count)]
    (coverage-scan-walk! (&mut counts) program)
    (let
      [build : CoverageBuild (coverage-build-fill (& counts))]
      (coverage-scan-walk! (&mut build) program)
      build.scan)))

;; Collect the candidate matches of one parsed file. Called only when the rule
;; is enabled, before the lint parse's pools are cleared for the check. The
;; walk runs in a scratch arena, so only the compact scan outlives it.
(define (coverage-scan-program [program : (& program ast.AstProgram)]) : CoverageScan
  (with-scratch (coverage-scan-build program)))

;; The candidates' sorted, distinct packed scrutinee start positions.
(define (coverage-positions [scan : (& scan CoverageScan)]) : (__tl_dyn-array
    i64)
  (let
    [sorted : position_vec.Vec
      (position_vec.with-capacity (array-length scan.candidates))]
    [distinct : i64 0]
    (for [index (iterator.range 0 (array-length scan.candidates))]
      (let
        [span : ast.AstSourceSpan (array-ref scan.candidates index).scrutinee]
        (when
          (> span.start-line 0)
          (position_vec.push-ref!
            (&mut sorted)
            (lint_manual_result.manual-result-pack
              span.start-line
              span.start-col)))))
    (position_sort.sort! (&mut sorted))
    (for [index (iterator.range 0 sorted.len)]
      (when
        (or
          (= index 0)
          (!=
            (array-ref sorted.slots index)
            (array-ref sorted.slots (- index 1))))
        (+= distinct 1)))
    (let
      [positions : (__tl_dyn-array i64) (__tl_make-array i64 distinct)]
      [slot : i64 0]
      (for [index (iterator.range 0 sorted.len)]
        (when
          (or
            (= index 0)
            (!=
              (array-ref sorted.slots index)
              (array-ref sorted.slots (- index 1))))
          (set! (array-ref positions slot) (array-ref sorted.slots index))
          (+= slot 1)))
      positions)))

;; Usefulness steps one match may spend; when they run out every remaining
;; arm of that match counts as reachable.
(define coverage-step-budget : i64
  4096)
(define coverage-steps : i64
  0)

(defstruct CoverageRows
  (rows (__tl_dyn-array (__tl_dyn-array i64))))

;; The coverage table with, per enum, the index of the first variant of each
;; spelling, so a pattern resolves its variant without a scan of the enum.
(defstruct CoverageFacts
  (table facts.CompilerSemanticCoverageTable)
  (names (__tl_dyn-array variant_index.Map)))

(define (coverage-facts [table : facts.CompilerSemanticCoverageTable]) : CoverageFacts
  (let
    [names : (__tl_dyn-array variant_index.Map)
      (__tl_make-array variant_index.Map (array-length table.enums))]
    (for [type (iterator.range 0 (array-length table.enums))]
      (let
        [variants (& (array-ref table.enums type).variants)]
        [map : variant_index.Map
          (variant_index.with-capacity (+ 16 (array-length variants)))]
        (for [index (iterator.range 0 (array-length variants))]
          (variant_index.insert-if-absent-ref!
            (&mut map)
            (string.copy (& (array-ref variants index).name))
            index))
        (set! (array-ref names type) map)))
    (CoverageFacts table names)))

;; The variant of enum `type` named by ctor node `node`, or -1 when the node
;; does not name one of its variants.
(define (coverage-variant
  [fact : (& fact CoverageFacts)]
  [type : i64]
  [node : (& node CoverageNode)]) : i64
  (let
    [enum (& (array-ref fact.table.enums type))]
    (when
      (and
        (not (string.eq (& node.qualifier) ""))
        (not (string.eq (& node.qualifier) (& enum.name))))
      (return -1))
    (match (variant_index.get-borrowed
      (& (array-ref fact.names type))
      (& node.name))
      [(LookupFound index)
        (if (=
          (array-length (array-ref enum.variants index).payload)
          node.count)
          index
          -1)]
      [(LookupMissing) -1])))

;; Rows with every top-level or-pattern head expanded into its alternatives.
(define (coverage-expand-heads
  [scan : (& scan CoverageScan)]
  [rows : (& rows (__tl_dyn-array (__tl_dyn-array i64)))]) : (__tl_dyn-array
    (__tl_dyn-array i64))
  (let
    [count : i64 0]
    (for [index (iterator.range 0 (array-length rows))]
      (+=
        count
        (coverage-alternative-count scan (array-ref (array-ref rows index) 0))))
    (let
      [out : (__tl_dyn-array (__tl_dyn-array i64))
        (__tl_make-array (__tl_dyn-array i64) count)]
      [slot : i64 0]
      (for [index (iterator.range 0 (array-length rows))]
        (let
          [row (& (array-ref rows index))]
          (for [alternative
            (iterator.range
              0
              (coverage-alternative-count scan (array-ref row 0)))]
            (set!
              (array-ref out slot)
              (coverage-replace-head
                scan
                row
                (coverage-alternative scan (array-ref row 0) alternative)
                false))
            (+= slot 1))))
      out)))

;; `row` with its head replaced by `head`, or by `head`'s children (`_` for
;; each of `arity` columns when it is the wildcard) when `spread?` holds.
(define (coverage-replace-head
  [scan : (& scan CoverageScan)]
  [row : (& row (__tl_dyn-array i64))]
  [head : i64]
  [spread? : bool]) : (__tl_dyn-array i64)
  (let
    [width : i64
      (if spread?
        (coverage-node scan head).count
        1)]
    [out : (__tl_dyn-array i64)
      (__tl_make-array i64 (+ width (- (array-length row) 1)))]
    (if spread?
      (for [index (iterator.range 0 width)]
        (set! (array-ref out index) (coverage-child scan head index)))
      (set! (array-ref out 0) head))
    (for [index (iterator.range 1 (array-length row))]
      (set! (array-ref out (+ width (- index 1))) (array-ref row index)))
    out))

(define (coverage-wilds-then [arity : i64] [row : (& row (__tl_dyn-array i64))]) : (__tl_dyn-array
    i64)
  (let
    [out : (__tl_dyn-array i64)
      (__tl_make-array i64 (+ arity (- (array-length row) 1)))]
    (for [index (iterator.range 0 arity)]
      (set! (array-ref out index) coverage-wild))
    (for [index (iterator.range 1 (array-length row))]
      (set! (array-ref out (+ arity (- index 1))) (array-ref row index)))
    out))

;; Column types after specializing the first column to a constructor whose
;; payload columns have `payload` types (-1 each when unknown).
(define (coverage-types-then
  [payload : (& payload (__tl_dyn-array i64))]
  [types : (& types (__tl_dyn-array i64))]) : (__tl_dyn-array i64)
  (let
    [arity : i64 (array-length payload)]
    [out : (__tl_dyn-array i64)
      (__tl_make-array i64 (+ arity (- (array-length types) 1)))]
    (for [index (iterator.range 0 arity)]
      (set! (array-ref out index) (array-ref payload index)))
    (for [index (iterator.range 1 (array-length types))]
      (set! (array-ref out (+ arity (- index 1))) (array-ref types index)))
    out))

;; The payload column types of `variant` in typed column `type`, or -1 for
;; each of `arity` payloads in an unknown column.
(define (coverage-payload-types
  [fact : (& fact CoverageFacts)]
  [type : i64]
  [variant : i64]
  [arity : i64]) : (__tl_dyn-array i64)
  (let
    [out : (__tl_dyn-array i64) (__tl_make-array i64 arity)]
    (for [index (iterator.range 0 arity)]
      (set!
        (array-ref out index)
        (if (>= type 0)
          (array-ref
            (array-ref (array-ref fact.table.enums type).variants variant).payload
            index)
          -1)))
    out))

;; Whether ctor node `node` in a column of type `type` is the constructor
;; `name`/`arity`, as -1 (unplaceable), 0 (another) or 1 (the same). Typed
;; columns compare variant indices; an unknown column compares spellings,
;; which all resolve in that one column's enum.
(define (coverage-same-ctor
  [fact : (& fact CoverageFacts)]
  [type : i64]
  [node : (& node CoverageNode)]
  [variant : i64]
  [name : (& name str)]
  [arity : i64]) : i64
  (if (>= type 0)
    (let
      [found : i64 (coverage-variant fact type node)]
      (cond [(< found 0) -1] [(= found variant) 1] [else 0]))
    (cond
      [(not (string.eq (& node.name) name)) 0]
      [(= node.count arity) 1]
      [else -1])))

;; The rows specialized to constructor `variant` (its index in a typed column,
;; else -1) spelled `name` with `arity` payloads, or none plus `false` when a
;; row head cannot be placed. Each row's fate is decided once, then the kept
;; rows fill an array of exactly their number.
(define coverage-row-dropped : i64
  0)
(define coverage-row-wild : i64
  1)
(define coverage-row-spread : i64
  2)

(define (coverage-specialize
  [scan : (& scan CoverageScan)]
  [fact : (& fact CoverageFacts)]
  [rows : (& rows (__tl_dyn-array (__tl_dyn-array i64)))]
  [type : i64]
  [variant : i64]
  [name : (& name str)]
  [arity : i64]
  [placed : (&mut placed bool)]) : (__tl_dyn-array (__tl_dyn-array i64))
  (let
    [fates : (__tl_dyn-array i64) (__tl_make-array i64 (array-length rows))]
    [count : i64 0]
    (for [index (iterator.range 0 (array-length rows))]
      (let
        [head (coverage-node scan (array-ref (array-ref rows index) 0))]
        (cond
          [(= head.kind coverage-wild)
            (set! (array-ref fates index) coverage-row-wild)
            (+= count 1)]
          [(= head.kind coverage-ctor)
            (let
              [same : i64
                (coverage-same-ctor fact type head variant name arity)]
              (cond
                [(< same 0) (set! (deref placed) false)]
                [(= same 1)
                  (set! (array-ref fates index) coverage-row-spread)
                  (+= count 1)]
                [else unit]))]
          ;; An opaque head never covers here: dropping its row can only
          ;; keep the arm reachable.
          [else unit])))
    (let
      [out : (__tl_dyn-array (__tl_dyn-array i64))
        (__tl_make-array (__tl_dyn-array i64) count)]
      [slot : i64 0]
      (for [index (iterator.range 0 (array-length rows))]
        (let
          [row (& (array-ref rows index))]
          [fate : i64 (array-ref fates index)]
          (unless
            (= fate coverage-row-dropped)
            (set!
              (array-ref out slot)
              (if (= fate coverage-row-wild)
                (coverage-wilds-then arity row)
                (coverage-replace-head scan row (array-ref row 0) true)))
            (+= slot 1))))
      out)))

;; The rows of a typed column whose heads all name its variants, grouped once
;; so each variant's specialization reads only its own rows and the `_` rows
;; (`coverage-specialize` would test every row for every variant). `wild`
;; holds the `_` rows; variant `v`'s rows are `rows` from `starts[v]` to
;; `starts[v + 1]`. Both keep the rows' order.
(defstruct CoverageBuckets
  (wild (__tl_dyn-array i64))
  (starts (__tl_dyn-array i64))
  (rows (__tl_dyn-array i64)))

(define (coverage-buckets
  [scan : (& scan CoverageScan)]
  [fact : (& fact CoverageFacts)]
  [rows : (& rows (__tl_dyn-array (__tl_dyn-array i64)))]
  [type : i64]) : CoverageBuckets
  (let
    [count : i64 (array-length (array-ref fact.table.enums type).variants)]
    [variants : (__tl_dyn-array i64) (__tl_make-array i64 (array-length rows))]
    [starts : (__tl_dyn-array i64) (__tl_make-array i64 (+ count 1))]
    [wild-count : i64 0]
    [ctor-count : i64 0]
    (for [index (iterator.range 0 (array-length rows))]
      (let
        [head (coverage-node scan (array-ref (array-ref rows index) 0))]
        (set! (array-ref variants index) -1)
        (cond
          [(= head.kind coverage-wild) (+= wild-count 1)]
          [(= head.kind coverage-ctor)
            (let
              [variant : i64 (coverage-variant fact type head)]
              (set! (array-ref variants index) variant)
              (set!
                (array-ref starts (+ variant 1))
                (+ (array-ref starts (+ variant 1)) 1))
              (+= ctor-count 1))]
          [else unit])))
    (for [variant (iterator.range 0 count)]
      (set!
        (array-ref starts (+ variant 1))
        (+ (array-ref starts (+ variant 1)) (array-ref starts variant))))
    (let
      [wild : (__tl_dyn-array i64) (__tl_make-array i64 wild-count)]
      [grouped : (__tl_dyn-array i64) (__tl_make-array i64 ctor-count)]
      [cursors : (__tl_dyn-array i64) (__tl_make-array i64 count)]
      [wild-slot : i64 0]
      (for [index (iterator.range 0 (array-length rows))]
        (let
          [variant : i64 (array-ref variants index)]
          (cond
            [(>= variant 0)
              (set!
                (array-ref
                  grouped
                  (+ (array-ref starts variant) (array-ref cursors variant)))
                index)
              (set!
                (array-ref cursors variant)
                (+ (array-ref cursors variant) 1))]
            [(=
              (coverage-node scan (array-ref (array-ref rows index) 0)).kind
              coverage-wild)
              (set! (array-ref wild wild-slot) index)
              (+= wild-slot 1)]
            [else unit])))
      (CoverageBuckets wild starts grouped))))

;; The rows specialized to `variant` with `arity` payloads: its own rows
;; spread and the `_` rows widened, in the rows' order.
(define (coverage-specialize-bucket
  [scan : (& scan CoverageScan)]
  [rows : (& rows (__tl_dyn-array (__tl_dyn-array i64)))]
  [buckets : (& buckets CoverageBuckets)]
  [variant : i64]
  [arity : i64]) : (__tl_dyn-array (__tl_dyn-array i64))
  (let
    [own : i64 (array-ref buckets.starts variant)]
    [own-end : i64 (array-ref buckets.starts (+ variant 1))]
    [wild : i64 0]
    [out : (__tl_dyn-array (__tl_dyn-array i64))
      (__tl_make-array
        (__tl_dyn-array i64)
        (+ (- own-end own) (array-length buckets.wild)))]
    (for [slot (iterator.range 0 (array-length out))]
      (if (and
        (< own own-end)
        (or
          (= wild (array-length buckets.wild))
          (< (array-ref buckets.rows own) (array-ref buckets.wild wild))))
        (let
          [row (& (array-ref rows (array-ref buckets.rows own)))]
          (set!
            (array-ref out slot)
            (coverage-replace-head scan row (array-ref row 0) true))
          (+= own 1))
        (begin
          (set!
            (array-ref out slot)
            (coverage-wilds-then
              arity
              (& (array-ref rows (array-ref buckets.wild wild)))))
          (+= wild 1))))
    out))

;; Whether the row heads name every variant of typed column `type`; `placed`
;; turns false when a head names none of them.
(define (coverage-complete?
  [scan : (& scan CoverageScan)]
  [fact : (& fact CoverageFacts)]
  [rows : (& rows (__tl_dyn-array (__tl_dyn-array i64)))]
  [type : i64]
  [placed : (&mut placed bool)]) : bool
  (let
    [count : i64 (array-length (array-ref fact.table.enums type).variants)]
    [seen : (__tl_dyn-array bool) (__tl_make-array bool count)]
    [found : i64 0]
    (for [index (iterator.range 0 (array-length rows))]
      (let
        [head (coverage-node scan (array-ref (array-ref rows index) 0))]
        (when
          (= head.kind coverage-ctor)
          (let
            [variant : i64 (coverage-variant fact type head)]
            (cond
              [(< variant 0) (set! (deref placed) false)]
              [(not (array-ref seen variant))
                (set! (array-ref seen variant) true)
                (+= found 1)]
              [else unit])))))
    (and (> count 0) (= found count))))

;; The default matrix: the tails of the rows whose head is `_`.
(define (coverage-default
  [scan : (& scan CoverageScan)]
  [rows : (& rows (__tl_dyn-array (__tl_dyn-array i64)))]) : (__tl_dyn-array
    (__tl_dyn-array i64))
  (let
    [count : i64 0]
    (for [index (iterator.range 0 (array-length rows))]
      (when (coverage-wild-head? scan (& (array-ref rows index))) (+= count 1)))
    (let
      [out : (__tl_dyn-array (__tl_dyn-array i64))
        (__tl_make-array (__tl_dyn-array i64) count)]
      [slot : i64 0]
      (for [index (iterator.range 0 (array-length rows))]
        (let
          [row (& (array-ref rows index))]
          (when
            (coverage-wild-head? scan row)
            (set! (array-ref out slot) (coverage-wilds-then 0 row))
            (+= slot 1))))
      out)))

(define (coverage-wild-head?
  [scan : (& scan CoverageScan)]
  [row : (& row (__tl_dyn-array i64))]) : bool
  (= (coverage-node scan (array-ref row 0)).kind coverage-wild))

(define (coverage-tail [row : (& row (__tl_dyn-array i64))]) : (__tl_dyn-array
    i64)
  (coverage-wilds-then 0 row))

;; Whether some value matched by pattern vector `q` (column types `types`)
;; matches no row of `rows`. Any pattern this cannot place, and an exhausted
;; budget, answer true: the arm then counts as reachable.
(define (coverage-useful?
  [scan : (& scan CoverageScan)]
  [fact : (& fact CoverageFacts)]
  [rows : (& rows (__tl_dyn-array (__tl_dyn-array i64)))]
  [q : (& q (__tl_dyn-array i64))]
  [types : (& types (__tl_dyn-array i64))]) : bool
  (-= coverage-steps 1)
  (when (< coverage-steps 0) (return true))
  (when (= (array-length q) 0) (return (= (array-length rows) 0)))
  (let
    [head-id : i64 (array-ref q 0)]
    [head (coverage-node scan head-id)]
    [type : i64 (array-ref types 0)]
    [expanded : (__tl_dyn-array (__tl_dyn-array i64))
      (coverage-expand-heads scan rows)]
    [placed : bool true]
    (cond
      [(= head.kind coverage-or)
        (for [index (iterator.range 0 head.count)]
          (when
            (coverage-useful?
              scan
              fact
              rows
              (&
                (coverage-replace-head
                  scan
                  q
                  (coverage-child scan head-id index)
                  false))
              types)
            (return true)))
        false]
      [(= head.kind coverage-ctor)
        (let
          [variant : i64
            (if (>= type 0)
              (coverage-variant fact type head)
              -1)]
          (if (and (>= type 0) (< variant 0))
            true
            (let
              [specialized : (__tl_dyn-array (__tl_dyn-array i64))
                (coverage-specialize
                  scan
                  fact
                  (& expanded)
                  type
                  variant
                  (& head.name)
                  head.count
                  (&mut placed))]
              (or
                (not placed)
                (coverage-useful?
                  scan
                  fact
                  (& specialized)
                  (& (coverage-replace-head scan q head-id true))
                  (&
                    (coverage-types-then
                      (& (coverage-payload-types fact type variant head.count))
                      types)))))))]
      [(= head.kind coverage-opaque)
        (coverage-useful?
          scan
          fact
          (& (coverage-default scan (& expanded)))
          (& (coverage-tail q))
          (& (coverage-tail types)))]
      [(and
          (>= type 0)
          (coverage-complete? scan fact (& expanded) type (&mut placed)))
        (if (not placed)
          true
          (let
            [enum (& (array-ref fact.table.enums type))]
            [buckets : CoverageBuckets
              (coverage-buckets scan fact (& expanded) type)]
            (for [variant (iterator.range 0 (array-length enum.variants))]
              (let
                [payload (& (array-ref enum.variants variant).payload)]
                [arity : i64 (array-length payload)]
                (when
                  (coverage-useful?
                    scan
                    fact
                    (&
                      (coverage-specialize-bucket
                        scan
                        (& expanded)
                        (& buckets)
                        variant
                        arity))
                    (& (coverage-wilds-then arity q))
                    (& (coverage-types-then payload types)))
                  (return true))))
            false))]
      [(not placed) true]
      [else
        (coverage-useful?
          scan
          fact
          (& (coverage-default scan (& expanded)))
          (& (coverage-tail q))
          (& (coverage-tail types)))])))

;; The checker accepts the match without arm `skip`: every variant of the
;; scrutinee's enum still has an arm that is `_` or that variant with only
;; `_` payloads, as its exhaustiveness rule requires. Without this an arm
;; that only a nested enumeration covers would be reported, and removing it
;; would not compile.
(define (coverage-removable?
  [scan : (& scan CoverageScan)]
  [fact : (& fact CoverageFacts)]
  [candidate : (& candidate CoverageCandidate)]
  [root : i64]
  [skip : i64]) : bool
  (let
    [count : i64 (array-length (array-ref fact.table.enums root).variants)]
    [covered : (__tl_dyn-array bool) (__tl_make-array bool count)]
    [found : i64 0]
    (for [arm (iterator.range 0 candidate.arm-count)]
      (unless
        (= arm skip)
        (let
          [arm-root : i64
            (array-ref scan.arms (+ candidate.first-arm arm)).root]
          (for [index
            (iterator.range 0 (coverage-alternative-count scan arm-root))]
            (let
              [id : i64 (coverage-alternative scan arm-root index)]
              [node (coverage-node scan id)]
              (cond
                [(= node.kind coverage-wild) (return true)]
                [(and
                    (= node.kind coverage-ctor)
                    (coverage-wild-payload? scan id))
                  (let
                    [variant : i64 (coverage-variant fact root node)]
                    (when
                      (and (>= variant 0) (not (array-ref covered variant)))
                      (set! (array-ref covered variant) true)
                      (+= found 1)))]
                [else unit]))))))
    (= found count)))

(define (coverage-wild-payload? [scan : (& scan CoverageScan)] [id : i64]) : bool
  (for [index (iterator.range 0 (coverage-node scan id).count)]
    (unless
      (= (coverage-node scan (coverage-child scan id index)).kind coverage-wild)
      (return false)))
  true)

;; Whether target arm `later` of `candidate` is unreachable and removable.
(define (coverage-arm-covered?
  [scan : (& scan CoverageScan)]
  [fact : (& fact CoverageFacts)]
  [candidate : (& candidate CoverageCandidate)]
  [root : i64]
  [later : i64]) : bool
  (let
    [rows : (__tl_dyn-array (__tl_dyn-array i64))
      (__tl_make-array (__tl_dyn-array i64) later)]
    [q : (__tl_dyn-array i64) (__tl_make-array i64 1)]
    [types : (__tl_dyn-array i64) (__tl_make-array i64 1)]
    (for [index (iterator.range 0 later)]
      (let
        [row : (__tl_dyn-array i64) (__tl_make-array i64 1)]
        (set!
          (array-ref row 0)
          (array-ref scan.arms (+ candidate.first-arm index)).root)
        (set! (array-ref rows index) row)))
    (set!
      (array-ref q 0)
      (array-ref scan.arms (+ candidate.first-arm later)).root)
    (set! (array-ref types 0) root)
    (and
      (not (coverage-useful? scan fact (& rows) (& q) (& types)))
      (>= coverage-steps 0)
      (coverage-removable? scan fact candidate root later))))

(define (coverage-finding
  [scan : (& scan CoverageScan)]
  [candidate : (& candidate CoverageCandidate)]
  [later : i64]) : lint_core.LintFinding
  (let
    [span : ast.AstSourceSpan
      (array-ref scan.arms (+ candidate.first-arm later)).span]
    [first-line : i64
      (ast.ast-source-span-start-line
        (array-ref scan.arms candidate.first-arm).span)]
    [last-line : i64
      (ast.ast-source-span-start-line
        (array-ref scan.arms (+ candidate.first-arm (- later 1))).span)]
    (lint_core.lint-finding-new
      ""
      (if (= later 1)
        (str_cat.str-cat
          "covered match arm: arm 1 (line "
          (string.int->string first-line)
          ") already matches every value this arm matches")
        (str_cat.str-cat
          "covered match arm: arms 1 to "
          (string.int->string later)
          " (lines "
          (string.int->string first-line)
          " to "
          (string.int->string last-line)
          ") together already match every value this arm matches"))
      (lint_core.lint-rule-covered-match-arm-id)
      0
      (ast.AstSourceSpan
        span.start-line
        span.start-col
        span.end-line
        span.end-col)
      (lint_core.lint-fix-unproven))))

;; A span's packed start and end, the key both sides of the join agree on.
(define (coverage-key [span : (& span ast.AstSourceSpan)]) : (Tuple i64 i64)
  (tuple
    (lint_manual_result.manual-result-pack span.start-line span.start-col)
    (lint_manual_result.manual-result-pack span.end-line span.end-col)))

;; The coverage table root per scrutinee span of the source `path`, or -1 when
;; the facts recorded for one span disagree about the enum.
(define (coverage-fact-index
  [snapshot : (& snapshot facts.CompilerSemanticFacts)]
  [path : (& str)]) : span_index.Map
  (let
    [count : i64 (facts.compiler-semantic-facts-coverage-count snapshot)]
    [index : span_index.Map (span_index.with-capacity (+ 16 count))]
    (for [slot (iterator.range 0 count)]
      (let
        [fact : facts.CompilerSemanticCoverageFact
          (facts.compiler-semantic-facts-coverage-at snapshot slot)]
        [key : (Tuple i64 i64) (coverage-key (& fact.span))]
        [existing : i64 (span_index.get-value-or (& index) key -2)]
        (cond
          [(not (string.eq (& fact.path) path)) unit]
          [(= existing -2) (span_index.insert-ref! (&mut index) key fact.root)]
          [(!= existing fact.root) (span_index.insert-ref! (&mut index) key -1)]
          [else unit])))
    index))

;; Check every candidate of `scan`, the scan of the source `path`, against the
;; checked snapshot and append a finding for each covered arm. Each arm's
;; search runs in a scratch arena.
(define (coverage-collect
  [snapshot : (& snapshot facts.CompilerSemanticFacts)]
  [path : (& str)]
  [scan : (& scan CoverageScan)]
  [findings : lint_core.LintFindings]) : lint_core.LintFindings
  (if (or
    (= (array-length scan.candidates) 0)
    (= (facts.compiler-semantic-facts-coverage-count snapshot) 0))
    findings
    (let
      [index : span_index.Map (coverage-fact-index snapshot path)]
      [fact : CoverageFacts
        (coverage-facts (facts.compiler-semantic-facts-coverage-table snapshot))]
      [out : lint_core.LintFindings findings]
      (for [candidate-index (iterator.range 0 (array-length scan.candidates))]
        (let
          [candidate (& (array-ref scan.candidates candidate-index))]
          [root : i64
            (span_index.get-value-or
              (& index)
              (coverage-key (& candidate.scrutinee))
              -1)]
          (when
            (and
              (>= root 0)
              (> (array-length (array-ref fact.table.enums root).variants) 0))
            (set! coverage-steps coverage-step-budget)
            (for [later (iterator.range 1 candidate.arm-count)]
              (when
                (and
                  (array-ref scan.arms (+ candidate.first-arm later)).target
                  (with-scratch
                    (coverage-arm-covered? scan (& fact) candidate root later)))
                (set!
                  out
                  (lint_core.lint-findings-add
                    (coverage-finding scan candidate later)
                    out)))))))
      out)))