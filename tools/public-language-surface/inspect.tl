;; Recognition evidence for the checked language inventory. Read the tables the
;; compiler installed and the declarations the parser produced for both targets.
(import compiler_ast_types as ast)
(import compiler_builtin_ids as builtin)
(import compiler_cfg_core as cfg_core)
(import compiler_intern as ci)
(import compiler_load as load)
(import compiler_parse_core as parser)
(import compiler_symbols as symbols)
(import compiler_typecheck_core as tc)
(import compiler_target_cfg_core as target)
(import lex)
(import token)
(import lsp_frame_core as lsp)
(import sym_i64_env as bindings)
(import stdlib.byte_buf)
(import stdlib.env)
(import stdlib.io)
(import stdlib.iterator)
(import stdlib.sort)
(import stdlib.str_cat_runtime as cat)
(import stdlib.string)
(import stdlib.vector)
(import (vector.vector String) as strings)
(import (sort.vec String) as ordered)

(define (record! [facts : (&mut strings.Vec)] [id : i64] [site : (& str)]) : unit
  (when
    (>= id 0)
    (strings.push-ref!
      facts
      (cat.str-cat "surface:" (ci.intern-str id) "\t" (string.copy site)))))

(define (parser-facts!
  [facts : (&mut strings.Vec)]
  [env : bindings.SymI64Env]
  [site : (& str)]) : unit
  (let
    [cursor : bindings.SymI64Env env]
    (while true
      (match (bindings.sym-i64-view cursor)
        [(SymI64ViewNil) (return unit)]
        [(SymI64ViewBind id _ tail)
          (record! facts id site)
          (set! cursor tail)]))))

(define (registry-facts! [facts : (&mut strings.Vec)]) : unit
  (let
    [ids : builtin.CompilerBuiltinIdsState (builtin.state-capture)]
    (for [i (iterator.range 0 (array-length ids.ids))]
      (record! facts (builtin.state-ref (& ids) i) "builtin/fixed"))
    (for [i (iterator.range 0 (array-length ids.ctfe-ids))]
      (record! facts (builtin.state-ctfe-ref (& ids) i) "builtin/ctfe")))
  (parser-facts! facts (parser.compiler-parse-dispatch-env) "parser/dispatch")
  (parser-facts!
    facts
    (parser.compiler-parse-dispatch-decls (bindings.sym-i64-empty) 0)
    "parser/declaration")
  (parser-facts!
    facts
    (parser.compiler-parse-dispatch-exprs (bindings.sym-i64-empty) 0)
    "parser/expression")
  (parser-facts!
    facts
    (parser.compiler-parse-dispatch-types (bindings.sym-i64-empty) 0)
    "parser/type")
  (parser-facts!
    facts
    (parser.compiler-parse-dispatch-patterns (bindings.sym-i64-empty) 0)
    "parser/pattern")
  (parser-facts!
    facts
    (parser.compiler-parse-dispatch-binops (bindings.sym-i64-empty) 0)
    "parser/operator")
  (parser-facts!
    facts
    (parser.compiler-parse-dispatch-unops (bindings.sym-i64-empty) 0)
    "parser/operator"))

;; The lexer returns reused storage. End is the logical boundary for
;; iteration and for every lookahead, even when a shorter scan follows.
(define (token-count [tokens : (& (__tl_dyn-array token.SpannedToken))]) : i64
  (for [i (iterator.range 0 (array-length tokens))]
    (match (token.spanned-token-token-ref (& (array-ref tokens i)))
      [(End) (return i)]
      [_ unit]))
  (io.panic "missing lexer End"))

(define (unsafe-call-facts! [facts : (&mut strings.Vec)] [source : (& str)]) : unit
  ;; The atomic/volatile fallback accepts ordinary spellings which have no
  ;; fixed slot. Feed literal candidates to the same semantic classifier.
  (match (lex.spanned-result source)
    [(Err error) (io.panic (token.source-error-message error))]
    [(Ok tokens)
      (for [i (iterator.range 0 (token-count (& tokens)))]
        (match (token.spanned-token-token-ref (& (array-ref tokens i)))
          [(Str payload)
            (let
              [id : i64 (ci.intern-id-value payload)]
              (when
                (builtin.compiler-builtin-typecheck-syntactic-unsafe-call-id?
                  id)
                (record! facts id "builtin/unsafe-call")))]
          [_ unit]))]))

(define (symbol-id [tokens : (& (__tl_dyn-array token.SpannedToken))] [i : i64]) : i64
  (match (token.spanned-token-token-ref (& (array-ref tokens i)))
    [(Sym id) (ci.intern-id-value id)]
    [_ -1]))

(define (literal-call-facts!
  [facts : (&mut strings.Vec)]
  [dynamic : (&mut strings.Vec)]
  [source : (& str)]
  [callee : String]
  [offset : i64]
  [site : (& str)]
  [only : (& str)]) : unit
  ;; Parser slot reads and literal unsafe-context guards have a fixed
  ;; literal argument. Retain the enclosing function as the recognition site.
  ;; A computed argument records its enclosing function as a dynamic site,
  ;; which needs a reviewed ledger entry. A non-empty `only` restricts the
  ;; scan to one enclosing function.
  (let
    [define-id : i64 (ci.intern "define")]
    [callee-id : i64 (ci.intern callee)]
    [only-id : i64
      (if (string.eq only "")
        -1
        (ci.intern (string.copy only)))]
    [owner : i64 -1]
    [owner-depth : i64 0]
    [depth : i64 0]
    [head? : bool false]
    (match (lex.spanned-result source)
      [(Err error) (io.panic (token.source-error-message error))]
      [(Ok tokens)
        (let
          [count : i64 (token-count (& tokens))]
          (for [i (iterator.range 0 count)]
            (match (token.spanned-token-token-ref (& (array-ref tokens i)))
              [(LParen)
                (+= depth 1)
                (set! head? true)]
              [(RParen)
                (when (= depth owner-depth) (set! owner -1))
                (-= depth 1)
                (set! head? false)]
              [(Sym payload)
                (let
                  [id : i64 (ci.intern-id-value payload)]
                  (when
                    (and head? (< owner 0) (= id define-id) (< (+ i 2) count))
                    (match (token.spanned-token-token-ref
                      (& (array-ref tokens (+ i 1))))
                      [(LParen)
                        (set! owner (symbol-id (& tokens) (+ i 2)))
                        (set! owner-depth depth)]
                      [_ unit]))
                  (when
                    (and
                      head?
                      (>= owner 0)
                      (!= owner callee-id)
                      (or (< only-id 0) (= owner only-id))
                      (= id callee-id)
                      (< (+ i offset) count))
                    (match (token.spanned-token-token-ref
                      (& (array-ref tokens (+ i offset))))
                      [(Str literal)
                        (unless
                          (string.contains-char (ci.intern-id-str literal) ' ')
                          (record!
                            facts
                            (ci.intern-id-value literal)
                            (string.append site (ci.intern-str owner))))]
                      [_
                        (strings.push-ref!
                          dynamic
                          (string.append site (ci.intern-str owner)))]))
                  (set! head? false))]
              [_ (set! head? false)])))])))

(define (call-facts! [facts : (&mut strings.Vec)]) : unit
  ;; The typechecker source and both builtin tables have been interned.
  ;; Ask the compiler which of these candidates it dispatches as calls.
  (for [id (iterator.range 0 (ci.intern-pool-len))]
    (let
      [name : String (ci.intern-str id)]
      (match (tc.tc-slice-view-spelling-kind (& name))
        [(None) unit]
        [_ (record! facts id "typechecker/slice-view")])
      (when
        (>= (tc.tc-cpu-query-spelling-kind id) 0)
        (record! facts id "typechecker/cpu-query"))
      (when
        (>= (tc.tc-process-syscall-spelling-kind id) 0)
        (record! facts id "typechecker/process-entry"))
      (when
        (tc.tc-layout-query-name? name)
        (record! facts id "typechecker/layout-query")))))

(define (completion-facts!
  [facts : (&mut strings.Vec)]
  [labels : String]
  [site : (& str)]) : unit
  (let
    [items (lsp.lsp-split-spaces labels)]
    (for [i (iterator.range 0 (strings.len (& items)))]
      (record! facts (ci.intern (strings.get (& items) i "")) site))))

(define (decl-facts!
  [facts : (&mut strings.Vec)]
  [decl : (& ast.AstDecl)]
  [site : (& str)]) : unit
  (match decl
    [(Unsafe inner)
      (decl-facts! facts (deref inner) (string.append site "/unsafe"))]
    [_
      (match (symbols.compiler-symbol-owner-decl-name-id decl)
        [(Some id) (record! facts id site)]
        [(None) unit])]))

(define (prelude-facts!
  [facts : (&mut strings.Vec)]
  [path : (& str)]
  [platform : target.CompilerTargetCfg]
  [extra : (& strings.Vec)]
  [site : (& str)]) : unit
  (let
    [cfgs : bindings.SymI64Env (bindings.sym-i64-empty)]
    [source : String (byte_buf.to-string (io.read-file (string.copy path)))]
    (for [i (iterator.range 0 (strings.len extra))]
      (set!
        cfgs
        (cfg_core.compiler-cfg-enable cfgs (& (strings.get extra i "")))))
    (match (parser.parse-ast-source-with-cfg
      (& source)
      (target.compiler-target-cfgs platform cfgs))
      [(Err message) (io.panic (cat.str-cat (string.copy site) ": " message))]
      [(Ok (Program boxed))
        (let
          [decls : ast.AstDeclList (deref boxed)]
          (for [i (iterator.range 0 (ast.ast-decl-list-len (& decls)))]
            (decl-facts!
              facts
              (ast.ast-decl-list-ref-borrowed (& decls) i)
              site)))]
      [_ (io.panic "unexpected prelude program shape")])))

(define (prelude-cfg-name! [names : (&mut strings.Vec)] [id : i64]) : unit
  (let
    [name : String (ci.intern-str id)]
    (unless
      (or
        (one-of-names? (& name) "all" "any" "not")
        (target.compiler-target-derived-cfg? (& name))
        (strings.contains? names (string.copy (& name))))
      (strings.push-ref! names name))))

(define (one-of-names?
  [name : (& str)]
  [a : (& str)]
  [b : (& str)]
  [c : (& str)]) : bool
  (or (string.eq name a) (string.eq name b) (string.eq name c)))

(define (prelude-cfg-names! [names : (&mut strings.Vec)] [path : (& str)]) : unit
  ;; Every non-target cfg name the prelude tests, including operands of
  ;; all/any/not, is enabled together in a second parse. Declarations behind
  ;; internal cfgs such as compiler-backtrace are then inventoried.
  (let
    [cfg-id : i64 (ci.intern "cfg")]
    [source : String (byte_buf.to-string (io.read-file (string.copy path)))]
    (match (lex.spanned-result (& source))
      [(Err error) (io.panic (token.source-error-message error))]
      [(Ok tokens)
        (let
          [count : i64 (token-count (& tokens))]
          (for [i (iterator.range 1 (- count 1))]
            (when
              (and
                (= (symbol-id (& tokens) i) cfg-id)
                (match (token.spanned-token-token-ref
                  (& (array-ref tokens (- i 1))))
                  [(LParen) true]
                  [_ false]))
              (match (token.spanned-token-token-ref
                (& (array-ref tokens (+ i 1))))
                [(Sym payload)
                  (prelude-cfg-name! names (ci.intern-id-value payload))]
                [(LParen)
                  (let
                    [j : i64 (+ i 2)]
                    [depth : i64 1]
                    (while (and (> depth 0) (< j count))
                      (match (token.spanned-token-token-ref
                        (& (array-ref tokens j)))
                        [(LParen) (+= depth 1)]
                        [(RParen) (-= depth 1)]
                        [(Sym payload)
                          (prelude-cfg-name! names (ci.intern-id-value payload))]
                        [_
                          (io.panic
                            (cat.str-cat
                              (string.copy path)
                              ": unsupported prelude cfg expression"))])
                      (+= j 1)))]
                [_
                  (io.panic
                    (cat.str-cat
                      (string.copy path)
                      ": unsupported prelude cfg expression"))]))))])))

(define (prelude-target-facts!
  [facts : (&mut strings.Vec)]
  [path : String]
  [platform : target.CompilerTargetCfg]
  [extra : (& strings.Vec)]) : unit
  ;; Declarations visible only when the non-target cfgs are enabled carry a
  ;; `+cfg` site. Declarations of the default parse keep the plain site.
  (let
    [site : String
      (cat.str-cat
        (string.copy (& path))
        "/"
        (target.compiler-target-name platform))]
    [plain : strings.Vec (strings.new)]
    [none : strings.Vec (strings.new)]
    [enabled : strings.Vec (strings.new)]
    (prelude-facts! (&mut plain) (& path) platform (& none) (& site))
    (prelude-facts!
      (&mut enabled)
      (& path)
      platform
      extra
      (& (cat.str-cat (string.copy (& site)) "+cfg")))
    (for [i (iterator.range 0 (strings.len (& plain)))]
      (strings.push-ref! facts (strings.get (& plain) i "")))
    (for [i (iterator.range 0 (strings.len (& enabled)))]
      (let
        [fact : String (strings.get (& enabled) i "")]
        [declared? : bool false]
        (for [j (iterator.range 0 (strings.len (& plain)))]
          (when
            (string.eq
              (fact-key (& fact))
              (fact-key (& (strings.get (& plain) j ""))))
            (set! declared? true)))
        (unless declared? (strings.push-ref! facts fact))))))

(define (fact-key [fact : (& str)]) : String
  (string.substring fact 0 (string.index-of-byte fact 0 9)))

(define (print-row [key : (& str)] [sites : (& str)]) : unit
  (let
    [name : String (string.substring key 8 (- (string.string-length key) 8))]
    [id : i64 (ci.intern name)]
    (io.println
      "{}\t{}\t{}\t{}"
      (string.copy key)
      (string.copy sites)
      (if (builtin.compiler-builtin-typecheck-syntactic-unsafe-call-id? id)
        "unsafe-call"
        "-")
      (if (builtin.compiler-builtin-private-intrinsic-id? id)
        "private-fallback"
        "-"))))

(define (check-scan-order!) : unit
  (let
    [facts : strings.Vec (strings.new)]
    [dynamic : strings.Vec (strings.new)]
    [long : String
      "(define (owner) (begin (slot xyz 0 \"atomic-load\"))) (define (later) (slot xyz 0 \"atomic-load\")) (define (computed) (slot xyz 0 name))"]
    ;; Same prefix through the callee, with the old argument beyond End.
    [short : String "(define (owner) (begin (slot"]
    (for [pass (iterator.range 0 2)]
      (literal-call-facts!
        (&mut facts)
        (&mut dynamic)
        (& long)
        "slot"
        3
        "fixture/"
        "")
      (unsafe-call-facts! (&mut facts) (& long))
      (unless
        (= (strings.len (& facts)) (* (+ pass 1) 4))
        (io.panic "missing fixture recognition"))
      (unless
        (= (strings.len (& dynamic)) (+ pass 1))
        (io.panic "missing dynamic fixture recognition"))
      (literal-call-facts!
        (&mut facts)
        (&mut dynamic)
        (& short)
        "slot"
        3
        "fixture/"
        "")
      (unsafe-call-facts! (&mut facts) (& short))
      (unless
        (and
          (= (strings.len (& facts)) (* (+ pass 1) 4))
          (= (strings.len (& dynamic)) (+ pass 1)))
        (io.panic "recognition beyond lexer End")))
    (literal-call-facts!
      (&mut facts)
      (&mut dynamic)
      (& long)
      "slot"
      3
      "fixture/"
      "later")
    (unless
      (and (= (strings.len (& facts)) 9) (= (strings.len (& dynamic)) 2))
      (io.panic "owner filter recognized another function"))))

(define (covering-site? [facts : (& strings.Vec)] [prefix : (& str)]) : bool
  (for [i (iterator.range 0 (strings.len facts))]
    (let
      [fact : String (strings.get facts i "")]
      [site : String
        (string.substring
          fact
          (+ (string.index-of-byte fact 0 9) 1)
          (- (string.string-length fact) (+ (string.index-of-byte fact 0 9) 1)))]
      (when
        (or
          (string.eq site prefix)
          (string.is-string-prefix-at
            (& site)
            (cat.str-cat (string.copy prefix) "/")
            0))
        (return true))))
  false)

(define (without-cr [line : String]) : String
  (let
    [n : i64 (string.string-length line)]
    (if (and (> n 0) (= (string.string-ref line (- n 1)) '\r'))
      (string.substring line 0 (- n 1))
      line)))

(define (check-dynamic-sites!
  [dynamic : (&mut strings.Vec)]
  [facts : (& strings.Vec)]
  [path : String]) : unit
  ;; Computed recognition arguments cannot be inventoried by spelling. Each
  ;; enclosing function needs a reviewed entry naming the covering sites.
  (let
    [lines
      (env.path-split-with-separator-vec
        (& (byte_buf.to-string (io.read-file (string.copy (& path)))))
        "\n")]
    [reviewed : strings.Vec (strings.new)]
    (unless
      (string.eq
        (without-cr (strings.get (& lines) 0 ""))
        "site\tcovered_by\treason")
      (io.panic (cat.str-cat path ": invalid header")))
    (for [i (iterator.range 1 (strings.len (& lines)))]
      (let
        [line : String (without-cr (strings.get (& lines) i ""))]
        (unless
          (string.eq line "")
          (let
            [cells (env.path-split-with-separator-vec (& line) "\t")]
            [covered : String (strings.get (& cells) 1 "")]
            [prefixes (env.path-split-with-separator-vec (& covered) ",")]
            (unless
              (string.eq covered "-")
              (for [j (iterator.range 0 (strings.len (& prefixes)))]
                (let
                  [prefix : String (strings.get (& prefixes) j "")]
                  (unless
                    (covering-site? facts (& prefix))
                    (io.panic
                      (cat.str-cat
                        "unknown covering site "
                        prefix
                        " for "
                        (strings.get (& cells) 0 "")
                        " in "
                        path))))))
            (strings.push-ref! (&mut reviewed) (fact-key (& line)))))))
    (for [i (iterator.range 0 (strings.len dynamic))]
      (let
        [site : String (strings.get dynamic i "")]
        (unless
          (strings.contains? (& reviewed) (string.copy (& site)))
          (io.panic
            (cat.str-cat
              "unreviewed dynamic recognition site "
              site
              " in "
              path)))))
    (for [i (iterator.range 0 (strings.len (& reviewed)))]
      (let
        [site : String (strings.get (& reviewed) i "")]
        (unless
          (strings.contains? dynamic (string.copy (& site)))
          (io.panic
            (cat.str-cat "stale dynamic recognition site " site " in " path)))))))

(define (main) : i64
  (ci.intern-reset!)
  (builtin.compiler-builtin-initialize-for-parse!)
  (when
    (and (= (io.arg-count) 2) (string.eq (io.arg 1) "--check-scan-order"))
    (check-scan-order!)
    (return 0))
  (let
    [facts : strings.Vec (strings.new)]
    [dynamic : strings.Vec (strings.new)]
    [key : String ""]
    [sites : String ""]
    [previous : String ""]
    (registry-facts! (&mut facts))
    (unsafe-call-facts!
      (&mut facts)
      (& (byte_buf.to-string (io.read-file "src/compiler_builtin_ids.tl"))))
    (literal-call-facts!
      (&mut facts)
      (&mut dynamic)
      (& (byte_buf.to-string (io.read-file "src/compiler_typecheck_core.tl")))
      "tc-require-unsafe"
      3
      "typechecker/unsafe-context/"
      "")
    (literal-call-facts!
      (&mut facts)
      (&mut dynamic)
      (& (byte_buf.to-string (io.read-file "src/compiler_parse_core.tl")))
      "cbi.compiler-builtin-ctfe"
      1
      "parser/slot/"
      "")
    (let
      [ctfe : String (byte_buf.to-string (io.read-file "src/compiler_ctfe.tl"))]
      ;; CTFE builds macro-expansion AST names outside the builtin tables.
      (literal-call-facts!
        (&mut facts)
        (&mut dynamic)
        (& ctfe)
        "ctfe-materialize-generated-name-id"
        1
        "ctfe/generated/"
        "")
      (literal-call-facts!
        (&mut facts)
        (&mut dynamic)
        (& ctfe)
        "ci.intern-generated-canonical-name"
        1
        "ctfe/generated/"
        ""))
    (literal-call-facts!
      (&mut facts)
      (&mut dynamic)
      (& (byte_buf.to-string (io.read-file "src/lsp_frame_core.tl")))
      "string.eq"
      2
      "lsp/hover/"
      "lsp-builtin-hover")
    (ordered.sort! (&mut dynamic) sort.string-less?)
    (call-facts! (&mut facts))
    (completion-facts! (&mut facts) (lsp.lsp-completion-keywords) "lsp/keyword")
    (completion-facts! (&mut facts) (lsp.lsp-completion-builtins) "lsp/builtin")
    (completion-facts! (&mut facts) (lsp.lsp-completion-types) "lsp/type")
    (let
      [core : String
        (string.copy (& load.compiler-load-core-macro-prelude-path))]
      [runtime : String
        (string.copy (& load.compiler-load-runtime-prelude-path))]
      [extra : strings.Vec (strings.new)]
      (prelude-cfg-names! (&mut extra) (& core))
      (prelude-cfg-names! (&mut extra) (& runtime))
      (ordered.sort! (&mut extra) sort.string-less?)
      (for [i (iterator.range 0 2)]
        (let
          [platform : target.CompilerTargetCfg
            (if (= i 0)
              Linux
              Windows)]
          (prelude-target-facts!
            (&mut facts)
            (string.copy (& core))
            platform
            (& extra))
          (prelude-target-facts!
            (&mut facts)
            (string.copy (& runtime))
            platform
            (& extra)))))
    (ordered.sort! (&mut facts) sort.string-less?)
    (check-dynamic-sites!
      (&mut dynamic)
      (& facts)
      (if (and (= (io.arg-count) 3) (string.eq (io.arg 1) "--dynamic-sites"))
        (io.arg 2)
        "tools/public-language-surface/dynamic-sites.tsv"))
    (for [i (iterator.range 0 (strings.len (& facts)))]
      (let
        [fact : String (strings.get (& facts) i "")]
        (unless
          (string.eq previous fact)
          (let
            [tab : i64 (string.index-of-byte fact 0 9)]
            [next-key : String (string.substring fact 0 tab)]
            [site : String
              (string.substring
                fact
                (+ tab 1)
                (- (string.string-length fact) (+ tab 1)))]
            (unless
              (string.eq key next-key)
              (unless (string.eq key "") (print-row (& key) (& sites)))
              (set! key next-key)
              (set! sites ""))
            (set!
              sites
              (if (string.eq sites "")
                (string.copy (& site))
                (cat.str-cat sites "," site)))
            (set! previous fact)))))
    (print-row (& key) (& sites)))
  0)