;; lsp_frame_core_tests.tl - White-box tests for the LSP frame: documents, the
;; semantic snapshot cache, diagnostics, completion and call contexts,
;; signatures, rename, text patches and the structural form editors.
(import stdlib.iterator)
(import compiler_owned_view as owned_view)
(import stdlib.io)
(import stdlib.json)
(import stdlib.arena)
(import stdlib.vector)
(import (vector.vector String) as lsp_svec)
(import compiler_semantic_index as sem)
(cfg test (import compiler_semantic_index_tests as sem_tests))
(import compiler_diagnostic as cdiag)
(import compiler_load)
(import compiler_typecheck_core as tc)
(import lsp_vector_families as lvf)
(import (vector.vector lvf.LspDeclEntry core) as lsp_decl_vec)
(import (vector.vector lvf.LspDocument core) as lsp_document_vec)
(import stdlib.string)
(import source_text_core as source_text)
(cfg test (import token))
(import lsp_frame_core as lsp)
(cfg test (import lint_driver_core))
(cfg test (import sym_i64_env))
(cfg test (import compiler_ast_types as ast))
(cfg test (import lint_core as lint))
(cfg test (import lint_policy_core as lint_policy))
(cfg test (import lint_policy_core_tests as policy_tests))
(cfg test (import lint_result_core as lint_result))
(cfg test (import lint_driver_core as lint_driver))
(cfg test (import stdlib.fs))
(cfg test (import stdlib.byte_buf))
(cfg test (import compiler_typecheck_api as tc_api))
(cfg test (import lint_baseline_core as lint_baseline))
(import cli_option_core as cli_option)

(cfg
  test
  (define (lsp-test-default-cfgs) : sym_i64_env.SymI64Env
    (let
      [resolved : compiler_load.ResolvedCompilerConfig
        (compiler_load.compiler-resolve-source-config
          (& (lsp.lsp-default-compiler-options)))]
      (lsp.lsp-resolved-cfgs (& resolved.values)))))

;; Percent-decoding a file URI yields bytes (#8376): `%XX` is byte XX, so the
;; encoder's output for a non-ASCII path decodes back to the same path.
(define (lsp-percent-decode-is? [text : String] [want : String]) : bool
  (match (lsp.lsp-percent-decode text)
    [(Ok decoded) (string.eq decoded want)]
    [(Err _) false]))

(define (lsp-percent-decode-error-is? [text : String] [want : String]) : bool
  (match (lsp.lsp-percent-decode text)
    [(Ok _) false]
    [(Err message) (string.eq message want)]))

(define (lsp-file-uri-round-trips? [path : String]) : bool
  (let
    [uri : String (lsp.lsp-path-to-file-uri (string.copy (& path)))]
    (match (lsp.lsp-file-uri-to-path (& uri))
      [(Ok decoded) (string.eq decoded path)]
      [(Err _) false])))

(define (lsp-percent-decode-bytes-ok?) : bool
  (and
    (lsp-percent-decode-is? "/tmp/%c3%a5/u.tl" "/tmp/å/u.tl")
    (lsp-percent-decode-is? "/tmp/%C3%A5/u.tl" "/tmp/å/u.tl")
    (lsp-percent-decode-is? "a%20b%26c%2Fd" "a b&c/d")
    (lsp-percent-decode-is? "plain" "plain")
    (lsp-percent-decode-error-is?
      "/tmp/%4"
      "lsp: invalid percent escape in file URI")
    (lsp-percent-decode-error-is?
      "/tmp/%"
      "lsp: invalid percent escape in file URI")
    (lsp-percent-decode-error-is?
      "/tmp/%zz/u.tl"
      "lsp: invalid percent escape in file URI")
    (lsp-percent-decode-error-is?
      "/tmp/%ff/u.tl"
      "lsp: file URI path is not valid UTF-8")
    (lsp-percent-decode-error-is?
      "/tmp/%c3/u.tl"
      "lsp: file URI path is not valid UTF-8")
    (lsp-percent-decode-error-is?
      "/tmp/%00/u.tl"
      "lsp: file URI path is not valid UTF-8")
    (lsp-file-uri-round-trips? "/tmp/å b&c/café.tl")
    (lsp-file-uri-round-trips? "/tmp/x/ascii.tl")))

(define (lsp-diagnostic-uris-single [uri : String]) : lvf.LspDiagnosticUris
  (lsp.lsp-diagnostic-uris-add (lsp.lsp-diagnostic-uris-empty) uri))

(define (lsp-documents-smoke-add [docs : lsp_document_vec.Vec] [uri : String]) : lsp_document_vec.Vec
  (lsp.lsp-documents-set-versioned
    docs
    (owned_view.compiler-owned-shared-view uri)
    (owned_view.compiler-owned-shared-view uri)
    uri
    -1
    (lsp.lsp-diagnostic-uris-empty)))

(define (lsp-documents-smoke-missing?
  [docs : (& docs lsp_document_vec.Vec)]
  [uri : String]) : bool
  (match (lsp.lsp-documents-lookup docs uri)
    [(Found _ _ _) false]
    [(Missing) true]))

(define (lsp-documents-smoke-text-eq?
  [docs : (& docs lsp_document_vec.Vec)]
  [uri : String]
  [expected-text : String]) : bool
  (match (lsp.lsp-documents-lookup docs uri)
    [(Found _ text _) (string.eq text expected-text)]
    [(Missing) false]))

(define (lsp-documents-smoke-check-cache-ok?
  [docs : (& docs lsp_document_vec.Vec)]
  [uri : (& uri str)]) : bool
  (let
    [idx : i64 (lsp.lsp-documents-find-index docs uri)]
    (if (< idx 0)
      false
      (let
        [view : (& docs (Slice lvf.LspDocument)) (lsp_document_vec.view docs)]
        (match (& (array-ref view idx).check-cache)
          [(LspCheckCacheOk) true]
          [_ false])))))

(define (lsp-documents-smoke-check-cache-invalid?
  [docs : lsp_document_vec.Vec]
  [uri : String]) : bool
  (let
    [idx : i64 (lsp.lsp-documents-find-index docs uri)]
    (if (< idx 0)
      false
      (let
        [view : (& docs (Slice lvf.LspDocument))
          (lsp_document_vec.view (& docs))]
        (match (& (array-ref view idx).check-cache)
          [(LspCheckCacheInvalid) true]
          [_ false])))))

(define (lsp-documents-check-cache-smoke-ok?) : bool
  (let
    [uri : String "file:///cached.tl"]
    [docs : lsp_document_vec.Vec
      (lsp.lsp-documents-set-versioned
        (lsp_document_vec.new)
        (owned_view.compiler-owned-shared-view uri)
        "cached.tl"
        "same"
        -1
        (lsp.lsp-diagnostic-uris-empty))]
    (lsp.lsp-documents-set-check-cache! (&mut docs) uri LspCheckCacheOk)
    (let
      [preserved-docs : lsp_document_vec.Vec
        (lsp.lsp-documents-set-versioned
          docs
          (owned_view.compiler-owned-shared-view uri)
          "cached.tl"
          "same"
          -1
          (lsp.lsp-diagnostic-uris-empty))]
      (if (not (lsp-documents-smoke-check-cache-ok? preserved-docs uri))
        false
        (let
          [invalidated-docs : lsp_document_vec.Vec
            (lsp.lsp-documents-set-versioned
              preserved-docs
              (owned_view.compiler-owned-shared-view uri)
              "cached.tl"
              "changed"
              -1
              (lsp.lsp-diagnostic-uris-empty))]
          (lsp-documents-smoke-check-cache-invalid? invalidated-docs uri))))))

(define (lsp-documents-open-retention-smoke-ok?) : bool
  (let
    [docs : lsp_document_vec.Vec (lsp_document_vec.new)]
    [empty-docs : lsp_document_vec.Vec (lsp_document_vec.new)]
    ;; Dropping an empty canonical vector is a no-op; removing below covers
    ;; the non-empty direct-len path after shift-left mutation.
    (lvf.lsp-documents-drop-last! (&mut empty-docs))
    (set! docs (lsp-documents-smoke-add docs "file:///doc00.tl"))
    (set! docs (lsp-documents-smoke-add docs "file:///doc01.tl"))
    (set! docs (lsp-documents-smoke-add docs "file:///doc02.tl"))
    (set! docs (lsp-documents-smoke-add docs "file:///doc03.tl"))
    (set! docs (lsp-documents-smoke-add docs "file:///doc04.tl"))
    (set! docs (lsp-documents-smoke-add docs "file:///doc05.tl"))
    (set! docs (lsp-documents-smoke-add docs "file:///doc06.tl"))
    (set! docs (lsp-documents-smoke-add docs "file:///doc07.tl"))
    (set! docs (lsp-documents-smoke-add docs "file:///doc08.tl"))
    (set! docs (lsp-documents-smoke-add docs "file:///doc09.tl"))
    (set! docs (lsp-documents-smoke-add docs "file:///doc10.tl"))
    (set! docs (lsp-documents-smoke-add docs "file:///doc11.tl"))
    (set! docs (lsp-documents-smoke-add docs "file:///doc12.tl"))
    (set! docs (lsp-documents-smoke-add docs "file:///doc13.tl"))
    (set! docs (lsp-documents-smoke-add docs "file:///doc14.tl"))
    (set! docs (lsp-documents-smoke-add docs "file:///doc15.tl"))
    (set!
      docs
      (lsp.lsp-documents-set-versioned
        docs
        "file:///doc10.tl"
        "doc10.tl"
        "updated"
        -1
        (lsp-diagnostic-uris-single "diag10")))
    (set! docs (lsp-documents-smoke-add docs "file:///doc16.tl"))
    (and
      (= (lsp_document_vec.len (& docs)) 17)
      (lsp-documents-smoke-text-eq? docs "file:///doc00.tl" "file:///doc00.tl")
      (lsp-documents-smoke-text-eq? docs "file:///doc01.tl" "file:///doc01.tl")
      (lsp-documents-smoke-text-eq? docs "file:///doc10.tl" "updated")
      (lsp-documents-smoke-text-eq? docs "file:///doc16.tl" "file:///doc16.tl")
      (= (lsp_document_vec.len (& empty-docs)) 0)
      (let
        [trimmed : lsp_document_vec.Vec
          (lsp.lsp-documents-remove docs "file:///doc08.tl")]
        [view : (& trimmed (Slice lvf.LspDocument))
          (lsp_document_vec.view (& trimmed))]
        [shifted-uri : String (string.copy (& (array-ref view 8).uri))]
        [last-uri : String (string.copy (& (array-ref view 15).uri))]
        (and
          (= (lsp_document_vec.len (& trimmed)) 16)
          (lsp-documents-smoke-missing? trimmed "file:///doc08.tl")
          (string.eq shifted-uri "file:///doc09.tl")
          (string.eq last-uri "file:///doc16.tl"))))))

(cfg
  test
  (define (lsp-semantic-smoke-current?
    [doc : (& doc lvf.LspDocument)]
    [version : i64]) : bool
    (match (lsp.lsp-document-semantic-snapshot-status doc)
      [(Current snapshot-version complete)
        (and (= snapshot-version version) complete)]
      [_ false])))

(cfg
  test
  (define (lsp-semantic-smoke-stale?
    [doc : (& doc lvf.LspDocument)]
    [version : i64]) : bool
    (match (lsp.lsp-document-semantic-snapshot-status doc)
      [(Stale snapshot-version complete)
        (and (= snapshot-version version) complete)]
      [_ false])))

(cfg
  test
  (define (lsp-semantic-smoke-current-partial?
    [doc : (& doc lvf.LspDocument)]
    [version : i64]) : bool
    (match (lsp.lsp-document-semantic-snapshot-status doc)
      [(Current snapshot-version complete)
        (and (= snapshot-version version) (not complete))]
      [_ false])))

(cfg
  test
  (define (lsp-semantic-smoke-query-ok?
    [docs : (& docs lsp_document_vec.Vec)]
    [uri : (& uri str)]
    [path : String]
    [version : i64]
    [complete : bool]) : bool
    (let
      [doc-index : i64 (lsp.lsp-documents-find-index docs uri)]
      (if (< doc-index 0)
        false
        (let
          [view : (& docs (Slice lvf.LspDocument)) (lsp_document_vec.view docs)]
          [doc : (& docs lvf.LspDocument) (& (array-ref view doc-index))]
          [use-index : i64
            (sem_tests.compiler-semantic-source-index-find-record
              (& doc.semantic.index)
              path
              "imported-value"
              Use
              -1)]
          [use-record : sem.CompilerSemanticRecord
            (sem.compiler-semantic-source-index-get
              (& doc.semantic.index)
              use-index)]
          [use-byte : i64 use-record.span.start-byte]
          [query-ok : bool true]
          [iteration : i64 0]
          ;; Warm navigation is a pure read of the retained owner. Repeating
          ;; the shared query catches accidental rechecks, file reads, or
          ;; per-request semantic-index ownership changes.
          (while (and query-ok (< iteration 1000))
            (match (lsp.lsp-document-semantic-symbol-query doc use-byte)
              [(Found cursor definition)
                (unless
                  (and
                    (sem.compiler-semantic-symbol-id-eq?
                      cursor.symbol
                      definition.symbol)
                    (lsp.lsp-semantic-record-exact-editable? cursor)
                    (lsp.lsp-semantic-record-exact-editable? definition)
                    (not (string.eq definition.span.path path)))
                  (set! query-ok false))]
              [(Missing) (set! query-ok false)])
            (let
              [highlights : lsp.LspDocumentHighlightResults
                (lsp.lsp-document-highlights-at doc use-byte)]
              (unless
                (and
                  (= highlights.len 1)
                  (=
                    highlights.record-visits
                    (sem.compiler-semantic-source-index-len
                      (& doc.semantic.index)))
                  (= (array-ref highlights.slots 0).kind 2))
                (set! query-ok false)))
            (+= iteration 1))
          (and
            (if complete
              (lsp-semantic-smoke-current? doc version)
              (lsp-semantic-smoke-current-partial? doc version))
            (>= use-index 0)
            query-ok
            (= iteration 1000)))))))

(cfg
  test
  (define (lsp-semantic-smoke-install
    [docs : lsp_document_vec.Vec]
    [uri : String]
    [path : String]
    [source : String]
    [version : i64]
    [index : sem.CompilerSemanticSourceIndex]) : lsp_document_vec.Vec
    (lsp.lsp-documents-set-semantic-index
      (lsp.lsp-documents-set-check-cache
        (lsp.lsp-documents-set-versioned
          docs
          (owned_view.compiler-owned-shared-view uri)
          path
          source
          version
          (lsp.lsp-diagnostic-uris-empty))
        uri
        LspCheckCacheOk)
      uri
      version
      index)))

(cfg
  test
  (define (lsp-semantic-smoke-server-transfer-ok?
    [docs : lsp_document_vec.Vec]
    [uri : (& uri str)]
    [path : String]
    [version : i64]
    [baseline : i64]) : bool
    (let
      [empty-state : lvf.LspServerState (lsp.lsp-server-state-new)]
      (match (lsp.lsp-server-state-copy-document-result
        empty-state
        (Continue docs)
        false)
        [(Exit unexpected)
          (lsp.lsp-server-state-destroy! unexpected)
          false]
        [(Continue first-state)
          (let
            [first-docs : lsp_document_vec.Vec
              (owned_view.compiler-owned-shared-view first-state.documents)]
            [first-ok : bool
              (and
                (=
                  (sem_tests.compiler-semantic-source-index-live-owner-count)
                  (+ baseline 1))
                (lsp-semantic-smoke-query-ok?
                  first-docs
                  uri
                  (owned_view.compiler-owned-shared-view path)
                  version
                  true))]
            (match (lsp.lsp-server-state-copy-document-result
              first-state
              (Continue first-docs)
              false)
              [(Exit unexpected)
                (lsp.lsp-server-state-destroy! unexpected)
                false]
              [(Continue second-state)
                (let
                  [second-docs : lsp_document_vec.Vec
                    (owned_view.compiler-owned-shared-view
                      second-state.documents)]
                  [second-ok : bool
                    (lsp-semantic-smoke-query-ok?
                      second-docs
                      uri
                      path
                      version
                      true)]
                  (lsp.lsp-server-state-destroy! second-state)
                  (and
                    first-ok
                    second-ok
                    (=
                      (sem_tests.compiler-semantic-source-index-live-owner-count)
                      baseline)))]))]))))

(cfg
  test
  (define (lsp-semantic-snapshot-lifecycle-smoke-ok?) : bool
    (let
      [baseline : i64
        (sem_tests.compiler-semantic-source-index-live-owner-count)]
      [uri : String "file:///lsp-semantic-snapshot-smoke.tl"]
      [path : String "src/tests/lsp_semantic_snapshot_smoke.tl"]
      [source1 : String
        "(module lsp.semantic.snapshot.smoke)\n(import semantic.index.import_dep as dep)\n(define answer : i64 1)\n(define (use) : i64 (+ answer dep.imported-value))\n"]
      [invalid-source : String
        "(module lsp.semantic.snapshot.smoke)\n(import semantic.index.import_dep as dep)\n(define answer : i64 true)\n(define (use) : i64 (+ answer dep.imported-value))\n"]
      [source2 : String
        "(module lsp.semantic.snapshot.smoke)\n(import semantic.index.import_dep as dep)\n(define answer : i64 2)\n(define (use) : i64 (+ answer dep.imported-value))\n"]
      [source3 : String
        "(module lsp.semantic.snapshot.smoke)\n(import semantic.index.import_dep as dep)\n(define answer : i64 3)\n(define (use) : i64 (+ answer dep.imported-value))\n"]
      [roots : lsp_svec.Vec (lsp_svec.new)]
      [docs : lsp_document_vec.Vec (lsp_document_vec.new)]
      (match (sem.compiler-check-source-index-with-roots-and-cfg
        (owned_view.compiler-owned-shared-view path)
        (owned_view.compiler-owned-shared-view source1)
        (owned_view.compiler-owned-shared-view roots)
        (lsp-test-default-cfgs))
        [(Err _) false]
        [(Partial _ unexpected)
          (sem.compiler-semantic-source-index-release! (&mut unexpected))
          false]
        [(Ok _ first)
          (set!
            docs
            (lsp-semantic-smoke-install
              docs
              (owned_view.compiler-owned-shared-view uri)
              (owned_view.compiler-owned-shared-view path)
              source1
              1
              first))
          (let
            [first-ok : bool
              (and
                (=
                  (sem_tests.compiler-semantic-source-index-live-owner-count)
                  (+ baseline 1))
                (lsp-semantic-smoke-query-ok?
                  docs
                  uri
                  (owned_view.compiler-owned-shared-view path)
                  1
                  true))]
            (set!
              docs
              (lsp.lsp-documents-set-versioned
                docs
                (owned_view.compiler-owned-shared-view uri)
                (owned_view.compiler-owned-shared-view path)
                (owned_view.compiler-owned-shared-view invalid-source)
                2
                (lsp.lsp-diagnostic-uris-empty)))
            (let
              [stale-doc-index : i64 (lsp.lsp-documents-find-index docs uri)]
              [stale-ok : bool
                (let
                  [stale-view : (& docs (Slice lvf.LspDocument))
                    (lsp_document_vec.view (& docs))]
                  [stale-doc : (& docs lvf.LspDocument)
                    (& (array-ref stale-view stale-doc-index))]
                  [stale-highlights : lsp.LspDocumentHighlightResults
                    (lsp.lsp-document-highlights-at stale-doc 1)]
                  (and
                    (lsp-semantic-smoke-stale? stale-doc 1)
                    (= (lsp.lsp-document-semantic-record-at stale-doc 0) -1)
                    (= stale-highlights.len 0)
                    (= stale-highlights.record-visits 0)
                    (=
                      (sem_tests.compiler-semantic-source-index-live-owner-count)
                      (+ baseline 1))))]
              [invalid-ok : bool
                (match (sem.compiler-check-source-index-with-roots-and-cfg
                  (owned_view.compiler-owned-shared-view path)
                  invalid-source
                  (owned_view.compiler-owned-shared-view roots)
                  (lsp-test-default-cfgs))
                  [(Err _) false]
                  [(Partial diagnostics current)
                    (let
                      [diagnostic-list : cdiag.CompilerDiagnosticList
                        (deref diagnostics)]
                      [first-diagnostic : cdiag.CompilerDiagnostic
                        (cdiag.compiler-diagnostic-list-first diagnostic-list)]
                      (set!
                        docs
                        (lsp.lsp-documents-set-semantic-index
                          (lsp.lsp-documents-set-check-cache
                            docs
                            uri
                            (LspCheckCacheErr
                              (cdiag.compiler-diagnostic-message
                                first-diagnostic)))
                          uri
                          2
                          current))
                      (let
                        [partial-doc-index : i64
                          (lsp.lsp-documents-find-index docs uri)]
                        [partial-current-ok : bool
                          (let
                            [partial-view : (& docs (Slice lvf.LspDocument))
                              (lsp_document_vec.view (& docs))]
                            (lsp-semantic-smoke-current-partial?
                              (& (array-ref partial-view partial-doc-index))
                              2))]
                        (and
                          partial-current-ok
                          (lsp-semantic-smoke-query-ok?
                            docs
                            uri
                            (owned_view.compiler-owned-shared-view path)
                            2
                            false)
                          (=
                            (sem_tests.compiler-semantic-source-index-live-owner-count)
                            (+ baseline 1)))))]
                  [(Ok _ unexpected)
                    (sem.compiler-semantic-source-index-release!
                      (&mut unexpected))
                    false])]
              (match (sem.compiler-check-source-index-with-roots-and-cfg
                (owned_view.compiler-owned-shared-view path)
                (owned_view.compiler-owned-shared-view source2)
                (owned_view.compiler-owned-shared-view roots)
                (lsp-test-default-cfgs))
                [(Err _)
                  (lsp.lsp-documents-release-all! (&mut docs))
                  false]
                [(Partial _ unexpected)
                  (sem.compiler-semantic-source-index-release!
                    (&mut unexpected))
                  (lsp.lsp-documents-release-all! (&mut docs))
                  false]
                [(Ok _ second)
                  (set!
                    docs
                    (lsp-semantic-smoke-install
                      docs
                      (owned_view.compiler-owned-shared-view uri)
                      (owned_view.compiler-owned-shared-view path)
                      source2
                      3
                      second))
                  (let
                    [replacement-ok : bool
                      (and
                        (=
                          (sem_tests.compiler-semantic-source-index-live-owner-count)
                          (+ baseline 1))
                        (lsp-semantic-smoke-query-ok?
                          docs
                          uri
                          (owned_view.compiler-owned-shared-view path)
                          3
                          true))]
                    (set!
                      docs
                      (lsp.lsp-documents-remove
                        docs
                        (owned_view.compiler-owned-shared-view uri)))
                    (let
                      [close-ok : bool
                        (and
                          (lsp-documents-smoke-missing?
                            docs
                            (owned_view.compiler-owned-shared-view uri))
                          (=
                            (sem_tests.compiler-semantic-source-index-live-owner-count)
                            baseline))]
                      (match (sem.compiler-check-source-index-with-roots-and-cfg
                        (owned_view.compiler-owned-shared-view path)
                        (owned_view.compiler-owned-shared-view source3)
                        roots
                        (lsp-test-default-cfgs))
                        [(Err _) false]
                        [(Partial _ unexpected)
                          (sem.compiler-semantic-source-index-release!
                            (&mut unexpected))
                          false]
                        [(Ok _ third)
                          (set!
                            docs
                            (lsp-semantic-smoke-install
                              docs
                              (owned_view.compiler-owned-shared-view uri)
                              (owned_view.compiler-owned-shared-view path)
                              source3
                              4
                              third))
                          (let
                            [server-transfer-ok : bool
                              (lsp-semantic-smoke-server-transfer-ok?
                                docs
                                uri
                                path
                                4
                                baseline)]
                            (and
                              first-ok
                              stale-ok
                              invalid-ok
                              replacement-ok
                              close-ok
                              server-transfer-ok
                              (=
                                (sem_tests.compiler-semantic-source-index-live-owner-count)
                                baseline)))])))])))]))))

(define (lsp-compiler-diagnostic
  [fallback-path : String]
  [fallback-text : String]
  [diag : cdiag.CompilerDiagnostic]) : json.Json
  (let
    [span : cdiag.CompilerDiagnosticSpan
      (cdiag.compiler-diagnostic-primary-span diag)]
    [path : String (cdiag.compiler-diagnostic-span-path span)]
    [text : String
      (lsp.lsp-source-for-compiler-span fallback-path fallback-text span)]
    [labels : cdiag.CompilerDiagnosticLabelList
      (cdiag.compiler-diagnostic-secondary-spans diag)]
    [range : json.Json
      (lsp.lsp-range-from-compiler-span fallback-path fallback-text span)]
    [message : String (cdiag.compiler-diagnostic-message diag)]
    [code : String (cdiag.compiler-diagnostic-code-or-empty diag)]
    (if (= (cdiag.compiler-diagnostic-label-list-count labels) 0)
      (lsp.lsp-diagnostic-with-range range message code)
      (lsp.lsp-diagnostic-with-range-tail
        range
        code
        (lsp.lsp-json-member
          "relatedInformation"
          (lsp.lsp-json-array
            (lsp.lsp-diagnostic-related-information-list path text labels))
          (lsp.lsp-diagnostic-message-tail message))))))

(define (lsp-compiler-diagnostic-code-ok?
  [diag : cdiag.CompilerDiagnostic]
  [want : String]) : bool
  (match (let
    [value (lsp-compiler-diagnostic "" "" diag)]
    (lsp.lsp-json-string-field value "code"))
    [(Ok code) (string.eq code want)]
    [(Missing) false]))

(define (lsp-compiler-diagnostic-uncoded-ok? [diag : cdiag.CompilerDiagnostic]) : bool
  (match (let
    [value (lsp-compiler-diagnostic "" "" diag)]
    (lsp.lsp-json-string-field value "code"))
    [(Ok _) false]
    [(Missing) true]))

(cfg
  test
  (define (lsp-compiler-diagnostic-related-ok?) : bool
    (let
      [diag : cdiag.CompilerDiagnostic
        (cdiag.compiler-diagnostic-with-secondary
          (&
            (cdiag.compiler-diagnostic-with-code
              (&
                (cdiag.compiler-diagnostic-from-span
                  "primary.tl"
                  (token.SourceSpan 2 3 2 9)
                  "wide primary"))
              "E7777"))
          (cdiag.CompilerDiagnosticSpan "" 4 5 4 8)
          (CompilerDiagnosticSomeString "borrow remains live"))]
      [source : String "\n  abcdefghij\n\n    abcdefghij"]
      [rendered : String
        (json.stringify (lsp-compiler-diagnostic "primary.tl" source diag))]
      [related-key : String "\"relatedInformation\""]
      [related-message : String "\"message\":\"borrow remains live\""]
      [related-uri-prefix : String "\"uri\":\"file:///"]
      [related-uri-suffix : String "/primary.tl\""]
      [primary-line : String "\"line\":1"]
      [primary-end : String "\"character\":8"]
      [secondary-line : String "\"line\":3"]
      [secondary-end : String "\"character\":7"]
      (and
        (string.contains (& rendered) (& related-key))
        (string.contains (& rendered) (& related-message))
        (string.contains (& rendered) (& related-uri-prefix))
        (string.contains (& rendered) (& related-uri-suffix))
        (string.contains (& rendered) (& primary-line))
        (string.contains (& rendered) (& primary-end))
        (string.contains (& rendered) (& secondary-line))
        (string.contains (& rendered) (& secondary-end))))))

(define (lsp-validate-forms-smoke-ok?) : bool
  (let
    [valid1 : bool (lsp.lsp-text-is-valid-forms "(define (foo) : i64 1)")]
    [valid2 : bool
      (lsp.lsp-text-is-valid-forms
        "(define (foo) : i64 1)\n(define (bar) : i64 2)")]
    [err1 : String (lsp.lsp-validate-forms-error "(define (foo) : i64 1")]
    [needle : String "unterminated"]
    (and
      valid1
      valid2
      (not (string.eq err1 ""))
      (string.contains (& err1) (& needle)))))

(define (lsp-validate-forms-line-context-ok?) : bool
  (match (lsp.lsp-validate-forms-result "(let [x : badtype] 1)")
    [(Valid) false]
    [(Invalid line col msg ctx _)
      (and
        (= line 1)
        (= col 1)
        (not (string.eq msg ""))
        (not (string.eq ctx "")))]))

;; A form validation failure carries the parse family code `typelisp check`
;; reports for the same source, never the E0100 fallback (#6953). Define
;; metadata (E0105, E0106) passes form validation; the full check codes it.
(define (lsp-validate-forms-code-is? [text : (& str)] [want : String]) : bool
  (match (lsp.lsp-validate-forms-result text)
    [(Valid) false]
    [(Invalid _ _ _ _ code) (string.eq code want)]))

(define (lsp-validate-forms-codes-ok?) : bool
  (and
    (lsp-validate-forms-code-is?
      "(define (main) : i64\n  (+ 1 2)\n"
      (cdiag.compiler-diagnostic-code-parse-unbalanced-delimiter))
    (lsp-validate-forms-code-is?
      "(define (main) : i64\n  (cast '\\q' : i64))\n"
      (cdiag.compiler-diagnostic-code-parse-malformed-token))
    (lsp-validate-forms-code-is?
      "(define (main) : i64\n  (if true 1))\n"
      (cdiag.compiler-diagnostic-code-parse-malformed-form))
    (lsp-validate-forms-code-is?
      "(let [x : badtype] 1)"
      (cdiag.compiler-diagnostic-code-parse-malformed-form))
    (lsp-validate-forms-code-is?
      "(define (first-or-zero [items : (& (Slice i64))]) : i64\n  (match items\n    [(slice first &rest) first]\n    [_ 0]))\n"
      (cdiag.compiler-diagnostic-code-parse-invalid-pattern))
    (lsp-validate-forms-code-is?
      "(define (main) : i64\n  (box-get (box 42)))\n"
      (cdiag.compiler-diagnostic-code-parse-removed-syntax))))

;; Every parse code is the "parse" diagnostic kind, not only E0100 (#7135).
(define (lsp-compiler-diagnostic-kind-is? [code : String] [want : String]) : bool
  (let
    [diag : cdiag.CompilerDiagnostic
      (cdiag.compiler-diagnostic-with-code
        (& (cdiag.compiler-diagnostic-simple "kind.tl" 1 1 "message"))
        code)]
    (string.eq (lsp.lsp-compiler-diagnostic-kind (& diag)) want)))

(define (lsp-compiler-diagnostic-kind-ok?) : bool
  (and
    (lsp-compiler-diagnostic-kind-is?
      (cdiag.compiler-diagnostic-code-parse)
      "parse")
    (lsp-compiler-diagnostic-kind-is?
      (cdiag.compiler-diagnostic-code-parse-unbalanced-delimiter)
      "parse")
    (lsp-compiler-diagnostic-kind-is?
      (cdiag.compiler-diagnostic-code-parse-malformed-form)
      "parse")
    (lsp-compiler-diagnostic-kind-is?
      (cdiag.compiler-diagnostic-code-parse-invalid-pattern)
      "parse")
    (lsp-compiler-diagnostic-kind-is?
      (cdiag.compiler-diagnostic-code-typecheck)
      "compiler")
    (lsp-compiler-diagnostic-kind-is?
      (cdiag.compiler-diagnostic-code-typecheck-pattern)
      "compiler")
    (string.eq
      (lsp.lsp-compiler-diagnostic-kind
        (& (cdiag.compiler-diagnostic-simple "kind.tl" 1 1 "uncoded")))
      "compiler")))

(define (lsp-diagnostic-metadata-smoke) : i64
  (let
    [parse-diag : cdiag.CompilerDiagnostic
      (cdiag.compiler-diagnostic-with-code
        (& (cdiag.compiler-diagnostic-simple "parse.tl" 2 3 "missing paren"))
        (cdiag.compiler-diagnostic-code-parse))]
    [typecheck-diag : cdiag.CompilerDiagnostic
      (cdiag.compiler-diagnostic-with-code
        (& (cdiag.compiler-diagnostic-simple "type.tl" 4 5 "not assignable"))
        (cdiag.compiler-diagnostic-code-typecheck))]
    [uncoded : cdiag.CompilerDiagnostic
      (cdiag.compiler-diagnostic-simple
        "plain.tl"
        1
        1
        "typecheck: prefix text only")]
    (begin
      (unless
        (lsp-compiler-diagnostic-code-ok?
          parse-diag
          (cdiag.compiler-diagnostic-code-parse))
        (return 1))
      (unless
        (lsp-compiler-diagnostic-code-ok?
          typecheck-diag
          (cdiag.compiler-diagnostic-code-typecheck))
        (return 2))
      (unless (lsp-compiler-diagnostic-uncoded-ok? uncoded) (return 3))
      (unless (lsp-compiler-diagnostic-kind-ok?) (return 3))
      (cfg test (unless (lsp-compiler-diagnostic-related-ok?) (return 4)) unit)
      (unless (lsp-frame-session-cache-smoke-ok?) (return 5))
      (unless (lsp-definition-smoke-ok?) (return 6))
      (cfg test (unless (lsp-validate-forms-smoke-ok?) (return 7)) unit)
      (cfg test (unless (lsp-validate-forms-line-context-ok?) (return 8)) unit)
      (unless (lsp-documents-open-retention-smoke-ok?) (return 12))
      (unless (lsp-documents-check-cache-smoke-ok?) (return 13))
      (unless
        (lsp-typecheck-tool-session-preserves-program-cache-ok?)
        (return 14))
      42)))

(define (lsp-call-context-at-position
  [text : String]
  [line0 : i64]
  [char0 : i64]) : lsp.LspCallContextLookup
  (if (or (< line0 0) (< char0 0))
    Missing
    (lsp.lsp-call-context-at-offset
      (owned_view.compiler-owned-shared-view text)
      (lsp.lsp-offset-at-position text line0 char0))))

(define (lsp-call-context-is?
  [lookup : lsp.LspCallContextLookup]
  [form-start : i64]
  [head-start : i64]
  [head-end : i64]
  [active-argument : i64]) : bool
  (match lookup
    [(Found context)
      (and
        (= context.form-start form-start)
        (= context.head-start head-start)
        (= context.head-end head-end)
        (= context.active-argument active-argument))]
    [(Missing) false]))

(define (lsp-call-context-missing? [lookup : lsp.LspCallContextLookup]) : bool
  (match lookup
    [(Found _) false]
    [(Missing) true]))

(define (lsp-completion-context-kind-code [kind : lsp.LspCompletionContextKind]) : i64
  (match kind
    [(Value) 0]
    [(CallHead) 1]
    [(Type) 2]
    [(ImportPathOrItem) 3]
    [(ImportAlias) 4]
    [(DottedMember) 5]
    [(Field) 6]
    [(Suppressed) 7]))

(define (lsp-completion-context-is?
  [lookup : lsp.LspCompletionContextLookup]
  [kind : i64]
  [cursor-byte : i64]
  [replace-start : i64]
  [token-start : i64]
  [token : String]
  [prefix : String]
  [receiver : String]
  [head : String]
  [form-start : i64]
  [active-argument : i64]) : bool
  (match lookup
    [(Found context)
      (and
        (= (lsp-completion-context-kind-code context.kind) kind)
        (= context.cursor-byte cursor-byte)
        (= context.replace-start replace-start)
        (= context.replace-end cursor-byte)
        (= context.token-start token-start)
        (string.eq context.token token)
        (string.eq context.prefix prefix)
        (string.eq context.receiver receiver)
        (string.eq context.head head)
        (= context.form-start form-start)
        (= context.active-argument active-argument))]
    [(Missing) false]))

(define (lsp-completion-context-at-end-is?
  [text : String]
  [kind : i64]
  [replace-start : i64]
  [token-start : i64]
  [token : String]
  [prefix : String]
  [receiver : String]
  [head : String]
  [form-start : i64]
  [active-argument : i64]) : bool
  (let
    [cursor-byte : i64 (string.string-length text)]
    (lsp-completion-context-is?
      (lsp.lsp-completion-context-at-offset text cursor-byte)
      kind
      cursor-byte
      replace-start
      token-start
      token
      prefix
      receiver
      head
      form-start
      active-argument)))

(define (lsp-completion-context-missing?
  [lookup : lsp.LspCompletionContextLookup]) : bool
  (match lookup
    [(Found _) false]
    [(Missing) true]))

(test
  lsp-completion-context-basic
  (unless
    (and
      (lsp-completion-context-at-end-is? "" 0 0 0 "" "" "" "" -1 -1)
      (lsp-completion-context-at-end-is?
        "alpha"
        0
        0
        0
        "alpha"
        "alpha"
        ""
        ""
        -1
        -1)
      (lsp-completion-context-at-end-is? "(pri" 1 1 1 "pri" "pri" "" "pri" 0 0)
      (lsp-completion-context-at-end-is? "(:" 1 1 1 ":" ":" "" ":" 0 0)
      (lsp-completion-context-at-end-is? "(emit " 0 6 6 "" "" "" "emit" 0 0)
      (lsp-completion-context-at-end-is?
        "(outer [x y"
        0
        10
        10
        "y"
        "y"
        ""
        "outer"
        0
        0)
      (lsp-completion-context-at-end-is? ")))(sa" 1 4 4 "sa" "sa" "" "sa" 3 0)
      (lsp-completion-context-missing?
        (lsp.lsp-completion-context-at-offset "alpha" -1))
      (lsp-completion-context-missing?
        (lsp.lsp-completion-context-at-offset "alpha" 6)))
    (io.panic "lsp-completion-context-basic failed")))

(test
  lsp-completion-context-syntax
  (unless
    (and
      (lsp-completion-context-at-end-is?
        "(outer [x : i6"
        2
        12
        12
        "i6"
        "i6"
        ""
        "outer"
        0
        0)
      (lsp-completion-context-at-end-is?
        "(define (f) : i6"
        2
        14
        14
        "i6"
        "i6"
        ""
        "define"
        0
        2)
      (lsp-completion-context-at-end-is?
        "(define (f) : "
        2
        14
        14
        ""
        ""
        ""
        "define"
        0
        2)
      (lsp-completion-context-at-end-is?
        "(define (f) : (Pt"
        2
        15
        15
        "Pt"
        "Pt"
        ""
        "Pt"
        14
        0)
      (lsp-completion-context-at-end-is?
        "(import stdlib.io"
        3
        15
        8
        "stdlib.io"
        "io"
        "stdlib"
        "import"
        0
        0)
      (lsp-completion-context-at-end-is?
        "(import stdlib.io.*"
        3
        18
        8
        "stdlib.io.*"
        "*"
        "stdlib.io"
        "import"
        0
        0)
      (lsp-completion-context-at-end-is?
        "(import stdlib.io as al"
        4
        21
        21
        "al"
        "al"
        ""
        "import"
        0
        2)
      (lsp-completion-context-at-end-is? "(import " 3 8 8 "" "" "" "import" 0 0)
      (lsp-completion-context-at-end-is?
        "(use data.va"
        5
        10
        5
        "data.va"
        "va"
        "data"
        "use"
        0
        0)
      (lsp-completion-context-at-end-is?
        "(__tl_struct-get value fi"
        6
        23
        23
        "fi"
        "fi"
        ""
        "__tl_struct-get"
        0
        1)
      (lsp-completion-context-at-end-is?
        "(struct-set value fi"
        6
        18
        18
        "fi"
        "fi"
        ""
        "struct-set"
        0
        1))
    (io.panic "lsp-completion-context-syntax failed")))

(test
  lsp-completion-context-literals
  (unless
    (and
      (lsp-completion-context-at-end-is?
        "(outer ; tail"
        7
        13
        13
        ""
        ""
        ""
        "outer"
        0
        0)
      (lsp-completion-context-at-end-is?
        "(outer ; tail\n"
        0
        14
        14
        ""
        ""
        ""
        "outer"
        0
        0)
      (lsp-completion-context-at-end-is?
        "(outer \"ta"
        7
        10
        10
        ""
        ""
        ""
        "outer"
        0
        0)
      (lsp-completion-context-at-end-is?
        "(outer \"ta\" "
        0
        12
        12
        ""
        ""
        ""
        "outer"
        0
        1)
      (lsp-completion-context-at-end-is?
        "(outer \"x \\\" y"
        7
        14
        14
        ""
        ""
        ""
        "outer"
        0
        0)
      (lsp-completion-context-at-end-is?
        "(outer \"x \\\" y\" "
        0
        16
        16
        ""
        ""
        ""
        "outer"
        0
        1)
      (lsp-completion-context-at-end-is?
        "(outer \"tail\\"
        7
        13
        13
        ""
        ""
        ""
        "outer"
        0
        0)
      (lsp-completion-context-at-end-is?
        "(outer 'sym"
        7
        8
        8
        "sym"
        "sym"
        ""
        "outer"
        0
        0)
      (lsp-completion-context-at-end-is?
        "(outer '(sym"
        7
        9
        9
        "sym"
        "sym"
        ""
        "sym"
        8
        0)
      (lsp-completion-context-at-end-is?
        "(outer '(sym) "
        0
        14
        14
        ""
        ""
        ""
        "outer"
        0
        1)
      (lsp-completion-context-at-end-is?
        "(outer ')' "
        0
        11
        11
        ""
        ""
        ""
        "outer"
        0
        1)
      (lsp-completion-context-at-end-is?
        "(outer `(sym ,value"
        7
        14
        14
        "value"
        "value"
        ""
        "sym"
        8
        0)
      (lsp-completion-context-at-end-is?
        "(outer [x ))"
        0
        12
        12
        ""
        ""
        ""
        ""
        -1
        -1))
    (io.panic "lsp-completion-context-literals failed")))

(test
  lsp-completion-context-position
  (unless
    (let
      [unicode : String "😀 (fo"]
      [crlf : String "x\r\n(fo"]
      [utf16-ok : bool false]
      [utf8-ok : bool false]
      [middle-missing : bool false]
      [crlf-ok : bool false]
      (lsp.lsp-position-encoding-use-utf16!)
      (set!
        utf16-ok
        (lsp-completion-context-is?
          (lsp.lsp-completion-context-at-position unicode 0 6)
          1
          8
          6
          6
          "fo"
          "fo"
          ""
          "fo"
          5
          0))
      (set!
        middle-missing
        (and
          (lsp-completion-context-missing?
            (lsp.lsp-completion-context-at-position unicode 0 1))
          (lsp-completion-context-missing?
            (lsp.lsp-completion-context-at-position unicode 0 7))
          (lsp-completion-context-missing?
            (lsp.lsp-completion-context-at-position unicode 1 0))))
      (set!
        crlf-ok
        (lsp-completion-context-is?
          (lsp.lsp-completion-context-at-position crlf 1 3)
          1
          6
          4
          4
          "fo"
          "fo"
          ""
          "fo"
          3
          0))
      (lsp.lsp-position-encoding-use-utf8!)
      (set!
        utf8-ok
        (lsp-completion-context-is?
          (lsp.lsp-completion-context-at-position unicode 0 8)
          1
          8
          6
          6
          "fo"
          "fo"
          ""
          "fo"
          5
          0))
      (lsp.lsp-position-encoding-use-utf16!)
      (and utf16-ok utf8-ok middle-missing crlf-ok))
    (io.panic "lsp-completion-context-position failed")))

;; `\n`, `\r\n` and a lone `\r` each end one line (source_text's rule): the
;; same text in all three spellings maps positions, line text and folds alike.
(define (lsp-line-terminator-positions-ok? [text : String] [e-offset : i64]) : bool
  (let
    [cache : lsp.LspLineColCache (lsp.LspLineColCache -1 1 1)]
    [at : lsp.LspLineCol
      (lsp.lsp-line-col-cache-at-offset! (&mut cache) text e-offset)]
    (and
      (= (lsp.lsp-offset-at-position text 2 2) e-offset)
      (= (lsp.lsp-offset-at-position text 1 9) (- e-offset 3))
      (match (lsp.lsp-offset-at-position-checked text 2 2)
        [(Found offset) (= offset e-offset)]
        [Missing false])
      (match (lsp.lsp-offset-at-position-checked text 3 0)
        [(Found _) false]
        [Missing true])
      (= at.line 3)
      (= at.col 3)
      (string.eq (lsp.lsp-line-text-at text 1) "cd"))))

(define (lsp-line-terminator-fold [text : (& text str)]) : lvf.LspFoldRange
  (let
    [folds : lvf.LspFoldRanges (lsp.lsp-fold-ranges-scan text)]
    (lvf.lsp-fold-ranges-get (& folds) 0 (lsp.lsp-fold-range-fallback))))

(define (lsp-line-terminator-fold-is? [text : (& text str)]) : bool
  (let
    [fold : lvf.LspFoldRange (lsp-line-terminator-fold text)]
    (and (= fold.start-line 1) (= fold.end-line 3) (= fold.end-char 4))))

(test
  lsp-line-terminator-positions
  (unless
    (and
      (lsp-line-terminator-positions-ok? "ab\ncd\n  ef" 8)
      (lsp-line-terminator-positions-ok? "ab\r\ncd\r\n  ef" 10)
      (lsp-line-terminator-positions-ok? "ab\rcd\r  ef" 8)
      (string.eq (lsp.lsp-line-at "ab\ncd\n  ef" 2) "cd")
      (string.eq (lsp.lsp-line-at "ab\r\ncd\r\n  ef" 2) "cd")
      (string.eq (lsp.lsp-line-at "ab\r\ncd\r\n  ef" 3) "  ef")
      (string.eq (lsp.lsp-line-at "ab\r\ncd\r\n" 3) "")
      (string.eq (lsp.lsp-line-at "ab\rcd\r  ef" 2) "cd")
      (lsp-line-terminator-fold-is? "(define (f)\n  1\n  2)\n")
      (lsp-line-terminator-fold-is? "(define (f)\r\n  1\r\n  2)\r\n")
      (lsp-line-terminator-fold-is? "(define (f)\r  1\r  2)\r"))
    (io.panic "lsp-line-terminator-positions failed")))

(test
  lsp-call-context-boundaries
  (unless
    (and
      (lsp-call-context-is? (lsp.lsp-call-context-at-offset "(zero)" 5) 0 1 5 0)
      (lsp-call-context-is?
        (lsp.lsp-call-context-at-offset "(one value)" 10)
        0
        1
        4
        0)
      (lsp-call-context-is?
        (lsp.lsp-call-context-at-offset "(one value )" 11)
        0
        1
        4
        1)
      (lsp-call-context-is?
        (lsp.lsp-call-context-at-offset "(many a b c)" 11)
        0
        1
        5
        2)
      (lsp-call-context-is?
        (lsp.lsp-call-context-at-offset "(many a b c )" 12)
        0
        1
        5
        3)
      (lsp-call-context-is?
        (lsp.lsp-call-context-at-offset "(define (f) : (Ptr i64) " 24)
        0
        1
        7
        3)
      (lsp-call-context-is?
        (lsp.lsp-call-context-at-offset "(head tail)" 5)
        0
        1
        5
        0)
      (lsp-call-context-is?
        (lsp.lsp-call-context-at-offset "(head tail)" 6)
        0
        1
        5
        0)
      (lsp-call-context-missing?
        (lsp.lsp-call-context-at-offset "(head tail)" 4))
      (lsp-call-context-missing?
        (lsp.lsp-call-context-at-offset "(head tail)" 11))
      (lsp-call-context-missing?
        (lsp.lsp-call-context-at-offset "(head tail)" -1))
      (lsp-call-context-missing?
        (lsp.lsp-call-context-at-offset "(head tail)" 12)))
    (io.panic "lsp-call-context-boundaries failed")))

(test
  lsp-call-context-nesting
  (unless
    (and
      (lsp-call-context-is?
        (lsp.lsp-call-context-at-offset "(outer (inner x " 16)
        7
        8
        13
        1)
      (lsp-call-context-is?
        (lsp.lsp-call-context-at-offset "(outer [x y " 12)
        0
        1
        6
        0)
      (lsp-call-context-is?
        (lsp.lsp-call-context-at-offset "(outer (inner x))" 16)
        0
        1
        6
        0)
      (lsp-call-context-is?
        (lsp.lsp-call-context-at-offset "(outer (inner x) " 17)
        0
        1
        6
        1)
      (lsp-call-context-is?
        (lsp.lsp-call-context-at-offset "(multi\n first\n second " 22)
        0
        1
        6
        2))
    (io.panic "lsp-call-context-nesting failed")))

(test
  lsp-call-context-lexical-and-malformed
  (unless
    (and
      (lsp-call-context-is?
        (lsp.lsp-call-context-at-offset "(outer \"x ) \\\" y\" next " 23)
        0
        1
        6
        2)
      (lsp-call-context-is?
        (lsp.lsp-call-context-at-offset "(outer \"line\n) still\" next " 27)
        0
        1
        6
        2)
      (lsp-call-context-is?
        (lsp.lsp-call-context-at-offset "(outer first ; ) ]\n second " 27)
        0
        1
        6
        2)
      (lsp-call-context-is?
        (lsp.lsp-call-context-at-offset "(outer '(' ')' '[' ']' " 23)
        0
        1
        6
        4)
      (lsp-call-context-is?
        (lsp.lsp-call-context-at-offset "(outer 'x `(inner y) ,z ,@w " 28)
        0
        1
        6
        4)
      (lsp-call-context-is?
        (lsp.lsp-call-context-at-offset "(outer a ' " 11)
        0
        1
        6
        1)
      (lsp-call-context-is?
        (lsp.lsp-call-context-at-offset "(outer a 'x " 12)
        0
        1
        6
        2)
      (lsp-call-context-is?
        (lsp.lsp-call-context-at-offset "(outer [x]tail" 14)
        0
        1
        6
        1)
      (lsp-call-context-is?
        (lsp.lsp-call-context-at-offset "(outer \"tail\\" 13)
        0
        1
        6
        0)
      (lsp-call-context-is?
        (lsp.lsp-call-context-at-offset "(outer x ; ]" 12)
        0
        1
        6
        1)
      (lsp-call-context-is?
        (lsp.lsp-call-context-at-offset "(outer first ] (later x " 24)
        15
        16
        21
        1)
      (lsp-call-context-is?
        (lsp.lsp-call-context-at-offset ")))(safe x " 11)
        3
        4
        8
        1)
      (lsp-call-context-missing?
        (lsp.lsp-call-context-at-offset "(outer [x ))" 12)))
    (io.panic "lsp-call-context-lexical-and-malformed failed")))

(define (lsp-definition-smoke-ok?) : bool
  (and
    (= (sem.compiler-semantic-source-utf16-col-at-offset "λ€𝄞foo" 9) 5)
    (= (sem.compiler-semantic-source-utf16-col-at-offset "λ€𝄞foo" 12) 8)
    (not (lsp.lsp-symbol-in-quoted-data? "(if true false)" 1))
    (lsp.lsp-symbol-in-quoted-data? "(quote if)" 7)
    (lsp.lsp-symbol-in-quoted-data? "(quote (if true false))" 8)
    (lsp.lsp-symbol-in-quoted-data? "'if" 1)
    (lsp.lsp-symbol-in-quoted-data? "`if" 1)))

(test
  lsp.lsp-signature-type-components
  (unless
    (let
      [parts : lsp_svec.Vec
        (lsp.lsp-signature-type-components
          "(-> i64 (Tuple i64 bool) (-> bool bool) unit)")]
      [zero : lsp_svec.Vec (lsp.lsp-signature-type-components "(-> i64)")]
      [plain : lsp_svec.Vec (lsp.lsp-signature-type-components "i64")]
      [unbalanced : lsp_svec.Vec
        (lsp.lsp-signature-type-components "(-> (Tuple i64 bool i64)")]
      (and
        (= (lsp_svec.len (& parts)) 4)
        (string.eq (lsp_svec.get (& parts) 0 "") "i64")
        (string.eq (lsp_svec.get (& parts) 1 "") "(Tuple i64 bool)")
        (string.eq (lsp_svec.get (& parts) 2 "") "(-> bool bool)")
        (string.eq (lsp_svec.get (& parts) 3 "") "unit")
        (= (lsp_svec.len (& zero)) 1)
        (string.eq (lsp_svec.get (& zero) 0 "") "i64")
        (= (lsp_svec.len (& plain)) 0)
        (= (lsp_svec.len (& unbalanced)) 0)))
    (io.panic "lsp-signature-type-components failed")))

(test
  lsp-signature-label-offsets
  (unless
    (let
      [labels : lsp_svec.Vec (lsp_svec.new)]
      (lsp_svec.push-ref! (&mut labels) "[λ : i64]")
      (lsp_svec.push-ref! (&mut labels) "(Tuple i64 bool)")
      (let
        [rendered : String
          (json.stringify
            (lsp.lsp-json-array
              (lsp.lsp-signature-parameter-information-list
                (& labels)
                0
                (lsp.lsp-signature-utf16-length "(λ-call"))))]
        (string.eq rendered "[{\"label\":[8,17]},{\"label\":[18,34]}]")))
    (io.panic "lsp-signature-label-offsets failed")))

(test
  lsp-signature-active-parameter
  (unless
    (let
      [index : sem.CompilerSemanticSourceIndex
        (sem.compiler-semantic-source-index-empty)]
      [definition : sem.CompilerSemanticRecord
        (sem.compiler-semantic-record-fallback)]
      [two : lsp_svec.Vec (lsp_svec.new)]
      [zero : lsp_svec.Vec (lsp_svec.new)]
      (lsp_svec.push-ref! (&mut two) "i64")
      (lsp_svec.push-ref! (&mut two) "bool")
      (lsp_svec.push-ref! (&mut two) "unit")
      (lsp_svec.push-ref! (&mut zero) "i64")
      (let
        [active : String
          (json.stringify
            (lsp.lsp-signature-help-result
              (& index)
              "(call"
              (lsp.LspCallContext 0 1 5 1)
              (lsp.lsp-global-shared-view definition)
              (& two)))]
        [excess : String
          (json.stringify
            (lsp.lsp-signature-help-result
              (& index)
              "(call"
              (lsp.LspCallContext 0 1 5 2)
              (lsp.lsp-global-shared-view definition)
              (& two)))]
        [empty : String
          (json.stringify
            (lsp.lsp-signature-help-result
              (& index)
              "(zero"
              (lsp.LspCallContext 0 1 5 0)
              definition
              (& zero)))]
        [active-needle : String "\"activeParameter\":1"]
        [field-needle : String "activeParameter"]
        (and
          (string.contains (& active) (& active-needle))
          (not (string.contains (& excess) (& field-needle)))
          (not (string.contains (& empty) (& field-needle))))))
    (io.panic "lsp-signature-active-parameter failed")))

(test
  lsp-signature-capability
  (unless
    (let
      [rendered : String (json.stringify (lsp.lsp-initialize-result))]
      [expected : String
        "\"signatureHelpProvider\":{\"triggerCharacters\":[\" \"],\"retriggerCharacters\":[\")\"]}"]
      (string.contains (& rendered) (& expected)))
    (io.panic "lsp-signature-capability failed")))

(define (lsp-completion-test-candidate
  [label : String]
  [match-rank : i64]
  [source-rank : i64]
  [namespace-rank : i64]
  [stable-key : String]) : lsp.LspCompletionCandidate
  (let
    [insert-text : String (string.copy (& label))]
    (lsp.LspCompletionCandidate
      match-rank
      source-rank
      namespace-rank
      6
      label
      ""
      ""
      ""
      ""
      0
      0
      stable-key
      insert-text)))

(define (lsp-completion-provider-smoke-ok?) : bool
  (let
    [ordered : lsp.LspCompletionResults (lsp.lsp-completion-results-new)]
    [capped : lsp.LspCompletionResults (lsp.lsp-completion-results-new)]
    (lsp.lsp-completion-results-insert!
      (&mut ordered)
      (lsp-completion-test-candidate "beta" 1 1 0 "beta"))
    (lsp.lsp-completion-results-insert!
      (&mut ordered)
      (lsp-completion-test-candidate "alpha" 1 2 0 "alpha-import"))
    (lsp.lsp-completion-results-insert!
      (&mut ordered)
      (lsp-completion-test-candidate "alpha" 1 0 0 "alpha-local"))
    ;; A repeated stable semantic identity never produces another item.
    (lsp.lsp-completion-results-insert!
      (&mut ordered)
      (lsp-completion-test-candidate "duplicate-label" 0 0 0 "alpha-local"))
    (for [index (iterator.range 0 (+ lsp.lsp-completion-result-limit 1))]
      (lsp.lsp-completion-results-insert!
        (&mut capped)
        (lsp-completion-test-candidate
          (string.concat3-borrowed "item-" (string.int->string index) "")
          1
          4
          0
          (string.concat3-borrowed "cap-" (string.int->string index) ""))))
    (and
      (= ordered.len 3)
      (string.eq
        (lsp.lsp-completion-results-get (& ordered) 0).stable-key
        "alpha-local")
      (string.eq
        (lsp.lsp-completion-results-get (& ordered) 1).stable-key
        "beta")
      (string.eq
        (lsp.lsp-completion-results-get (& ordered) 2).stable-key
        "alpha-import")
      (= capped.len lsp.lsp-completion-result-limit)
      capped.incomplete
      (string.eq
        (lsp.lsp-completion-module-next-segment "stdlib.string" "")
        "stdlib")
      (string.eq
        (lsp.lsp-completion-module-next-segment "stdlib.string" "stdlib")
        "string")
      (string.eq
        (lsp.lsp-completion-module-next-segment
          "compiler.parse.core"
          "compiler")
        "parse")
      (string.eq
        (lsp.lsp-completion-module-next-segment "stdlib.string" "compiler")
        "")
      (string.eq
        (lsp.lsp-completion-rendered-type-owner-name "app.main/AB")
        "app.main/AB")
      (string.eq
        (lsp.lsp-completion-rendered-type-owner-name "(& app.main/AB)")
        "app.main/AB")
      (string.eq
        (lsp.lsp-completion-rendered-type-owner-name "(& lifetime app.main/AB)")
        "app.main/AB")
      (string.eq
        (lsp.lsp-completion-rendered-type-owner-name
          "(Region phase (& lifetime (app.main/RefBox lifetime)))")
        "app.main/RefBox"))))

(test
  lsp-completion-provider-ranking-dedup-cap
  (unless
    (lsp-completion-provider-smoke-ok?)
    (io.panic "lsp-completion-provider-ranking-dedup-cap failed")))

(test
  lsp-rename-module-move-probe
  (unless
    (and
      (match (lsp.lsp-rename-module-move-from-probe
        "/workspace/old.tl"
        "/outside/new.tl"
        false
        (OkIoBool false))
        [(Err message)
          (string.eq
            message
            "Renamed module path would leave the editable workspace")]
        [(Ok _) false])
      (match (lsp.lsp-rename-module-move-from-probe
        "/workspace/old.tl"
        "/workspace/new.tl"
        true
        (ErrIoBool (IoInvalidPath "/workspace/new.tl")))
        [(Err message)
          (string.eq message "Cannot validate the renamed module destination")]
        [(Ok _) false])
      (match (lsp.lsp-rename-module-move-from-probe
        "/workspace/old.tl"
        "/workspace/new.tl"
        true
        (OkIoBool true))
        [(Err message)
          (string.eq message "Renamed module source path already exists")]
        [(Ok _) false])
      (match (lsp.lsp-rename-module-move-from-probe
        "/workspace/old.tl"
        "/workspace/new.tl"
        true
        (OkIoBool false))
        [(Ok move)
          (match move
            [(Found old-path new-path)
              (and
                (string.eq old-path "/workspace/old.tl")
                (string.eq new-path "/workspace/new.tl"))]
            [(Missing) false])]
        [(Err _) false]))
    (io.panic "lsp-rename-module-move-probe failed")))

(test
  lsp-rename-module-move-append
  (unless
    (let
      [missing-changes : json.JsonSeq
        (lsp.lsp-rename-append-module-move
          (lsp.lsp-json-list-cons
            (lsp.lsp-json-obj "kind" (JsonString "text"))
            (json.list-empty))
          Missing)]
      [found-changes : json.JsonSeq
        (lsp.lsp-rename-append-module-move
          (lsp.lsp-json-list-cons
            (lsp.lsp-json-obj "kind" (JsonString "text"))
            (json.list-empty))
          (Found "/old.tl" "/new.tl"))]
      [missing-count : i64 (json.list-count-ref (& missing-changes))]
      [found-count : i64 (json.list-count-ref (& found-changes))]
      [missing-rendered : String
        (json.stringify (lsp.lsp-json-array missing-changes))]
      [found-rendered : String
        (json.stringify (lsp.lsp-json-array found-changes))]
      (and
        (= missing-count 1)
        (= found-count 2)
        (string.eq missing-rendered "[{\"kind\":\"text\"}]")
        (string.eq
          found-rendered
          "[{\"kind\":\"text\"},{\"kind\":\"rename\",\"oldUri\":\"file:///old.tl\",\"newUri\":\"file:///new.tl\"}]")))
    (io.panic "lsp-rename-module-move-append failed")))

(define (lsp-workspace-index-declaration-count
  [index : (& index lvf.LspWorkspaceIndex)]) : i64
  (let
    [count : i64 0]
    (for [source-index
      (iterator.range 0 (lsp.lsp-workspace-sources-len (& index.sources)))]
      (let
        [source : lvf.LspWorkspaceSource
          (lsp.lsp-workspace-sources-get (& index.sources) source-index)]
        (+= count (lsp_decl_vec.len (& source.decls)))))
    count))

(define (lsp-workspace-index-declaration-at
  [index : (& index lvf.LspWorkspaceIndex)]
  [wanted : i64]) : lvf.LspWorkspaceDeclLookup
  (if (< wanted 0)
    Missing
    (let
      [source-index : i64 0]
      [offset : i64 wanted]
      [result : lvf.LspWorkspaceDeclLookup Missing]
      [done : bool false]
      (while (and
        (< source-index (lsp.lsp-workspace-sources-len (& index.sources)))
        (not done))
        (let
          [source : lvf.LspWorkspaceSource
            (lsp.lsp-workspace-sources-get (& index.sources) source-index)]
          [decls : lsp_decl_vec.Vec source.decls]
          [count : i64 (lsp_decl_vec.len (& decls))]
          (if (< offset count)
            (begin
              (set!
                result
                (Found
                  (lvf.LspWorkspaceDeclRow
                    source.root-uri
                    source.root-path
                    source.uri
                    source.path
                    source.module
                    source.explicit-module
                    source.overlay
                    (lvf.lsp-decl-entry-clone
                      (lvf.lsp-decl-vec-ref (& decls) offset)))))
              (set! done true))
            (begin
              (-= offset count)
              (+= source-index 1)))))
      result)))

(define (lsp-server-state-declaration-count
  [state : (& state lvf.LspServerState)]) : i64
  (lsp-workspace-index-declaration-count (& state.workspace)))

(define (lsp-server-state-declaration-at
  [state : (& state lvf.LspServerState)]
  [index : i64]) : lvf.LspWorkspaceDeclLookup
  (lsp-workspace-index-declaration-at (& state.workspace) index))

(define (lsp-document-symbols-for-text [text : String]) : json.Json
  (let
    [decls : lsp_decl_vec.Vec (lsp.lsp-scan-decls (& text))]
    [count : i64 (lsp_decl_vec.len (& decls))]
    [items : json.JsonSeq (json.list-empty)]
    (for [i (iterator.range 0 count)]
      (let
        [entry : (& decls lvf.LspDeclEntry)
          (lvf.lsp-decl-vec-ref (& decls) (- count (+ i 1)))]
        (set!
          items
          (json.list-cons
            (lsp.lsp-json-obj
              "name"
              (JsonString (string.copy (& entry.name)))
              "kind"
              (lsp.lsp-json-number entry.symbol-kind)
              "range"
              (lsp.lsp-decl-entry-form-range-json entry)
              "selectionRange"
              (lsp.lsp-decl-selection-range-json entry))
            items))))
    (lsp.lsp-json-array items)))

(define (lsp-typecheck-tool-session-preserves-program-cache-ok?) : bool
  (compiler_load.compiler-load-session-cache-disable-for-test!)
  (compiler_load.compiler-load-session-cache-enable!)
  (compiler_load.compiler-load-session-program-cache-enable!)
  (lsp.lsp-typecheck-tool-session-before!)
  (lsp.lsp-typecheck-tool-session-after!)
  (let
    [enabled-ok : bool
      (compiler_load.compiler-load-session-program-cache-enabled?)]
    (compiler_load.compiler-load-session-program-cache-disable!)
    (lsp.lsp-typecheck-tool-session-before!)
    (lsp.lsp-typecheck-tool-session-after!)
    (let
      [disabled-ok : bool
        (not (compiler_load.compiler-load-session-program-cache-enabled?))]
      (compiler_load.compiler-load-session-cache-disable-for-test!)
      (and enabled-ok disabled-ok))))

(define (lsp-frame-session-cache-smoke-ok?) : bool
  (compiler_load.compiler-load-session-cache-disable-for-test!)
  (lsp.lsp-frame-session-cache-enable!)
  (let
    [ok : bool (compiler_load.compiler-load-session-cache-enabled?)]
    (compiler_load.compiler-load-session-cache-disable-for-test!)
    ok))

(test
  lsp-patch-text-smoke
  (unless
    (let
      [text : String "(define (foo) : i64 1)"]
      (match (lsp.lsp-patch-text text "1" "2")
        [(Ok replaced) (string.eq replaced "(define (foo) : i64 2)")]
        [(Err _) false]))
    (io.panic "lsp-patch-text-smoke failed")))

(test
  lsp-patch-text-duplicate
  (unless
    (let
      [text : String "(define (foo) : i64 1)\n(define (bar) : i64 1)"]
      [needle : String "more than once"]
      (match (lsp.lsp-patch-text text "1" "2")
        [(Ok _) false]
        [(Err message) (string.contains (& message) (& needle))]))
    (io.panic "lsp-patch-text-duplicate failed")))

(test
  lsp-patch-text-invalid
  (unless
    (let
      [text : String "(define (foo) : i64 1)"]
      [needle : String "invalid form"]
      (match (lsp.lsp-patch-text text "1)" "1")
        [(Ok _) false]
        [(Err message) (string.contains (& message) (& needle))]))
    (io.panic "lsp-patch-text-invalid failed")))

(test
  lsp-patch-text-first-byte-collisions
  (unless
    (let
      [text : String "(define (aaaaa) : i64 1)\n(define (abc) : i64 2)"]
      [expected : String "(define (aaaaa) : i64 1)\n(define (renamed) : i64 2)"]
      (match (lsp.lsp-patch-text text "abc" "renamed")
        [(Ok replaced) (string.eq replaced expected)]
        [(Err _) false]))
    (io.panic "lsp-patch-text-first-byte-collisions failed")))

(test
  lsp-diagnostic-uris-dense
  (unless
    (let
      [empty : lvf.LspDiagnosticUris (lsp.lsp-diagnostic-uris-empty)]
      [one : lvf.LspDiagnosticUris
        (lsp.lsp-diagnostic-uris-add
          (owned_view.compiler-owned-shared-view empty)
          "one")]
      [duplicate : lvf.LspDiagnosticUris
        (lsp.lsp-diagnostic-uris-add
          (owned_view.compiler-owned-shared-view one)
          "one")]
      [two : lvf.LspDiagnosticUris
        (lsp.lsp-diagnostic-uris-add
          (owned_view.compiler-owned-shared-view duplicate)
          "two")]
      [many0 : lvf.LspDiagnosticUris (lsp.lsp-diagnostic-uris-add two "three")]
      [many1 : lvf.LspDiagnosticUris (lsp.lsp-diagnostic-uris-add many0 "four")]
      [many : lvf.LspDiagnosticUris (lsp.lsp-diagnostic-uris-add many1 "five")]
      (and
        (= (lsp.lsp-diagnostic-uris-len empty) 0)
        (= (lsp.lsp-diagnostic-uris-len one) 1)
        (= (lsp.lsp-diagnostic-uris-len duplicate) 1)
        (= (lsp.lsp-diagnostic-uris-len many) 5)
        (lsp.lsp-diagnostic-uris-contains? many "one")
        (lsp.lsp-diagnostic-uris-contains? many "five")
        (not (lsp.lsp-diagnostic-uris-contains? many "missing"))
        (string.eq (lsp.lsp-diagnostic-uris-get many 0) "one")
        (string.eq (lsp.lsp-diagnostic-uris-get many 4) "five")))
    (io.panic "lsp diagnostic URI empty/one/many/duplicate smoke failed")))

(test
  lsp-validate-forms-smoke
  (unless
    (lsp-validate-forms-smoke-ok?)
    (io.panic "lsp-validate-forms-smoke failed")))

(test
  lsp-validate-forms-line-context
  (unless
    (lsp-validate-forms-line-context-ok?)
    (io.panic "lsp-validate-forms-line-context failed")))

(test
  lsp-validate-forms-codes
  (unless
    (lsp-validate-forms-codes-ok?)
    (io.panic "lsp-validate-forms-codes failed")))

(test
  lsp-documents-open-retention
  (unless
    (lsp-documents-open-retention-smoke-ok?)
    (io.panic "lsp-documents-open-retention failed")))

(test
  lsp-semantic-snapshot-lifecycle
  (unless
    (lsp-semantic-snapshot-lifecycle-smoke-ok?)
    (io.panic "lsp-semantic-snapshot-lifecycle failed")))

(test
  lsp-declaration-context-smoke
  (unless
    (let
      [text : String
        "(define (n00) : i64 0)\n(define (n01) : i64 1)\n(define (n02) : i64 2)\n(define (n03) : i64 3)\n(define (n04) : i64 4)\n(define (n05) : i64 5)\n(define (n06) : i64 6)\n(define (n07) : i64 7)\n(define (n08) : i64 8)\n(define (n09) : i64 9)\n(define (n10) : i64 10)\n(define (n11) : i64 11)\n(define (n12) : i64 12)\n(define (n13) : i64 13)\n(define (n14) : i64 14)\n(define (n15) : i64 15)\n(define (n16) : i64 16)\n(define (n17) : i64 17)\n(define (n18) : i64 18)\n(define (n19) : i64 19)\n(define (n20) : i64 20)\n(define (n21) : i64 21)\n(define (n22) : i64 22)\n(define (n23) : i64 23)\n(define (n24) : i64 24)\n(define (n25) : i64 25)\n(define (n26) : i64 26)\n(define (n27) : i64 27)\n(define (n28) : i64 28)\n(define (n29) : i64 29)\n(define (n30) : i64 30)\n(define (n31) : i64 31)\n(define (n32) : i64 32)\n(define (n33) : i64 33)\n"]
      [decls : lsp_decl_vec.Vec (lsp.lsp-scan-decls text)]
      [context-text : String
        (json.stringify (lsp.lsp-declaration-context-json decls "n3x"))]
      [all-name-count-fragment : String "\"allNameCount\":34"]
      [truncated-fragment : String "\"allNamesTruncated\":true"]
      [limit-fragment : String "\"allNameLimit\":32"]
      [similar-fragment : String "\"similarNames\":[\"n30\""]
      (and
        (lsp.lsp-decl-name-similar? "foz" "foo")
        (not (lsp.lsp-decl-name-similar? "zzz" "foo"))
        (string.contains (& context-text) (& all-name-count-fragment))
        (string.contains (& context-text) (& truncated-fragment))
        (string.contains (& context-text) (& limit-fragment))
        (string.contains (& context-text) (& similar-fragment))))
    (io.panic "lsp-declaration-context-smoke failed")))

;; Find start of the top-level form containing offset.
;; Scans forward tracking depth; a '(' at depth 0 is a top-level form.
;; Returns -1 if offset is not inside any top-level form.
(define (lsp-find-top-level-form-at-offset [text : (& text str)] [offset : i64]) : i64
  (let
    [n : i64 (string.string-length text)]
    (if (or (< offset 0) (>= offset n))
      -1
      (let
        [i : i64 0]
        [depth : i64 0]
        [current-start : i64 -1]
        [result : i64 -1]
        (while (and (< i n) (= result -1))
          (let
            [c : char (string.string-ref text i)]
            (if (= c (string.string-ref "(" 0))
              (begin
                (if (= depth 0)
                  (set! current-start i)
                  unit)
                (+= depth 1))
              (if (= c (string.string-ref ")" 0))
                (when
                  (> depth 0)
                  (-= depth 1)
                  (if (= depth 0)
                    (if (and (>= offset current-start) (<= offset i))
                      (set! result current-start)
                      unit)
                    unit))
                unit))
            (+= i 1)))
        result))))

(define (lsp-replace-form-at-position
  [text : String]
  [line : i64]
  [col : i64]
  [new-text : String]) : lsp.LspEditResult
  (lsp.lsp-replace-form-at-position-with-decls
    (owned_view.compiler-owned-shared-view text)
    (lsp.lsp-scan-decls text)
    line
    col
    new-text))

(define (lsp-is-whitespace [c : char]) : bool
  (source_text.source-text-space? c))

;; Helper: Extract function name from a define or defmacro form.
(define (lsp-extract-define-name [text : String]) : String
  (let
    [n : i64 (string.string-length text)]
    (when (= n 0) (return ""))
    (let
      [open : i64 (source_text.source-text-skip-space text 0 n)]
      (when
        (or
          (>= open n)
          (!= (string.string-ref text open) (string.string-ref "(" 0)))
        (return ""))
      (let
        [kw-start : i64 (source_text.source-text-skip-space text (+ open 1) n)]
        [kw-end : i64 0]
        [kw : String ""]
        (set! kw-end (lsp.lsp-scan-ident text kw-start n))
        (when (= kw-end kw-start) (return ""))
        (set! kw (string.substring text kw-start (- kw-end kw-start)))
        (when
          (not (or (string.eq kw "define") (string.eq kw "defmacro")))
          (return ""))
        (let
          [name-start : i64 (source_text.source-text-skip-space text kw-end n)]
          (when (>= name-start n) (return ""))
          (if (= (string.string-ref text name-start) (string.string-ref "(" 0))
            (set!
              name-start
              (source_text.source-text-skip-space text (+ name-start 1) n))
            unit)
          (let
            [name-end : i64 (lsp.lsp-scan-ident text name-start n)]
            (if (= name-end name-start)
              ""
              (string.substring text name-start (- name-end name-start)))))))))

;; Helper: Search outward from a position to find a define/defmacro form and extract its name.
(define (lsp-find-define-name-outward [text : String] [search-offset : i64]) : String
  (if (< search-offset 0)
    ""
    (let
      [form-start : i64 (lsp.lsp-find-form-at-offset text search-offset)]
      (if (= form-start -1)
        ""
        (let
          [form-end : i64 (lsp.lsp-find-form-end-at-offset text form-start)]
          (if (= form-end -1)
            ""
            (let
              [form-text : String
                (string.substring text form-start (- form-end form-start))]
              [name : String (lsp-extract-define-name form-text)]
              (if (= (string.string-length name) 0)
                (lsp-find-define-name-outward text (- form-start 1))
                name))))))))

;; Helper: Find form at position and extract its name.
(define (lsp-find-and-extract-name [text : String] [line : i64] [col : i64]) : String
  (if (or (< line 0) (< col 0))
    ""
    (let
      [offset : i64 (lsp.lsp-offset-at-position text line col)]
      (if (>= offset (string.string-length text))
        ""
        (lsp-find-define-name-outward text offset)))))

(define (lsp-test-scan-decls [text : (& text str)]) : lsp_decl_vec.Vec
  (let
    [copy : String (string.copy text)]
    (lsp.lsp-scan-decls copy)))

(define (lsp-test-path1 [a : String]) : json.JsonSeq
  (lsp.lsp-json-list-cons (JsonString a) (json.list-empty)))

(define (lsp-test-path3 [a : String] [b : String] [c : String]) : json.JsonSeq
  (lsp.lsp-json-list-cons
    (JsonString a)
    (lsp.lsp-json-list-cons
      (JsonString b)
      (lsp.lsp-json-list-cons (JsonString c) (json.list-empty)))))

(define (lsp-test-path4 [a : String] [b : String] [c : String] [d : String]) : json.JsonSeq
  (lsp.lsp-json-list-cons
    (JsonString a)
    (lsp.lsp-json-list-cons
      (JsonString b)
      (lsp.lsp-json-list-cons
        (JsonString c)
        (lsp.lsp-json-list-cons (JsonString d) (json.list-empty))))))

(define (lsp-nested-path-test-text) : String
  "(define (foo [x : i64]) : i64
  (let [value : i64 1]
    (match x
      [(Ok value) value]
      [_ value])))")

(define (lsp-workspace-symbol-test-decl [name : String] [line : i64]) : lvf.LspDeclEntry
  (let
    [name-length : i64 (string.string-length name)]
    (lvf.LspDeclEntry
      "function"
      name
      line
      2
      name-length
      line
      1
      line
      (+ name-length 2)
      12
      false)))

(define (lsp-workspace-symbol-test-source
  [uri : String]
  [module : String]
  [decls : lsp_decl_vec.Vec]) : lvf.LspWorkspaceSource
  (lvf.LspWorkspaceSource
    "file:///workspace"
    "/workspace"
    (string.copy (& uri))
    uri
    module
    true
    false
    decls))

(define (lsp-workspace-symbol-test-candidate-name
  [results : (& results lsp.LspWorkspaceSymbolResults)]
  [index : i64]) : String
  (let
    [candidate : lsp.LspWorkspaceSymbolCandidate
      (lsp.lsp-workspace-symbol-results-get results index)]
    (string.copy (& candidate.row.decl.name))))

(define (lsp-workspace-symbol-test-candidate-module
  [results : (& results lsp.LspWorkspaceSymbolResults)]
  [index : i64]) : String
  (let
    [candidate : lsp.LspWorkspaceSymbolCandidate
      (lsp.lsp-workspace-symbol-results-get results index)]
    (string.copy (& candidate.row.module))))

(define (lsp-workspace-symbol-test-candidate-line
  [results : (& results lsp.LspWorkspaceSymbolResults)]
  [index : i64]) : i64
  (let
    [candidate : lsp.LspWorkspaceSymbolCandidate
      (lsp.lsp-workspace-symbol-results-get results index)]
    candidate.row.decl.name-line))

(test
  lsp-workspace-symbol-ranking
  (unless
    (let
      [z-decls : lsp_decl_vec.Vec (lsp_decl_vec.new)]
      [a-decls : lsp_decl_vec.Vec (lsp_decl_vec.new)]
      [sources : lvf.LspWorkspaceSources (lsp.lsp-workspace-sources-new)]
      ;; Deliberately insert in the reverse of the required result order.
      (lsp_decl_vec.push-ref!
        (&mut z-decls)
        (lsp-workspace-symbol-test-decl "mytarget" 4))
      (lsp_decl_vec.push-ref!
        (&mut z-decls)
        (lsp-workspace-symbol-test-decl "targetPrefix" 3))
      (lsp_decl_vec.push-ref!
        (&mut z-decls)
        (lsp-workspace-symbol-test-decl "target" 2))
      (lsp_decl_vec.push-ref!
        (&mut z-decls)
        (lsp-workspace-symbol-test-decl "Target" 1))
      (lsp_decl_vec.push-ref!
        (&mut a-decls)
        (lsp-workspace-symbol-test-decl "target" 5))
      (lsp.lsp-workspace-sources-push!
        (&mut sources)
        (lsp-workspace-symbol-test-source "file:///z.tl" "z.module" z-decls))
      (lsp.lsp-workspace-sources-push!
        (&mut sources)
        (lsp-workspace-symbol-test-source "file:///a.tl" "a.module" a-decls))
      (let
        [workspace : lvf.LspWorkspaceIndex
          (lvf.LspWorkspaceIndex
            (lsp.lsp-workspace-roots-new)
            sources
            (lsp.lsp-default-compiler-options))]
        [ranked : lsp.LspWorkspaceSymbolResults
          (lsp.lsp-workspace-symbol-query (& workspace) "target")]
        [all : lsp.LspWorkspaceSymbolResults
          (lsp.lsp-workspace-symbol-query (& workspace) "")]
        [rendered : String
          (json.stringify
            (lsp.lsp-workspace-symbol-result-json (& workspace) "target"))]
        [exact-rendered : String
          (json.stringify
            (lsp.lsp-project-search-result-json (& workspace) "target"))]
        [prefix-needle : String "targetPrefix"]
        [substring-needle : String "mytarget"]
        [location-needle : String "\"location\":{\"uri\":\"file:///a.tl\""]
        [container-needle : String "\"containerName\":\"a.module\""]
        (and
          (= (lsp.lsp-workspace-symbol-results-len (& ranked)) 4)
          (string.eq
            (lsp-workspace-symbol-test-candidate-name (& ranked) 0)
            "target")
          (string.eq
            (lsp-workspace-symbol-test-candidate-module (& ranked) 0)
            "a.module")
          (string.eq
            (lsp-workspace-symbol-test-candidate-name (& ranked) 1)
            "target")
          (string.eq
            (lsp-workspace-symbol-test-candidate-module (& ranked) 1)
            "z.module")
          (string.eq
            (lsp-workspace-symbol-test-candidate-name (& ranked) 2)
            "targetPrefix")
          (string.eq
            (lsp-workspace-symbol-test-candidate-name (& ranked) 3)
            "mytarget")
          (= (lsp.lsp-workspace-symbol-results-len (& all)) 5)
          (string.eq
            (lsp-workspace-symbol-test-candidate-name (& all) 0)
            "Target")
          (string.contains (& rendered) (& location-needle))
          (string.contains (& rendered) (& container-needle))
          (not (string.contains (& exact-rendered) (& prefix-needle)))
          (not (string.contains (& exact-rendered) (& substring-needle))))))
    (io.panic "lsp-workspace-symbol-ranking failed")))

(test
  lsp-workspace-symbol-cap-dedup
  (unless
    (let
      [decls : lsp_decl_vec.Vec (lsp_decl_vec.with-capacity 301)]
      (for [index (iterator.range 0 300)]
        (lsp_decl_vec.push-ref!
          (&mut decls)
          (lsp-workspace-symbol-test-decl "same" (+ index 1))))
      ;; Exact duplicate source identities collapse to one result.
      (lsp_decl_vec.push-ref!
        (&mut decls)
        (lsp-workspace-symbol-test-decl "same" 1))
      (let
        [sources : lvf.LspWorkspaceSources (lsp.lsp-workspace-sources-new)]
        (lsp.lsp-workspace-sources-push!
          (&mut sources)
          (lsp-workspace-symbol-test-source "file:///many.tl" "many" decls))
        (let
          [workspace : lvf.LspWorkspaceIndex
            (lvf.LspWorkspaceIndex
              (lsp.lsp-workspace-roots-new)
              sources
              (lsp.lsp-default-compiler-options))]
          [results : lsp.LspWorkspaceSymbolResults
            (lsp.lsp-workspace-symbol-query (& workspace) "same")]
          (and
            (=
              (lsp.lsp-workspace-symbol-results-len (& results))
              lsp.lsp-workspace-symbol-result-limit)
            (= (lsp-workspace-symbol-test-candidate-line (& results) 0) 1)
            (= (lsp-workspace-symbol-test-candidate-line (& results) 255) 256)))))
    (io.panic "lsp-workspace-symbol-cap-dedup failed")))

(test
  lsp-replace-form-at-position-smoke
  (unless
    (let
      [text : String "(define (foo) : i64 1)\n(define (bar) : i64 2)"]
      (match (lsp-replace-form-at-position text 1 5 "(define (baz) : i64 3)")
        [(Ok replaced)
          (string.eq replaced "(define (foo) : i64 1)\n(define (baz) : i64 3)")]
        [(Err _) false]))
    (io.panic "lsp-replace-form-at-position-smoke failed")))

(test
  lsp-find-top-level-form-at-offset-smoke
  (unless
    (let
      [text : String "(define (foo) : i64\n  (+ 1 2))\n(define (bar) : i64 3)"]
      [text-length : i64 (string.string-length text)]
      [nested-offset : i64 (lsp.lsp-offset-at-position text 1 4)]
      [second-offset : i64 (lsp.lsp-offset-at-position text 2 9)]
      (and
        (= (lsp-find-top-level-form-at-offset text nested-offset) 0)
        (=
          (lsp-find-top-level-form-at-offset text second-offset)
          (lsp.lsp-offset-at-position text 2 0))
        (= (lsp-find-top-level-form-at-offset text -1) -1)
        (= (lsp-find-top-level-form-at-offset text text-length) -1)))
    (io.panic "lsp-find-top-level-form-at-offset-smoke failed")))

(test
  lsp-replace-form-at-position-nested-smoke
  (unless
    (let
      [text : String "(define (foo) : i64\n  (+ 1 2))\n(define (bar) : i64 3)"]
      (match (lsp-replace-form-at-position text 1 4 "(define (baz) : i64 4)")
        [(Ok replaced)
          (string.eq replaced "(define (baz) : i64 4)\n(define (bar) : i64 3)")]
        [(Err _) false]))
    (io.panic "lsp-replace-form-at-position-nested-smoke failed")))

(test
  lsp-replace-form-at-position-noop
  (unless
    (let
      [text : String "(define (foo) : i64 1)"]
      (match (lsp-replace-form-at-position text 0 22 "(define (bad) : i64 0)")
        [(Ok _) false]
        [(Err message) (string.eq message "No form found at position")]))
    (io.panic "lsp-replace-form-at-position-noop failed")))

(test
  lsp-structural-replace-by-name-smoke
  (unless
    (let
      [text : String "(define (foo) : i64 1)\n(define (bar) : i64 2)"]
      [decls : lsp_decl_vec.Vec (lsp-test-scan-decls text)]
      (match (lsp.lsp-structural-replace-text-with-decls
        text
        "bar"
        "(define (bar) : i64 42)"
        decls)
        [(Ok replaced)
          (string.eq replaced "(define (foo) : i64 1)\n(define (bar) : i64 42)")]
        [(Err _) false]))
    (io.panic "lsp-structural-replace-by-name-smoke failed")))

(test
  lsp-delete-form-by-name-smoke
  (unless
    (let
      [text : String "(define (foo) : i64 1)\n(define (bar) : i64 2)"]
      [decls : lsp_decl_vec.Vec (lsp-test-scan-decls text)]
      (match (lsp.lsp-delete-form-by-name-with-decls text "bar" decls)
        [(Ok deleted) (string.eq deleted "(define (foo) : i64 1)\n")]
        [(Err _) false]))
    (io.panic "lsp-delete-form-by-name-smoke failed")))

(test
  lsp-read-form-by-name-smoke
  (unless
    (let
      [text : String "(define (foo) : i64 1)\n(define (bar) : i64 2)"]
      [decls : lsp_decl_vec.Vec (lsp-test-scan-decls text)]
      (match (lsp.lsp-read-form-by-name-with-decls text "bar" decls)
        [(Ok form-text) (string.eq form-text "(define (bar) : i64 2)")]
        [(Err _) false]))
    (io.panic "lsp-read-form-by-name-smoke failed")))

(test
  lsp-replace-pattern-by-name-smoke
  (unless
    (let
      [text : String "(define (foo) : i64 1)\n(define (bar) : i64 2)"]
      [decls : lsp_decl_vec.Vec (lsp-test-scan-decls text)]
      (match (lsp.lsp-replace-pattern-text-with-decls text "bar" "2" "4" decls)
        [(Ok replaced)
          (string.eq replaced "(define (foo) : i64 1)\n(define (bar) : i64 4)")]
        [(Err _) false]))
    (io.panic "lsp-replace-pattern-by-name-smoke failed")))

(test
  lsp-find-path-nested-smoke
  (unless
    (let
      [text : String (lsp-nested-path-test-text)]
      [decls : lsp_decl_vec.Vec (lsp-test-scan-decls text)]
      [path : json.JsonSeq (lsp-test-path4 "foo" "let" "match" "Ok")]
      [needle : String "(Ok value)"]
      (match (lsp.lsp-lookup-form-path text decls path)
        [(Found start end name)
          (let
            [form-text : String (string.substring text start (- end start))]
            (and
              (string.eq name "Ok")
              (string.contains (& form-text) (& needle))))]
        [(Err _) false]))
    (io.panic "lsp-find-path-nested-smoke failed")))

(test
  lsp-replace-form-by-path-smoke
  (unless
    (let
      [text : String (lsp-nested-path-test-text)]
      [decls : lsp_decl_vec.Vec (lsp-test-scan-decls text)]
      [path : json.JsonSeq (lsp-test-path3 "foo" "let" "match")]
      [new-text : String "(+ x 1)"]
      [old-match : String "(match x"]
      (match (lsp.lsp-replace-form-by-path-with-decls
        text
        path
        (owned_view.compiler-owned-shared-view new-text)
        decls)
        [(Ok replaced)
          (and
            (string.contains (& replaced) (& new-text))
            (not (string.contains (& replaced) (& old-match))))]
        [(Err _) false]))
    (io.panic "lsp-replace-form-by-path-smoke failed")))

(test
  lsp-replace-body-by-path-smoke
  (unless
    (let
      [text : String (lsp-nested-path-test-text)]
      [decls : lsp_decl_vec.Vec (lsp-test-scan-decls text)]
      [path : json.JsonSeq (lsp-test-path1 "foo")]
      [new-body : String "(+ x 2)"]
      [old-match : String "(match x"]
      (match (lsp.lsp-replace-body-by-path-with-decls
        text
        path
        (owned_view.compiler-owned-shared-view new-body)
        decls)
        [(Ok replaced)
          (and
            (string.contains (& replaced) (& new-body))
            (not (string.contains (& replaced) (& old-match))))]
        [(Err _) false]))
    (io.panic "lsp-replace-body-by-path-smoke failed")))

(define (lsp-envelope-case-ok?
  [source : (& source str)]
  [expected : i64]
  [expected-id : (& expected-id str)]) : bool
  (match (json.parse source)
    [(OkJson message)
      (let
        [kind : i64
          (match (lsp.lsp-message-envelope (& message))
            [(Request) 0]
            [(Response) 1]
            [(Invalid) 2])]
        [id : String (json.stringify (lsp.lsp-invalid-request-id (& message)))]
        (and (= kind expected) (string.eq id expected-id)))]
    [(ErrJson _) false]))

(test
  lsp-json-rpc-envelope-admission
  (let
    [cases : (Array (Tuple String i64 String) 35)
      (array
        (tuple "{}" 2 "null")
        (tuple "null" 2 "null")
        (tuple "true" 2 "null")
        (tuple "42" 2 "null")
        (tuple "\"request\"" 2 "null")
        (tuple "[]" 2 "null")
        (tuple "[{}]" 2 "null")
        (tuple "{\"method\":\"shutdown\",\"id\":1}" 2 "1")
        (tuple "{\"jsonrpc\":2,\"method\":\"shutdown\",\"id\":2}" 2 "2")
        (tuple "{\"jsonrpc\":\"1.0\",\"method\":\"shutdown\",\"id\":3}" 2 "3")
        (tuple "{\"jsonrpc\":null,\"method\":\"shutdown\",\"id\":4}" 2 "4")
        (tuple "{\"jsonrpc\":\"2.0\",\"id\":\"missing\"}" 2 "\"missing\"")
        (tuple "{\"jsonrpc\":\"2.0\",\"method\":42,\"id\":5}" 2 "5")
        (tuple "{\"jsonrpc\":\"2.0\",\"method\":null,\"id\":6}" 2 "6")
        (tuple "{\"jsonrpc\":\"2.0\",\"method\":{},\"id\":7}" 2 "7")
        (tuple
          "{\"jsonrpc\":\"2.0\",\"method\":\"shutdown\",\"id\":true}"
          2
          "null")
        (tuple
          "{\"jsonrpc\":\"2.0\",\"method\":\"shutdown\",\"id\":[]}"
          2
          "null")
        (tuple
          "{\"jsonrpc\":\"2.0\",\"method\":\"shutdown\",\"id\":{}}"
          2
          "null")
        (tuple
          "{\"jsonrpc\":\"2.0\",\"method\":\"shutdown\",\"id\":8,\"params\":null}"
          0
          "8")
        (tuple
          "{\"jsonrpc\":\"2.0\",\"method\":\"shutdown\",\"id\":null}"
          0
          "null")
        (tuple
          "{\"jsonrpc\":\"2.0\",\"method\":\"unknown\",\"id\":1.5}"
          0
          "1.5")
        (tuple
          "{\"jsonrpc\":\"2.0\",\"method\":\"unknown\",\"id\":1e50}"
          0
          "1e50")
        (tuple "{\"jsonrpc\":\"2.0\",\"method\":\"initialized\"}" 0 "null")
        (tuple "{\"jsonrpc\":\"2.0\",\"method\":\"\",\"id\":9}" 0 "9")
        (tuple "{\"jsonrpc\":\"2.0\",\"id\":10,\"result\":null}" 1 "10")
        (tuple
          "{\"jsonrpc\":\"2.0\",\"id\":\"response\",\"error\":{\"code\":-32601,\"message\":\"missing\",\"data\":{}}}"
          1
          "\"response\"")
        (tuple
          "{\"jsonrpc\":\"2.0\",\"id\":11,\"result\":null,\"error\":{\"code\":-32601,\"message\":\"missing\"}}"
          2
          "11")
        (tuple
          "{\"jsonrpc\":\"2.0\",\"id\":12,\"error\":{\"code\":1.5,\"message\":\"bad\"}}"
          2
          "12")
        (tuple
          "{\"jsonrpc\":\"2.0\",\"id\":13,\"error\":{\"code\":\"bad\",\"message\":\"bad\"}}"
          2
          "13")
        (tuple
          "{\"jsonrpc\":\"2.0\",\"id\":14,\"error\":{\"code\":-32601,\"message\":42}}"
          2
          "14")
        (tuple "{\"jsonrpc\":\"2.0\",\"id\":15,\"error\":null}" 2 "15")
        (tuple "{\"jsonrpc\":\"2.0\",\"result\":null}" 2 "null")
        (tuple
          "{\"jsonrpc\":\"2.0\",\"method\":\"tl/getType\",\"params\":42,\"id\":16}"
          0
          "16")
        (tuple
          "{\"jsonrpc\":\"2.0\",\"method\":\"unknown\",\"params\":42,\"id\":17}"
          0
          "17")
        (tuple
          "{\"jsonrpc\":\"2.0\",\"id\":18,\"error\":{\"code\":99999999999999999999999999,\"message\":\"large\"}}"
          1
          "18"))]
    (for [index (iterator.range 0 (array-length cases))]
      (unless
        (lsp-envelope-case-ok?
          (tuple-ref (array-ref cases index) 0)
          (tuple-ref (array-ref cases index) 1)
          (tuple-ref (array-ref cases index) 2))
        (io.panic (string.copy (tuple-ref (array-ref cases index) 0)))))))

(define (lsp-params-case-ok?
  [method : (& method str)]
  [source : (& source str)]
  [expected-error : (& expected-error str)]) : bool
  (match (json.parse source)
    [(OkJson params)
      (match (lsp.lsp-method-params-error method (& params))
        [(Missing) (= (string.string-length expected-error) 0)]
        [(Ok message)
          (and
            (> (string.string-length expected-error) 0)
            (string.contains (& message) expected-error))])]
    [(ErrJson _) false]))

(test
  lsp-required-parameter-admission
  (let
    [cases : (Array (Tuple String String String) 60)
      (array
        (tuple "tl/getType" "null" "params must be an object")
        (tuple "tl/getType" "{}" "Missing uri")
        (tuple "tl/getType" "{\"textDocument\":42}" "invalid uri")
        (tuple "tl/getType" "{\"textDocument\":{\"uri\":false}}" "invalid uri")
        (tuple
          "tl/getType"
          "{\"textDocument\":{\"uri\":\"file:///test.tl\"}}"
          "Missing position")
        (tuple
          "tl/getType"
          "{\"textDocument\":{\"uri\":\"file:///test.tl\"},\"position\":{}}"
          "Invalid position")
        (tuple
          "tl/getType"
          "{\"textDocument\":{\"uri\":\"file:///test.tl\"},\"position\":null}"
          "Invalid position")
        (tuple
          "tl/getType"
          "{\"textDocument\":{\"uri\":\"file:///test.tl\"},\"position\":{\"line\":\"0\",\"character\":0}}"
          "Invalid position")
        (tuple
          "tl/getType"
          "{\"textDocument\":{\"uri\":\"file:///test.tl\"},\"position\":{\"line\":-1,\"character\":0}}"
          "Invalid position")
        (tuple
          "tl/getType"
          "{\"textDocument\":{\"uri\":\"file:///test.tl\"},\"position\":{\"line\":1.5,\"character\":0}}"
          "Invalid position")
        (tuple
          "tl/getType"
          "{\"textDocument\":{\"uri\":\"file:///test.tl\"},\"position\":{\"line\":2147483648,\"character\":0}}"
          "Invalid position")
        (tuple
          "tl/getType"
          "{\"textDocument\":{\"uri\":\"file:///test.tl\"},\"position\":{\"line\":2147483647,\"character\":2147483647}}"
          "")
        (tuple
          "tl/getType"
          "{\"textDocument\":{\"uri\":\"file:///test.tl\"},\"position\":{\"line\":0,\"character\":0}}"
          "")
        (tuple
          "tl/expandMacro"
          "{\"textDocument\":{\"uri\":\"file:///test.tl\"},\"position\":[]}"
          "Invalid position")
        (tuple
          "tl/findPosition"
          "{\"textDocument\":{\"uri\":\"file:///test.tl\"}}"
          "name")
        (tuple
          "tl/findPosition"
          "{\"textDocument\":{\"uri\":\"file:///test.tl\"},\"name\":42}"
          "name")
        (tuple
          "tl/findPosition"
          "{\"textDocument\":{\"uri\":\"file:///test.tl\"},\"name\":\"missing\"}"
          "")
        (tuple
          "tl/read"
          "{\"textDocument\":{\"uri\":\"file:///test.tl\"},\"position\":{\"line\":0,\"character\":0},\"name\":false}"
          "name must be a string")
        (tuple
          "tl/read"
          "{\"textDocument\":{\"uri\":\"file:///test.tl\"},\"name\":\"\"}"
          "Missing position")
        (tuple
          "tl/read"
          "{\"textDocument\":{\"uri\":\"file:///test.tl\"},\"position\":{\"line\":0,\"character\":0},\"name\":\"\"}"
          "")
        (tuple
          "tl/read"
          "{\"textDocument\":{\"uri\":\"file:///test.tl\"},\"name\":\"main\",\"position\":null}"
          "")
        (tuple
          "tl/replace"
          "{\"textDocument\":{\"uri\":\"file:///test.tl\"},\"newText\":\"1\",\"path\":[\"main\"]}"
          "")
        (tuple
          "tl/replace"
          "{\"textDocument\":{\"uri\":\"file:///test.tl\"},\"newText\":\"1\",\"path\":[]}"
          "path must not be empty")
        (tuple
          "tl/replace"
          "{\"textDocument\":{\"uri\":\"file:///test.tl\"},\"newText\":\"1\",\"path\":[\"main\",0]}"
          "path entries must be strings")
        (tuple
          "tl/replace"
          "{\"textDocument\":{\"uri\":\"file:///test.tl\"},\"newText\":\"1\",\"path\":null}"
          "path must be an array")
        (tuple
          "tl/replaceBody"
          "{\"textDocument\":{\"uri\":\"file:///test.tl\"},\"newBody\":\"(\",\"path\":[\"main\"]}"
          "")
        (tuple
          "tl/replacePattern"
          "{\"textDocument\":{\"uri\":\"file:///test.tl\"},\"name\":\"main\",\"oldPattern\":\"x\"}"
          "newPattern")
        (tuple
          "tl/patch"
          "{\"textDocument\":{\"uri\":\"file:///test.tl\"},\"oldText\":42,\"newText\":\"\"}"
          "oldText")
        (tuple
          "tl/patch"
          "{\"textDocument\":{\"uri\":\"file:///test.tl\"},\"oldText\":\"x\"}"
          "newText")
        (tuple
          "tl/appendFunction"
          "{\"textDocument\":{\"uri\":\"file:///test.tl\"}}"
          "newText")
        (tuple
          "tl/insertAfter"
          "{\"textDocument\":{\"uri\":\"file:///test.tl\"},\"newText\":\"1\"}"
          "Missing position")
        (tuple
          "tl/delete"
          "{\"textDocument\":{\"uri\":\"file:///test.tl\"},\"position\":{\"line\":0,\"character\":0}}"
          "")
        (tuple
          "tl/move"
          "{\"textDocument\":{\"uri\":\"file:///test.tl\"},\"name\":\"main\"}"
          "direction or destination")
        (tuple
          "tl/move"
          "{\"textDocument\":{\"uri\":\"file:///test.tl\"},\"name\":\"main\",\"destination\":42,\"direction\":\"up\"}"
          "destination must be a string")
        (tuple
          "tl/move"
          "{\"textDocument\":{\"uri\":\"file:///test.tl\"},\"name\":\"main\",\"direction\":\"unsupported\"}"
          "")
        (tuple
          "tl/batch"
          "{\"textDocument\":{\"uri\":\"file:///test.tl\"},\"operations\":[]}"
          "")
        (tuple
          "tl/batch"
          "{\"textDocument\":{\"uri\":\"file:///test.tl\"},\"operations\":{}}"
          "operations must be an array")
        (tuple
          "textDocument/hover"
          "{\"textDocument\":{\"uri\":\"file:///test.tl\"}}"
          "Missing position")
        (tuple
          "textDocument/references"
          "{\"textDocument\":{\"uri\":\"file:///test.tl\"},\"position\":{\"line\":0,\"character\":0}}"
          "")
        (tuple
          "textDocument/rename"
          "{\"textDocument\":{\"uri\":\"file:///test.tl\"},\"position\":{\"line\":0,\"character\":0}}"
          "newName")
        (tuple "textDocument/documentSymbol" "{}" "Missing uri")
        (tuple
          "textDocument/semanticTokens/full"
          "{\"textDocument\":{\"uri\":\"file:///test.tl\"}}"
          "")
        (tuple
          "textDocument/didOpen"
          "{\"textDocument\":{\"uri\":\"file:///test.tl\"}}"
          "invalid text")
        (tuple
          "textDocument/didOpen"
          "{\"textDocument\":{\"uri\":\"file:///test.tl\",\"text\":null}}"
          "invalid text")
        (tuple
          "textDocument/didOpen"
          "{\"textDocument\":{\"uri\":\"file:///test.tl\",\"text\":false}}"
          "invalid text")
        (tuple
          "textDocument/didOpen"
          "{\"textDocument\":{\"uri\":\"file:///test.tl\",\"text\":42}}"
          "invalid text")
        (tuple
          "textDocument/didOpen"
          "{\"textDocument\":{\"uri\":\"file:///test.tl\",\"text\":{}}}"
          "invalid text")
        (tuple
          "textDocument/didOpen"
          "{\"textDocument\":{\"uri\":\"file:///test.tl\",\"text\":[]}}"
          "invalid text")
        (tuple
          "textDocument/didOpen"
          "{\"textDocument\":{\"uri\":\"file:///test.tl\",\"text\":\"\"}}"
          "")
        (tuple
          "textDocument/didOpen"
          "{\"textDocument\":{\"uri\":\"file:///test.tl\",\"text\":\"(define x : i64 0)\"}}"
          "")
        (tuple
          "textDocument/didClose"
          "{\"textDocument\":{\"uri\":42}}"
          "invalid uri")
        (tuple "tl/check" "{\"uri\":\"file:///test.tl\"}" "")
        (tuple "tl/check" "{\"textDocument\":{\"uri\":\"file:///test.tl\"}}" "")
        (tuple
          "tl/check"
          "{\"uri\":42,\"textDocument\":{\"uri\":\"file:///test.tl\"}}"
          "uri")
        (tuple
          "tl/check"
          "{\"uri\":\"file:///test.tl\",\"textDocument\":42}"
          "")
        (tuple "workspace/symbol" "{}" "query")
        (tuple "workspace/symbol" "{\"query\":\"\"}" "")
        (tuple "tl/projectSearch" "{\"name\":42}" "name")
        (tuple "unknown/method" "null" "")
        (tuple "shutdown" "null" ""))]
    (for [index (iterator.range 0 (array-length cases))]
      (unless
        (lsp-params-case-ok?
          (tuple-ref (array-ref cases index) 0)
          (tuple-ref (array-ref cases index) 1)
          (tuple-ref (array-ref cases index) 2))
        (io.panic (string.copy (tuple-ref (array-ref cases index) 1)))))))

(define (lsp-invalid-params-preserve-state?
  [source : (& source str)]
  [response : bool]) : bool
  (let
    [state : lvf.LspServerState (lsp.lsp-server-state-new)]
    [owner : i64 state.owner-arena]
    [roots : lsp_svec.Vec (lsp_svec.new)]
    (set! state.semantic-cache.source-checks 17)
    (lsp.lsp-frame-memory-install! "" (arena.tl_arena_current))
    (let
      [ok : bool
        (match (json.parse source)
          [(ErrJson _)
            (lsp.lsp-server-state-destroy! state)
            false]
          [(OkJson message)
            (match (lsp.lsp-handle-message
              message
              state
              roots
              (tc.tc-job-state-new)
              (arena.tl_arena_current))
              [(Exit next)
                (lsp.lsp-server-state-destroy! next)
                false]
              [(Continue next)
                (let
                  [stdout : String (lsp.lsp-frame-memory-copy-stdout)]
                  [unchanged : bool
                    (and
                      (= next.owner-arena owner)
                      (= (lsp_document_vec.len (& next.documents)) 0)
                      (= next.semantic-cache.source-checks 17)
                      (= next.semantic-cache.len 0))]
                  (lsp.lsp-server-state-destroy! next)
                  (and
                    unchanged
                    (if response
                      (string.contains (& stdout) "\"code\":-32602")
                      (string.eq stdout ""))))])])]
      (lsp.lsp-frame-memory-reset!)
      ok)))

(test
  lsp-invalid-params-preserve-state-and-notification-suppression
  (unless
    (and
      (lsp-invalid-params-preserve-state?
        "{\"jsonrpc\":\"2.0\",\"id\":\"bad\",\"method\":\"tl/replace\",\"params\":{\"textDocument\":{\"uri\":\"file:///missing.tl\"}}}"
        true)
      (lsp-invalid-params-preserve-state?
        "{\"jsonrpc\":\"2.0\",\"method\":\"tl/replace\",\"params\":{\"textDocument\":{\"uri\":\"file:///missing.tl\"}}}"
        false)
      (lsp-invalid-params-preserve-state?
        "{\"jsonrpc\":\"2.0\",\"id\":\"uri\",\"method\":\"tl/check\",\"params\":{\"uri\":42,\"textDocument\":{\"uri\":\"file:///missing.tl\"}}}"
        true)
      (lsp-invalid-params-preserve-state?
        "{\"jsonrpc\":\"2.0\",\"method\":\"textDocument/didOpen\",\"params\":{\"textDocument\":{\"uri\":\"file:///missing.tl\"}}}"
        false)
      (lsp-invalid-params-preserve-state?
        "{\"jsonrpc\":\"2.0\",\"method\":\"textDocument/didOpen\",\"params\":{\"textDocument\":{\"uri\":\"file:///missing.tl\",\"text\":false}}}"
        false)
      (lsp-invalid-params-preserve-state?
        "{\"jsonrpc\":\"2.0\",\"method\":\"textDocument/didClose\",\"params\":{\"textDocument\":{\"uri\":42}}}"
        false))
    (io.panic "invalid parameter dispatch changed state or notification output")))

(cfg test (import compiler_allocation_profile as alloc))
(cfg test (import compiler_ast_types as ast))
(cfg test (import compiler_intern as ci))
(cfg test (import read as reader))
(cfg test (import stdlib.str_cat_runtime as cat))

(cfg
  test
  (define (lsp-test-install-message
    [msg : (& json.Json)]
    [transport : arena.Arena]) : unit
    (let
      [body : String (json.stringify-ref msg)]
      [wire : String
        (cat.str-cat
          "Content-Length: "
          (string.int->string (string.string-length body))
          "\r\n\r\n"
          body
          "")]
      (lsp.lsp-frame-memory-install! wire (arena.raw-handle transport)))))

(cfg
  test
  (define (lsp-test-next
    [state : lvf.LspServerState]
    [roots : (& lsp_svec.Vec)]
    [job : tc.TcJobState]) : lvf.LspServerState
    (let
      [status : i64 0]
      (match (lsp.lsp-frame-next state roots job (&mut status))
        [(Continue next) next]
        [(Exit next)
          (io.panic "unexpected end of LSP input")
          next]))))

(cfg
  test
  (define (lsp-test-deliver
    [state : lvf.LspServerState]
    [msg : json.Json]
    [transport : arena.Arena]
    [job : tc.TcJobState]) : lvf.LspServerState
    (let
      [roots : lsp_svec.Vec (lsp_svec.new)]
      (in-arena transport (lsp-test-install-message (& msg) transport))
      (lsp-test-next state (& roots) job))))

(cfg
  test
  (define (lsp-test-document-event
    [method : String]
    [uri : (& str)]
    [source : (& str)]
    [version : i64]) : json.Json
    (let
      [doc : json.Json
        (lsp.lsp-json-obj
          "uri"
          (JsonString (string.copy uri))
          "version"
          (lsp.lsp-json-number version))]
      [params : json.Json
        (cond
          [(string.eq method "textDocument/didOpen")
            (lsp.lsp-json-obj
              "textDocument"
              (lsp.lsp-json-obj
                "uri"
                (JsonString (string.copy uri))
                "version"
                (lsp.lsp-json-number version)
                "text"
                (JsonString (string.copy source))))]
          [(string.eq method "textDocument/didChange")
            (lsp.lsp-json-obj
              "textDocument"
              doc
              "contentChanges"
              (JsonArray
                (box
                  (lsp.lsp-json-list-cons
                    (lsp.lsp-json-obj "text" (JsonString (string.copy source)))
                    (json.list-empty)))))]
          [else (lsp.lsp-json-obj "textDocument" doc)])]
      (lsp.lsp-json-obj
        "jsonrpc"
        (JsonString "2.0")
        "method"
        (JsonString method)
        "params"
        params))))

(test
  lsp-frame-ownership-edit-check-close
  (compiler_load.compiler-load-session-cache-disable-for-test!)
  (lsp.lsp-frame-session-cache-enable!)
  (let
    [baseline : i64 (sem_tests.compiler-semantic-source-index-live-owner-count)]
    [session : i64 (arena.raw-handle (arena.current))]
    [transport : arena.Arena (arena.make)]
    [job : tc.TcJobState (tc.tc-job-state-new)]
    [uri : String "file:///frame-ownership.tl"]
    [source : String "(define (answer) : i64 true)"]
    [state : lvf.LspServerState
      (lsp-test-deliver
        (lsp.lsp-server-state-new)
        (lsp-test-document-event "textDocument/didOpen" uri source 1)
        transport
        job)]
    (for [version (iterator.range 2 6)]
      (let
        [prior : i64
          (alloc.compiler-allocation-profile-arena-bump-bytes session)]
        [intern-owner : i64 (ci.intern-persistent-arena-handle)]
        [intern-prior : i64
          (alloc.compiler-allocation-profile-arena-bump-bytes intern-owner)]
        [rows : i64 (reader.sp-node-pool-len)]
        (set!
          state
          (lsp-test-deliver
            state
            (lsp-test-document-event
              "textDocument/didChange"
              uri
              (if (= (% version 2) 0)
                (string.concat3-borrowed source " " "")
                (string.copy (& source)))
              version)
            transport
            job))
        (when
          (> version 2)
          (unless
            (and
              (<=
                (-
                  (alloc.compiler-allocation-profile-arena-bump-bytes session)
                  prior)
                2097152)
              (<=
                (-
                  (alloc.compiler-allocation-profile-arena-bump-bytes
                    intern-owner)
                  intern-prior)
                32768)
              (= rows (reader.sp-node-pool-len)))
            (io.panic
              "warm edit exceeded its session, interner or reader allowance")))))
    (let
      [doc-owner : i64 state.owner-arena]
      [before : i64
        (alloc.compiler-allocation-profile-arena-bump-bytes doc-owner)]
      [miss-output : String ""]
      ;; didChange also fills this cache. Clear it to exercise the request miss.
      (lsp.lsp-documents-set-check-cache!
        (&mut state.documents)
        uri
        LspCheckCacheInvalid)
      (for [i (iterator.range 0 2)]
        (let
          [prior : i64
            (alloc.compiler-allocation-profile-arena-bump-bytes doc-owner)]
          (set!
            state
            (lsp-test-deliver
              state
              (lsp.lsp-json-obj
                "jsonrpc"
                (JsonString "2.0")
                "method"
                (JsonString "tl/check")
                "id"
                (lsp.lsp-json-number 1)
                "params"
                (lsp.lsp-json-obj "uri" (JsonString (string.copy (& uri)))))
              transport
              job))
          (unless
            (= doc-owner state.owner-arena)
            (io.panic "tl/check replaced the document owner"))
          (let
            [out : String (lsp.lsp-frame-memory-copy-stdout)]
            [now : i64
              (alloc.compiler-allocation-profile-arena-bump-bytes doc-owner)]
            (if (= i 0)
              (begin
                (unless
                  (and
                    (> now before)
                    (string.contains out "\"success\":false")
                    (string.contains out "typecheck"))
                  (io.panic "miss failed to retain the document diagnostic"))
                (set! miss-output out))
              (unless
                (and (= now prior) (string.eq miss-output out))
                (io.panic "cached diagnostic changed after frame cleanup")))))))
    (set!
      state
      (lsp-test-deliver
        state
        (lsp-test-document-event "textDocument/didClose" uri "" 0)
        transport
        job))
    (unless
      (and
        (= (lsp_document_vec.len (& state.documents)) 0)
        (= baseline (sem_tests.compiler-semantic-source-index-live-owner-count)))
      (io.panic "closing the document kept a semantic owner"))
    (lsp.lsp-server-state-destroy! state)
    (tc.tc-job-state-retire-owned-storage! job)
    (lsp.lsp-frame-memory-reset!)
    (arena.destroy-safe! transport)
    (lsp.lsp-frame-fresh-session-reset!)))

(test
  lsp-expansion-checkpoint-preserves-admitted-origin-chain
  (ci.intern-expansion-reset!)
  (let
    [parent : i64 0]
    ;; Admit a chain that already extends beyond the static first segment.
    (for [i (iterator.range 0 (+ ci.intern-expansion-segment-capacity 1))]
      (set! parent (ci.intern-expansion-push parent 3 i 1 i 4 5 7)))
    (let
      [saved (ci.intern-expansion-checkpoint)]
      [bytes
        (alloc.compiler-allocation-profile-arena-bump-bytes
          ci.intern-expansion-arena)]
      [trace-bytes (ci.intern-expansion-bytes parent)]
      [child parent]
      (for [i (iterator.range 0 ci.intern-expansion-segment-capacity)]
        (set! child (ci.intern-expansion-push child 8 i 1 i 4 9 10)))
      (ci.intern-expansion-rollback! saved)
      (let
        [kept (ci.intern-expansion-at parent)]
        (unless
          (and
            (=
              bytes
              (alloc.compiler-allocation-profile-arena-bump-bytes
                ci.intern-expansion-arena))
            (= trace-bytes (ci.intern-expansion-bytes parent))
            (= kept.origin-path-id 5)
            (= kept.macro-name-id 7)
            (= (ci.intern-expansion-at kept.previous).macro-name-id 7)
            (= (ci.intern-expansion-bytes child) 0))
          (io.panic
            "expansion rollback lost an admitted origin or retained the edit tail"))))
    (ci.intern-expansion-reset!)))

(cfg
  test
  (define (lsp-test-retained-owner-sizes [session : i64]) : (Array i64 8)
    (array
      (alloc.compiler-allocation-profile-arena-bump-bytes session)
      (alloc.compiler-allocation-profile-arena-bump-bytes
        (ast.ast-node-pool-base-arena-handle))
      (alloc.compiler-allocation-profile-arena-bump-bytes
        (ci.intern-persistent-arena-handle))
      (alloc.compiler-allocation-profile-arena-bump-bytes
        ci.intern-expansion-arena)
      ci.intern-expansion-count
      (alloc.compiler-allocation-profile-arena-bump-bytes
        tc.tc-serial-job-state-arena)
      (alloc.compiler-allocation-profile-arena-bump-bytes lsp.lsp-edit-arena)
      (alloc.compiler-allocation-profile-arena-bump-bytes
        lsp.lsp-file-reset-arena))))

(test
  lsp-frame-ownership-warm-hit-then-cold-import
  (compiler_load.compiler-load-session-cache-disable-for-test!)
  (lsp.lsp-frame-session-cache-enable!)
  (let
    [transport : arena.Arena (arena.make)]
    [job : tc.TcJobState (tc.tc-job-state-new)]
    [state : lvf.LspServerState (lsp.lsp-server-state-new)]
    [first : String
      (lsp.lsp-resolved-path-to-file-uri "src/tests/frame_first.tl")]
    [second : String
      (lsp.lsp-resolved-path-to-file-uri "src/tests/frame_second.tl")]
    [source : String
      "(import semantic.index.import_dep as dep)\n(define answer : i64 dep.imported-value)"]
    [cold : String
      "(import semantic.index.nominal_dep as dep)\n(define (extract [x : dep.ImportedBox]) : i64 x.value)"]
    [generated : String
      "(defmacro (emit-import) : Decls `(begin (import semantic.index.macro_dep as dep)))\n(emit-import)\n(define value : i64 (dep.imported-wrap 40))"]
    [load : compiler_load.CompilerLoadSessionState
      (compiler_load.compiler-load-serial-test-session-state)]
    (for [version (iterator.range 1 4)]
      (set!
        state
        (lsp-test-deliver
          state
          (lsp-test-document-event
            (if (= version 1)
              "textDocument/didOpen"
              "textDocument/didChange")
            first
            source
            version)
          transport
          job)))
    (unless
      (>
        (compiler_load.compiler-load-session-state-program-cache-hit-count-value
          load)
        0)
      (io.panic "expected a warm program cache hit"))
    (let
      [stores : i64
        (compiler_load.compiler-load-session-state-program-cache-store-count-value
          load)]
      [index-owner : i64
        (array-ref state.documents.slots 0).semantic.index.owner-arena]
      [root (arena.tl_arena_current)]
      [check : json.Json
        (lsp.lsp-json-obj
          "jsonrpc"
          (JsonString "2.0")
          "method"
          (JsonString "tl/check")
          "id"
          (lsp.lsp-json-number 1)
          "params"
          (lsp.lsp-json-obj "uri" (JsonString (string.copy (& second)))))]
      [floor : (Array i64 8) (make-array i64 8)]
      [roots : lsp_svec.Vec (lsp_svec.new)]
      (for [version (iterator.range 1 13)]
        (let
          [prior-stores
            (compiler_load.compiler-load-session-state-program-cache-store-count-value
              load)]
          (in-arena
            transport
            (lsp-test-install-message
              (&
                (lsp-test-document-event
                  (if (= version 1)
                    "textDocument/didOpen"
                    "textDocument/didChange")
                  second
                  (if (< version 6)
                    cold
                    generated)
                  version))
              transport))
          (set! state (lsp-test-next state (& roots) job))
          (unless
            (match (&
              (array-ref
                state.documents.slots
                (lsp.lsp-documents-find-index state.documents second)).check-cache)
              [(LspCheckCacheOk) true]
              [_ false])
            (io.panic "import check failed"))
          (in-arena transport (lsp-test-install-message (& check) transport))
          (set! state (lsp-test-next state (& roots) job))
          (unless
            (in-arena
              transport
              (string.contains
                (lsp.lsp-frame-memory-copy-stdout)
                "\"success\":true"))
            (io.panic "warm check lost its cached result"))
          (cond
            [(or (= version 3) (= version 8))
              (set! floor (lsp-test-retained-owner-sizes root))]
            [(or (= version 4) (= version 5) (> version 8))
              (unless
                (=
                  prior-stores
                  (compiler_load.compiler-load-session-state-program-cache-store-count-value
                    load))
                (io.panic "warm edit admitted an import again"))
              (let
                [now (lsp-test-retained-owner-sizes root)]
                (for [i (iterator.range 0 (array-length floor))]
                  (unless
                    (= (array-ref floor i) (array-ref now i))
                    (io.print-format
                      "owner {} at version {}: {} -> {}\n"
                      i
                      version
                      (array-ref floor i)
                      (array-ref now i))
                    (io.panic
                      "warm import owners exceeded their post-warmup sizes"))))]
            [else unit])
          (when
            (or (= version 2) (= version 7))
            (unless
              (>
                (compiler_load.compiler-load-session-state-program-cache-store-count-value
                  load)
                prior-stores)
              (io.panic "new import missed durable admission")))))
      (unless
        (>
          (compiler_load.compiler-load-session-state-program-cache-store-count-value
            load)
          stores)
        (io.panic "expected the new import to reach cache admission"))
      (let
        [doc : (& state lvf.LspDocument)
          (&
            (array-ref
              state.documents.slots
              (lsp.lsp-documents-find-index state.documents first)))]
        (unless
          (and
            (> index-owner 0)
            (= doc.semantic.index.owner-arena index-owner)
            (match (lsp.lsp-document-semantic-symbol-query
              doc
              (- (string.string-length source) 4))
              [(Found cursor definition)
                (and
                  (string.eq definition.display-name "imported-value")
                  (sem.compiler-semantic-symbol-id-eq?
                    cursor.symbol
                    definition.symbol))]
              [_ false]))
          (io.panic "previously published index lost its import definition"))))
    ;; Read the earlier parsed import after both admissions and journal replay.
    ;; Rechecking the overlay must use that cache entry and resolve its alias.
    (let
      [hits
        (compiler_load.compiler-load-session-state-program-cache-hit-count-value
          load)]
      [stores
        (compiler_load.compiler-load-session-state-program-cache-store-count-value
          load)]
      (set!
        state
        (lsp-test-deliver
          state
          (lsp-test-document-event "textDocument/didChange" first source 4)
          transport
          job))
      (unless
        (and
          (>
            (compiler_load.compiler-load-session-state-program-cache-hit-count-value
              load)
            hits)
          (=
            stores
            (compiler_load.compiler-load-session-state-program-cache-store-count-value
              load))
          (match (&
            (array-ref
              state.documents.slots
              (lsp.lsp-documents-find-index state.documents first)).check-cache)
            [(LspCheckCacheOk) true]
            [_ false]))
        (io.panic
          "earlier import could not be reused after a generated admission")))
    (lsp.lsp-server-state-destroy! state)
    (tc.tc-job-state-retire-owned-storage! job)
    (lsp.lsp-frame-memory-reset!)
    (arena.destroy-safe! transport)
    (lsp.lsp-frame-fresh-session-reset!)))

(test
  lsp-frame-package-workspace-edit-releases-load-owners
  (compiler_load.compiler-load-session-cache-disable-for-test!)
  (lsp.lsp-frame-session-cache-enable!)
  (let
    [transport : arena.Arena (arena.make)]
    [job : tc.TcJobState (tc.tc-job-state-new)]
    [state : lvf.LspServerState (lsp.lsp-server-state-new)]
    [root : String (lsp.lsp-resolved-path-to-file-uri "tests/apps/csvstat")]
    [uri : String
      (lsp.lsp-resolved-path-to-file-uri "tests/apps/csvstat/src/main.tl")]
    [source : String
      "(import stdlib.string as s)\n(define (main) : i64 (s.string-length \"a\"))"]
    [warm : i64 0]
    (lsp.lsp-workspace-roots-add-uri! (&mut state.workspace.roots) root)
    (for [version (iterator.range 1 5)]
      (set!
        state
        (lsp-test-deliver
          state
          (lsp-test-document-event
            (if (= version 1)
              "textDocument/didOpen"
              "textDocument/didChange")
            uri
            (if (= (% version 2) 0)
              (string.concat3-borrowed source " " "")
              (string.copy (& source)))
            version)
          transport
          job))
      (unless
        (match (& (array-ref state.documents.slots 0).check-cache)
          [(LspCheckCacheOk) true]
          [_ false])
        (io.panic "package workspace check failed"))
      (if (= version 1)
        (set! warm compiler_load.compiler-load-test-live-cache-owners)
        (unless
          (= warm compiler_load.compiler-load-test-live-cache-owners)
          (io.panic "package workspace edit retained load cache owners"))))
    (lsp.lsp-server-state-destroy! state)
    (tc.tc-job-state-retire-owned-storage! job)
    (lsp.lsp-frame-memory-reset!)
    (arena.destroy-safe! transport)
    (lsp.lsp-frame-fresh-session-reset!)))

;; LSP lint diagnostics use the CLI's effective policy decision (#7334).
(cfg
  test
  (define (lsp-lint-test-policy [level : lint.LintLevel]) : lint_policy.LintPolicyResolution
    (lint_policy.lint-policy-resolve
      (lint_policy.lint-policy-groups-empty)
      (policy_tests.lint-policy-assignments-from
        (__tl_make-array
          (policy_tests.lint-policy-test-rule-assignment
            "single-begin"
            level
            (Project)
            true
            "lsp-lint-test"))))))

(cfg
  test
  (define (lsp-lint-test-json [source : (& str)] [level : lint.LintLevel]) : String
    (let
      [policy : lint_policy.LintPolicyResolution (lsp-lint-test-policy level)]
      [result : lint_result.LintResult
        (lint_driver_core.selfhost-lint-compose-source
          source
          (match (sem.compiler-check-source-index-parse
            "lsp-lint-policy.tl"
            source
            (lsp-test-default-cfgs)
            sem.compiler-semantic-index-parse-error-limit)
            [(Parsed program _)
              (lsp.lsp-lint-syntax
                "lsp-lint-policy.tl"
                source
                (& program)
                (& (lsp_svec.new))
                (lsp-test-default-cfgs)
                (& policy)
                (arena.tl_arena_current)).findings]
            [(Fatal _) (lint.lint-findings-empty)])
          (& policy))]
      (json.stringify-list (lsp.lsp-lint-result-to-json source 1 (& result))))))

(test
  lsp-lint-diagnostics-use-effective-policy
  (let
    [plain : String "(define (main) : i64\n  (begin 42))"]
    [allowed : String
      "(define (main) : i64\n  ;; lint-allow: single-begin\n  (begin 42))"]
    [forbid-allowed : String (lsp-lint-test-json (& allowed) (Forbid))]
    [deny : String (lsp-lint-test-json (& plain) (Deny))]
    [warn : String (lsp-lint-test-json (& plain) (Warn))]
    (unless
      (and
        (string.contains (& forbid-allowed) "\"code\":\"single-begin\"")
        (string.contains (& forbid-allowed) "\"severity\":1"))
      (io.panic "forbid did not win over a source lint-allow"))
    (unless
      (and
        (string.contains (& deny) "\"code\":\"single-begin\"")
        (string.contains (& deny) "\"severity\":1"))
      (io.panic "deny did not publish as an LSP error"))
    (unless
      (and
        (string.contains (& warn) "\"code\":\"single-begin\"")
        (string.contains (& warn) "\"severity\":2"))
      (io.panic "warn did not publish as an LSP warning"))
    (unless
      (and
        (string.eq (lsp-lint-test-json (& plain) (Allow)) "")
        (string.eq (lsp-lint-test-json (& allowed) (Warn)) "")
        (string.eq (lsp-lint-test-json (& allowed) (Deny)) ""))
      (io.panic "an allowed lint finding was published"))))

(cfg
  test
  (define (lsp-lint-test-code-action [uri : (& str)] [rule : (& str)]) : json.Json
    (let
      [range : json.Json
        (lsp.lsp-json-obj
          "start"
          (lsp.lsp-json-obj
            "line"
            (lsp.lsp-json-number 1)
            "character"
            (lsp.lsp-json-number 2))
          "end"
          (lsp.lsp-json-obj
            "line"
            (lsp.lsp-json-number 1)
            "character"
            (lsp.lsp-json-number 3)))]
      [diagnostic : json.Json
        (lsp.lsp-json-obj
          "range"
          (json.clone-json (& range))
          "code"
          (JsonString (string.copy rule))
          "data"
          (lsp.lsp-json-obj
            "version"
            (lsp.lsp-json-number 3)
            "kind"
            (JsonString "lint")
            "index"
            (lsp.lsp-json-number 0)))]
      (lsp.lsp-json-obj
        "jsonrpc"
        (JsonString "2.0")
        "id"
        (lsp.lsp-json-number 9)
        "method"
        (JsonString "textDocument/codeAction")
        "params"
        (lsp.lsp-json-obj
          "textDocument"
          (lsp.lsp-json-obj "uri" (JsonString (string.copy uri)))
          "range"
          range
          "context"
          (lsp.lsp-json-obj
            "diagnostics"
            (lsp.lsp-json-array
              (lsp.lsp-json-list-cons diagnostic (json.list-empty)))))))))

(cfg
  test
  (define (lsp-lint-test-cached-result
    [rule : String]
    [level : lint.LintLevel]
    [identity : lvf.LspLintIdentity]) : lvf.LspLintCache
    (let
      [result : lint_result.LintResult
        (lint_result.lint-result-compose
          (&
            (lint.lint-findings-add
              (lint.lint-finding-new
                ""
                "cached finding"
                rule
                0
                (ast.AstSourceSpan 2 3 2 4)
                (lint.lint-fix-unproven))
              (lint.lint-findings-empty)))
          (& (lint_result.lint-result-unsuppressed))
          (& (lsp-lint-test-policy level)))]
      (LspLintCacheReady result identity))))

(cfg
  test
  ;; The identity of the document's analyzed result, so a substituted cache
  ;; is current for the same version and configured lint.
  (define (lsp-lint-test-identity
    [docs : (& lsp_document_vec.Vec)]
    [uri : (& str)]) : lvf.LspLintIdentity
    (match (&
      (array-ref docs.slots (lsp.lsp-documents-find-index docs uri)).lint)
      [(LspLintCacheReady _ identity)
        (lvf.LspLintIdentity
          (string.copy (& identity.key))
          (string.copy (& identity.baseline)))]
      [(LspLintCacheInvalid) (lvf.LspLintIdentity "" "")])))

;; Analysis composes lint findings once per version; code actions read that
;; cached result instead of re-running the collectors on the overlay text.
(test
  lsp-lint-code-actions-reuse-cached-result
  (compiler_load.compiler-load-session-cache-disable-for-test!)
  (lsp.lsp-frame-session-cache-enable!)
  (let
    [transport : arena.Arena (arena.make)]
    [job : tc.TcJobState (tc.tc-job-state-new)]
    [uri : String "file:///lsp-lint-cache.tl"]
    [state : lvf.LspServerState
      (lsp-test-deliver
        (lsp.lsp-server-state-new)
        (lsp-test-document-event
          "textDocument/didOpen"
          uri
          "(define (main) : i64\n  (begin 42))"
          3)
        transport
        job)]
    [published : String (lsp.lsp-frame-memory-copy-stdout)]
    [index : i64 (lsp.lsp-documents-find-index (& state.documents) (& uri))]
    (unless
      (and
        (string.contains (& published) "\"code\":\"single-begin\"")
        (string.contains (& published) "\"severity\":2")
        (>= index 0)
        (match (& (array-ref state.documents.slots index).lint)
          [(LspLintCacheReady result _)
            (and
              (= result.len 1)
              (string.eq
                (& (array-ref result.items 0).finding.rule-id)
                "single-begin"))]
          [(LspLintCacheInvalid) false]))
      (io.panic "didOpen did not publish and cache its lint result"))
    ;; Replace the cache with a finding the overlay cannot produce: only a
    ;; provider reading the cache can answer for it.
    (lsp.lsp-documents-set-lint!
      (&mut state.documents)
      (& uri)
      (lsp-lint-test-cached-result
        "nested-let"
        (Warn)
        (lsp-lint-test-identity (& state.documents) (& uri))))
    (set!
      state
      (lsp-test-deliver
        state
        (lsp-lint-test-code-action (& uri) "nested-let")
        transport
        job))
    (unless
      (string.contains
        (& (lsp.lsp-frame-memory-copy-stdout))
        "Suppress nested-let for this form")
      (io.panic "code action did not use the cached lint result"))
    (lsp.lsp-documents-set-lint!
      (&mut state.documents)
      (& uri)
      (lsp-lint-test-cached-result
        "single-begin"
        (Forbid)
        (lsp-lint-test-identity (& state.documents) (& uri))))
    (set!
      state
      (lsp-test-deliver
        state
        (lsp-lint-test-code-action (& uri) "single-begin")
        transport
        job))
    (when
      (string.contains
        (& (lsp.lsp-frame-memory-copy-stdout))
        "Suppress single-begin for this form")
      (io.panic "a forbid finding offered a lint-allow suppression"))
    (lsp.lsp-server-state-destroy! state)
    (tc.tc-job-state-retire-owned-storage! job)
    (lsp.lsp-frame-memory-reset!)
    (arena.destroy-safe! transport)
    (lsp.lsp-frame-fresh-session-reset!)))

(cfg
  test
  (define (lsp-lint-test-unused-unsafe-open
    [state : lvf.LspServerState]
    [uri : (& str)]
    [transport : arena.Arena]
    [job : tc.TcJobState]) : lvf.LspServerState
    (lsp-test-deliver
      state
      (lsp-test-document-event
        "textDocument/didOpen"
        uri
        "(define (main) : i64\n  (unsafe 42))"
        1)
      transport
      job)))

;; A manifest `unused-unsafe` allow gates the collector as `typelisp lint`
;; does: the classifier never runs and nothing is published. A loose file
;; under the built-in warn level runs it and publishes the finding.
(test
  lsp-lint-unused-unsafe-allow-skips-classifier
  (compiler_load.compiler-load-session-cache-disable-for-test!)
  (lsp.lsp-frame-session-cache-enable!)
  (let
    [root : String "target/lsp_lint_unused_unsafe_allow"]
    [transport : arena.Arena (arena.make)]
    [job : tc.TcJobState (tc.tc-job-state-new)]
    [_setup : unit
      (begin
        (match (fs.try-mkdir-if-missing (& root))
          [(OkIoUnit) unit]
          [(ErrIoUnit _) unit])
        (io.write-file
          "target/lsp_lint_unused_unsafe_allow/typelisp.pkg"
          (byte_buf.str-as-bytes
            "(package (name \"allow\") (version \"1\") (lint (rule unused-unsafe allow)))")))]
    [root-uri : String
      (lsp.lsp-resolved-path-to-file-uri
        (lsp.lsp-normalized-absolute-path (& root)))]
    [allowed-uri : String
      (lsp.lsp-resolved-path-to-file-uri
        (lsp.lsp-normalized-absolute-path
          "target/lsp_lint_unused_unsafe_allow/main.tl"))]
    [state : lvf.LspServerState
      (lsp.lsp-server-state-initialize-workspaces
        (lsp.lsp-server-state-new)
        (lsp.lsp-json-obj
          "params"
          (lsp.lsp-json-obj
            "workspaceFolders"
            (lsp.lsp-json-array
              (lsp.lsp-json-list-cons
                (lsp.lsp-json-obj
                  "uri"
                  (JsonString root-uri)
                  "name"
                  (JsonString "allow"))
                (json.list-empty)))))
        (& (lsp.lsp-default-compiler-options)))]
    (set!
      state
      (lsp-lint-test-unused-unsafe-open state (& allowed-uri) transport job))
    (unless
      (and
        (= lint_driver.selfhost-lint-unused-unsafe-fallback-file-count 0)
        (not
          (string.contains
            (& (lsp.lsp-frame-memory-copy-stdout))
            "unused-unsafe")))
      (io.panic "an allowed unused-unsafe rule ran its classifier or published"))
    (let
      [runs : i64 tc_api.compiler-typecheck-pipeline-runs]
      (set!
        state
        (lsp-lint-test-unused-unsafe-open
          state
          "file:///lsp-lint-unused-unsafe-warn.tl"
          transport
          job))
      ;; Compiler diagnostics, semantic index, must-use and unused-unsafe
      ;; findings all come from one typecheck of the one parse.
      (unless
        (= (- tc_api.compiler-typecheck-pipeline-runs runs) 1)
        (io.panic "an analysis with unused-unsafe ran more than one typecheck")))
    ;; The document's one index check tracks its unsafe blocks: no lint
    ;; fallback check runs beside it.
    (unless
      (= lint_driver.selfhost-lint-unused-unsafe-fallback-file-count 0)
      (io.panic "a warned unused-unsafe rule ran a second, fallback check"))
    (unless
      (string.contains
        (& (lsp.lsp-frame-memory-copy-stdout))
        "\"code\":\"unused-unsafe\"")
      (io.panic "a warned unused-unsafe rule did not run or publish"))
    ;; The syntax pass leaves no classifier table or surface cache pointing
    ;; into the session it ran in.
    (unless
      (and
        (= lint_driver.selfhost-lint-unsafe-surface-cache-arena 0)
        (not lint.lint-unused-unsafe-classifier-enabled))
      (io.panic "an analysis left the unsafe classifier or its cache live"))
    (lsp.lsp-server-state-destroy! state)
    (tc.tc-job-state-retire-owned-storage! job)
    (lsp.lsp-frame-memory-reset!)
    (arena.destroy-safe! transport)
    (lsp.lsp-frame-fresh-session-reset!)))

(cfg
  test
  (define (lsp-dep-view-test-write [path : (& str)] [text : (& str)]) : unit
    (io.write-file path (byte_buf.str-as-bytes text))))

(cfg
  test
  (define (lsp-dep-view-test-mkdir [path : (& str)]) : unit
    (match (fs.try-mkdir-if-missing path)
      [(OkIoUnit) unit]
      [(ErrIoUnit _) unit])))

;; The editor checks the manifest entry as production source: a test-only
;; dependency is inactive for it unless the import is test material. Any other
;; document, such as a support file only tests import or a repository test
;; root, may be test material and sees test-only dependencies (#10835).
(test
  lsp-frame-package-dep-view-per-document
  (compiler_load.compiler-load-session-cache-disable-for-test!)
  (lsp.lsp-frame-session-cache-enable!)
  (let
    [transport : arena.Arena (arena.make)]
    [job : tc.TcJobState (tc.tc-job-state-new)]
    [state : lvf.LspServerState (lsp.lsp-server-state-new)]
    [_setup : unit
      (begin
        (lsp-dep-view-test-mkdir "target/lsp_dep_view")
        (lsp-dep-view-test-mkdir "target/lsp_dep_view/src")
        (lsp-dep-view-test-mkdir "target/lsp_dep_view/tests")
        (lsp-dep-view-test-mkdir "target/lsp_dep_view/vendor")
        (lsp-dep-view-test-mkdir "target/lsp_dep_view/vendor/core")
        (lsp-dep-view-test-mkdir "target/lsp_dep_view/vendor/core/src")
        (lsp-dep-view-test-mkdir "target/lsp_dep_view/vendor/kit")
        (lsp-dep-view-test-mkdir "target/lsp_dep_view/vendor/kit/src")
        (lsp-dep-view-test-write
          "target/lsp_dep_view/typelisp.pkg"
          "(package (name \"depview\") (version \"0.1.0\") (kind bin)
  (dependencies (core \"vendor/core\") (kit \"vendor/kit\" (context test))))")
        (lsp-dep-view-test-write
          "target/lsp_dep_view/vendor/core/typelisp.pkg"
          "(package (name \"core\") (version \"0.1.0\") (kind staticlib))")
        (lsp-dep-view-test-write
          "target/lsp_dep_view/vendor/core/src/lib.tl"
          "(define (base) : i64 40)")
        (lsp-dep-view-test-write
          "target/lsp_dep_view/vendor/kit/typelisp.pkg"
          "(package (name \"kit\") (version \"0.1.0\") (kind staticlib))")
        (lsp-dep-view-test-write
          "target/lsp_dep_view/vendor/kit/src/lib.tl"
          "(define (seven) : i64 7)"))]
    [root : String (lsp.lsp-resolved-path-to-file-uri "target/lsp_dep_view")]
    [main-uri : String
      (lsp.lsp-resolved-path-to-file-uri "target/lsp_dep_view/src/main.tl")]
    [test-root-uri : String
      (lsp.lsp-resolved-path-to-file-uri "target/lsp_dep_view/tests/kit_use.tl")]
    [support-uri : String
      (lsp.lsp-resolved-path-to-file-uri "target/lsp_dep_view/src/support.tl")]
    (lsp.lsp-workspace-roots-add-uri! (&mut state.workspace.roots) root)
    (set!
      state
      (lsp-test-deliver
        state
        (lsp-test-document-event
          "textDocument/didOpen"
          main-uri
          "(import core.src.lib as core)
(import kit.src.lib as kit)
(define (main) : i64 (+ (core.base) (kit.seven)))"
          1)
        transport
        job))
    (when
      (lsp-documents-smoke-check-cache-ok? (& state.documents) (& main-uri))
      (io.panic "a production import of a test-only dependency checked"))
    (set!
      state
      (lsp-test-deliver
        state
        (lsp-test-document-event
          "textDocument/didChange"
          main-uri
          "(import core.src.lib as core)
(cfg test (import kit.src.lib as kit))
(define (main) : i64 (core.base))"
          2)
        transport
        job))
    (unless
      (lsp-documents-smoke-check-cache-ok? (& state.documents) (& main-uri))
      (io.panic "a test-material import of a test-only dependency failed"))
    (set!
      state
      (lsp-test-deliver
        state
        (lsp-test-document-event
          "textDocument/didOpen"
          test-root-uri
          "(import kit.src.lib as kit)
(define (seven-again) : i64 (kit.seven))"
          1)
        transport
        job))
    (unless
      (lsp-documents-smoke-check-cache-ok?
        (& state.documents)
        (& test-root-uri))
      (io.panic "a repository test root lost its test-only dependency"))
    (set!
      state
      (lsp-test-deliver
        state
        (lsp-test-document-event
          "textDocument/didOpen"
          support-uri
          "(import kit.src.lib as kit)
(define (kit-seven) : i64 (kit.seven))"
          1)
        transport
        job))
    (unless
      (lsp-documents-smoke-check-cache-ok? (& state.documents) (& support-uri))
      (io.panic
        "a support file only tests import lost its test-only dependency"))
    (lsp.lsp-server-state-destroy! state)
    (tc.tc-job-state-retire-owned-storage! job)
    (lsp.lsp-frame-memory-reset!)
    (arena.destroy-safe! transport)
    (lsp.lsp-frame-fresh-session-reset!)))

(cfg
  test
  (define (lsp-configured-lint-test-watch [uri : (& str)]) : json.Json
    (lsp.lsp-json-obj
      "jsonrpc"
      (JsonString "2.0")
      "method"
      (JsonString "workspace/didChangeWatchedFiles")
      "params"
      (lsp.lsp-json-obj
        "changes"
        (lsp.lsp-json-array
          (lsp.lsp-json-list-cons
            (lsp.lsp-json-obj
              "uri"
              (JsonString (string.copy uri))
              "type"
              (lsp.lsp-json-number 2))
            (json.list-empty)))))))

(cfg
  test
  (define (lsp-configured-lint-test-manifest [level : (& str)]) : unit
    (io.write-file
      "target/lsp_configured_lint/typelisp.pkg"
      (byte_buf.str-as-bytes
        (cat.str-cat
          "(package (name \"configured\") (version \"1\") (kind \"bin\") (entry \"main.tl\") (lint (rule single-begin "
          (string.copy level)
          ")))")))))

;; The package's configured lint policy decides the LSP severity (#7336). A
;; manifest change invalidates the cached result: a code action at the same
;; document version offers no lint edit until the watched-file refresh
;; republishes under the new policy. A change older than the retained version
;; is dropped without analysis or publication.
(test
  lsp-configured-lint-follows-manifest-and-version
  (compiler_load.compiler-load-session-cache-disable-for-test!)
  (lsp.lsp-frame-session-cache-enable!)
  (let
    [root : String "target/lsp_configured_lint"]
    [transport : arena.Arena (arena.make)]
    [job : tc.TcJobState (tc.tc-job-state-new)]
    [_setup : unit
      (begin
        (match (fs.try-mkdir-if-missing (& root))
          [(OkIoUnit) unit]
          [(ErrIoUnit _) unit])
        (lsp-configured-lint-test-manifest "deny"))]
    [root-uri : String
      (lsp.lsp-resolved-path-to-file-uri
        (lsp.lsp-normalized-absolute-path (& root)))]
    [uri : String
      (lsp.lsp-resolved-path-to-file-uri
        (lsp.lsp-normalized-absolute-path "target/lsp_configured_lint/main.tl"))]
    [manifest-uri : String
      (lsp.lsp-resolved-path-to-file-uri
        (lsp.lsp-normalized-absolute-path
          "target/lsp_configured_lint/typelisp.pkg"))]
    [source : String "(define (main) : i64\n  (begin 42))"]
    [state : lvf.LspServerState
      (lsp.lsp-server-state-initialize-workspaces
        (lsp.lsp-server-state-new)
        (lsp.lsp-json-obj
          "params"
          (lsp.lsp-json-obj
            "workspaceFolders"
            (lsp.lsp-json-array
              (lsp.lsp-json-list-cons
                (lsp.lsp-json-obj
                  "uri"
                  (JsonString root-uri)
                  "name"
                  (JsonString "configured"))
                (json.list-empty)))))
        (& (lsp.lsp-default-compiler-options)))]
    (set!
      state
      (lsp-test-deliver
        state
        (lsp-test-document-event "textDocument/didOpen" (& uri) (& source) 3)
        transport
        job))
    (let
      [published : String (lsp.lsp-frame-memory-copy-stdout)]
      (unless
        (and
          (string.contains (& published) "\"code\":\"single-begin\"")
          (string.contains (& published) "\"severity\":1")
          (string.contains (& published) "\"version\":3}"))
        (io.panic "a configured deny did not publish as a versioned LSP error")))
    (set!
      state
      (lsp-test-deliver
        state
        (lsp-lint-test-code-action (& uri) "single-begin")
        transport
        job))
    (unless
      (string.contains
        (& (lsp.lsp-frame-memory-copy-stdout))
        "Suppress single-begin for this form")
      (io.panic "the current lint result offered no suppression"))
    ;; Same document version, changed policy: the cached result is stale.
    (lsp-configured-lint-test-manifest "warn")
    (set!
      state
      (lsp-test-deliver
        state
        (lsp-lint-test-code-action (& uri) "single-begin")
        transport
        job))
    (when
      (string.contains
        (& (lsp.lsp-frame-memory-copy-stdout))
        "Suppress single-begin for this form")
      (io.panic "a code action used a lint result of a changed policy"))
    (set!
      state
      (lsp-test-deliver
        state
        (lsp-configured-lint-test-watch (& manifest-uri))
        transport
        job))
    (let
      [published : String (lsp.lsp-frame-memory-copy-stdout)]
      (unless
        (and
          (string.contains (& published) "\"code\":\"single-begin\"")
          (string.contains (& published) "\"severity\":2")
          (not (string.contains (& published) "\"severity\":1")))
        (io.panic "a manifest watch did not republish under the new policy")))
    (set!
      state
      (lsp-test-deliver
        state
        (lsp-lint-test-code-action (& uri) "single-begin")
        transport
        job))
    (unless
      (string.contains
        (& (lsp.lsp-frame-memory-copy-stdout))
        "Suppress single-begin for this form")
      (io.panic "the republished lint result offered no suppression"))
    (set!
      state
      (lsp-test-deliver
        state
        (lsp-test-document-event
          "textDocument/didChange"
          (& uri)
          "(define (main) : i64 42)"
          2)
        transport
        job))
    (unless
      (and
        (string.eq (& (lsp.lsp-frame-memory-copy-stdout)) "")
        (=
          (array-ref
            state.documents.slots
            (lsp.lsp-documents-find-index (& state.documents) (& uri))).version
          3))
      (io.panic "a stale document version was analyzed or published"))
    (lsp.lsp-server-state-destroy! state)
    (tc.tc-job-state-retire-owned-storage! job)
    (lsp.lsp-frame-memory-reset!)
    (arena.destroy-safe! transport)
    (lsp.lsp-frame-fresh-session-reset!)))

;; A parse that needed recovery keeps the syntax findings of the forms it
;; parsed; module-wide findings, which a dropped form could refute, fail
;; closed with the semantic ones.
(test
  lsp-configured-lint-recovered-parse-keeps-syntax-findings
  (compiler_load.compiler-load-session-cache-disable-for-test!)
  (lsp.lsp-frame-session-cache-enable!)
  (let
    [transport : arena.Arena (arena.make)]
    [job : tc.TcJobState (tc.tc-job-state-new)]
    [uri : String "file:///lsp-lint-recovered.tl"]
    [state : lvf.LspServerState
      (lsp-test-deliver
        (lsp.lsp-server-state-new)
        (lsp-test-document-event
          "textDocument/didOpen"
          (& uri)
          "(import stdlib.string as s)\n(define (main) : i64\n  (begin 42))"
          1)
        transport
        job)]
    (let
      [published : String (lsp.lsp-frame-memory-copy-stdout)]
      (unless
        (and
          (string.contains (& published) "\"code\":\"single-begin\"")
          (string.contains (& published) "\"code\":\"unused-import\""))
        (io.panic "the parsed control document lost a lint finding")))
    (set!
      state
      (lsp-test-deliver
        state
        (lsp-test-document-event
          "textDocument/didChange"
          (& uri)
          "(import stdlib.string as s)\n(define)\n(define (main) : i64\n  (begin 42))"
          2)
        transport
        job))
    (let
      [published : String (lsp.lsp-frame-memory-copy-stdout)]
      (unless
        (and
          (string.contains (& published) "parse: malformed define")
          (string.contains (& published) "\"code\":\"single-begin\"")
          (not (string.contains (& published) "\"code\":\"unused-import\"")))
        (io.panic "a recovered parse did not keep only its reliable findings")))
    (lsp.lsp-server-state-destroy! state)
    (tc.tc-job-state-retire-owned-storage! job)
    (lsp.lsp-frame-memory-reset!)
    (arena.destroy-safe! transport)
    (lsp.lsp-frame-fresh-session-reset!)))

;; A configured baseline is read-only input to the lint result: one LSP
;; cannot read reports a lint-config error, and a watched change of that file
;; refreshes and republishes the document.
(test
  lsp-configured-lint-baseline-watch-republishes
  (compiler_load.compiler-load-session-cache-disable-for-test!)
  (lsp.lsp-frame-session-cache-enable!)
  (let
    [root : String "target/lsp_configured_baseline"]
    [baseline-path : String "target/lsp_configured_baseline/debt.txt"]
    [transport : arena.Arena (arena.make)]
    [job : tc.TcJobState (tc.tc-job-state-new)]
    [_setup : unit
      (begin
        (match (fs.try-mkdir-if-missing (& root))
          [(OkIoUnit) unit]
          [(ErrIoUnit _) unit])
        (fs.try-remove-file-if-exists (& baseline-path))
        (io.write-file
          "target/lsp_configured_baseline/typelisp.pkg"
          (byte_buf.str-as-bytes
            "(package (name \"baselined\") (version \"1\") (kind \"bin\") (entry \"main.tl\") (lint (baseline check \"debt.txt\")))")))]
    [root-uri : String
      (lsp.lsp-resolved-path-to-file-uri
        (lsp.lsp-normalized-absolute-path (& root)))]
    [uri : String
      (lsp.lsp-resolved-path-to-file-uri
        (lsp.lsp-normalized-absolute-path
          "target/lsp_configured_baseline/main.tl"))]
    [baseline-uri : String
      (lsp.lsp-resolved-path-to-file-uri
        (lsp.lsp-normalized-absolute-path (& baseline-path)))]
    [state : lvf.LspServerState
      (lsp.lsp-server-state-initialize-workspaces
        (lsp.lsp-server-state-new)
        (lsp.lsp-json-obj
          "params"
          (lsp.lsp-json-obj
            "workspaceFolders"
            (lsp.lsp-json-array
              (lsp.lsp-json-list-cons
                (lsp.lsp-json-obj
                  "uri"
                  (JsonString root-uri)
                  "name"
                  (JsonString "baselined"))
                (json.list-empty)))))
        (& (lsp.lsp-default-compiler-options)))]
    (set!
      state
      (lsp-test-deliver
        state
        (lsp-test-document-event
          "textDocument/didOpen"
          (& uri)
          "(define (main) : i64\n  (begin 42))"
          1)
        transport
        job))
    (let
      [published : String (lsp.lsp-frame-memory-copy-stdout)]
      (unless
        (and
          (string.contains (& published) "\"code\":\"lint-config\"")
          (string.contains (& published) "\"code\":\"single-begin\""))
        (io.panic "an unreadable baseline did not fail closed")))
    (io.write-file
      (& baseline-path)
      (byte_buf.str-as-bytes (lint_baseline.header "baselined")))
    (set!
      state
      (lsp-test-deliver
        state
        (lsp-configured-lint-test-watch (& baseline-uri))
        transport
        job))
    (let
      [published : String (lsp.lsp-frame-memory-copy-stdout)]
      (unless
        (and
          (string.contains (& published) "\"code\":\"single-begin\"")
          (not (string.contains (& published) "\"code\":\"lint-config\"")))
        (io.panic "a baseline watch did not refresh the lint result")))
    (fs.try-remove-file-if-exists (& baseline-path))
    (lsp.lsp-server-state-destroy! state)
    (tc.tc-job-state-retire-owned-storage! job)
    (lsp.lsp-frame-memory-reset!)
    (arena.destroy-safe! transport)
    (lsp.lsp-frame-fresh-session-reset!)))

(test
  lsp-max-errors-options-and-context-key
  (let
    [defaults : cli_option.CliCompileOptions (lsp.lsp-default-compiler-options)]
    (unless
      (= defaults.paths.max-errors 100)
      (io.panic "lsp default max-errors should be 100"))
    (match (json.parse "{\"maxErrors\":10}")
      [(OkJson direct-json)
        (match (lsp.lsp-read-typelisp-options direct-json (& defaults))
          [(Ok direct-opts warning)
            (unless
              (and
                (= direct-opts.paths.max-errors 10)
                (string.eq (& warning) "")
                (not
                  (lsp.lsp-compiler-options-equal? (& defaults) (& direct-opts))))
              (io.panic "direct maxErrors: 10 should update options cleanly"))
            (let
              [ws-a : lvf.LspWorkspaceIndex
                (lvf.LspWorkspaceIndex
                  (lsp.lsp-workspace-roots-new)
                  (lsp.lsp-workspace-sources-new)
                  (cli_option.clone-cli-compile-options (& defaults)))]
              [ws-b : lvf.LspWorkspaceIndex
                (lvf.LspWorkspaceIndex
                  (lsp.lsp-workspace-roots-new)
                  (lsp.lsp-workspace-sources-new)
                  (cli_option.clone-cli-compile-options (& direct-opts)))]
              [roots : lsp_svec.Vec (lsp_svec.new)]
              (when
                (string.eq
                  (lsp.lsp-workspace-semantic-context-key (& ws-a) (& roots))
                  (lsp.lsp-workspace-semantic-context-key (& ws-b) (& roots)))
                (io.panic
                  "workspace semantic context key must distinguish max-errors")))]
          [(Err _) (io.panic "valid maxErrors must not fail")])]
      [(ErrJson _) (io.panic "valid json failed to parse")])
    (match (json.parse "{\"typelisp\":{\"maxErrors\":25}}")
      [(OkJson nested-json)
        (match (lsp.lsp-read-typelisp-options nested-json (& defaults))
          [(Ok nested-opts warning)
            (unless
              (and
                (= nested-opts.paths.max-errors 25)
                (string.eq (& warning) ""))
              (io.panic "nested typelisp.maxErrors should update options"))]
          [(Err _) (io.panic "valid nested maxErrors must not fail")])]
      [(ErrJson _) (io.panic "valid nested json failed to parse")])
    (let
      [invalid-inputs : (Array String 7)
        (array
          "{\"maxErrors\":0}"
          "{\"maxErrors\":-5}"
          "{\"maxErrors\":1000001}"
          "{\"maxErrors\":1.5}"
          "{\"maxErrors\":\"10\"}"
          "{\"maxErrors\":true}"
          "{\"maxErrors\":null}")]
      (for [index (iterator.range 0 7)]
        (match (json.parse (& (array-ref invalid-inputs index)))
          [(OkJson bad-json)
            (match (lsp.lsp-read-typelisp-options bad-json (& defaults))
              [(Ok kept warning)
                (unless
                  (and
                    (= kept.paths.max-errors 100)
                    (not (string.eq (& warning) ""))
                    (lsp.lsp-compiler-options-equal? (& defaults) (& kept)))
                  (io.panic "invalid maxErrors must be ignored with a warning"))]
              [(Err _) (io.panic "invalid maxErrors must never return Err")])]
          [(ErrJson _) (io.panic "invalid maxErrors fixture json failed")])))))

(test
  lsp-uncached-check-and-get-type-enforce-error-budget
  (compiler_load.compiler-load-session-cache-disable-for-test!)
  (lsp.lsp-frame-session-cache-enable!)
  (let
    [root : String "target/lsp_uncached_check_budget"]
    [file-path : String "target/lsp_uncached_check_budget/main.tl"]
    [transport : arena.Arena (arena.make)]
    [job : tc.TcJobState (tc.tc-job-state-new)]
    [_setup : unit
      (begin
        (match (fs.try-mkdir-if-missing (& root))
          [(OkIoUnit) unit]
          [(ErrIoUnit _) unit])
        (io.write-file
          (& file-path)
          (byte_buf.str-as-bytes
            "(define (f0) : i64 missing_0)\n(define (f1) : i64 missing_1)\n(define (f2) : i64 missing_2)\n(define (f3) : i64 missing_3)\n(define (f4) : i64 missing_4)\n")))]
    [uri : String
      (lsp.lsp-resolved-path-to-file-uri
        (lsp.lsp-normalized-absolute-path (& file-path)))]
    [state : lvf.LspServerState (lsp.lsp-server-state-new)]
    (set! state.workspace.options.paths.max-errors 2)
    (set!
      state
      (lsp-test-deliver
        state
        (lsp.lsp-json-obj
          "jsonrpc"
          (JsonString "2.0")
          "id"
          (lsp.lsp-json-number 1)
          "method"
          (JsonString "tl/check")
          "params"
          (lsp.lsp-json-obj "uri" (JsonString (string.copy (& uri)))))
        transport
        job))
    (let
      [response : String (lsp.lsp-frame-memory-copy-stdout)]
      [unchecked : i64
        (cdiag.compiler-error-budget-unchecked
          (tc.tc-job-state-error-budget (tc.tc-serial-job-state)))]
      (unless
        (and
          (string.contains (& response) "\"success\":false")
          (string.contains (& response) "missing_0"))
        (io.panic "uncached tl/check must report the first error"))
      (unless
        (= unchecked 3)
        (io.panic
          "uncached tl/check must trip max-errors budget with 3 unchecked declarations")))
    (set!
      state
      (lsp-test-deliver
        state
        (lsp-test-document-event
          "textDocument/didOpen"
          (& uri)
          "(define (f0) : i64 missing_0)\n(define (f1) : i64 missing_1)\n(define (f2) : i64 missing_2)\n(define (f3) : i64 missing_3)\n(define (f4) : i64 missing_4)\n"
          1)
        transport
        job))
    (cdiag.compiler-error-budget-begin! (tc.tc-job-state-error-budget job) -1)
    (set!
      state
      (lsp-test-deliver
        state
        (lsp.lsp-json-obj
          "jsonrpc"
          (JsonString "2.0")
          "id"
          (lsp.lsp-json-number 2)
          "method"
          (JsonString "tl/getType")
          "params"
          (lsp.lsp-json-obj
            "textDocument"
            (lsp.lsp-json-obj "uri" (JsonString (string.copy (& uri))))
            "position"
            (lsp.lsp-json-obj
              "line"
              (lsp.lsp-json-number 0)
              "character"
              (lsp.lsp-json-number 0))))
        transport
        job))
    (let
      [unchecked : i64
        (cdiag.compiler-error-budget-unchecked
          (tc.tc-job-state-error-budget job))]
      (unless
        (= unchecked 3)
        (io.panic
          "tl/getType must trip max-errors budget with 3 unchecked declarations")))
    (cdiag.compiler-error-budget-begin! (tc.tc-job-state-error-budget job) -1)
    (set!
      state
      (lsp-test-deliver
        state
        (lsp.lsp-json-obj
          "jsonrpc"
          (JsonString "2.0")
          "id"
          (lsp.lsp-json-number 3)
          "method"
          (JsonString "textDocument/inlayHint")
          "params"
          (lsp.lsp-json-obj
            "textDocument"
            (lsp.lsp-json-obj "uri" (JsonString (string.copy (& uri))))
            "range"
            (lsp.lsp-json-obj
              "start"
              (lsp.lsp-json-obj
                "line"
                (lsp.lsp-json-number 0)
                "character"
                (lsp.lsp-json-number 0))
              "end"
              (lsp.lsp-json-obj
                "line"
                (lsp.lsp-json-number 5)
                "character"
                (lsp.lsp-json-number 0)))))
        transport
        job))
    (let
      [unchecked : i64
        (cdiag.compiler-error-budget-unchecked
          (tc.tc-job-state-error-budget job))]
      (unless
        (= unchecked 3)
        (io.panic
          "textDocument/inlayHint must trip max-errors budget with 3 unchecked declarations")))
    (fs.try-remove-file-if-exists (& file-path))
    (lsp.lsp-server-state-destroy! state)
    (tc.tc-job-state-retire-owned-storage! job)
    (lsp.lsp-frame-memory-reset!)
    (arena.destroy-safe! transport)
    (lsp.lsp-frame-fresh-session-reset!)))