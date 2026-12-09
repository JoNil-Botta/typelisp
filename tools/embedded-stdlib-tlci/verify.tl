;; Exercise the embedded bytes through the production loader and registration
;; entry. The exact count is pinned by the current 42-module source manifest so
;; additions/removals require regenerating and reviewing the catalog together.
;; The native check dispatches the one source-compiled entry with a real
;; operand through the compiler-owned host table and asserts the committed
;; result matches the interpreted builders' AST shape. Refs #5212.
(import compiler_embedded_stdlib_tlci)
(import compiler_embedded_stdlib_tlci_payload as compressed_payload)
(import tlci_core)
(import tlci_loader)
(import compiler_ast_types)
(import compiler_ctfe)
(import compiler_intern as ci)
(import stdlib.arena)
(import stdlib.io)
(import stdlib.str_cat)
(import stdlib.string)

;; The raw verifier image is immutable process-global storage. Equality needs
;; a shallow view of its bytes, not ownership of the global array.
(defmacro (embedded-verify-global-shared-view [place : Expr]) : Expr
  `(unsafe
    (ptr-read (ptr-addr-of ,place))))

;; Compare complete reconstruction with the builder's ordinary format-v2
;; artifact. Shipped compilers carry only the indexed compressed payload.
(include-bin
  embedded-verify-raw-image
  "../../target/embedded-stdlib-tlci/stdlib.tlci")

(define embedded-verify-cookie : i64
  0x5151)

(define (embedded-verify-payload-exact-and-bounded?) : bool
  (let
    [raw : (__tl_dyn-array u8)
      (embedded-verify-global-shared-view embedded-verify-raw-image)]
    [expanded : (__tl_dyn-array u8)
      (compiler_embedded_stdlib_tlci.compiler-embedded-stdlib-tlci-copy)]
    [raw-len : i64 (array-length raw)]
    [compressed-len : i64
      (array-length compressed_payload.embedded-stdlib-tlci-bytes)]
    (io.print-error
      (str_cat.str-cat
        "embedded stdlib tlci payload: raw="
        (string.int->string raw-len)
        " compressed="
        (string.int->string compressed-len)
        "\n"))
    (and
      (> raw-len 0)
      (> compressed-len 0)
      (<= (* compressed-len 100) (* raw-len 40))
      (tlci_core.tlci-bytes-eq? (& raw) (& expanded)))))

;; The expansion carries the template's `Spanned` wrappers, the way the
;; interpreted quote leaves them, so the shape probe reads through them.
(define (embedded-verify-expr-get
  [pools : compiler_ast_types.AstNodePoolContext]
  [node : i64]) : compiler_ast_types.AstExpr
  (let
    [expr : compiler_ast_types.AstExpr
      (compiler_ast_types.ast-node-pool-context-expr-get pools node)]
    (match (& expr)
      [(Spanned inner _) (embedded-verify-expr-get pools inner)]
      [_ expr])))

;; The operand is the node a parsed call site would hand over, so it carries
;; its own span: substitution into the template's unquote position keeps that
;; origin and the argument stays the very node passed in.
(define (embedded-verify-operand-node
  [pools : compiler_ast_types.AstNodePoolContext]) : i64
  (compiler_ast_types.ast-expr-spanned-with-pools
    pools
    (compiler_ast_types.ast-node-pool-context-expr-push
      (compiler_ast_types.ast-node-pool-context-shared-view (& pools))
      (Var (ci.intern "xs")))
    (compiler_ast_types.ast-source-span 900 7 900 9)))

(define (embedded-verify-result-shape-ok?
  [pools : compiler_ast_types.AstNodePoolContext]
  [operand-node : i64]) : bool
  (match (compiler_embedded_stdlib_tlci.compiler-comptime-host-result-value)
    [(Expr node _)
      (match (embedded-verify-expr-get
        (compiler_ast_types.ast-node-pool-context-shared-view (& pools))
        node)
        [(BoxGet inner) (= inner operand-node)]
        [_ false])]
    [_ false]))

(define (embedded-verify-native-array-length-ok?) : bool
  (match (tlci_loader.tlci-loader-load-from-bytes-with-host
    (arena.tl_arena_current)
    (& (compiler_embedded_stdlib_tlci.compiler-embedded-stdlib-tlci-copy))
    (& (compiler_embedded_stdlib_tlci.compiler-comptime-host-table)))
    [(Err _) false]
    [(Ok loaded)
      (let
        [pools : compiler_ast_types.AstNodePoolContext
          (compiler_ast_types.ast-node-pool-context-capture-active)]
        [operand-node : i64
          (embedded-verify-operand-node
            (compiler_ast_types.ast-node-pool-context-shared-view (& pools)))]
        [operands : (__tl_dyn-array compiler_ctfe.CompilerCtfeValue)
          (__tl_make-array compiler_ctfe.CompilerCtfeValue 1)]
        (set!
          (array-ref operands 0)
          (compiler_ctfe.CompilerCtfeValue.Expr operand-node (Expr)))
        (compiler_embedded_stdlib_tlci.compiler-comptime-host-session-open!
          (compiler_ast_types.ast-node-pool-context-shared-view (& pools))
          operands
          1
          32
          embedded-verify-cookie
          (compiler_ctfe.ctfe-reflect-info-list-empty))
        (let
          [ok : bool
            (match (tlci_loader.tlci-loader-dispatch-macro
              (& loaded)
              "stdlib.core_macros/__tl-box-place"
              embedded-verify-cookie
              (& (__tl_make-array i64 0))
              0)
              [(Err _) false]
              [(Ok dispatch)
                (and
                  (= dispatch.status 0)
                  (compiler_embedded_stdlib_tlci.compiler-comptime-host-result-ready?)
                  (embedded-verify-result-shape-ok? pools operand-node))])]
          (compiler_embedded_stdlib_tlci.compiler-comptime-host-session-close!)
          (match (tlci_loader.tlci-loader-release loaded)
            [(Ok) ok]
            [(Err _) false])))]))

(define (embedded-verify-native-array-length-error-ok?
  [fuel : i64]
  [operand-count : i64]
  [expected-status : i64]) : bool
  (match (tlci_loader.tlci-loader-load-from-bytes-with-host
    (arena.tl_arena_current)
    (& (compiler_embedded_stdlib_tlci.compiler-embedded-stdlib-tlci-copy))
    (& (compiler_embedded_stdlib_tlci.compiler-comptime-host-table)))
    [(Err _) false]
    [(Ok loaded)
      (let
        [pools : compiler_ast_types.AstNodePoolContext
          (compiler_ast_types.ast-node-pool-context-capture-active)]
        [operand-node : i64
          (embedded-verify-operand-node
            (compiler_ast_types.ast-node-pool-context-shared-view (& pools)))]
        [operands : (__tl_dyn-array compiler_ctfe.CompilerCtfeValue)
          (__tl_make-array compiler_ctfe.CompilerCtfeValue 1)]
        (set!
          (array-ref operands 0)
          (compiler_ctfe.CompilerCtfeValue.Expr operand-node (Expr)))
        (compiler_embedded_stdlib_tlci.compiler-comptime-host-session-open!
          pools
          operands
          operand-count
          fuel
          embedded-verify-cookie
          (compiler_ctfe.ctfe-reflect-info-list-empty))
        (let
          [ok : bool
            (match (tlci_loader.tlci-loader-dispatch-macro
              (& loaded)
              "stdlib.core_macros/__tl-box-place"
              embedded-verify-cookie
              (& (__tl_make-array i64 0))
              0)
              [(Err _) false]
              [(Ok dispatch)
                (and
                  (= dispatch.status expected-status)
                  (not
                    (compiler_embedded_stdlib_tlci.compiler-comptime-host-result-ready?)))])]
          (compiler_embedded_stdlib_tlci.compiler-comptime-host-session-close!)
          (match (tlci_loader.tlci-loader-release loaded)
            [(Ok) ok]
            [(Err _) false])))]))

(define (embedded-verify-indexed-lifetime-ok?) : bool
  (match (compiler_embedded_stdlib_tlci.compiler-embedded-stdlib-tlci-catalog-lookup
    "stdlib.core_macros/__tl-box-place")
    [(Resolved first)
      (let
        [slot : i64
          (compiler_embedded_stdlib_tlci.compiler-embedded-stdlib-tlci-session-index
            first.catalog-generation)]
        [copy : tlci_loader.TlciLoadedImage
          (compiler_embedded_stdlib_tlci.compiler-embedded-stdlib-tlci-session-image-shared-view
            slot)]
        [second-ok : bool
          (match (compiler_embedded_stdlib_tlci.compiler-embedded-stdlib-tlci-catalog-lookup
            "stdlib.core_macros/and")
            [(Resolved second)
              (!= first.catalog-generation second.catalog-generation)]
            [_ false])]
        [pools : compiler_ast_types.AstNodePoolContext
          (compiler_ast_types.ast-node-pool-context-capture-active)]
        [operand : i64
          (embedded-verify-operand-node
            (compiler_ast_types.ast-node-pool-context-shared-view (& pools)))]
        [operands : (__tl_dyn-array compiler_ctfe.CompilerCtfeValue)
          (__tl_make-array
            (compiler_ctfe.CompilerCtfeValue.Expr operand (Expr)))]
        ;; Check the copy's revocation storage while the image is still live.
        ;; A wrong owner must fail here, before any post-close query.
        (unless
          (match (& copy.lifetime)
            [(EmbeddedFrame frame generation)
              (and (= frame slot) (= generation first.catalog-generation))]
            [_ false])
          (return false))
        (compiler_embedded_stdlib_tlci.compiler-comptime-host-session-open!
          (compiler_ast_types.ast-node-pool-context-shared-view (& pools))
          operands
          1
          32
          embedded-verify-cookie
          (compiler_ctfe.ctfe-reflect-info-list-empty))
        (let
          [dispatched : bool
            (match (compiler_embedded_stdlib_tlci.compiler-embedded-stdlib-tlci-session-dispatch
              first
              embedded-verify-cookie)
              [(Ok result)
                (and
                  (= result.status 0)
                  (embedded-verify-result-shape-ok? pools operand))]
              [(Err _) false])]
          [marked : bool
            (match (compiler_embedded_stdlib_tlci.compiler-embedded-stdlib-tlci-session-mark-shell!
              first)
              [(Ok) true]
              [(Err _) false])]
          [shell : bool
            (match (compiler_embedded_stdlib_tlci.compiler-embedded-stdlib-tlci-catalog-lookup
              "stdlib.core_macros/__tl-box-place")
              [(Shell _) true]
              [_ false])]
          (compiler_embedded_stdlib_tlci.compiler-comptime-host-session-close!)
          (compiler_embedded_stdlib_tlci.compiler-embedded-stdlib-tlci-session-close!)
          (let
            [revoked : bool
              (match (compiler_embedded_stdlib_tlci.compiler-embedded-stdlib-tlci-session-dispatch
                first
                embedded-verify-cookie)
                [(Err _) true]
                [(Ok _) false])]
            [copy-revoked : bool
              (not (tlci_loader.tlci-loader-image-live? (& copy)))]
            [fresh : bool
              (match (compiler_embedded_stdlib_tlci.compiler-embedded-stdlib-tlci-catalog-lookup
                "stdlib.core_macros/__tl-box-place")
                [(Resolved next)
                  (and
                    (!= next.catalog-generation first.catalog-generation)
                    (not (tlci_loader.tlci-loader-image-live? (& copy)))
                    (match (tlci_loader.tlci-loader-release copy)
                      [(Err _) true]
                      [(Ok) false])
                    (match (compiler_embedded_stdlib_tlci.compiler-embedded-stdlib-tlci-catalog-lookup
                      "stdlib.core_macros/__tl-box-place")
                      [(Resolved current)
                        (= current.catalog-generation next.catalog-generation)]
                      [_ false]))]
                [_ false])]
            [still-revoked : bool
              (match (compiler_embedded_stdlib_tlci.compiler-embedded-stdlib-tlci-session-dispatch
                first
                embedded-verify-cookie)
                [(Err _) true]
                [(Ok _) false])]
            (compiler_embedded_stdlib_tlci.compiler-embedded-stdlib-tlci-session-close!)
            (and
              second-ok
              dispatched
              marked
              shell
              revoked
              copy-revoked
              fresh
              still-revoked))))]
    [_ false]))

(define (main) : i64
  (match (compiler_embedded_stdlib_tlci.compiler-embedded-stdlib-tlci-validate)
    [(Err message)
      (io.print-error
        (str_cat.str-cat "embedded stdlib tlci validation failed: " message))
      1]
    [(Ok count)
      (if (= count 246)
        (if (and
          (embedded-verify-payload-exact-and-bounded?)
          (embedded-verify-indexed-lifetime-ok?)
          (embedded-verify-native-array-length-ok?)
          (embedded-verify-native-array-length-error-ok?
            0
            1
            tlci_core.tlci-host-callback-status-fuel-exhausted)
          (embedded-verify-native-array-length-error-ok?
            32
            0
            tlci_core.tlci-host-callback-status-bad-request))
          42
          (begin
            (io.print-error
              "embedded stdlib tlci payload/native verification failed")
            3))
        (begin
          (io.print-error
            (str_cat.str-cat
              "embedded stdlib tlci macro count mismatch: expected 246, got "
              (string.int->string count)))
          2))]))