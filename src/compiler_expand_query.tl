;; compiler_expand_query.tl - The macro-expansion inspection query shared by
;; `typelisp expand` and LSP `tl/expandMacro` (#7067).
;;
;; One query checks a source exactly as `typelisp check` does, then reads the
;; checked program: every expression macro invocation leaves a
;; `MacroExpansion produced provenance name` node viewed at its call site,
;; whose provenance records the invoking and defining source paths. The query
;; selects the innermost invocation in the checked source that covers a
;; position, reports the ordered frames from the outermost invocation to it,
;; and renders its checked expansion as source text. It reuses the production
;; expansion pipeline and never evaluates a transformer of its own.
(import stdlib.iterator)
(import stdlib.io)
(import stdlib.string)
(import stdlib.text_buf)
(import stdlib.byte_buf_core as byte_buf)
(import stdlib.str_cat_runtime as str_cat)
(import stdlib.vector)
(import (vector.vector String) as svec)
(import stdlib.set)
(import (set.set String) as sset)
(import stdlib.hashmap)
(import (hashmap.hashmap String i64) as smap)
(import sym_i64_env)
(import token)
(import read as reader)
(import compiler_ast_types as ast)
(import compiler_intern as ci)
(import compiler_intern_state as cis)
(import compiler_diagnostic as cdiag)
(import compiler_load as cload)
(import compiler_parse_core as parse_core)
(import compiler_check_core as check_core)
(import compiler_typecheck_core as tc)
(import compiler_typecheck_api as tc_api)
(import compiler_comptime_diagnostics_core as comptime_diagnostics)
(import format_rules)
(import doc_expand)
(import compiler_semantic_index as semantic)

;: One macro invocation on the path to the selected one: the macro's name, the
;: source path that defines it, the path the invocation is written in and its
;: span there (1-based, exclusive end), its nesting depth (1 for an invocation
;: no other invocation encloses), and the route that ran its transformer:
;: "native-tlci", "source-ctfe", or "unknown" when more native macros ran than
;: the route journal holds. The route never changes the expansion.
(defstruct CompilerExpandFrame
  (macro-name String)
  (module-path String)
  (call-path String)
  (route String)
  (start-line i64)
  (start-col i64)
  (end-line i64)
  (end-col i64)
  (depth i64))

;: Frames from the outermost invocation to the selected, innermost one, seven
;: words each: macro name id, provenance id, the span's four coordinates and
;: the depth.
(defstruct CompilerExpandFrames
  (slots (__tl_dyn-array i64))
  (len i64))

(define compiler-expand-frame-words : i64
  7)

;: `Expanded` carries the frames, the rendered expansion, and whether the
;: rendering stopped at the byte limit. Diagnostics of a source that does not
;: fully check travel with the answer: an expansion that fails to typecheck is
;: exactly the one worth inspecting.
(defenum CompilerExpandQueryResult
  (:must-use)
  (Expanded CompilerExpandFrames String bool cdiag.CompilerDiagnosticList)
  (NotFound cdiag.CompilerDiagnosticList)
  (Failed cdiag.CompilerDiagnosticList))

;; The default bound on rendered expansion text.
(define compiler-expand-default-max-bytes : i64
  65536)

;; --- packed rows -----------------------------------------------------------
;; Frames and argument segments are rows of i64 words packed in one growable
;; array; these two helpers are its only storage code.
;; The first `words` words of `slots` in a fresh array of `capacity` words.
(define (compiler-expand-rows-copy
  [slots : (& slots (__tl_dyn-array i64))]
  [words : i64]
  [capacity : i64])
  (:cold) : (__tl_dyn-array i64)
  (let
    [copy : (__tl_dyn-array i64) (__tl_make-array i64 capacity)]
    (for [index (iterator.range 0 words)]
      (set! (array-ref copy index) (array-ref slots index)))
    copy))

;; Whether a row of `width` words fits after the first `used` of `slots`;
;; when not, the rows move to `compiler-expand-rows-copy` with twice the room.
(define (compiler-expand-rows-fit?
  [slots : (& slots (__tl_dyn-array i64))]
  [used : i64]
  [width : i64])
  (:cold) : bool
  (<= (+ used width) (array-length slots)))

(define (compiler-expand-frames-new)
  (:cold) : CompilerExpandFrames
  (CompilerExpandFrames
    (__tl_make-array i64 (* 4 compiler-expand-frame-words))
    0))

(define (compiler-expand-frames-push!
  [frames : (&mut frames CompilerExpandFrames)]
  [name-id : i64]
  [provenance : i64]
  [span : ast.AstSourceSpan]
  [depth : i64])
  (:cold) : unit
  (let
    [base : i64 (* frames.len compiler-expand-frame-words)]
    (unless
      (compiler-expand-rows-fit?
        (& frames.slots)
        base
        compiler-expand-frame-words)
      (set!
        frames.slots
        (compiler-expand-rows-copy
          (& frames.slots)
          base
          (* 2 (+ base compiler-expand-frame-words)))))
    (set! (array-ref frames.slots base) name-id)
    (set! (array-ref frames.slots (+ base 1)) provenance)
    (set! (array-ref frames.slots (+ base 2)) (cast span.start-line : i64))
    (set! (array-ref frames.slots (+ base 3)) (cast span.start-col : i64))
    (set! (array-ref frames.slots (+ base 4)) (cast span.end-line : i64))
    (set! (array-ref frames.slots (+ base 5)) (+ (cast span.end-col : i64) 1))
    (set! (array-ref frames.slots (+ base 6)) depth)
    (set! frames.len (+ frames.len 1))))

(define (compiler-expand-frames-copy [frames : (& frames CompilerExpandFrames)])
  (:cold) : CompilerExpandFrames
  (let
    [words : i64 (* frames.len compiler-expand-frame-words)]
    (CompilerExpandFrames
      (compiler-expand-rows-copy (& frames.slots) words (+ words 1))
      frames.len)))

;: Frame `index`, 0 being the outermost.
(define (compiler-expand-frame-ref
  [frames : (& frames CompilerExpandFrames)]
  [index : i64])
  (:cold) : CompilerExpandFrame
  (let
    [base : i64 (* index compiler-expand-frame-words)]
    [name-id : i64 (array-ref frames.slots base)]
    [provenance : i64 (array-ref frames.slots (+ base 1))]
    [origin-path-id : i64 (tc.macro-expansion-origin-path-id provenance)]
    [call-path-id : i64 (tc.macro-expansion-invocation-path-id provenance)]
    (CompilerExpandFrame
      (ci.intern-str name-id)
      (if (< origin-path-id 0)
        ""
        (ci.intern-str origin-path-id))
      (if (< call-path-id 0)
        ""
        (ci.intern-str call-path-id))
      (cond
        [(comptime_diagnostics.compiler-comptime-route-native?
            name-id
            call-path-id
            (ast.AstSourceSpan
              (cast (array-ref frames.slots (+ base 2)) : i32)
              (cast (array-ref frames.slots (+ base 3)) : i32)
              (cast (array-ref frames.slots (+ base 4)) : i32)
              (cast (- (array-ref frames.slots (+ base 5)) 1) : i32)))
          "native-tlci"]
        [comptime_diagnostics.compiler-comptime-journal-truncated? "unknown"]
        [else "source-ctfe"])
      (array-ref frames.slots (+ base 2))
      (array-ref frames.slots (+ base 3))
      (array-ref frames.slots (+ base 4))
      (array-ref frames.slots (+ base 5))
      (array-ref frames.slots (+ base 6)))))

;; AST spans include their final byte; reported frame ends are exclusive.
(define (compiler-expand-span-covers?
  [span : ast.AstSourceSpan]
  [line : i64]
  [col : i64])
  (:cold) : bool
  (let
    [start-line : i64 (cast span.start-line : i64)]
    [start-col : i64 (cast span.start-col : i64)]
    [end-line : i64 (cast span.end-line : i64)]
    [end-col : i64 (cast span.end-col : i64)]
    (and
      (or (> line start-line) (and (= line start-line) (>= col start-col)))
      (or (< line end-line) (and (= line end-line) (<= col end-col))))))

;; --- finding the invocation ------------------------------------------------
;: The declarations macro invocations of the inspected source generated, in
;: program order: each one's kind, name ("" for the declarations of a
;: `MacroDecls` import) and, when the request asks for types, its resolved
;: type in source syntax ("" otherwise), and in `frames` its invocation chain
;: from the call in the inspected source followed by the invocations inside
;: the generated code, a depth-1 frame starting each declaration. `truncated`
;: is set when frames past `compiler-expand-list-limit` or the depth bound are
;: left out.
(defstruct CompilerExpandDecls
  (frames CompilerExpandFrames)
  (kinds svec.Vec)
  (names svec.Vec)
  (types svec.Vec)
  (truncated bool))

;; `list?` collects every call-site invocation of the inspected source, to
;; `max-depth` levels and `compiler-expand-list-limit` entries, instead of
;; selecting the one at the position. `declarations?` collects the generated
;; declarations into `decls` instead of walking expressions, with their types
;; resolved when `types?` is set.
(defstruct CompilerExpandWalk
  (expr-bases i64)
  (path-id i64)
  (line i64)
  (col i64)
  (frames CompilerExpandFrames)
  (best CompilerExpandFrames)
  (best-produced i64)
  (list? bool)
  (max-depth i64)
  (listed CompilerExpandFrames)
  (list-truncated bool)
  (declarations? bool)
  (decls CompilerExpandDecls)
  (types? bool))

;; The most invocations a listing reports.
(define compiler-expand-list-limit : i64
  4096)

;; Walk expression `id`. A call-site `MacroExpansion` node of the
;; inspected source that covers the position pushes a frame for its subtree;
;; the deepest one seen is the selection. Argument syntax a macro splices back
;; keeps its own invocations, so a covering nested invocation is found inside
;; the produced expression. A listing stops once it is known to be truncated
;; at the entry limit.
(define (compiler-expand-walk!
  [walk : (&mut walk CompilerExpandWalk)]
  [id : i64])
  (:cold) : unit
  (when
    (and walk.list-truncated (>= walk.listed.len compiler-expand-list-limit))
    (return unit))
  (let
    [expr : ast.AstExpr (ast.ast-expr-segment-bases-get walk.expr-bases id)]
    [pushed? : bool false]
    (match (& expr)
      [(MacroExpansion produced provenance name-id)
        (match (compiler-expand-own-view walk.expr-bases id)
          [(Some span)
            (when
              (and
                (>= name-id 0)
                (=
                  (tc.macro-expansion-invocation-path-id provenance)
                  walk.path-id)
                (or
                  walk.list?
                  (compiler-expand-span-covers? span walk.line walk.col)))
              (compiler-expand-frames-push!
                (&mut walk.frames)
                name-id
                provenance
                span
                (+ walk.frames.len 1))
              (set! pushed? true)
              (cond
                [(not walk.list?)
                  (when
                    (> walk.frames.len walk.best.len)
                    (set!
                      walk.best
                      (compiler-expand-frames-copy (& walk.frames)))
                    (set! walk.best-produced produced))]
                [(or
                    (> walk.frames.len walk.max-depth)
                    (>= walk.listed.len compiler-expand-list-limit))
                  (set! walk.list-truncated true)]
                [else
                  (compiler-expand-frames-push!
                    (&mut walk.listed)
                    name-id
                    provenance
                    span
                    walk.frames.len)]))]
          [(No) unit])]
      [_ unit])
    (let
      [children : ast.AstExprList (ast.ast-expr-child-ids expr)]
      [index : i64 0]
      (while (< index (ast.ast-expr-list-len (& children)))
        (compiler-expand-walk!
          walk
          (ast.ast-expr-list-get (& children) index -1))
        (set! index (+ index 1))))
    (when pushed? (set! walk.frames.len (- walk.frames.len 1)))))

;; Push the invocations inside expression `id` of a generated declaration,
;; wherever they are written, `depth` being the depth of the next one. The
;; listing stops, marked truncated, at the depth bound or once it holds
;; `compiler-expand-list-limit` frames.
(define (compiler-expand-decl-chain!
  [walk : (&mut walk CompilerExpandWalk)]
  [id : i64]
  [depth : i64])
  (:cold) : unit
  (let
    [expr : ast.AstExpr (ast.ast-expr-segment-bases-get walk.expr-bases id)]
    [inner-depth : i64 depth]
    (match (& expr)
      [(MacroExpansion _ provenance macro-id)
        (match (compiler-expand-own-view walk.expr-bases id)
          [(Some span)
            (when
              (>= macro-id 0)
              (when
                (or
                  (> depth walk.max-depth)
                  (>= walk.decls.frames.len compiler-expand-list-limit))
                (set! walk.decls.truncated true)
                (return unit))
              (compiler-expand-frames-push!
                (&mut walk.decls.frames)
                macro-id
                provenance
                span
                depth)
              (set! inner-depth (+ depth 1)))]
          [(No) unit])]
      [_ unit])
    (let
      [children : ast.AstExprList (ast.ast-expr-child-ids expr)]
      (for [index (iterator.range 0 (ast.ast-expr-list-len (& children)))]
        (compiler-expand-decl-chain!
          walk
          (ast.ast-expr-list-get (& children) index -1)
          inner-depth)))))

;; Whether the invocation of macro `macro-id` at `span` with `provenance`
;; belongs to the inspected source and covers the position (any position when
;; `walk.line` is negative).
(define (compiler-expand-decl-selected?
  [walk : (& walk CompilerExpandWalk)]
  [macro-id : i64]
  [provenance : i64]
  [span : ast.AstSourceSpan])
  (:cold) : bool
  (and
    (>= macro-id 0)
    (= (tc.macro-expansion-invocation-path-id provenance) walk.path-id)
    (or (< walk.line 0) (compiler-expand-span-covers? span walk.line walk.col))))

;; Whether generated declaration `decl` is one a declarations walk records.
(define (compiler-expand-decl-listed?
  [walk : (& walk CompilerExpandWalk)]
  [decl : ast.AstDecl])
  (:cold) : bool
  (compiler-expand-decl-body-listed?
    walk
    (match (& decl)
      [(or (Def _ _ _ body) (DefFn _ _ _ _ body _) (DefMacro _ _ _ _ body)
           (Test _ body _ _))
        body]
      [_ -1])))

;; Whether a generated declaration with body `body` is one a declarations
;; walk records.
(define (compiler-expand-decl-body-listed?
  [walk : (& walk CompilerExpandWalk)]
  [body : i64])
  (:cold) : bool
  (and
    (>= body 0)
    (match (ast.ast-expr-segment-bases-get walk.expr-bases body)
      [(MacroExpansion _ provenance macro-id)
        (match (compiler-expand-own-view walk.expr-bases body)
          [(Some span)
            (compiler-expand-decl-selected? walk macro-id provenance span)]
          [(No) false])]
      [_ false])))

;; Record a generated declaration whose `MacroExpansion` frame is `wrapper`,
;; when the frame belongs to the inspected source and covers the position
;; (any position when `walk.line` is negative), with the invocations nested
;; inside it.
(define (compiler-expand-decl-push!
  [walk : (&mut walk CompilerExpandWalk)]
  [names : doc_expand.DocExpandContext]
  [wrapper : i64]
  [span : ast.AstSourceSpan]
  [kind : String]
  [name-id : i64]
  [type-text : String])
  (:cold) : unit
  (let
    [expr : ast.AstExpr
      (ast.ast-expr-segment-bases-get walk.expr-bases wrapper)]
    (match (& expr)
      [(MacroExpansion produced provenance macro-id)
        (when
          (compiler-expand-decl-selected? walk macro-id provenance span)
          (when
            (>= walk.decls.frames.len compiler-expand-list-limit)
            (set! walk.decls.truncated true)
            (return unit))
          (compiler-expand-frames-push!
            (&mut walk.decls.frames)
            macro-id
            provenance
            span
            1)
          (compiler-expand-decl-chain! walk produced 2)
          (svec.push-ref! (&mut walk.decls.kinds) kind)
          (svec.push-ref! (&mut walk.decls.types) type-text)
          (svec.push-ref!
            (&mut walk.decls.names)
            (if (< name-id 0)
              ""
              (doc_expand.doc-expand-name-text names name-id))))]
      [_ unit])))

;; A generated declaration's body is a `MacroExpansion` whose own source view
;; is the invocation.
(define (compiler-expand-decl-body!
  [walk : (&mut walk CompilerExpandWalk)]
  [names : doc_expand.DocExpandContext]
  [body : i64]
  [kind : String]
  [name-id : i64]
  [type-text : String])
  (:cold) : unit
  (match (compiler-expand-own-view walk.expr-bases body)
    [(Some span)
      (compiler-expand-decl-push! walk names body span kind name-id type-text)]
    [(No) unit]))

;; A generated struct or enum `name-id` has no body to carry its frames: the
;; route journal holds an expression framed as its body would be. The first
;; one the walk selects is recorded.
(define (compiler-expand-decl-aggregate!
  [walk : (&mut walk CompilerExpandWalk)]
  [names : doc_expand.DocExpandContext]
  [name-id : i64]
  [kind : String])
  (:cold) : unit
  (for [row
    (iterator.range 0 comptime_diagnostics.compiler-comptime-journal-row-count)]
    (let
      [body : i64 (comptime_diagnostics.compiler-comptime-journal-word row 2)]
      (when
        (and
          (=
            (comptime_diagnostics.compiler-comptime-journal-word row 0)
            comptime_diagnostics.compiler-comptime-journal-generated-kind)
          (=
            (comptime_diagnostics.compiler-comptime-journal-word row 1)
            name-id)
          (compiler-expand-decl-body-listed? walk body))
        (compiler-expand-decl-body! walk names body kind name-id "")
        (return unit)))))

;; The resolved type of `decl`, when a macro generated it, as `typelisp doc`
;; and the language server render it; "" otherwise.
(define (compiler-expand-decl-type
  [ctx : tc.TcContext]
  [env : tc.TcTypeEnv]
  [decl : ast.AstDecl])
  (:cold) : String
  (let
    [generated? : bool
      (match (ast.ast-decl-generated-meta (& decl))
        [(No) false]
        [_ true])]
    [kind : semantic.CompilerSemanticSymbolKind
      (match (& decl)
        [(Def _ _ _ _) semantic.Value]
        [(DefMacro _ _ _ _ _) semantic.Macro]
        [_ semantic.Function])]
    [name-id : i64
      (match (& decl)
        [(or (Def _ name _ _) (DefFn _ name _ _ _ _) (DefMacro _ name _ _ _))
          name]
        [_ -1])]
    (if (and generated? (>= name-id 0))
      (semantic.decl-type ctx env decl kind name-id "")
      "")))

;; Walk declaration `decl`: its body's invocations, or in a declarations walk
;; the declaration itself when a macro generated it.
(define (compiler-expand-walk-decl!
  [walk : (&mut walk CompilerExpandWalk)]
  [names : doc_expand.DocExpandContext]
  [ctx : tc.TcContext]
  [env : tc.TcTypeEnv]
  [decl : ast.AstDecl]
  [type-text : String])
  (:cold) : unit
  (let
    [generated? : bool
      (and
        walk.declarations?
        (match (ast.ast-decl-generated-meta (& decl))
          [(No) false]
          [_ true]))]
    (match decl
      [(Unsafe inner)
        (compiler-expand-walk-decl! walk names ctx env (deref inner) type-text)]
      [(ModuleBody _ inner)
        (compiler-expand-walk-decls! walk names ctx env (& (deref inner)))]
      [(Import _ (Spec (MacroDecls call _) _ _ _ span))
        (when
          walk.declarations?
          (compiler-expand-decl-push!
            walk
            names
            call
            (deref span)
            "declarations"
            -1
            ""))]
      [(Def _ name _ body)
        (cond
          [generated?
            (compiler-expand-decl-body! walk names body "define" name type-text)]
          [(not walk.declarations?) (compiler-expand-walk! walk body)]
          [else unit])]
      [(DefFn _ name _ _ body _)
        (cond
          [generated?
            (compiler-expand-decl-body!
              walk
              names
              body
              "function"
              name
              type-text)]
          [(not walk.declarations?) (compiler-expand-walk! walk body)]
          [else unit])]
      [(DefMacro _ name _ _ body)
        (when
          generated?
          (compiler-expand-decl-body! walk names body "macro" name type-text))]
      [(or (DefStruct _ name _ _ _) (DefStructLifetimes _ name _ _ _ _))
        (when
          generated?
          (compiler-expand-decl-aggregate! walk names name "struct"))]
      [(or (DefEnum _ name _ _) (DefEnumLifetimes _ name _ _ _))
        (when
          generated?
          (compiler-expand-decl-aggregate! walk names name "enum"))]
      [(Test name body _ _)
        (cond
          [generated?
            (compiler-expand-decl-body! walk names body "test" name type-text)]
          [(not walk.declarations?) (compiler-expand-walk! walk body)]
          [else unit])]
      [_ unit])))

;; `ctx` and `env` are the checked session, resolving types for `walk.types?`
;; of the generated declarations the walk records, and no others.
(define (compiler-expand-walk-decls!
  [walk : (&mut walk CompilerExpandWalk)]
  [names : doc_expand.DocExpandContext]
  [ctx : tc.TcContext]
  [env : tc.TcTypeEnv]
  [decls : (& decls ast.AstDeclList)])
  (:cold) : unit
  (for [index (iterator.range 0 (ast.ast-decl-list-len decls))]
    (compiler-expand-walk-decl!
      walk
      names
      ctx
      env
      (ast.ast-decl-list-get decls index (ast.ast-decl-fallback))
      (if (and
        walk.types?
        (compiler-expand-decl-listed?
          walk
          (ast.ast-decl-list-get decls index (ast.ast-decl-fallback))))
        (compiler-expand-decl-type
          ctx
          env
          (ast.ast-decl-list-get decls index (ast.ast-decl-fallback)))
        ""))))

;; --- rendering -------------------------------------------------------------
;: Byte ranges of the rendered expansion that are argument syntax written at
;: the call site, with that syntax's span in the inspected source: six words
;: each, the start and exclusive end offsets and the span's four coordinates
;: (1-based, exclusive end). Every other byte is generated by the macro.
(defstruct CompilerExpandSegments
  (slots (__tl_dyn-array i64))
  (len i64))

(define compiler-expand-segment-words : i64
  6)

(define (compiler-expand-segments-push!
  [segments : (&mut segments CompilerExpandSegments)]
  [start : i64]
  [end : i64]
  [span : token.SourceSpan])
  (:cold) : unit
  (let
    [base : i64 (* segments.len compiler-expand-segment-words)]
    (unless
      (compiler-expand-rows-fit?
        (& segments.slots)
        base
        compiler-expand-segment-words)
      (set!
        segments.slots
        (compiler-expand-rows-copy
          (& segments.slots)
          base
          (* 2 (+ base compiler-expand-segment-words)))))
    (set! (array-ref segments.slots base) start)
    (set! (array-ref segments.slots (+ base 1)) end)
    (set! (array-ref segments.slots (+ base 2)) span.start-line)
    (set! (array-ref segments.slots (+ base 3)) span.start-col)
    (set! (array-ref segments.slots (+ base 4)) span.end-line)
    (set! (array-ref segments.slots (+ base 5)) (+ span.end-col 1))
    (set! segments.len (+ segments.len 1))))

;: Word `word` of segment `index`.
(define (compiler-expand-segment-word
  [segments : (& segments CompilerExpandSegments)]
  [index : i64]
  [word : i64])
  (:cold) : i64
  (array-ref segments.slots (+ (* index compiler-expand-segment-words) word)))

;; A set key for a span's four coordinates.
(define (compiler-expand-span-key
  [start-line : i64]
  [start-col : i64]
  [end-line : i64]
  [end-col : i64])
  (:cold) : String
  (str_cat.str-cat
    (string.int->string start-line)
    ":"
    (string.int->string start-col)
    ":"
    (string.int->string end-line)
    ":"
    (string.int->string end-col)))

;; Record the call-site syntax under expression `id`. The typechecker wraps
;; every operand it splices into a template in a caller-origin marker
;; (`MacroExpansion` with a negative macro name) whose provenance names the
;; file the operand was written in, so a marker of the inspected source
;; (`path-id`) inside the invocation's span `call` is argument syntax.
;; Template nodes carry spans of the macro's own source, which can fall
;; numerically anywhere, so spans alone cannot tell the two apart. The marker's
;; span becomes a row of `out.markers`; the rendered operand carries the
;; innermost span of the marker's wrapper chain, so every span on that chain
;; keys the row in `out.arguments`. Nothing below a marker needs walking.
(define (compiler-expand-collect-arguments!
  [out : (&mut out CompilerExpandText)]
  [bases : i64]
  [path-id : i64]
  [call : ast.AstSourceSpan]
  [id : i64])
  (:cold) : unit
  (let
    [expr : ast.AstExpr (ast.ast-expr-segment-bases-get bases id)]
    (match (& expr)
      [(MacroExpansion _ provenance name-id)
        (match (compiler-expand-own-view bases id)
          [(Some span)
            (when
              (and
                (< name-id 0)
                (= (tc.macro-expansion-origin-path-id provenance) path-id)
                (compiler-expand-span-covers?
                  call
                  (cast span.start-line : i64)
                  (cast span.start-col : i64))
                (compiler-expand-span-covers?
                  call
                  (cast span.end-line : i64)
                  (cast span.end-col : i64)))
              (compiler-expand-frames-push! (&mut out.markers) -1 -1 span 0)
              (compiler-expand-argument-chain!
                out
                bases
                id
                (- out.markers.len 1))
              (return unit))]
          [(No) unit])]
      [_ unit])
    (let
      [children : ast.AstExprList (ast.ast-expr-child-ids expr)]
      (for [index (iterator.range 0 (ast.ast-expr-list-len (& children)))]
        (compiler-expand-collect-arguments!
          out
          bases
          path-id
          call
          (ast.ast-expr-list-get (& children) index -1))))))

;; Key marker row `row` by every span on the wrapper chain from `id`.
(define (compiler-expand-argument-chain!
  [out : (&mut out CompilerExpandText)]
  [bases : i64]
  [id : i64]
  [row : i64])
  (:cold) : unit
  (when
    (= bases (ast.ast-node-pool-active-expr-segment-bases))
    (match (ast.ast-expr-own-span id)
      [(Some located)
        (compiler-expand-argument-key! out located row)
        (match (ast.ast-expr-view-span id)
          [(Some view)
            (when
              (not (ast.ast-source-span-eq? view located))
              (compiler-expand-argument-key! out view row))]
          [(No) unit])]
      [(No) unit]))
  (match (ast.ast-expr-segment-bases-get bases id)
    [(MacroExpansion inner _ _)
      (compiler-expand-argument-chain! out bases inner row)]
    [_ unit]))

(define (compiler-expand-argument-key!
  [out : (&mut out CompilerExpandText)]
  [span : ast.AstSourceSpan]
  [row : i64])
  (:cold) : unit
  (smap.insert-ref!
    (&mut out.arguments)
    (compiler-expand-span-key
      (cast span.start-line : i64)
      (cast span.start-col : i64)
      (cast span.end-line : i64)
      (cast span.end-col : i64))
    row))

;; The source view the node at ID holds of its own, read from the installed
;; pool that BASES names.
(define (compiler-expand-own-view [bases : i64] [id : i64])
  (:cold) : ast.AstMaybeSourceSpan
  (if (and
    (= bases (ast.ast-node-pool-active-expr-segment-bases))
    (match (ast.ast-expr-own-span id)
      [(Some _) true]
      [(No) false]))
    (ast.ast-expr-view-span id)
    (ast.AstMaybeSourceSpan.No)))

;; The rendering state: the text, its byte budget, the list nesting depth and
;; its bound, and with `provenance?` the argument syntax (marker spans and
;; the rendered spans that key them), the open argument's marker row, the
;; argument segments, and the macro-introduced names seen, with kinds.
(defstruct CompilerExpandText
  (buf text_buf.TextBuf)
  (remaining i64)
  (truncated bool)
  (limit i64)
  (depth i64)
  (max-depth i64)
  (depth-truncated bool)
  (provenance? bool)
  (markers CompilerExpandFrames)
  (arguments smap.Map)
  (in-argument bool)
  (argument-row i64)
  (segments CompilerExpandSegments)
  (names-seen sset.Set)
  (generated-names svec.Vec)
  (generated-kinds svec.Vec))

(define (compiler-expand-text-new
  [max-bytes : i64]
  [max-depth : i64]
  [provenance? : bool])
  (:cold) : CompilerExpandText
  (CompilerExpandText
    (text_buf.empty)
    max-bytes
    false
    max-bytes
    0
    max-depth
    false
    provenance?
    (compiler-expand-frames-new)
    (smap.new)
    false
    -1
    (CompilerExpandSegments (__tl_make-array i64 0) 0)
    (sset.new)
    (svec.new)
    (svec.new)))

(define (compiler-expand-text-append!
  [out : (&mut out CompilerExpandText)]
  [chunk : String])
  (:cold) : unit
  (unless
    out.truncated
    (if (> (string.string-length (& chunk)) out.remaining)
      (set! out.truncated true)
      (begin
        (set! out.remaining (- out.remaining (string.string-length (& chunk))))
        (set!
          out.buf
          (text_buf.append (replace! out.buf (text_buf.empty)) chunk))))))

(define (compiler-expand-string-literal [text : String])
  (:cold) : String
  (let
    [buf : text_buf.TextBuf (text_buf.append (text_buf.empty) "\"")]
    [index : i64 0]
    [count : i64 (string.string-length (& text))]
    (while (< index count)
      (let
        [c : char (string.char-at (& text) index)]
        (set!
          buf
          (cond
            [(= c '"') (text_buf.append buf "\\\"")]
            [(= c '\\') (text_buf.append buf "\\\\")]
            [(= c '\n') (text_buf.append buf "\\n")]
            [(= c '\t') (text_buf.append buf "\\t")]
            [(= c '\r') (text_buf.append buf "\\r")]
            [else (text_buf.append buf (string.substring (& text) index 1))])))
      (set! index (+ index 1)))
    (text_buf.render (text_buf.append buf "\""))))

(define (compiler-expand-char-literal [c : char])
  (:cold) : String
  (cond
    [(= c '\n') "'\\n'"]
    [(= c '\t') "'\\t'"]
    [(= c '\r') "'\\r'"]
    [(= c '\0') "'\\0'"]
    [(= c '\\') "'\\\\'"]
    [(= c '\'') "'\\''"]
    [else
      (let
        [buf : byte_buf.ByteBufBuilder
          (byte_buf.byte-buf-builder-with-capacity 3)]
        (byte_buf.byte-buf-builder-push (&mut buf) (cast 39 : u8))
        (byte_buf.byte-buf-builder-push (&mut buf) (cast c : u8))
        (byte_buf.byte-buf-builder-push (&mut buf) (cast 39 : u8))
        (byte_buf.byte-buf-builder-to-string (& buf)))]))

(define (compiler-expand-sexpr-items!
  [out : (&mut out CompilerExpandText)]
  [names : doc_expand.DocExpandContext]
  [session : cis.InternStructuralSessionHandle]
  [items : (& program (Slice reader.SpannedSexpr))]
  [open : String]
  [close : String])
  (:cold) : unit
  (if (>= out.depth out.max-depth)
    (begin
      (compiler-expand-text-append! out "...")
      (set! out.depth-truncated true))
    (begin
      (compiler-expand-text-append! out open)
      (+= out.depth 1)
      (compiler-expand-sexpr-each! out names session items false)
      (-= out.depth 1)
      (compiler-expand-text-append! out close))))

(define (compiler-expand-sexpr-each!
  [out : (&mut out CompilerExpandText)]
  [names : doc_expand.DocExpandContext]
  [session : cis.InternStructuralSessionHandle]
  [items : (& program (Slice reader.SpannedSexpr))]
  [separate? : bool])
  (:cold) : unit
  (match items
    [(slice) unit]
    [(slice item & rest)
      (unless
        out.truncated
        (when separate? (compiler-expand-text-append! out " "))
        (compiler-expand-sexpr! out names session item)
        (compiler-expand-sexpr-each! out names session rest true))]))

;; Open an argument segment at the outermost node of argument syntax: its
;; start offset, or -1.
(define (compiler-expand-segment-open!
  [out : (&mut out CompilerExpandText)]
  [span : (& span token.SourceSpan)])
  (:cold) : i64
  (when (or out.in-argument (= out.markers.len 0)) (return -1))
  (let
    [row : i64
      (smap.get-value-or
        (& out.arguments)
        (compiler-expand-span-key
          span.start-line
          span.start-col
          span.end-line
          span.end-col)
        -1)]
    (if (< row 0)
      -1
      (begin
        (set! out.in-argument true)
        (set! out.argument-row row)
        (- out.limit out.remaining)))))

;; Close the segment opened at `start` with its marker's source span.
(define (compiler-expand-segment-close!
  [out : (&mut out CompilerExpandText)]
  [start : i64])
  (:cold) : unit
  (when
    (>= start 0)
    (set! out.in-argument false)
    (unless
      out.truncated
      (let
        [base : i64 (* out.argument-row compiler-expand-frame-words)]
        [slots : (& out (__tl_dyn-array i64)) (& out.markers.slots)]
        (compiler-expand-segments-push!
          (&mut out.segments)
          start
          (- out.limit out.remaining)
          (token.SourceSpan
            (array-ref slots (+ base 2))
            (array-ref slots (+ base 3))
            (array-ref slots (+ base 4))
            (- (array-ref slots (+ base 5)) 1)))))))

;; How the expansion came by name `name-id`: "template" for a name written in
;; the macro's template, "hygienic-local" for a binder hygiene renamed,
;; "macro-module-global" for a global of the macro's module, or "" for a name
;; written at the call site.
(define (compiler-expand-generated-name-kind
  [session : cis.InternStructuralSessionHandle]
  [name-id : i64])
  (:cold) : String
  (cond
    [(tc.macro-hygiene-global-id? session name-id) "macro-module-global"]
    [(tc.tc-structural-local-name-id? session name-id) "hygienic-local"]
    [(cis.intern-structural-session-template-source-id? session name-id)
      "template"]
    [else ""]))

;; Record the rendered name `name-id` once when the macro introduced it. It
;; shares the rendering's budget: a name past the byte bound is not seen.
(define (compiler-expand-generated-name!
  [out : (&mut out CompilerExpandText)]
  [names : doc_expand.DocExpandContext]
  [session : cis.InternStructuralSessionHandle]
  [name-id : i64])
  (:cold) : unit
  (let
    [kind : String (compiler-expand-generated-name-kind session name-id)]
    (unless
      (or out.truncated (string.eq (& kind) ""))
      (let
        [text : String
          (doc_expand.doc-expand-name-text
            names
            (tc.macro-output-source-identity-id-at session name-id "expr-var"))]
        [key : String
          (str_cat.str-cat (string.copy (& kind)) " " (string.copy (& text)))]
        (unless
          (sset.contains-borrowed? (& out.names-seen) (& key))
          (sset.insert-ref! (&mut out.names-seen) key)
          (svec.push-ref! (&mut out.generated-names) text)
          (svec.push-ref! (&mut out.generated-kinds) kind))))))

;; Write `s` in reader syntax: the text reads back as the same form. Names
;; resolve through the checked session, so hygiene-renamed and structural names
;; render as `typelisp doc` renders them.
(define (compiler-expand-sexpr!
  [out : (&mut out CompilerExpandText)]
  [names : doc_expand.DocExpandContext]
  [session : cis.InternStructuralSessionHandle]
  [s : reader.SpannedSexpr])
  (:cold) : unit
  (match (reader.spanned-sexpr-view s)
    [(Int n text span)
      (let
        [start : i64 (compiler-expand-segment-open! out (& span))]
        (compiler-expand-text-append!
          out
          (if (> (string.string-length (& text)) 0)
            text
            (string.int->string n)))
        (compiler-expand-segment-close! out start))]
    [(Sym name span)
      (let
        [start : i64 (compiler-expand-segment-open! out (& span))]
        [name-id : i64 (ci.intern-syntax-id-value name)]
        (compiler-expand-text-append!
          out
          (doc_expand.doc-expand-name-text names name-id))
        (when
          out.provenance?
          (compiler-expand-generated-name! out names session name-id))
        (compiler-expand-segment-close! out start))]
    [(List items span)
      (let
        [start : i64 (compiler-expand-segment-open! out (& span))]
        (compiler-expand-sexpr-items! out names session items "(" ")")
        (compiler-expand-segment-close! out start))]
    [(BracketList items span)
      (let
        [start : i64 (compiler-expand-segment-open! out (& span))]
        (compiler-expand-sexpr-items! out names session items "[" "]")
        (compiler-expand-segment-close! out start))]
    [(Str text-id span)
      (let
        [start : i64 (compiler-expand-segment-open! out (& span))]
        (compiler-expand-text-append!
          out
          (compiler-expand-string-literal (ci.intern-id-str text-id)))
        (compiler-expand-segment-close! out start))]
    [(Char c span)
      (let
        [start : i64 (compiler-expand-segment-open! out (& span))]
        (compiler-expand-text-append! out (compiler-expand-char-literal c))
        (compiler-expand-segment-close! out start))]
    [(Float text span)
      (let
        [start : i64 (compiler-expand-segment-open! out (& span))]
        (compiler-expand-text-append! out text)
        (compiler-expand-segment-close! out start))]))

;; Offsets of the non-whitespace bytes of `text`. The formatter changes only
;; whitespace, so equal sequences map the one-line rendering onto its layout.
(define (compiler-expand-ink [text : (& text str)])
  (:cold) : (__tl_dyn-array i64)
  (let
    [count : i64 (string.string-length text)]
    [ink : (__tl_dyn-array i64) (__tl_make-array i64 count)]
    [len : i64 0]
    (for [index (iterator.range 0 count)]
      (let
        [c : char (string.char-at text index)]
        (unless
          (or (= c ' ') (= c '\n') (= c '\t') (= c '\r'))
          (set! (array-ref ink len) index)
          (+= len 1))))
    (let
      [out : (__tl_dyn-array i64) (__tl_make-array i64 len)]
      (for [index (iterator.range 0 len)]
        (set! (array-ref out index) (array-ref ink index)))
      out)))

;; The index in `ink` of the byte at `offset`.
(define (compiler-expand-ink-index
  [ink : (& ink (__tl_dyn-array i64))]
  [offset : i64])
  (:cold) : i64
  (let
    [low : i64 0]
    [high : i64 (array-length ink)]
    (while (< low high)
      (let
        [mid : i64 (/ (+ low high) 2)]
        (if (< (array-ref ink mid) offset)
          (set! low (+ mid 1))
          (set! high mid))))
    low))

;; `segments` re-based from `flat` onto `laid`, or false when the two texts
;; differ in more than whitespace.
(define (compiler-expand-segments-relayout!
  [segments : (&mut segments CompilerExpandSegments)]
  [flat : (& flat str)]
  [laid : (& laid str)])
  (:cold) : bool
  (let
    [from : (__tl_dyn-array i64) (compiler-expand-ink flat)]
    [to : (__tl_dyn-array i64) (compiler-expand-ink laid)]
    (when (!= (array-length from) (array-length to)) (return false))
    (for [index (iterator.range 0 (array-length from))]
      (when
        (!=
          (string.char-at flat (array-ref from index))
          (string.char-at laid (array-ref to index)))
        (return false)))
    (for [index (iterator.range 0 segments.len)]
      (let
        [base : i64 (* index compiler-expand-segment-words)]
        [first : i64
          (compiler-expand-ink-index (& from) (array-ref segments.slots base))]
        [last : i64
          (compiler-expand-ink-index
            (& from)
            (- (array-ref segments.slots (+ base 1)) 1))]
        (set! (array-ref segments.slots base) (array-ref to first))
        (set! (array-ref segments.slots (+ base 1)) (+ (array-ref to last) 1))))
    true))

;; Names as the checked session spells them, for rendering and declarations.
(define (compiler-expand-names [ctx : (& ctx tc.TcContext)])
  (:cold) : doc_expand.DocExpandContext
  (doc_expand.DocExpandContext
    (tc.tc-context-expr-bases (deref ctx))
    (ast.ast-node-pool-context-type-segment-bases (tc.tc-context-pools-ref ctx))
    (tc.tc-context-source-names (deref ctx))))

;; The expansion `produced` as source text no longer than `max-bytes`, its
;; lists nested at most `max-depth` deep. The formatter's layout is used only
;; when it fits too: its line breaks and indentation make it longer than the
;; one-line rendering, which is kept otherwise. With `provenance?`, argument
;; segments index the text returned and the generated names are collected;
;; without it, neither is computed.
(define (compiler-expand-render
  [ctx : tc.TcContext]
  [path-id : i64]
  [produced : i64]
  [frame : CompilerExpandFrame]
  [request : (& request CompilerExpandRequest)])
  (:cold) : CompilerExpandText
  (let
    [owner : tc.MacroSexprOwner
      (tc.macro-sexpr-owner
        (tc.tc-context-expr-bases ctx)
        (tc.tc-context-structural-session ctx))]
    [names : doc_expand.DocExpandContext (compiler-expand-names (& ctx))]
    [max-bytes : i64 request.max-bytes]
    [out : CompilerExpandText
      (compiler-expand-text-new max-bytes request.max-depth request.provenance?)]
    (when
      request.provenance?
      (compiler-expand-collect-arguments!
        (&mut out)
        (tc.tc-context-expr-bases ctx)
        path-id
        (ast.AstSourceSpan
          (cast frame.start-line : i32)
          (cast frame.start-col : i32)
          (cast frame.end-line : i32)
          (cast (- frame.end-col 1) : i32))
        produced))
    (match (tc.macro-child-to-spanned-sexpr
      (& owner)
      produced
      (token.SourceSpan
        frame.start-line
        frame.start-col
        frame.end-line
        (- frame.end-col 1))
      (ast.ast-expr-segment-bases-get (tc.tc-context-expr-bases ctx) produced))
      [(Ok sexpr)
        (compiler-expand-sexpr!
          (&mut out)
          names
          (cis.intern-structural-session-handle-from-source-names
            (tc.tc-context-source-names ctx))
          sexpr)
        (if out.truncated
          out
          (let
            [flat : String
              (text_buf.render (text_buf.clone-text-buf (& out.buf)))]
            (match (format_rules.format-rules-render-source-width-result
              (string.copy (& flat))
              80)
              [(Ok formatted)
                (let
                  [length : i64 (string.string-length (& formatted))]
                  (when
                    (and
                      (<= length max-bytes)
                      (or
                        (not out.provenance?)
                        (compiler-expand-segments-relayout!
                          (&mut out.segments)
                          (& flat)
                          (& formatted))))
                    (set! out.buf (text_buf.append (text_buf.empty) formatted))
                    (set! out.remaining (- max-bytes length)))
                  out)]
              [(Err _) out])))]
      [(Err diag)
        (compiler-expand-text-append!
          (&mut out)
          (str_cat.str-cat
            "; expansion cannot be rendered: "
            (cdiag.compiler-diagnostic-message (deref diag))))
        out])))

;; --- the query -------------------------------------------------------------
;: What to answer: the invocation at `line`:`col`, every invocation of the
;: source, or the declarations its invocations generated (those covering
;: `line`:`col`, or all when `line` is negative).
(defenum CompilerExpandMode
  (SelectAt)
  (ListAll)
  (GeneratedDeclarations))

;: `provenance?` asks a selection for its argument segments and generated
;: names; `types?` asks generated declarations for their resolved types.
(defstruct CompilerExpandRequest
  (mode CompilerExpandMode)
  (line i64)
  (col i64)
  (max-bytes i64)
  (max-depth i64)
  (provenance? bool)
  (types? bool))

;; The default bound on rendered list nesting and listed invocation depth.
(define compiler-expand-default-max-depth : i64
  256)

;: The selected invocation: its frames, the rendered expansion, whether the
;: rendering stopped at the byte or depth bound, its argument segments, and
;: the names the macro introduced with their kinds.
(defstruct CompilerExpandSelection
  (frames CompilerExpandFrames)
  (text String)
  (truncated bool)
  (depth-truncated bool)
  (segments CompilerExpandSegments)
  (generated-names svec.Vec)
  (generated-kinds svec.Vec))

;: The answer to a request. Diagnostics of a source that does not fully check
;: travel with it.
(defenum CompilerExpandReport
  (:must-use)
  (Selection CompilerExpandSelection cdiag.CompilerDiagnosticList)
  (Invocations CompilerExpandFrames bool cdiag.CompilerDiagnosticList)
  (Declarations CompilerExpandDecls cdiag.CompilerDiagnosticList)
  (NoInvocation cdiag.CompilerDiagnosticList)
  (QueryFailed cdiag.CompilerDiagnosticList))

(define (compiler-expand-answer
  [ctx : tc.TcContext]
  [env : tc.TcTypeEnv]
  [path : String]
  [request : (& request CompilerExpandRequest)]
  [diagnostics : cdiag.CompilerDiagnosticList])
  (:cold) : CompilerExpandReport
  (let
    [list? : bool
      (match (& request.mode)
        [(ListAll) true]
        [_ false])]
    [declarations? : bool
      (match (& request.mode)
        [(GeneratedDeclarations) true]
        [_ false])]
    [path-id : i64 (ci.intern path)]
    [walk : CompilerExpandWalk
      (CompilerExpandWalk
        (tc.tc-context-expr-bases ctx)
        path-id
        request.line
        request.col
        (compiler-expand-frames-new)
        (compiler-expand-frames-new)
        -1
        list?
        request.max-depth
        (compiler-expand-frames-new)
        false
        declarations?
        (CompilerExpandDecls
          (compiler-expand-frames-new)
          (svec.new)
          (svec.new)
          (svec.new)
          false)
        request.types?)]
    (compiler-expand-walk-decls!
      (&mut walk)
      (compiler-expand-names (& ctx))
      ctx
      env
      (&
        (match (tc.tc-context-program ctx)
          [(Program decls-box) (deref decls-box)])))
    (cond
      [declarations? (Declarations walk.decls diagnostics)]
      [list? (Invocations walk.listed walk.list-truncated diagnostics)]
      [(= walk.best.len 0) (NoInvocation diagnostics)]
      [else
        (let
          [rendered : CompilerExpandText
            (compiler-expand-render
              ctx
              path-id
              walk.best-produced
              (compiler-expand-frame-ref (& walk.best) (- walk.best.len 1))
              request)]
          (Selection
            (CompilerExpandSelection
              walk.best
              (text_buf.render rendered.buf)
              rendered.truncated
              rendered.depth-truncated
              rendered.segments
              rendered.generated-names
              rendered.generated-kinds)
            diagnostics))])))

(define (compiler-expand-loaded
  [path : String]
  [prelude-decls : ast.AstDeclList]
  [prelude-paths : ast.AstDeclPathList]
  [loaded : cload.ResultCompilerLoadWithPaths]
  [stdlib-roots : svec.Vec]
  [cfgs : sym_i64_env.SymI64Env]
  [request : (& request CompilerExpandRequest)])
  (:cold) : CompilerExpandReport
  (match loaded
    [(Ok entry-decls entry-paths entry-modules _)
      (match (tc_api.typecheck-compiler-program-with-paths-checked-cache
        (ast.ast-program
          (cload.compiler-load-decl-list-append (& prelude-decls) entry-decls))
        (cload.compiler-load-decl-path-list-append
          (& prelude-paths)
          (& (ast.ast-decl-path-list-with-modules entry-paths entry-modules)))
        stdlib-roots
        (& (cload.compiler-load-dirname (& path)))
        cfgs
        "typecheck-prefix-expand")
        [(Ok _ ctx env _)
          (compiler-expand-answer
            ctx
            env
            path
            request
            (cdiag.compiler-diagnostic-list-empty))]
        [(Partial diagnostics ctx env _)
          (compiler-expand-answer ctx env path request (deref diagnostics))]
        [(Err diagnostics) (QueryFailed (deref diagnostics))])]
    [(Err diag)
      (QueryFailed (cdiag.compiler-diagnostic-list-single (deref diag)))]))

;: Check `source` (read from `path`) with the core macro prelude and answer
;: `request` over the checked program.
(define (compiler-expand-source-query
  [path : String]
  [source : String]
  [stdlib-roots : svec.Vec]
  [cfgs : sym_i64_env.SymI64Env]
  [request : CompilerExpandRequest])
  (:cold) : CompilerExpandReport
  (check_core.compiler-check-reset-pools!)
  (comptime_diagnostics.compiler-comptime-route-journal-begin!)
  (let
    [report : CompilerExpandReport
      (match (cload.compiler-load-core-macro-prelude-with-roots-cfg
        (sym_i64_env.sym-i64-empty)
        (& stdlib-roots)
        cfgs)
        [(Ok prelude-decls prelude-paths prelude-modules prelude-seen)
          (match (parse_core.parse-ast-source-recovery-diagnostic-with-cfg
            (string.copy (& path))
            (& source)
            cfgs)
            [(Fatal diagnostics) (QueryFailed (deref diagnostics))]
            [(Parsed program diagnostics)
              (if (>
                (cdiag.compiler-diagnostic-list-count (deref diagnostics))
                0)
                (QueryFailed (deref diagnostics))
                (let
                  [loaded : cload.ResultCompilerLoadWithPaths
                    (cload.compiler-load-program-with-paths-and-roots-expect-cfg
                      (& path)
                      program
                      prelude-seen
                      (& stdlib-roots)
                      No
                      cfgs
                      (cload.compiler-load-parse-identity
                        (& path)
                        (&
                          (cload.compiler-load-canonical-module-id-from-path
                            (& path)))
                        No))]
                  (compiler-expand-loaded
                    path
                    prelude-decls
                    (ast.ast-decl-path-list-with-modules
                      prelude-paths
                      prelude-modules)
                    loaded
                    stdlib-roots
                    cfgs
                    (& request))))])]
        [(Err diag)
          (QueryFailed (cdiag.compiler-diagnostic-list-single (deref diag)))])]
    (comptime_diagnostics.compiler-comptime-route-journal-end!)
    report))

;: Answer `request` for package source `path` as `typelisp check` checks the
;: package: its entry `entry-path` loaded against the open dependencies `deps`,
;: core macro prelude included.
(define (compiler-expand-package-query
  [path : String]
  [entry-path : (& entry-path str)]
  [stdlib-roots : svec.Vec]
  [manifest-dir : (& manifest-dir str)]
  [deps : (& deps cload.CompilerPkgDeps)]
  [emit-entry : bool]
  [cfgs : sym_i64_env.SymI64Env]
  [request : CompilerExpandRequest])
  (:cold) : CompilerExpandReport
  (comptime_diagnostics.compiler-comptime-route-journal-begin!)
  (let
    [report : CompilerExpandReport
      (compiler-expand-loaded
        path
        (ast.ast-decl-list-new)
        (ast.ast-decl-path-list-new)
        (cload.compiler-load-package-file-with-runtime-cfg
          entry-path
          (& stdlib-roots)
          manifest-dir
          deps
          emit-entry
          cfgs)
        stdlib-roots
        cfgs
        (& request))]
    (comptime_diagnostics.compiler-comptime-route-journal-end!)
    report))

;: The invocation at 1-based `line`:`col`, in the shape the language
;: server's `tl/expandMacro` reads: no depth bound, and no segments or
;: generated names. This wrapper goes away when `lsp_frame_core` calls
;: `compiler-expand-source-query` directly.
(define (compiler-expand-source-at
  [path : String]
  [source : String]
  [stdlib-roots : svec.Vec]
  [cfgs : sym_i64_env.SymI64Env]
  [line : i64]
  [col : i64]
  [max-bytes : i64])
  (:cold) : CompilerExpandQueryResult
  (match (compiler-expand-source-query
    path
    source
    stdlib-roots
    cfgs
    (CompilerExpandRequest
      SelectAt
      line
      col
      max-bytes
      9223372036854775807
      false
      false))
    [(Selection selection diagnostics)
      (Expanded selection.frames selection.text selection.truncated diagnostics)]
    [(NoInvocation diagnostics) (NotFound diagnostics)]
    [(QueryFailed diagnostics) (Failed diagnostics)]
    [(Invocations _ _ diagnostics) (Failed diagnostics)]
    [(Declarations _ diagnostics) (Failed diagnostics)]))

;; A route is the route of one invocation: the same macro invoked at another
;; span, or at the same span of another file, ran in source CTFE.
(test
  expand-route-is-per-invocation
  (let
    [name-id : i64 (ci.intern "expand-route-test/m")]
    [path-a : i64 (ci.intern "a.tl")]
    [path-b : i64 (ci.intern "b.tl")]
    [span-a : ast.AstSourceSpan (ast.AstSourceSpan 3 5 3 9)]
    [span-b : ast.AstSourceSpan (ast.AstSourceSpan 4 5 4 9)]
    [frames : CompilerExpandFrames (compiler-expand-frames-new)]
    (comptime_diagnostics.compiler-comptime-route-journal-begin!)
    (comptime_diagnostics.compiler-comptime-route-note-native!
      "expand-route-test/m"
      path-a
      span-a)
    (compiler-expand-frames-push!
      (&mut frames)
      name-id
      (tc.macro-expansion-provenance-id path-a -1)
      span-a
      1)
    (compiler-expand-frames-push!
      (&mut frames)
      name-id
      (tc.macro-expansion-provenance-id path-a -1)
      span-b
      1)
    (compiler-expand-frames-push!
      (&mut frames)
      name-id
      (tc.macro-expansion-provenance-id path-b -1)
      span-a
      1)
    (let
      [routes : String
        (str_cat.str-cat
          (compiler-expand-frame-ref (& frames) 0).route
          (compiler-expand-frame-ref (& frames) 1).route
          (compiler-expand-frame-ref (& frames) 2).route)]
      (comptime_diagnostics.compiler-comptime-route-journal-end!)
      (unless
        (string.eq (& routes) "native-tlcisource-ctfesource-ctfe")
        (io.panic
          "expand reports a macro's native route for another invocation")))))