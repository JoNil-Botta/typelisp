(cfg compile-profile (import compiler_driver_core as lsp_profile))
(import stdlib.clone as clone_gen)
(import package_profile_core as pkg_profile)
(import cli_option_core as cli_option)

;; lsp_frame_core.tl - Main-free selfhost LSP stdio framing and JSON-RPC slice.
;;
;; This driver owns JSON-RPC/LSP Content-Length framing over stdin/stdout plus
;; the first selfhost protocol loop: initialize/shutdown, document tracking, and
;; diagnostics for full-document open/change notifications.
(import stdlib.iterator)
(import compiler_owned_view as owned_view)
(import stdlib.str_cat_runtime as cat)
(import stdlib.fs)
(import stdlib.io)
(import stdlib.arena)
(import stdlib.byte_buf)
(import compiler_incremental_binary)
(import stdlib.json)
(import stdlib.sort)
(import stdlib.vector)
(import (vector.vector String) as lsp_svec)
(import lex as lexer)
(import read as reader)
(import compiler_builtin_ids as cbi)
(import compiler_module_name as module_name)
(import compiler_target_cfg_core as target_cfg)
(import compiler_check_core)
(import compiler_expand_query as expand)
(import compiler_semantic_index as sem)
(import doc_extract)
(import compiler_ast_types as ast)
(import compiler_ctfe as ctfe)
(import compiler_diagnostic as cdiag)
(import compiler_load)
(import compiler_parse_core as parser)
(import compiler_typecheck_core as tc)
(import format_tokens)
(import format_rules)
(import lint_core as lint)
(import lint_driver_core)
(import lint_config_core as lint_config)
(import lint_policy_core as lint_policy)
(import lint_result_core as lint_result)
(import lint_baseline_cli as lint_baseline)
(import lint_config_schema as lint_schema)
(import package_source_core)
(import package_dep_core)
(import build_run_core)
(import lsp_vector_families as lvf)
(import (vector.vector lvf.LspDeclEntry core) as lsp_decl_vec)
(import (vector.vector lvf.LspDocument core) as lsp_document_vec)
(import stdlib.string)
(import source_text_core as source_text)
(import token)
(import sym_i64_env)

(defmacro (lsp-global-shared-view [place : Expr]) : Expr
  `(unsafe
    (ptr-read (ptr-addr-of ,place))))

(defmacro (lsp-str3 [args : String ...]) : String
  `(cat.str-cat ,@args))

(defmacro (lsp-str4 [args : String ...]) : String
  `(cat.str-cat ,@args))

(defmacro (lsp-str5 [args : String ...]) : String
  `(cat.str-cat ,@args))

(defmacro (lsp-str7 [args : String ...]) : String
  `(cat.str-cat ,@args))

(define (lsp-read-file-text-or [path : (& source str)] [fallback : String])
  (:cold) : String
  (byte_buf.to-string (io.read-file-or path (byte_buf.from-string fallback))))

(define (lsp-write-file-text [path : String] [contents : String])
  (:cold) : unit
  (io.write-file path (byte_buf.str-as-bytes (& contents))))

(defenum LspFrameRead
  (:must-use)
  (Ok String)
  (Eof)
  (Err String))

;; Exact bytes captured from one in-process transcript run. JSON-RPC ids do
;; not appear here because they are owned by each input message and echoed by
;; the shared handlers; there is no process/session id counter to reset.
(defstruct LspTranscriptResult
  (stdout String)
  (stderr String)
  (status i64))

(defstruct LspTranscriptBatchEntry
  (case-id String)
  (input-path String)
  (stdout-path String)
  (stderr-path String)
  (status-path String))

(defenum ResultLspTranscriptBatchEntry
  (:must-use)
  (Ok LspTranscriptBatchEntry)
  (Err String))

(defenum LspLengthParse
  (:must-use)
  (Ignore)
  (Ok i64)
  (Err String))

(defenum LspStringResult
  (:must-use)
  (Ok String)
  (Err String))

(defenum LspUriPath
  (:must-use)
  (Ok String)
  (Err String))

(defenum LspJsonText
  (Ok String)
  (Missing))

(defenum LspJsonValue
  (Found json.Json)
  (Missing))

(defenum LspJsonFieldRef
  (:lifetimes value)
  (Found (& value json.Json))
  (Missing))

(defenum LspMessageEnvelope
  (Request)
  (Response)
  (Invalid))

(defenum LspCodeActionDocument
  (Found String String i64)
  (Missing))

(defenum LspInitializeLanguageConfig
  (:must-use)
  (Ok cli_option.CliCompileOptions String)
  (Err String))

(defenum LspDocumentLookup
  (Found String String lvf.LspDiagnosticUris)
  (Missing))

;; Narrow lookup for providers that must inspect the retained semantic owner.
;; Keeping this separate avoids widening the common text-only lookup contract.
(defenum LspSemanticDocumentLookup
  (Found lvf.LspDocument)
  (Missing))

(defenum LspDocumentDeclsLookup
  (Found String String lvf.LspDiagnosticUris lsp_decl_vec.Vec)
  (Missing))

(defenum LspDocumentHandleResult
  (Continue lsp_document_vec.Vec)
  (Exit lsp_document_vec.Vec))

(defenum LspHandleResult
  (Continue lvf.LspServerState)
  (Exit lvf.LspServerState))

;; Bounded, request-local workspace-symbol candidates. `rank` is 0 for an
;; exact match, 1 for a prefix match, and 2 for a substring match. Empty
;; queries assign rank 0 to every declaration and use the same tie-breaks.
(defstruct LspWorkspaceSymbolCandidate
  (rank i64)
  (row lvf.LspWorkspaceDeclRow))

(defstruct LspWorkspaceSymbolResults
  (slots (__tl_dyn-array LspWorkspaceSymbolCandidate))
  (len i64))

;; Request-local completion rows.  The provider keeps only the best fixed
;; prefix, so a large workspace cannot make one keystroke allocate an
;; unbounded candidate vector.  `stable-key` is an opaque semantic identity
;; (or an explicit language/workspace identity for non-semantic candidates).
(defstruct LspCompletionCandidate
  (match-rank i64)
  (source-rank i64)
  (namespace-rank i64)
  (kind i64)
  (label String)
  (detail String)
  (documentation String)
  (module String)
  (path String)
  (line i64)
  (col i64)
  (stable-key String)
  (new-text String))

(defstruct LspCompletionResults
  (slots (__tl_dyn-array LspCompletionCandidate))
  (len i64)
  (incomplete bool))

(defstruct LspWorkspaceSemanticQuery
  (slots (__tl_dyn-array lvf.LspWorkspaceSemanticFact))
  (len i64)
  ;; 0 complete, 1 refreshable, 2 currently incomplete.
  (completeness i64))

(defstruct LspRenameTarget
  (canonical-key String)
  ;; Exact source spelling selected by the user. Import aliases and module
  ;; components can share a canonical declaration while remaining separate
  ;; rename surfaces.
  (surface-name String)
  (kind sem.CompilerSemanticSymbolKind)
  (edit-span sem.CompilerSemanticSpan))

(defenum LspRenameTargetLookup
  (Found LspRenameTarget)
  (Missing))

(defenum LspRenameSourceLookup
  (Found String)
  (Missing))

(defenum LspRenameValidation
  (:must-use)
  (Ok i64)
  (Err String))

(defenum LspRenameModuleMove
  (Found String String)
  (Missing))

(defenum LspRenameModuleMoveLookup
  (:must-use)
  (Ok LspRenameModuleMove)
  (Err String))

(defstruct LspLineCol
  (line i64)
  (col i64))

(defstruct LspLineColCache
  (offset i64)
  (line i64)
  (col i64))

;; One request-local semantic-token candidate. Byte ranges remain the common
;; merge key; negotiated line/character positions are computed once after the
;; radix sort. `priority` resolves equal-start overlaps (exact semantic facts
;; precede lexical classifications).
(defstruct LspSemanticTokenCandidate
  (start-byte i64)
  (end-byte i64)
  (token-type i64)
  (modifiers i64)
  (priority i64))

(defstruct LspSemanticTokenCandidates
  (slots (__tl_dyn-array LspSemanticTokenCandidate))
  (len i64))

(defstruct LspDocumentHighlightCandidate
  (start-byte i64)
  (end-byte i64)
  (start-line i64)
  (start-col i64)
  (end-line i64)
  (end-col i64)
  (utf16-start-col i64)
  (utf16-end-col i64)
  (kind i64))

(defstruct LspDocumentHighlightResults
  (slots (__tl_dyn-array LspDocumentHighlightCandidate))
  (len i64)
  ;; Exposed to tests and measurements so the provider's single occurrence
  ;; pass remains observable without production counters.
  (record-visits i64))

;; Pure lexical context used by signature-help providers. Every offset is a
;; byte offset into the current document; position conversion happens only at
;; the public position-based entry point.
(defstruct LspCallContext
  (form-start i64)
  (head-start i64)
  (head-end i64)
  (active-argument i64))

(defenum LspCallContextLookup
  (Found LspCallContext)
  (Missing))

;; Syntax-only completion context. Dotted import paths deliberately remain
;; ambiguous between a module and a selected item until the semantic provider
;; resolves the receiver. `token` is the whole token written before the cursor;
;; `prefix` is its replaceable suffix after the final dot, and replacement ends
;; at the cursor. All offsets are exact UTF-8 byte offsets.
(defenum LspCompletionContextKind
  (Value)
  (CallHead)
  (Type)
  (ImportPathOrItem)
  (ImportAlias)
  (DottedMember)
  (Field)
  (Suppressed))

(defstruct LspCompletionContext
  (kind LspCompletionContextKind)
  (cursor-byte i64)
  (replace-start i64)
  (replace-end i64)
  (token-start i64)
  (token String)
  (prefix String)
  (receiver String)
  (head String)
  (form-start i64)
  (head-start i64)
  (head-end i64)
  (active-argument i64))

(defenum LspCompletionContextLookup
  (Found LspCompletionContext)
  (Missing))

(defstruct LspCursorContextScan
  (call LspCallContextLookup)
  (completion LspCompletionContextLookup))

(defstruct LspCompletionTokenScan
  (end i64)
  (last-dot i64))

(defenum LspOffsetLookup
  (Found i64)
  (Missing))

;; Folding-range scan position: 1-based line, 1-based negotiated column, and
;; whether anything other than whitespace has been seen on the current line.
(defstruct LspFoldCursor
  (line i64)
  (col i64)
  (code bool))

;; A token at the end of an unfinished document may still extend to a valid
;; identity. Only Complete can resolve an import; Prefix never changes grammar.
(defenum LspDottedImportNameKind
  (Complete)
  (Prefix)
  (Invalid))

(defenum LspImportTarget
  (Found String i64 i64)
  (Missing))

(defenum LspEditResult
  (:must-use)
  (Ok String)
  (Err String))

(defenum LspSaveResult
  (:must-use)
  (Ok unit)
  (Err String))

(defenum LspBatchOpResult
  (:must-use)
  (Ok String json.Json)
  (Err String json.Json))

(defenum LspBatchRunResult
  (:must-use)
  (Ok String json.JsonSeq)
  (Err String i64 String json.Json))

(defenum LspPathParam
  (:must-use)
  (Ok json.JsonSeq)
  (Err String))

(defenum LspPathLookup
  (:must-use)
  (Found i64 i64 String)
  (Err String))

(defenum LspValidationResult
  (:must-use)
  (Valid)
  (Invalid i64 i64 String String String))

(clone_gen.gen-clone LspValidationResult)

(defenum LspSemanticSnapshotStatus
  (Missing)
  (Current i64 bool)
  (Stale i64 bool))

;; One identity-first query shared by definition and hover. Both records are
;; immutable values owned by the current document's semantic snapshot.
(defenum LspSemanticSymbolQuery
  (Found sem.CompilerSemanticRecord sem.CompilerSemanticRecord)
  (Missing))

(defstruct LspAnalyzeResult
  (diagnostic-uris lvf.LspDiagnosticUris)
  (check-cache lvf.LspCheckCache)
  (semantic-index sem.CompilerSemanticSourceIndex)
  (semantic-present bool)
  (lint lvf.LspLintCache))

(define (lsp-frame-space? [c : char])
  (:cold) : bool
  (or (= c ' ') (= c '\t')))

(define (lsp-frame-trim-right-space-cr [text : String])
  (:cold) : String
  (let
    [i : i64 (string.string-length text)]
    [end : i64 (string.string-length text)]
    [done : bool false]
    (while (> i 0)
      (if done
        (set! i 0)
        (let
          [c : char (string.string-ref text (- i 1))]
          (if (or (lsp-frame-space? c) (= c '\r'))
            (begin
              (set! end (- i 1))
              (-= i 1))
            (set! done true)))))
    (string.substring text 0 end)))

(define (lsp-frame-trim-left-space [text : String])
  (:cold) : String
  (let
    [n : i64 (string.string-length text)]
    [i : i64 0]
    [start : i64 0]
    [done : bool false]
    (while (< i n)
      (if done
        (set! i n)
        (if (lsp-frame-space? (string.string-ref text i))
          (begin
            (set! start (+ i 1))
            (+= i 1))
          (set! done true))))
    (string.substring text start (- n start))))

(define (lsp-frame-trim-header-value [text : String])
  (:cold) : String
  (lsp-frame-trim-left-space (lsp-frame-trim-right-space-cr text)))

(define (lsp-frame-digit? [c : char])
  (:cold) : bool
  (and (>= c '0') (<= c '9')))

(define (lsp-frame-decimal? [text : (& text str)])
  (:cold) : bool
  (let
    [n : i64 (string.string-length text)]
    [i : i64 0]
    [ok : bool true]
    (if (= n 0)
      false
      (begin
        (while (< i n)
          (if ok
            (if (lsp-frame-digit? (string.string-ref text i))
              (+= i 1)
              (begin
                (set! ok false)
                (set! i n)))
            (set! i n)))
        ok))))

(define (lsp-frame-parse-content-length [line : String])
  (:cold) : LspLengthParse
  (if (source_text.starts-with? line "Content-Length:")
    (let
      [value : String
        (lsp-frame-trim-header-value
          (string.substring line 15 (- (string.string-length line) 15)))]
      (if (lsp-frame-decimal? value)
        (let
          [n : i64 (string.>int value)]
          (if (< n 0)
            (Err "lsp: invalid Content-Length")
            (Ok n)))
        (Err "lsp: invalid Content-Length")))
    Ignore))

;; The LSP is serial, so the narrow frame boundary can select one active
;; memory transport without plumbing transport arguments through every request
;; handler. Stdio remains the default. The transport's arena handle, input
;; snapshot, cursor, EOF flag and captured output form one value: install and
;; reset replace it whole, so no field outlives the owner it was built in, and
;; the transcript wrapper resets it before its arenas are retired.
(defstruct LspFrameMemoryState
  (active bool)
  (owner arena.Arena)
  (input String)
  (input-offset i64)
  (eof bool)
  (stdout String)
  (stderr String))

(define lsp-frame-memory-state : LspFrameMemoryState
  (LspFrameMemoryState
    false
    (unsafe
      (arena.from-raw-handle 0))
    ""
    0
    false
    ""
    ""))

(define (lsp-frame-memory-reset!)
  (:cold) : unit
  (set!
    lsp-frame-memory-state
    (LspFrameMemoryState
      false
      (unsafe
        (arena.from-raw-handle 0))
      ""
      0
      false
      ""
      "")))

(define (lsp-frame-memory-install!
  [input : (& input str)]
  [transport-arena : i64])
  (:cold) : unit
  (set!
    lsp-frame-memory-state
    (in-arena
      (unsafe
        (arena.from-raw-handle transport-arena))
      (LspFrameMemoryState
        true
        (unsafe
          (arena.from-raw-handle transport-arena))
        (string.copy input)
        0
        false
        ""
        ""))))

(define (lsp-frame-memory-stdout-append! [text : String])
  (:cold) : unit
  (in-arena
    lsp-frame-memory-state.owner
    (set!
      lsp-frame-memory-state.stdout
      (cat.str-cat-scoped lsp-frame-memory-state.stdout text))))

(define (lsp-frame-memory-copy-stdout)
  (:cold) : String
  (string.copy (& lsp-frame-memory-state.stdout)))

(define (lsp-frame-memory-stderr-append! [text : String])
  (:cold) : unit
  (in-arena
    lsp-frame-memory-state.owner
    (set!
      lsp-frame-memory-state.stderr
      (cat.str-cat-scoped lsp-frame-memory-state.stderr text))))

(define (lsp-frame-memory-read-line)
  (:cold) : io.StdinRead
  (let
    [n : i64 (string.string-length lsp-frame-memory-state.input)]
    [start : i64 lsp-frame-memory-state.input-offset]
    (if (or lsp-frame-memory-state.eof (>= start n))
      (begin
        (set! lsp-frame-memory-state.eof true)
        (io.StdinRead (byte_buf.new) true))
      (let
        [end : i64 start]
        [found-newline : bool false]
        (while (and (< end n) (not found-newline))
          (if (= (string.string-ref lsp-frame-memory-state.input end) '\n')
            (set! found-newline true)
            (+= end 1)))
        (if found-newline
          (begin
            (set! lsp-frame-memory-state.input-offset (+ end 1))
            (io.StdinRead
              (byte_buf.from-string
                (string.substring
                  lsp-frame-memory-state.input
                  start
                  (- end start)))
              false))
          (begin
            (set! lsp-frame-memory-state.input-offset n)
            (set! lsp-frame-memory-state.eof true)
            (io.StdinRead
              (byte_buf.from-string
                (string.substring
                  lsp-frame-memory-state.input
                  start
                  (- n start)))
              true)))))))

(define (lsp-frame-memory-read-bytes [count : i64])
  (:cold) : io.StdinRead
  (let
    [n : i64 (string.string-length lsp-frame-memory-state.input)]
    [start : i64 lsp-frame-memory-state.input-offset]
    [available : i64 (- n lsp-frame-memory-state.input-offset)]
    [take : i64
      (if (< available count)
        available
        count)]
    [next : i64 (+ lsp-frame-memory-state.input-offset take)]
    [short : bool (< available count)]
    (set! lsp-frame-memory-state.input-offset next)
    (when short (set! lsp-frame-memory-state.eof true))
    (io.StdinRead
      (byte_buf.from-string
        (string.substring lsp-frame-memory-state.input start take))
      lsp-frame-memory-state.eof)))

(define (lsp-frame-input-read-line)
  (:cold) : io.StdinRead
  (if lsp-frame-memory-state.active
    (lsp-frame-memory-read-line)
    (io.stdin-read-line)))

(define (lsp-frame-input-read-bytes [count : i64])
  (:cold) : io.StdinRead
  (if lsp-frame-memory-state.active
    (lsp-frame-memory-read-bytes count)
    (io.stdin-read-bytes count)))

(define (lsp-frame-read-message)
  (:cold) : LspFrameRead
  (let
    [content-length : i64 -1]
    [saw-header : bool false]
    [done : bool false]
    [clean-eof : bool false]
    [err : String ""]
    [has-error : bool false]
    (while (not done)
      (let
        [line-read : io.StdinRead (lsp-frame-input-read-line)]
        [line-eof : bool (io.stdin-read-eof? (& line-read))]
        [line : String
          (lsp-frame-trim-right-space-cr
            (byte_buf.to-string (io.stdin-read-buffer line-read)))]
        (if line-eof
          (if (= (string.string-length line) 0)
            (if saw-header
              (begin
                (set! err "lsp: EOF before header terminator")
                (set! has-error true)
                (set! done true))
              (begin
                (set! clean-eof true)
                (set! done true)))
            (begin
              (set! saw-header true)
              (match (lsp-frame-parse-content-length line)
                [(Ignore) unit]
                [(Ok n) (set! content-length n)]
                [(Err message)
                  (set! err message)
                  (set! has-error true)
                  (set! done true)])))
          (if (string.eq line "")
            (set! done true)
            (begin
              (set! saw-header true)
              (match (lsp-frame-parse-content-length line)
                [(Ignore) unit]
                [(Ok n) (set! content-length n)]
                [(Err message)
                  (set! err message)
                  (set! has-error true)
                  (set! done true)]))))))
    (cond
      [clean-eof Eof]
      [has-error (Err err)]
      [(< content-length 0) (Err "lsp: missing Content-Length")]
      [else
        (let
          [payload-read : io.StdinRead
            (lsp-frame-input-read-bytes content-length)]
          [payload-eof : bool (io.stdin-read-eof? (& payload-read))]
          [payload : String
            (byte_buf.to-string (io.stdin-read-buffer payload-read))]
          (if (and
            payload-eof
            (< (string.string-length payload) content-length))
            (Err "lsp: truncated payload")
            (Ok payload)))])))

(define (lsp-frame-stdout-write [text : String])
  (:cold) : unit
  (if lsp-frame-memory-state.active
    (lsp-frame-memory-stdout-append! text)
    (io.stdout-write (byte_buf.str-as-bytes (& text)))))

(define (lsp-frame-stderr-write [text : String])
  (:cold) : unit
  (if lsp-frame-memory-state.active
    (lsp-frame-memory-stderr-append! text)
    (io.stderr-write (byte_buf.str-as-bytes (& text)))))

(define (lsp-frame-stdout-flush)
  (:cold) : unit
  (unless lsp-frame-memory-state.active (io.stdout-flush)))

(define (lsp-frame-write-body [body : String])
  (:cold) : unit
  (lsp-frame-stdout-write
    (cat.str-cat
      "Content-Length: "
      (string.int->string (string.string-length body))
      "\r\n\r\n"
      body
      ""))
  (lsp-frame-stdout-flush))

(define (lsp-json-number [value : i64])
  (:cold) : json.Json
  (JsonNumber (string.int->string value)))

(define (lsp-json-member
  [k : String]
  [v : json.Json]
  [rest : json.JsonMemberSeq])
  (:cold) : json.JsonMemberSeq
  (json.member-cons k v rest))

(define (lsp-json-object [members : json.JsonMemberSeq])
  (:cold) : json.Json
  (JsonObject (box members)))

(define (lsp-json-list-cons [value : json.Json] [rest : json.JsonSeq])
  (:cold) : json.JsonSeq
  (json.list-cons value rest))

(define (lsp-json-array [items : json.JsonSeq])
  (:cold) : json.Json
  (JsonArray (box items)))

;; Build a JSON object from alternating key/value operands, in order.
(defmacro (lsp-json-obj [args : Expr ...]) : Expr
  (let
    [index : i64 (comptime.expr-list-length args)]
    [members : Expr `(json.member-list-empty)]
    (while (> index 1)
      (set!
        members
        `(json.member-cons
          ,(comptime.expr-list-nth args (- index 2))
          ,(comptime.expr-list-nth args (- index 1))
          ,members))
      (-= index 2))
    `(json.JsonObject (box ,members))))

(defmacro (lsp-json-object1 [args : Expr ...]) : Expr
  `(lsp-json-obj ,@args))

(defmacro (lsp-json-object2 [args : Expr ...]) : Expr
  `(lsp-json-obj ,@args))

(define (lsp-json-field-ref [value : (& value json.Json)] [key : (& key str)])
  (:cold) : (LspJsonFieldRef value)
  (match value
    [(JsonObject members)
      (let
        [count : i64 (json.member-list-count-ref members)]
        (for [index (iterator.range 0 count)]
          (let
            [member : (& value json.JsonMember)
              (& (array-ref members.slots index))]
            (when (string.eq member.key key) (return (Found (& member.value))))))
        Missing)]
    [_ Missing]))

(define (lsp-json-string-field [value : (& value json.Json)] [key : String])
  (:cold) : LspJsonText
  (match (lsp-json-field-ref value (& key))
    [(Found field)
      (match field
        [(JsonString text) (Ok (string.copy text))]
        [_ Missing])]
    [(Missing) Missing]))

(define (lsp-json-string-field-default
  [value : (& json.Json)]
  [key : String]
  [fallback : String])
  (:cold) : String
  (match (lsp-json-string-field value key)
    [(Ok text) text]
    [(Missing) fallback]))

(define lsp-hierarchical-symbols : bool
  false)

(define (lsp-initialize-hierarchical-symbols? [message : (& json.Json)])
  (:cold) : bool
  (match (lsp-json-field-ref message "params")
    [(Found params)
      (match (lsp-json-field-ref params "capabilities")
        [(Found caps)
          (match (lsp-json-field-ref caps "textDocument")
            [(Found document)
              (match (lsp-json-field-ref document "documentSymbol")
                [(Found symbols)
                  (match (lsp-json-field-ref
                    symbols
                    "hierarchicalDocumentSymbolSupport")
                    [(Found value)
                      (match value
                        [(JsonBool enabled) enabled]
                        [_ false])]
                    [_ false])]
                [_ false])]
            [_ false])]
        [_ false])]
    [_ false]))

(define lsp-position-encoding-utf8 : bool
  false)

(define (lsp-default-compiler-options) : cli_option.CliCompileOptions
  (let
    [paths : cli_option.CompilerInvocationPaths
      (compiler_load.compiler-load-active-invocation-paths)]
    (set! paths.max-errors sem.compiler-semantic-index-parse-error-limit)
    (cli_option.cli-compile-options-with-paths paths)))

(define (lsp-position-encoding-name)
  (:cold) : String
  (if lsp-position-encoding-utf8
    "utf-8"
    "utf-16"))

(define (lsp-position-encoding-use-utf16!)
  (:cold) : unit
  (set! lsp-position-encoding-utf8 false))

(define (lsp-position-encoding-use-utf8!)
  (:cold) : unit
  (set! lsp-position-encoding-utf8 true))

(define (lsp-position-encodings-offer-utf8? [items : json.JsonSeq])
  (:cold) : bool
  (let
    [i : i64 0]
    [n : i64 (json.list-count-ref (& items))]
    [found : bool false]
    (while (and (< i n) (not found))
      (match (json.list-get-index-owned (& items) i)
        [(JsonFound entry)
          (match entry
            [(JsonString name)
              (when (string.eq name "utf-8") (set! found true))]
            [_ unit])]
        [(JsonMissing) unit])
      (+= i 1))
    found))

;; LSP 3.17 defaults to UTF-16. TypeLisp also supports UTF-8 positions and
;; selects them whenever the client explicitly offers that encoding.
(define (lsp-initialize-position-encoding-utf8? [message : (& json.Json)])
  (:cold) : bool
  (match (json.object-get-value-owned-ref message "params")
    [(JsonFound params)
      (match (json.object-get params "capabilities")
        [(JsonFound capabilities)
          (match (json.object-get capabilities "general")
            [(JsonFound general)
              (match (json.object-get general "positionEncodings")
                [(JsonFound encodings)
                  (match encodings
                    [(JsonArray items)
                      (lsp-position-encodings-offer-utf8? (deref items))]
                    [_ false])]
                [(JsonMissing) false])]
            [(JsonMissing) false])]
        [(JsonMissing) false])]
    [(JsonMissing) false]))

(define (lsp-compiler-options-equal?
  [left : (& cli_option.CliCompileOptions)]
  [right : (& cli_option.CliCompileOptions)]) : bool
  (and
    (= left.has-target right.has-target)
    (= left.has-profile right.has-profile)
    (= left.has-debug right.has-debug)
    (= left.debug right.debug)
    (= left.paths.max-errors right.paths.max-errors)
    (=
      (pkg_profile.package-profile-release? (& left.profile))
      (pkg_profile.package-profile-release? (& right.profile)))
    (string.eq
      (cli_option.cli-option-target-name
        (target_cfg.clone-compiler-target-cfg (& left.target)))
      (cli_option.cli-option-target-name
        (target_cfg.clone-compiler-target-cfg (& right.target))))
    (lsp_svec.eq-vec (& left.cfgs) (& right.cfgs))))

(define (lsp-read-compiler-options
  [options : json.Json]
  [previous : (& cli_option.CliCompileOptions)]) : LspInitializeLanguageConfig
  (let
    [out : cli_option.CliCompileOptions
      (cli_option.clone-cli-compile-options previous)]
    [error : String ""]
    [warning : String ""]
    (match (json.object-get-value-owned-ref (& options) "target")
      [(JsonMissing) unit]
      [(JsonFound target-value)
        (match target-value
          [(JsonString target-name)
            (match (cli_option.cli-option-target target-name)
              [(Ok parsed-target)
                (set! out.target parsed-target)
                (set! out.has-target true)]
              [(Err message) (set! error (cat.str-cat "lsp: " message))])]
          [_ (set! error "lsp: initializationOptions.target must be a string")])])
    (when
      (= (string.string-length (& error)) 0)
      (match (lsp-json-field-ref (& options) "profile")
        [(Missing) unit]
        [(Found value)
          (match value
            [(JsonString name)
              (match (pkg_profile.package-profile-parse name)
                [(Ok profile)
                  (set! out.profile profile)
                  (set! out.has-profile true)]
                [(Err message) (set! error (cat.str-cat "lsp: " message))])]
            [_ (set! error "lsp: compiler profile must be a string")])]))
    (when
      (= (string.string-length (& error)) 0)
      (match (lsp-json-field-ref (& options) "debug")
        [(Missing) unit]
        [(Found value)
          (match value
            [(JsonBool debug)
              (set! out.debug debug)
              (set! out.has-debug true)]
            [_ (set! error "lsp: compiler debug must be a boolean")])]))
    (when
      (= (string.string-length (& error)) 0)
      (match (lsp-json-field-ref (& options) "maxErrors")
        [(Missing) unit]
        [(Found value)
          (match value
            [(JsonNumber text)
              (let
                [limit : i64 (cli_option.cli-option-max-errors text)]
                (if (< limit 0)
                  (set!
                    warning
                    "lsp: ignoring invalid maxErrors; expected an integer from 1 to 1000000")
                  (begin
                    (set! out.paths.max-errors limit)
                    (set! out.has-max-errors true))))]
            [_
              (set!
                warning
                "lsp: ignoring invalid maxErrors; expected an integer from 1 to 1000000")])]))
    (when
      (= (string.string-length error) 0)
      (match (json.object-get options "cfg")
        [(JsonMissing) unit]
        [(JsonFound cfg-value)
          (match cfg-value
            [(JsonArray items-box)
              (let
                [items : json.JsonSeq (deref items-box)]
                [index : i64 0]
                (set! out.cfgs (lsp_svec.new))
                (while (and
                  (= (string.string-length error) 0)
                  (< index items.len))
                  (match (owned_view.compiler-owned-element-view
                    items.slots
                    index)
                    [(JsonString name)
                      (lsp_svec.push-ref!
                        (&mut out.cfgs)
                        (string.copy (& name)))]
                    [_
                      (set!
                        error
                        "lsp: initializationOptions.cfg must contain strings")])
                  (+= index 1)))]
            [_ (set! error "lsp: initializationOptions.cfg must be an array")])]))
    (if (= (string.string-length error) 0)
      (Ok out warning)
      (Err error))))

(define (lsp-read-typelisp-options
  [options : json.Json]
  [previous : (& cli_option.CliCompileOptions)]) : LspInitializeLanguageConfig
  (match (json.object-get-value-owned-ref (& options) "typelisp")
    [(JsonFound nested) (lsp-read-compiler-options nested previous)]
    [(JsonMissing) (lsp-read-compiler-options options previous)]))

(define (lsp-initialize-language-config
  [message : (& json.Json)]
  [defaults : (& cli_option.CliCompileOptions)])
  (:cold) : LspInitializeLanguageConfig
  (match (json.object-get-value-owned-ref message "params")
    [(JsonMissing) (Ok (cli_option.clone-cli-compile-options defaults) "")]
    [(JsonFound params)
      (match (json.object-get params "initializationOptions")
        [(JsonMissing) (Ok (cli_option.clone-cli-compile-options defaults) "")]
        [(JsonFound options) (lsp-read-typelisp-options options defaults)])]))

(define (lsp-write-json [value : json.Json])
  (:cold) : unit
  (with-scratch
    (unsafe
      ;; unsafe: the memory transport copies output into its own arena.
      (lsp-frame-write-body (json.stringify value)))))

(define (lsp-write-response [id : json.Json] [result : json.Json])
  (:cold) : unit
  (lsp-write-json
    (lsp-json-obj "jsonrpc" (JsonString "2.0") "id" id "result" result)))

(define (lsp-write-error [id : json.Json] [code : i64] [message : (& str)])
  (:cold) : unit
  (lsp-write-json
    (lsp-json-obj
      "jsonrpc"
      (JsonString "2.0")
      "id"
      id
      "error"
      (lsp-json-obj
        "code"
        (lsp-json-number code)
        "message"
        (JsonString (string.copy message))))))

(define (lsp-write-log-message [kind : i64] [message : (& str)])
  (:cold) : unit
  (lsp-write-json
    (lsp-json-obj
      "jsonrpc"
      (JsonString "2.0")
      "method"
      (JsonString "window/logMessage")
      "params"
      (lsp-json-obj
        "type"
        (lsp-json-number kind)
        "message"
        (JsonString (string.copy message))))))

(define (lsp-document-request-error
  [id : json.Json]
  [message : String]
  [docs : lsp_document_vec.Vec])
  (:cold) : LspDocumentHandleResult
  (lsp-write-error id -32600 message)
  (Continue docs))

(define (lsp-write-error-with-data
  [id : json.Json]
  [code : i64]
  [message : String]
  [data : json.Json])
  (:cold) : unit
  (lsp-write-json
    (lsp-json-obj
      "jsonrpc"
      (JsonString "2.0")
      "id"
      id
      "error"
      (lsp-json-obj
        "code"
        (lsp-json-number code)
        "message"
        (JsonString message)
        "data"
        data))))

(define (lsp-write-error-with-context
  [id : json.Json]
  [code : i64]
  [message : String]
  [context : json.Json])
  (:cold) : unit
  (lsp-write-json
    (lsp-json-obj
      "jsonrpc"
      (JsonString "2.0")
      "id"
      id
      "error"
      (lsp-json-obj
        "code"
        (lsp-json-number code)
        "message"
        (JsonString (string.copy (& message)))
        "data"
        (lsp-json-obj
          "success"
          (JsonBool false)
          "error"
          (JsonString message)
          "context"
          context)))))

(define (lsp-write-parse-error [message : (& str)])
  (:cold) : unit
  (lsp-write-error JsonNull -32700 message))

(define (lsp-semantic-token-legend-types)
  (:cold) : json.Json
  (let
    [items : (__tl_dyn-array json.Json) (__tl_make-array json.Json 13)]
    (set! (array-ref items 0) (json.JsonString "namespace"))
    (set! (array-ref items 1) (json.JsonString "type"))
    (set! (array-ref items 2) (json.JsonString "enumMember"))
    (set! (array-ref items 3) (json.JsonString "function"))
    (set! (array-ref items 4) (json.JsonString "macro"))
    (set! (array-ref items 5) (json.JsonString "parameter"))
    (set! (array-ref items 6) (json.JsonString "variable"))
    (set! (array-ref items 7) (json.JsonString "property"))
    (set! (array-ref items 8) (json.JsonString "keyword"))
    (set! (array-ref items 9) (json.JsonString "comment"))
    (set! (array-ref items 10) (json.JsonString "string"))
    (set! (array-ref items 11) (json.JsonString "number"))
    (set! (array-ref items 12) (json.JsonString "operator"))
    (lsp-json-array (json.JsonSeq items 13))))

(define (lsp-semantic-token-legend-modifiers)
  (:cold) : json.Json
  (let
    [items : (__tl_dyn-array json.Json) (__tl_make-array json.Json 4)]
    (set! (array-ref items 0) (json.JsonString "declaration"))
    (set! (array-ref items 1) (json.JsonString "definition"))
    (set! (array-ref items 2) (json.JsonString "readonly"))
    (set! (array-ref items 3) (json.JsonString "defaultLibrary"))
    (lsp-json-array (json.JsonSeq items 4))))

(define (lsp-semantic-token-provider-capability)
  (:cold) : json.Json
  (lsp-json-obj
    "legend"
    (lsp-json-obj
      "tokenTypes"
      (lsp-semantic-token-legend-types)
      "tokenModifiers"
      (lsp-semantic-token-legend-modifiers))
    "full"
    (JsonBool true)))

(define (lsp-initialize-result)
  (:cold) : json.Json
  (lsp-json-obj
    "capabilities"
    (lsp-json-obj
      "positionEncoding"
      (JsonString (lsp-position-encoding-name))
      "textDocumentSync"
      (lsp-json-obj "openClose" (JsonBool true) "change" (lsp-json-number 1))
      "definitionProvider"
      (JsonBool true)
      "referencesProvider"
      (JsonBool true)
      "renameProvider"
      (lsp-json-obj "prepareProvider" (JsonBool true))
      "documentSymbolProvider"
      (JsonBool true)
      "documentHighlightProvider"
      (JsonBool true)
      "completionProvider"
      (lsp-json-obj "resolveProvider" (JsonBool false))
      "signatureHelpProvider"
      (lsp-json-obj
        "triggerCharacters"
        (lsp-json-array (lsp-json-list-cons (JsonString " ") (json.list-empty)))
        "retriggerCharacters"
        (lsp-json-array (lsp-json-list-cons (JsonString ")") (json.list-empty))))
      "codeActionProvider"
      (lsp-json-obj
        "codeActionKinds"
        (lsp-json-array
          (lsp-json-list-cons (JsonString "quickfix") (json.list-empty))))
      "inlayHintProvider"
      (JsonBool true)
      "documentFormattingProvider"
      (JsonBool true)
      "hoverProvider"
      (JsonBool true)
      "documentLinkProvider"
      (lsp-json-obj "resolveProvider" (JsonBool false))
      "foldingRangeProvider"
      (JsonBool true)
      "semanticTokensProvider"
      (lsp-semantic-token-provider-capability)
      "workspaceSymbolProvider"
      (JsonBool true)
      "workspace"
      (lsp-json-obj
        "workspaceFolders"
        (lsp-json-obj
          "supported"
          (JsonBool true)
          "changeNotifications"
          (JsonBool true))))
    "serverInfo"
    (lsp-json-obj
      "name"
      (JsonString "typelisp")
      "version"
      (JsonString "selfhost"))))

(define (lsp-diagnostic-uris-empty)
  (:cold) : lvf.LspDiagnosticUris
  (lvf.LspDiagnosticUris (__tl_make-array String 0) 0))

(define (lsp-diagnostic-uris-len [uris : (& uris lvf.LspDiagnosticUris)])
  (:cold) : i64
  uris.len)

(define (lsp-diagnostic-uris-get
  [uris : (& lvf.LspDiagnosticUris)]
  [index : i64])
  (:cold) : String
  (owned_view.compiler-owned-element-view uris.slots index))

(define (lsp-diagnostic-uris-contains-from?
  [uris : (& lvf.LspDiagnosticUris)]
  [uri : (& str)])
  (:cold) : bool
  (for [index (iterator.range 0 (lsp-diagnostic-uris-len uris))]
    (when (string.eq (lsp-diagnostic-uris-get uris index) uri) (return true)))
  false)

(define (lsp-diagnostic-uris-contains?
  [uris : (& lvf.LspDiagnosticUris)]
  [uri : (& str)])
  (:cold) : bool
  (lsp-diagnostic-uris-contains-from? uris uri))

(define (lsp-diagnostic-uris-add [uris : lvf.LspDiagnosticUris] [uri : String])
  (:cold) : lvf.LspDiagnosticUris
  (if (lsp-diagnostic-uris-contains? uris uri)
    uris
    (let
      [n : i64 (lsp-diagnostic-uris-len uris)]
      [slots : (__tl_dyn-array String) uris.slots]
      (unless
        (< n (array-length slots))
        (let
          [old-cap : i64 (array-length slots)]
          [new-cap : i64
            (if (< old-cap 4)
              4
              (* old-cap 2))]
          [bigger : (__tl_dyn-array String) (__tl_make-array String new-cap)]
          (for [index (iterator.range 0 n)]
            (set!
              (array-ref bigger index)
              (owned_view.compiler-owned-element-view slots index)))
          (set! slots bigger)))
      (set! (array-ref slots n) uri)
      (lvf.LspDiagnosticUris slots (+ n 1)))))

(define (lsp-semantic-snapshot-empty)
  (:cold) : lvf.LspSemanticSnapshot
  (lvf.LspSemanticSnapshot
    (sem.compiler-semantic-source-index-empty)
    -1
    ""
    ""
    false))

(define (lsp-semantic-snapshot-release!
  [snapshot : (&mut snapshot lvf.LspSemanticSnapshot)])
  (:cold) : unit
  (when
    snapshot.present
    (sem.compiler-semantic-source-index-release! (&mut snapshot.index))
    (set! snapshot.version -1)
    (set! snapshot.source-path "")
    (set! snapshot.source-text "")
    (set! snapshot.present false)))

(define (lsp-document-semantic-snapshot-status [doc : (& doc lvf.LspDocument)])
  (:cold) : LspSemanticSnapshotStatus
  (let
    [snapshot : lvf.LspSemanticSnapshot doc.semantic]
    (if (not snapshot.present)
      Missing
      (let
        [index : sem.CompilerSemanticSourceIndex snapshot.index]
        [version : i64 snapshot.version]
        [complete : bool
          (sem.compiler-semantic-source-index-complete? (& index))]
        [current : bool
          (and
            (= version doc.version)
            (string.eq snapshot.source-path doc.path)
            (string.eq snapshot.source-text doc.text))]
        (if current
          (Current version complete)
          (Stale version complete))))))

(define (lsp-document-semantic-record-at
  [doc : (& doc lvf.LspDocument)]
  [byte-position : i64])
  (:cold) : i64
  (match (lsp-document-semantic-snapshot-status doc)
    [(Current _ _)
      (sem.compiler-semantic-source-index-find-editable-record-at
        (& doc.semantic.index)
        (& doc.path)
        byte-position)]
    [_ -1]))

(define (lsp-semantic-record-exact-span?
  [record : (& record sem.CompilerSemanticRecord)])
  (:cold) : bool
  (let
    [span : sem.CompilerSemanticSpan record.span]
    [source-span : ast.AstSourceSpan span.source]
    (and
      (match record.provenance
        [(EditableSource) true]
        [_ false])
      (not (string.eq span.path ""))
      (>= span.start-byte 0)
      (> span.end-byte span.start-byte)
      (> (cast source-span.start-line : i64) 0)
      (> (cast source-span.start-col : i64) 0)
      (> (cast source-span.end-line : i64) 0)
      (> (cast source-span.end-col : i64) 0)
      (> span.utf16-start-col 0)
      (> span.utf16-end-col 0))))

(define (lsp-semantic-record-exact-editable?
  [record : (& record sem.CompilerSemanticRecord)])
  (:cold) : bool
  (and record.editable (lsp-semantic-record-exact-span? record)))

(define (lsp-document-semantic-symbol-query
  [doc : (& doc lvf.LspDocument)]
  [byte-position : i64])
  (:cold) : LspSemanticSymbolQuery
  (lsp-document-semantic-symbol-query-with-hover doc byte-position false))

(define (lsp-document-semantic-symbol-query-with-hover
  [doc : (& doc lvf.LspDocument)]
  [byte-position : i64]
  [hover? : bool])
  (:cold) : LspSemanticSymbolQuery
  (match (lsp-document-semantic-snapshot-status doc)
    [(Current _ _)
      (let
        [index : sem.CompilerSemanticSourceIndex doc.semantic.index]
        [cursor-index : i64
          (sem.compiler-semantic-source-index-find-editable-record-at
            (& index)
            (& doc.path)
            byte-position)]
        [cursor-record : sem.CompilerSemanticRecord
          (sem.compiler-semantic-source-index-get (& index) cursor-index)]
        [definition-index : i64
          (if (< cursor-index 0)
            -1
            (sem.compiler-semantic-source-index-find-symbol-role
              (& index)
              cursor-record.symbol
              Definition))]
        (if (or (< cursor-index 0) (< definition-index 0))
          Missing
          (let
            [cursor : sem.CompilerSemanticRecord cursor-record]
            [definition : sem.CompilerSemanticRecord
              (sem.compiler-semantic-source-index-get
                (& index)
                definition-index)]
            (if (and
              (lsp-semantic-record-exact-editable? cursor)
              (or
                (lsp-semantic-record-exact-editable? definition)
                (and
                  hover?
                  (or
                    (lsp-semantic-record-exact-span? (& definition))
                    (not
                      (string.eq
                        (sem.compiler-semantic-representation-signature
                          (& index)
                          (& definition))
                        ""))))))
              (Found cursor definition)
              Missing))))]
    [_ Missing]))

(define lsp-document-cache-arena : i64
  0)

(define (lsp-documents-find-index-from
  [docs : (& docs lsp_document_vec.Vec)]
  [uri : (& uri str)]
  [index : i64])
  (:cold) : i64
  (let
    [i : i64 index]
    [found : i64 -1]
    [done : bool false]
    (while (< i (lsp_document_vec.len docs))
      (if done
        (set! i (lsp_document_vec.len docs))
        (let
          [view : (& docs (Slice lvf.LspDocument)) (lsp_document_vec.view docs)]
          [doc : (& docs lvf.LspDocument) (& (array-ref view i))]
          (if (string.eq (& doc.uri) uri)
            (begin
              (set! found i)
              (set! done true)
              (set! i (lsp_document_vec.len docs)))
            (+= i 1)))))
    found))

(define (lsp-documents-find-index
  [docs : (& docs lsp_document_vec.Vec)]
  [uri : (& uri str)])
  (:cold) : i64
  (lsp-documents-find-index-from docs uri 0))

(define (lsp-documents-set-versioned!
  [docs : (&mut lsp_document_vec.Vec)]
  [uri : String]
  [path : String]
  [text : String]
  [version : i64]
  [diagnostic-uris : lvf.LspDiagnosticUris])
  (:cold) : unit
  (let
    [index : i64 (lsp-documents-find-index docs uri)]
    [cached-diagnostic-uris : lvf.LspDiagnosticUris
      (lsp-cache-diagnostic-uris-copy diagnostic-uris)]
    (if (>= index 0)
      (let
        [same-text : bool
          (string.eq (& (array-ref docs.slots index).text) (& text))]
        (set! (array-ref docs.slots index).uri uri)
        (set! (array-ref docs.slots index).path path)
        (set! (array-ref docs.slots index).text text)
        (set! (array-ref docs.slots index).version version)
        (set! (array-ref docs.slots index).outline "")
        (set!
          (array-ref docs.slots index).diagnostic-uris
          cached-diagnostic-uris)
        (unless
          same-text
          (set! (array-ref docs.slots index).decls (lsp_decl_vec.new))
          (set! (array-ref docs.slots index).decls-valid false)
          (set! (array-ref docs.slots index).check-cache LspCheckCacheInvalid)
          (set! (array-ref docs.slots index).lint LspLintCacheInvalid)))
      (let
        [doc : lvf.LspDocument
          (lvf.LspDocument
            uri
            path
            text
            version
            cached-diagnostic-uris
            (lsp_decl_vec.new)
            false
            ""
            LspCheckCacheInvalid
            LspLintCacheInvalid
            (lsp-semantic-snapshot-empty))]
        ;; Open buffers are correctness state, not an eviction cache. The
        ;; enclosing lsp_vector_families.LspServerState snapshot bounds their retained storage.
        (lsp_document_vec.push-ref! docs doc)))))

(define (lsp-documents-set-versioned
  [docs : lsp_document_vec.Vec]
  [uri : String]
  [path : String]
  [text : String]
  [version : i64]
  [diagnostic-uris : lvf.LspDiagnosticUris])
  (:cold) : lsp_document_vec.Vec
  (let
    [docs : lsp_document_vec.Vec docs]
    (lsp-documents-set-versioned!
      (&mut docs)
      uri
      path
      text
      version
      diagnostic-uris)
    docs))

(define (lsp-documents-set
  [docs : lsp_document_vec.Vec]
  [uri : String]
  [path : String]
  [text : String]
  [diagnostic-uris : lvf.LspDiagnosticUris])
  (:cold) : lsp_document_vec.Vec
  (lsp-documents-set-versioned docs uri path text -1 diagnostic-uris))

(define (lsp-documents-set-check-cache!
  [docs : (&mut docs lsp_document_vec.Vec)]
  [uri : (& uri str)]
  [check-cache : lvf.LspCheckCache])
  (:cold) : unit
  (let
    [index : i64 0]
    [found : i64 -1]
    (while (and (< index (lsp_document_vec.len docs)) (< found 0))
      (if (string.eq (& (array-ref docs.slots index).uri) uri)
        (set! found index)
        (+= index 1)))
    (when
      (>= found 0)
      (set! (array-ref docs.slots found).check-cache check-cache))))

(define (lsp-documents-set-check-cache
  [docs : lsp_document_vec.Vec]
  [uri : (& uri str)]
  [check-cache : lvf.LspCheckCache])
  (:cold) : lsp_document_vec.Vec
  (let
    [docs : lsp_document_vec.Vec docs]
    (lsp-documents-set-check-cache! (&mut docs) uri check-cache)
    docs))

(define (lsp-documents-set-lint!
  [docs : (&mut docs lsp_document_vec.Vec)]
  [uri : (& uri str)]
  [lint-cache : lvf.LspLintCache])
  (:cold) : unit
  (let
    [index : i64 (lsp-documents-find-index docs uri)]
    (when (>= index 0) (set! (array-ref docs.slots index).lint lint-cache))))

(define (lsp-document-install-semantic-index!
  [doc : (&mut lvf.LspDocument)]
  [version : i64]
  [semantic-index : sem.CompilerSemanticSourceIndex]) : unit
  (let
    [snapshot : lvf.LspSemanticSnapshot
      (in-arena
        (unsafe
          (arena.from-raw-handle semantic-index.owner-arena))
        (lvf.LspSemanticSnapshot
          semantic-index
          version
          (string.copy (& doc.path))
          (string.copy (& doc.text))
          true))]
    (lsp-semantic-snapshot-release! (&mut doc.semantic))
    (set! doc.semantic snapshot)
    (set! doc.outline "")))

(define (lsp-documents-set-semantic-index
  [docs : lsp_document_vec.Vec]
  [uri : (& uri str)]
  [version : i64]
  [semantic-index : sem.CompilerSemanticSourceIndex])
  (:cold) : lsp_document_vec.Vec
  (let
    [docs : lsp_document_vec.Vec docs]
    [semantic-index : sem.CompilerSemanticSourceIndex semantic-index]
    [index : i64 (lsp-documents-find-index docs uri)]
    (if (>= index 0)
      (begin
        (lsp-document-install-semantic-index!
          (&mut (array-ref docs.slots index))
          version
          semantic-index)
        docs)
      (begin
        (sem.compiler-semantic-source-index-release! (&mut semantic-index))
        docs))))

(define (lsp-documents-release-index!
  [docs : (&mut docs lsp_document_vec.Vec)]
  [index : i64])
  (:cold) : unit
  (when
    (and (>= index 0) (< index (lsp_document_vec.len docs)))
    (lsp-semantic-snapshot-release!
      (&mut (array-ref docs.slots index).semantic))))

(define (lsp-documents-release-all! [docs : (&mut docs lsp_document_vec.Vec)])
  (:cold) : unit
  (let
    [index : i64 0]
    (while (< index (lsp_document_vec.len docs))
      (lsp-documents-release-index! docs index)
      (+= index 1))))

(define (lsp-documents-shift-left!
  [docs : (&mut docs lsp_document_vec.Vec)]
  [index : i64])
  (:cold) : unit
  (let
    [last : i64 (- (lsp_document_vec.len docs) 1)]
    (for [i (iterator.range index last)]
      ;; Slot `i` was released; move slot `i + 1` down once before dropping tail.
      (set!
        (array-ref docs.slots i)
        (unsafe
          (ptr-read (ptr-offset (__tl_array-data docs.slots) (+ i 1))))))))

(define (lsp-documents-remove-index [docs : lsp_document_vec.Vec] [index : i64])
  (:cold) : lsp_document_vec.Vec
  (let
    [docs : lsp_document_vec.Vec docs]
    (if (if (>= index 0)
      (< index (lsp_document_vec.len (& docs)))
      false)
      (begin
        (lsp-documents-release-index! (&mut docs) index)
        (lsp-documents-shift-left! (&mut docs) index)
        (lvf.lsp-documents-drop-last! (&mut docs))
        docs)
      docs)))

(define (lsp-documents-remove [docs : lsp_document_vec.Vec] [uri : String])
  (:cold) : lsp_document_vec.Vec
  (let
    [index : i64 (lsp-documents-find-index docs uri)]
    (lsp-documents-remove-index docs index)))

(define (lsp-documents-lookup
  [docs : (& docs lsp_document_vec.Vec)]
  [uri : (& uri str)])
  (:cold) : LspDocumentLookup
  (let
    [index : i64 (lsp-documents-find-index docs uri)]
    (if (>= index 0)
      (let
        [view : (& docs (Slice lvf.LspDocument)) (lsp_document_vec.view docs)]
        [doc : (& docs lvf.LspDocument) (& (array-ref view index))]
        (Found
          (string.copy (& doc.path))
          (string.copy (& doc.text))
          (lsp-cache-diagnostic-uris-copy (& doc.diagnostic-uris))))
      Missing)))

(define (lsp-document-install-disk-text!
  [doc : (&mut lvf.LspDocument)]
  [text : (& str)])
  (:cold) : unit
  (lsp-semantic-snapshot-release! (&mut doc.semantic))
  (set! doc.text (string.copy text))
  (set! doc.outline "")
  (set! doc.decls (lsp_decl_vec.new))
  (set! doc.decls-valid false)
  (set! doc.check-cache LspCheckCacheInvalid)
  (set! doc.lint LspLintCacheInvalid)
  (set! doc.semantic (lsp-semantic-snapshot-empty)))

(define (lsp-document-refresh-disk-text! [doc : (&mut lvf.LspDocument)])
  (:cold) : bool
  (when (or (>= doc.version 0) (string.eq (& doc.path) "")) (return true))
  (match (io.try-read-file (& doc.path))
    [(OkIoBytes bytes)
      (let
        [text (byte_buf.to-string bytes)]
        (unless
          (string.eq (& text) (& doc.text))
          (if (> lsp-document-cache-arena 0)
            (in-arena
              (unsafe
                (arena.from-raw-handle lsp-document-cache-arena))
              (lsp-document-install-disk-text! doc (& text)))
            (lsp-document-install-disk-text! doc (& text))))
        true)]
    [(ErrIoBytes _) false]))

(define (lsp-document-refresh-from-disk
  [docs : (&mut lsp_document_vec.Vec)]
  [index : i64])
  (:cold) : lvf.LspDocument
  (lsp-document-refresh-disk-text! (&mut (array-ref docs.slots index)))
  (lsp-document-copy (& (array-ref docs.slots index))))

(define (lsp-documents-lookup-resynced
  [docs : (&mut lsp_document_vec.Vec)]
  [uri : (& uri str)])
  (:cold) : LspDocumentLookup
  (let
    [index : i64 (lsp-documents-find-index docs uri)]
    (if (>= index 0)
      (let
        [doc : lvf.LspDocument (lsp-document-refresh-from-disk docs index)]
        (Found doc.path doc.text doc.diagnostic-uris))
      Missing)))

(define (lsp-workspace-root-fallback)
  (:cold) : lvf.LspWorkspaceRoot
  (lvf.LspWorkspaceRoot "" ""))

(define (lsp-workspace-source-fallback)
  (:cold) : lvf.LspWorkspaceSource
  (lvf.LspWorkspaceSource "" "" "" "" "" false false (lsp_decl_vec.new)))

(define (lsp-workspace-roots-new)
  (:cold) : lvf.LspWorkspaceRoots
  (lvf.LspWorkspaceRoots (__tl_make-array lvf.LspWorkspaceRoot 0) 0))

(define (lsp-workspace-roots-len [roots : (& roots lvf.LspWorkspaceRoots)])
  (:cold) : i64
  roots.len)

(define (lsp-workspace-roots-get
  [roots : (& roots lvf.LspWorkspaceRoots)]
  [index : i64])
  (:cold) : lvf.LspWorkspaceRoot
  (if (and (>= index 0) (< index roots.len))
    (owned_view.compiler-owned-element-view (& roots.slots) index)
    (lsp-workspace-root-fallback)))

(define (lsp-workspace-roots-copy-range!
  [dst : (&mut dst (__tl_dyn-array lvf.LspWorkspaceRoot))]
  [src : (& src (__tl_dyn-array lvf.LspWorkspaceRoot))]
  [count : i64])
  (:cold) : unit
  (for [index (iterator.range 0 count)]
    (set!
      (array-ref dst index)
      (owned_view.compiler-owned-element-view src index))))

(define (lsp-workspace-roots-grow! [roots : (&mut roots lvf.LspWorkspaceRoots)])
  (:cold) : unit
  (let
    [old-cap : i64 (array-length roots.slots)]
    [new-cap : i64
      (if (< old-cap 4)
        4
        (* old-cap 2))]
    [bigger : (__tl_dyn-array lvf.LspWorkspaceRoot)
      (__tl_make-array lvf.LspWorkspaceRoot new-cap)]
    (lsp-workspace-roots-copy-range! (&mut bigger) (& roots.slots) roots.len)
    (set! roots.slots bigger)))

(define (lsp-workspace-roots-push!
  [roots : (&mut roots lvf.LspWorkspaceRoots)]
  [root : lvf.LspWorkspaceRoot])
  (:cold) : unit
  (when
    (>= roots.len (array-length roots.slots))
    (lsp-workspace-roots-grow! roots))
  (set! (array-ref roots.slots roots.len) root)
  (+= roots.len 1))

(define (lsp-workspace-roots-find-uri
  [roots : (& roots lvf.LspWorkspaceRoots)]
  [uri : (& str)])
  (:cold) : i64
  (let
    [index : i64 0]
    [found : i64 -1]
    (while (and (< index roots.len) (< found 0))
      (if (string.eq (__tl-project-field (array-ref roots.slots index) uri) uri)
        (set! found index)
        (+= index 1)))
    found))

(define (lsp-workspace-roots-remove-index!
  [roots : (&mut roots lvf.LspWorkspaceRoots)]
  [index : i64])
  (:cold) : unit
  (unless
    (or (< index 0) (>= index roots.len))
    (let
      ;; Rotate the removed slot to the end: each element moves down one slot.
      [last : i64 (- roots.len 1)]
      [carry : lvf.LspWorkspaceRoot
        (replace! (array-ref roots.slots last) (lsp-workspace-root-fallback))]
      [cursor : i64 (- last 1)]
      (while (>= cursor index)
        (set! carry (replace! (array-ref roots.slots cursor) carry))
        (-= cursor 1))
      (set! roots.len last))))

(define (lsp-workspace-sources-new)
  (:cold) : lvf.LspWorkspaceSources
  (lvf.LspWorkspaceSources (__tl_make-array lvf.LspWorkspaceSource 0) 0))

(define (lsp-workspace-sources-len
  [sources : (& sources lvf.LspWorkspaceSources)])
  (:cold) : i64
  sources.len)

(define (lsp-workspace-sources-get
  [sources : (& sources lvf.LspWorkspaceSources)]
  [index : i64])
  (:cold) : lvf.LspWorkspaceSource
  (if (and (>= index 0) (< index sources.len))
    (owned_view.compiler-owned-element-view (& sources.slots) index)
    (lsp-workspace-source-fallback)))

(define (lsp-workspace-sources-copy-range!
  [dst : (&mut dst (__tl_dyn-array lvf.LspWorkspaceSource))]
  [src : (& src (__tl_dyn-array lvf.LspWorkspaceSource))]
  [count : i64])
  (:cold) : unit
  (for [index (iterator.range 0 count)]
    (set!
      (array-ref dst index)
      (owned_view.compiler-owned-element-view src index))))

(define (lsp-workspace-sources-grow!
  [sources : (&mut sources lvf.LspWorkspaceSources)])
  (:cold) : unit
  (let
    [old-cap : i64 (array-length sources.slots)]
    [new-cap : i64
      (if (< old-cap 8)
        8
        (* old-cap 2))]
    [bigger : (__tl_dyn-array lvf.LspWorkspaceSource)
      (__tl_make-array lvf.LspWorkspaceSource new-cap)]
    (lsp-workspace-sources-copy-range!
      (&mut bigger)
      (& sources.slots)
      sources.len)
    (set! sources.slots bigger)))

(define (lsp-workspace-sources-push!
  [sources : (&mut sources lvf.LspWorkspaceSources)]
  [source : lvf.LspWorkspaceSource])
  (:cold) : unit
  (when
    (>= sources.len (array-length sources.slots))
    (lsp-workspace-sources-grow! sources))
  (set! (array-ref sources.slots sources.len) source)
  (+= sources.len 1))

(define (lsp-workspace-sources-set!
  [sources : (&mut sources lvf.LspWorkspaceSources)]
  [index : i64]
  [source : lvf.LspWorkspaceSource])
  (:cold) : unit
  (when
    (and (>= index 0) (< index sources.len))
    (set! (array-ref sources.slots index) source)))

(define (lsp-workspace-sources-find-uri
  [sources : (& sources lvf.LspWorkspaceSources)]
  [uri : (& str)])
  (:cold) : i64
  (let
    [index : i64 0]
    [found : i64 -1]
    (while (and (< index sources.len) (< found 0))
      (if (string.eq
        (__tl-project-field (array-ref sources.slots index) uri)
        uri)
        (set! found index)
        (+= index 1)))
    found))

(define (lsp-workspace-sources-remove-index!
  [sources : (&mut sources lvf.LspWorkspaceSources)]
  [index : i64])
  (:cold) : unit
  (unless
    (or (< index 0) (>= index sources.len))
    (let
      ;; Rotate the removed slot to the end: each element moves down one slot.
      [last : i64 (- sources.len 1)]
      [carry : lvf.LspWorkspaceSource
        (replace!
          (array-ref sources.slots last)
          (lsp-workspace-source-fallback))]
      [cursor : i64 (- last 1)]
      (while (>= cursor index)
        (set! carry (replace! (array-ref sources.slots cursor) carry))
        (-= cursor 1))
      (set! sources.len last))))

(define (lsp-documents-find-path-index
  [docs : (& docs lsp_document_vec.Vec)]
  [path : (& path str)])
  (:cold) : i64
  (let
    [normalized : String (compiler_load.compiler-load-normalize-path path)]
    [index : i64 0]
    [found : i64 -1]
    (while (and (< index (lsp_document_vec.len docs)) (< found 0))
      (let
        [view : (& docs (Slice lvf.LspDocument)) (lsp_document_vec.view docs)]
        [doc : (& docs lvf.LspDocument) (& (array-ref view index))]
        (if (string.eq
          (compiler_load.compiler-load-normalize-path (& doc.path))
          normalized)
          (set! found index)
          (+= index 1))))
    found))

(define (lsp-hex-value [c : char])
  (:cold) : i64
  (let
    [code : i64 (cast c : i64)]
    (cond
      [(and (>= code 48) (<= code 57)) (- code 48)]
      [(and (>= code 65) (<= code 70)) (+ 10 (- code 65))]
      [(and (>= code 97) (<= code 102)) (+ 10 (- code 97))]
      [else -1])))

;; A file URI percent-encodes the path's bytes (#8376): `%XX` is the byte XX,
;; not the code point U+00XX, so a non-ASCII name such as `%C3%A5` decodes to
;; the two bytes of its UTF-8 spelling. That inverts `lsp-percent-encode-path`
;; for every path it encodes. Decoded bytes that are not well-formed UTF-8, or
;; that contain NUL, are refused rather than repaired.
(define (lsp-percent-decode [text : String])
  (:cold) : LspStringResult
  (let
    [n : i64 (string.string-length text)]
    ;; Decoding never lengthens the text.
    [bytes : (__tl_dyn-array u8) (__tl_make-array u8 n)]
    [len : i64 0]
    [i : i64 0]
    [ok : bool true]
    (while (and ok (< i n))
      (if (= (string.string-ref text i) '%')
        (let
          [hi : i64
            (if (< (+ i 2) n)
              (lsp-hex-value (string.string-ref text (+ i 1)))
              -1)]
          [lo : i64
            (if (< (+ i 2) n)
              (lsp-hex-value (string.string-ref text (+ i 2)))
              -1)]
          (if (and (>= hi 0) (>= lo 0))
            (begin
              (set! (array-ref bytes len) (cast (+ (* hi 16) lo) : u8))
              (+= len 1)
              (+= i 3))
            (set! ok false)))
        (begin
          (set! (array-ref bytes len) (cast (string.string-ref text i) : u8))
          (+= len 1)
          (+= i 1))))
    (cond
      [(not ok) (Err "lsp: invalid percent escape in file URI")]
      [(not
          (compiler_incremental_binary.compiler-incremental-binary-utf8-range-valid?
            (& bytes)
            0
            len))
        (Err "lsp: file URI path is not valid UTF-8")]
      [(= len 0) (Ok "")]
      [else
        (Ok
          (unsafe
            (string-from-bytes
              (ptr-cast (__tl_array-data bytes) : (Ptr u8))
              len)))])))

(define (lsp-uri-path-strip-windows-leading-slash [path : String])
  (:cold) : String
  (let
    [n : i64 (string.string-length path)]
    (if (and
      (> n 2)
      (= (string.string-ref path 0) '/')
      (= (string.string-ref path 2) ':'))
      (string.substring path 1 (- n 1))
      path)))

(define (lsp-file-uri-to-path [uri : (& uri str)])
  (:cold) : LspUriPath
  (if (source_text.starts-with? uri "file://")
    (let
      [decoded
        (try
          (lsp-percent-decode
            (string.substring uri 7 (- (string.string-length uri) 7))))]
      [path : String (lsp-uri-path-strip-windows-leading-slash decoded)]
      (if (> (string.string-length path) 0)
        (Ok path)
        (Err "unsupported TypeLisp LSP URI: empty file path")))
    (Err "unsupported TypeLisp LSP URI: expected file:// URI")))

(define (lsp-uri-safe-code? [code : i64])
  (:cold) : bool
  (or
    (and (>= code 65) (<= code 90))
    (and (>= code 97) (<= code 122))
    (and (>= code 48) (<= code 57))
    (= code 45)
    (= code 46)
    (= code 95)
    (= code 126)
    (= code 47)
    (= code 58)))

(define (lsp-percent-encode-path [path : (& str)])
  (:cold) : String
  (let
    [n : i64 (string.string-length path)]
    [out : String ""]
    (for [i (iterator.range 0 n)]
      (let
        [code : i64 (cast (string.string-ref path i) : i64)]
        (if (lsp-uri-safe-code? code)
          (set! out (cat.str-cat out (string.substring path i 1) ""))
          (set!
            out
            (cat.str-cat
              out
              "%"
              (json.hex-digit (/ code 16))
              (json.hex-digit (- code (* (/ code 16) 16))))))))
    out))

(define (lsp-path-to-file-uri [path : (& str)])
  (:cold) : String
  (if (and (> (string.string-length path) 0) (= (string.string-ref path 0) '/'))
    (string.concat3-borrowed "file://" (lsp-percent-encode-path path) "")
    (string.concat3-borrowed "file:///" (lsp-percent-encode-path path) "")))

(define (lsp-resolved-path-to-file-uri [path : (& path str)])
  (:cold) : String
  (let
    [normalized : String (fs.path-normalize path)]
    (lsp-path-to-file-uri
      (if (fs.path-absolute? (& normalized))
        normalized
        (let
          [cwd : String (compiler_load.compiler-load-invocation-cwd)]
          [joined : String (fs.path-join (& cwd) (& normalized))]
          (fs.path-normalize (& joined)))))))

(define (lsp-normalized-absolute-path [path : (& str)])
  (:cold) : String
  (let
    [normalized : String (fs.path-normalize path)]
    (if (fs.path-absolute? (& normalized))
      normalized
      (let
        [cwd : String (compiler_load.compiler-load-invocation-cwd)]
        [joined : String (fs.path-join (& cwd) (& normalized))]
        (fs.path-normalize (& joined))))))

(define (lsp-workspace-root-from-uri [uri : String])
  (:cold) : lvf.LspWorkspaceRootLookup
  (match (lsp-file-uri-to-path uri)
    [(Err _) Missing]
    [(Ok path)
      (let
        [normalized : String (lsp-normalized-absolute-path path)]
        [canonical-uri : String (lsp-path-to-file-uri normalized)]
        (Found
          (lvf.LspWorkspaceRoot
            (string.copy (& canonical-uri))
            (string.copy (& normalized)))))]))

(define (lsp-workspace-roots-add-uri!
  [roots : (&mut roots lvf.LspWorkspaceRoots)]
  [uri : String])
  (:cold) : unit
  (match (lsp-workspace-root-from-uri uri)
    [(Missing) unit]
    [(Found root)
      (unless
        (>= (lsp-workspace-roots-find-uri roots (& root.uri)) 0)
        (lsp-workspace-roots-push! roots root))]))

(define (lsp-workspace-roots-add-folder-items!
  [roots : (&mut roots lvf.LspWorkspaceRoots)]
  [items : json.JsonSeq])
  (:cold) : unit
  (let
    [count : i64 (json.list-count-ref (& items))]
    (for [index (iterator.range 0 count)]
      (match (json.list-get-index-owned (& items) index)
        [(JsonMissing) unit]
        [(JsonFound folder)
          (match (lsp-json-string-field folder "uri")
            [(Missing) unit]
            [(Ok uri) (lsp-workspace-roots-add-uri! roots uri)])]))))

(define (lsp-initialize-workspace-roots [message : json.Json])
  (:cold) : lvf.LspWorkspaceRoots
  (let
    [roots : lvf.LspWorkspaceRoots (lsp-workspace-roots-new)]
    (match (json.object-get message "params")
      [(JsonMissing) unit]
      [(JsonFound params)
        (let
          [folders-key : String "workspaceFolders"]
          (match (json.object-get-value-owned-ref (& params) (& folders-key))
            [(JsonMissing) unit]
            [(JsonFound folders)
              (match folders
                [(JsonArray items)
                  (lsp-workspace-roots-add-folder-items!
                    (&mut roots)
                    (deref items))]
                [_ unit])])
          (when
            (= (lsp-workspace-roots-len (& roots)) 0)
            (match (lsp-json-string-field params "rootUri")
              [(Missing) unit]
              [(Ok uri) (lsp-workspace-roots-add-uri! (&mut roots) uri)])))])
    roots))

(define (lsp-zero-based [value : i64])
  (:cold) : i64
  (if (> value 0)
    (- value 1)
    0))

(define (lsp-position [line : i64] [character : i64])
  (:cold) : json.Json
  (lsp-json-obj
    "line"
    (lsp-json-number (lsp-zero-based line))
    "character"
    (lsp-json-number (lsp-zero-based character))))

(define (lsp-range [line : i64] [col : i64])
  (:cold) : json.Json
  (lsp-json-obj
    "start"
    (lsp-position line col)
    "end"
    (lsp-position line (+ col 1))))

(define (lsp-source-for-compiler-span
  [fallback-path : (& fallback-path str)]
  [fallback-text : (& str)]
  [span : (& span cdiag.CompilerDiagnosticSpan)])
  (:cold) : String
  (let
    [path : String (cdiag.compiler-diagnostic-span-path span)]
    (if (or (string.eq path "") (string.eq path fallback-path))
      (string.copy fallback-text)
      (lsp-read-file-text-or (& path) ""))))

(define (lsp-position-from-byte-line-col
  [text : (& text str)]
  [line : i64]
  [col : i64])
  (:cold) : json.Json
  (let
    [offset : i64
      (source_text.source-text-offset-at-byte-position
        text
        (lsp-zero-based line)
        (lsp-zero-based col))]
    [lc : LspLineCol (lsp-line-col-at-offset text offset)]
    (lsp-position lc.line lc.col)))

(define (lsp-range-from-compiler-span
  [fallback-path : (& str)]
  [fallback-text : (& str)]
  [span : (& span cdiag.CompilerDiagnosticSpan)])
  (:cold) : json.Json
  (let
    [path : String (cdiag.compiler-diagnostic-span-path span)]
    (if (or (string.eq path "") (string.eq path fallback-path))
      (lsp-range-in-source fallback-text span)
      (let
        [text : String (lsp-read-file-text-or (& path) "")]
        (lsp-range-in-source (& text) span)))))

(define (lsp-range-in-source
  [text : (& str)]
  [span : (& span cdiag.CompilerDiagnosticSpan)])
  (:cold) : json.Json
  (let
    [start-line : i64 (cdiag.compiler-diagnostic-span-start-line span)]
    [start-col : i64 (cdiag.compiler-diagnostic-span-start-col span)]
    [raw-end-line : i64 (cdiag.compiler-diagnostic-span-end-line span)]
    [safe-end-line : i64
      (if (>= raw-end-line start-line)
        raw-end-line
        start-line)]
    [raw-end-col : i64 (cdiag.compiler-diagnostic-span-end-col span)]
    [safe-end-col : i64
      (if (and (= start-line safe-end-line) (<= raw-end-col start-col))
        (+ start-col 1)
        raw-end-col)]
    (lsp-json-obj
      "start"
      (lsp-position-from-byte-line-col text start-line start-col)
      "end"
      (lsp-position-from-byte-line-col text safe-end-line safe-end-col))))

(define (lsp-diagnostic-related-uri
  [fallback-path : String]
  [span : (& span cdiag.CompilerDiagnosticSpan)])
  (:cold) : String
  (let
    [path : String (cdiag.compiler-diagnostic-span-path span)]
    [path-arg
      (if (string.eq path "")
        fallback-path
        path)]
    (lsp-resolved-path-to-file-uri path-arg)))

(define (lsp-diagnostic-related-message
  [label : cdiag.CompilerDiagnosticMaybeString])
  (:cold) : String
  (match label
    [(CompilerDiagnosticSomeString text) text]
    [CompilerDiagnosticNoString "related location"]))

(define (lsp-diagnostic-related-information
  [fallback-path : String]
  [fallback-text : (& str)]
  [entry : cdiag.CompilerDiagnosticLabel])
  (:cold) : json.Json
  (let
    [span : cdiag.CompilerDiagnosticSpan entry.span]
    (lsp-json-obj
      "location"
      (lsp-json-obj
        "uri"
        (JsonString
          (lsp-diagnostic-related-uri (string.copy (& fallback-path)) span))
        "range"
        (lsp-range-from-compiler-span fallback-path fallback-text span))
      "message"
      (JsonString (lsp-diagnostic-related-message entry.label)))))

(define (lsp-diagnostic-related-information-list
  [fallback-path : String]
  [fallback-text : (& str)]
  [labels : cdiag.CompilerDiagnosticLabelList])
  (:cold) : json.JsonSeq
  (let
    [index : i64 (- (cdiag.compiler-diagnostic-label-list-count labels) 1)]
    [out : json.JsonSeq (json.list-empty)]
    (while (>= index 0)
      (set!
        out
        (lsp-json-list-cons
          (lsp-diagnostic-related-information
            (string.copy (& fallback-path))
            fallback-text
            (cdiag.compiler-diagnostic-label-list-get labels index))
          out))
      (-= index 1))
    out))

(define (lsp-diagnostic-message-tail [message : (& str)])
  (:cold) : json.JsonMemberSeq
  (lsp-json-member
    "message"
    (JsonString (string.copy message))
    (json.member-list-empty)))

(define (lsp-diagnostic-data [version : i64] [kind : String] [index : i64])
  (:cold) : json.Json
  (lsp-json-obj
    "version"
    (lsp-json-number version)
    "kind"
    (JsonString kind)
    "index"
    (lsp-json-number index)))

(define (lsp-diagnostic-data-tail
  [version : i64]
  [kind : String]
  [index : i64]
  [tail : json.JsonMemberSeq])
  (:cold) : json.JsonMemberSeq
  (lsp-json-member "data" (lsp-diagnostic-data version kind index) tail))

(define (lsp-diagnostic-code-tail [code : String] [tail : json.JsonMemberSeq])
  (:cold) : json.JsonMemberSeq
  (if (string.eq code "")
    tail
    (lsp-json-member "code" (JsonString code) tail)))

(define (lsp-diagnostic-with-range-tail
  [range : json.Json]
  [code : String]
  [tail : json.JsonMemberSeq])
  (:cold) : json.Json
  (lsp-json-object
    (lsp-json-member
      "range"
      range
      (lsp-json-member
        "severity"
        (lsp-json-number 1)
        (lsp-json-member
          "source"
          (JsonString "typelisp")
          (lsp-diagnostic-code-tail code tail))))))

(define (lsp-diagnostic-with-range
  [range : json.Json]
  [message : String]
  [code : String])
  (:cold) : json.Json
  (lsp-diagnostic-with-range-tail
    range
    code
    (lsp-diagnostic-message-tail message)))

(define (lsp-diagnostic-with-range-data
  [range : json.Json]
  [message : (& str)]
  [code : String]
  [version : i64]
  [kind : String]
  [index : i64])
  (:cold) : json.Json
  (lsp-diagnostic-with-range-tail
    range
    code
    (lsp-diagnostic-data-tail
      version
      kind
      index
      (lsp-diagnostic-message-tail message))))

(define (lsp-diagnostic
  [line : i64]
  [col : i64]
  [message : String]
  [code : String])
  (:cold) : json.Json
  (lsp-diagnostic-with-range (lsp-range line col) message code))

(define (lsp-one-codepoint-range-from-byte-position
  [text : (& text str)]
  [line : i64]
  [col : i64])
  (:cold) : json.Json
  (let
    [n : i64 (string.string-length text)]
    [start : i64
      (source_text.source-text-offset-at-byte-position
        text
        (lsp-zero-based line)
        (lsp-zero-based col))]
    [end : i64
      (if (< start n)
        (+ start 1)
        start)]
    (while (and
      (< end n)
      (source_text.source-text-utf8-continuation-byte?
        (string.string-ref text end)))
      (+= end 1))
    (lsp-json-obj
      "start"
      (lsp-offset-position-json text start)
      "end"
      (lsp-offset-position-json text end))))

(define (lsp-diagnostic-from-byte-position-data
  [text : (& str)]
  [line : i64]
  [col : i64]
  [message : (& str)]
  [code : String]
  [version : i64]
  [kind : String]
  [index : i64])
  (:cold) : json.Json
  (lsp-diagnostic-with-range-data
    (lsp-one-codepoint-range-from-byte-position text line col)
    message
    code
    version
    kind
    index))

(define (lsp-compiler-diagnostic-kind
  [diag : (& diag cdiag.CompilerDiagnostic)])
  (:cold) : String
  (let
    [code : String (cdiag.compiler-diagnostic-code-or-empty diag)]
    (if (cdiag.compiler-diagnostic-parse-code? (& code))
      "parse"
      "compiler")))

(define (lsp-compiler-diagnostic-versioned
  [fallback-path : (& str)]
  [fallback-text : (& str)]
  [version : i64]
  [index : i64]
  [diag : cdiag.CompilerDiagnostic])
  (:cold) : json.Json
  (when
    (cdiag.compiler-diagnostic-budget-summary? (& diag))
    (return
      (lsp-json-obj
        "range"
        (lsp-json-obj "start" (lsp-position 1 1) "end" (lsp-position 1 1))
        "severity"
        (lsp-json-number 3)
        "source"
        (JsonString "typelisp")
        "code"
        (JsonString (cdiag.compiler-diagnostic-code-or-empty (& diag)))
        "message"
        (JsonString (cdiag.compiler-diagnostic-message (& diag))))))
  (let
    [span : cdiag.CompilerDiagnosticSpan
      (cdiag.compiler-diagnostic-primary-span diag)]
    [path : String (cdiag.compiler-diagnostic-span-path span)]
    [labels : cdiag.CompilerDiagnosticLabelList
      (cdiag.compiler-diagnostic-secondary-spans diag)]
    [range : json.Json
      (lsp-range-from-compiler-span fallback-path fallback-text span)]
    [message : String (cdiag.compiler-diagnostic-message diag)]
    [code : String (cdiag.compiler-diagnostic-code-or-empty diag)]
    [tail : json.JsonMemberSeq
      (lsp-diagnostic-data-tail
        version
        (lsp-compiler-diagnostic-kind diag)
        index
        (lsp-diagnostic-message-tail message))]
    (if (= (cdiag.compiler-diagnostic-label-list-count labels) 0)
      (lsp-diagnostic-with-range-tail range code tail)
      (lsp-diagnostic-with-range-tail
        range
        code
        (lsp-json-member
          "relatedInformation"
          (lsp-json-array
            (if (or (string.eq path "") (string.eq path fallback-path))
              (lsp-diagnostic-related-information-list
                path
                fallback-text
                labels)
              (let
                [text : String (lsp-read-file-text-or (& path) "")]
                (lsp-diagnostic-related-information-list path (& text) labels))))
          tail)))))

(define (lsp-diagnostic-uri
  [root-uri : (& str)]
  [root-path : (& root-path str)]
  [diag : (& diag cdiag.CompilerDiagnostic)])
  (:cold) : String
  (let
    [diag-path : String (cdiag.compiler-diagnostic-path diag)]
    (if (or (string.eq diag-path "") (string.eq diag-path root-path))
      (string.copy root-uri)
      (lsp-resolved-path-to-file-uri diag-path))))

(define (lsp-publish-diagnostics [uri : (& str)] [diagnostics : json.JsonSeq])
  (:cold) : unit
  (lsp-write-json
    (lsp-json-obj
      "jsonrpc"
      (JsonString "2.0")
      "method"
      (JsonString "textDocument/publishDiagnostics")
      "params"
      (lsp-json-obj
        "uri"
        (JsonString (string.copy uri))
        "diagnostics"
        (lsp-json-array diagnostics)))))

;: Publish an analyzed document's diagnostics with the document version that
;: produced them, so a client drops a publication its newer edit superseded.
(define (lsp-publish-document-diagnostics
  [uri : (& str)]
  [version : i64]
  [diagnostics : json.JsonSeq])
  (:cold) : unit
  (if (< version 0)
    (lsp-publish-diagnostics uri diagnostics)
    (lsp-write-json
      (lsp-json-obj
        "jsonrpc"
        (JsonString "2.0")
        "method"
        (JsonString "textDocument/publishDiagnostics")
        "params"
        (lsp-json-obj
          "uri"
          (JsonString (string.copy uri))
          "diagnostics"
          (lsp-json-array diagnostics)
          "version"
          (lsp-json-number version))))))

(define (lsp-publish-uri-diagnostic [uri : String] [message : String])
  (:cold) : unit
  (lsp-publish-diagnostics
    (& uri)
    (lsp-json-list-cons (lsp-diagnostic 1 1 message "") (json.list-empty))))

(define (lsp-clear-diagnostic-uris-not-in
  [old-uris : (& lvf.LspDiagnosticUris)]
  [next-uris : (& lvf.LspDiagnosticUris)])
  (:cold) : unit
  (let
    ;; Dense construction appends first-seen URIs. Walk backward so stale
    ;; clears go out newest first, the established wire order.
    [index : i64 (- (lsp-diagnostic-uris-len old-uris) 1)]
    (while (>= index 0)
      (let
        [old-uri : String (lsp-diagnostic-uris-get old-uris index)]
        (unless
          (lsp-diagnostic-uris-contains? next-uris old-uri)
          (lsp-publish-diagnostics (& old-uri) (json.list-empty)))
        (-= index 1)))))

(define (lsp-clear-stale-diagnostics
  [docs : (& docs lsp_document_vec.Vec)]
  [uri : (& uri str)]
  [next-diagnostic-uris : lvf.LspDiagnosticUris])
  (:cold) : unit
  (match (lsp-documents-lookup docs uri)
    [(Found _ _ old-diagnostic-uris)
      (lsp-clear-diagnostic-uris-not-in
        old-diagnostic-uris
        next-diagnostic-uris)]
    [(Missing) unit]))

(define (lsp-clear-close-diagnostics
  [docs : (& docs lsp_document_vec.Vec)]
  [uri : (& str)])
  (:cold) : unit
  (match (lsp-documents-lookup docs uri)
    [(Found _ _ old-diagnostic-uris)
      (lsp-publish-diagnostics uri (json.list-empty))
      (lsp-clear-diagnostic-uris-not-in
        old-diagnostic-uris
        (& (lsp-diagnostic-uris-empty)))]
    [(Missing) (lsp-publish-diagnostics uri (json.list-empty))]))

;; --------------------------------------------------------------------------
;; Lint findings as diagnostics, published for the open document alongside the
;; compiler diagnostics. Findings are composed once per analyzed document text
;; by `lint_result_core` under the same effective policy as `typelisp lint`:
;; `forbid` beats a `;; lint-allow: <rule-id>` suppression, `deny`/`forbid`
;; publish as errors, `warn` as warnings, and allowed findings are dropped.
;; The rule id is the diagnostic code; code actions reuse the cached result.
;; --------------------------------------------------------------------------
(define (lsp-lint-item-diagnostic
  [text : (& str)]
  [version : i64]
  [index : i64]
  [item : (& lint_policy.LintPolicyResolvedFinding)])
  (:cold) : json.Json
  (lsp-json-obj
    "range"
    (lsp-one-codepoint-range-from-byte-position
      text
      (cast item.finding.span.start-line : i64)
      (cast item.finding.span.start-col : i64))
    "severity"
    (lsp-json-number
      (if (>= (lint_result.lint-result-level-rank item) 2)
        1
        2))
    "source"
    (JsonString "typelisp-lint")
    "code"
    (JsonString (string.copy (& item.finding.rule-id)))
    "message"
    (JsonString (string.copy (& item.finding.message)))
    "data"
    (lsp-diagnostic-data version "lint" index)))

(define (lsp-lint-result-to-json
  [text : (& str)]
  [version : i64]
  [result : (& lint_result.LintResult)])
  (:cold) : json.JsonSeq
  (let
    [acc : json.JsonSeq (json.list-empty)]
    (for [i (iterator.range 0 result.len)]
      (set!
        acc
        (lsp-json-list-cons
          (lsp-lint-item-diagnostic
            text
            version
            i
            (& (array-ref result.items i)))
          acc)))
    acc))

;; The caller captures the compiler session before entering request scratch.
;; Compiler callbacks may publish pool rows and cache entries into that session.
(defmacro (lsp-in-compiler-session [session : Expr] [body : Expr ...]) : Expr
  `(in-arena
    (unsafe
      (arena.from-raw-handle ,session))
    ,@body))

;: The configured lint a document is analyzed under, resolved as `typelisp
;: lint` resolves it, with the root its baseline census paths are relative to
;: and the invocation directory; or the diagnostic of a rejected compiler
;: config, whose document is neither checked nor linted.
(defenum LspLint
  (Rejected (Box cdiag.CompilerDiagnostic))
  (Resolved lint_config.ResolvedLintConfig String String))

(define (lsp-lint-key-field [value : (& str)]) : String
  (lsp-workspace-semantic-key-field (string.copy value)))

;: Name the bytes of a baseline snapshot: its size and hash when read.
(define (lsp-lint-baseline-stamp [snapshot : (& lint_baseline.Snapshot)]) : String
  (match snapshot
    [(Missing) "missing"]
    [(Error) "error"]
    [(Bytes data) (lint_baseline.source-stamp data)]))

;: The identity of a lint result: the document version and every
;: code-affecting lint input, length-framed: package, manifest, each rule's
;: effective level, baseline mode, bound path and the bytes `stamp` names,
;: path remap, target, profile, debug and ordered cfgs. `baseline` is the
;: bound baseline path whose watched change refreshes the result.
(define (lsp-lint-identity
  [lint-input : (& LspLint)]
  [version : i64]
  [stamp : (& str)])
  (:cold) : lvf.LspLintIdentity
  (match lint-input
    [(Rejected _)
      (lvf.LspLintIdentity
        (cat.str-cat "lsp-lint-v1|" (string.int->string version) "|rejected")
        "")]
    [(Resolved config root _)
      (let
        [rules : lint.LintRuleList (lint.lint-rule-registry)]
        [baseline : String
          (match config.baseline.mode
            [(Disabled) ""]
            [_ (string.copy (& config.baseline.bound-path))])]
        [key : String
          (cat.str-cat
            "lsp-lint-v1|"
            (string.int->string version)
            "|"
            (lsp-lint-key-field (& config.package))
            (lsp-lint-key-field (& config.manifest))
            (lsp-lint-key-field root)
            (lsp-lint-key-field
              (& (lint_schema.baseline-mode-name (& config.baseline.mode))))
            (lsp-lint-key-field (& baseline))
            (lsp-lint-key-field stamp)
            (lsp-lint-key-field (& config.remap.from))
            (lsp-lint-key-field (& config.remap.to))
            (lsp-lint-key-field
              (&
                (target_cfg.compiler-target-name
                  (target_cfg.clone-compiler-target-cfg
                    (& config.compiler.values.target)))))
            (lsp-lint-key-field
              (&
                (pkg_profile.package-profile-name
                  (pkg_profile.clone-package-profile
                    (& config.compiler.values.profile)))))
            (if config.compiler.values.debug
              "debug|"
              "nodebug|")
            (string.int->string (lsp_svec.len (& config.compiler.values.cfgs)))
            "|cfg|")]
        (for [index
          (iterator.range 0 (lsp_svec.len (& config.compiler.values.cfgs)))]
          (set!
            key
            (cat.str-cat
              key
              (lsp-lint-key-field
                (& (lsp_svec.get (& config.compiler.values.cfgs) index ""))))))
        (set! key (cat.str-cat key "levels|"))
        (for [index (iterator.range 0 rules.len)]
          (set!
            key
            (cat.str-cat
              key
              (string.int->string
                (lint.lint-level-rank
                  (&
                    (lint_policy.lint-policy-rule-level
                      (& config.policy.decisions)
                      (& (array-ref rules.slots index).rule-id))))))))
        (lvf.LspLintIdentity key baseline))]))

;: The identity the document's lint inputs have now, read again from disk:
;: a cached result whose identity differs is stale even at the same version.
(define (lsp-lint-current-identity [lint-input : (& LspLint)] [version : i64])
  (:cold) : lvf.LspLintIdentity
  (let
    [stamp : String
      (match lint-input
        [(Rejected _) ""]
        [(Resolved config _ _)
          (match config.baseline.mode
            [(Disabled) ""]
            [_
              (lsp-lint-baseline-stamp
                (& (lint_baseline.snapshot (& config.baseline.bound-path))))])])]
    (lsp-lint-identity lint-input version (& stamp))))

(define (lsp-lint-identity-current?
  [identity : (& lvf.LspLintIdentity)]
  [lint-input : (& LspLint)]
  [version : i64])
  (:cold) : bool
  (let
    [current : lvf.LspLintIdentity
      (lsp-lint-current-identity lint-input version)]
    (string.eq (& identity.key) (& current.key))))

;: The baseline one analysis keys its findings against, read-only: LSP
;: never writes a baseline. `run` addresses the prepared run in `storage`,
;: or is 0 when no baseline applies; `error` reports one that cannot.
(defstruct LspLintBaseline
  (storage (__tl_dyn-array lint_baseline.Run))
  (run i64)
  (stamp String)
  (error String))

(define (lsp-lint-baseline-prepare
  [config : (& lint_config.ResolvedLintConfig)]
  [root : (& str)]
  [cwd : (& str)])
  (:cold) : LspLintBaseline
  (let
    [storage : (__tl_dyn-array lint_baseline.Run)
      (__tl_make-array lint_baseline.Run 1)]
    (match config.baseline.mode
      [(Disabled) (return (LspLintBaseline storage 0 "" ""))]
      [_ unit])
    (when
      (> config.errors.len 0)
      (return
        (LspLintBaseline
          storage
          0
          "error"
          (cat.str-cat
            "lint config: "
            (string.copy (& (array-ref config.errors.slots 0).message))))))
    (match (lint_baseline.prepare (lint_baseline.options) config cwd root)
      [(Err reason)
        (LspLintBaseline
          storage
          0
          (lsp-lint-baseline-stamp
            (& (lint_baseline.snapshot (& config.baseline.bound-path))))
          (cat.str-cat "lint baseline: " reason))]
      [(Ok run)
        (let
          [stamp : String (lsp-lint-baseline-stamp (& run.initial))]
          (set! (array-ref storage 0) run)
          (let
            [address : i64
              (unsafe
                (cast (ptr->int (__tl_array-data storage)) : i64))]
            (LspLintBaseline storage address stamp "")))])))

;: Rules a form the recovery parse dropped could refute: module-wide ones
;: (every reference, or the entry roots) and unused-unsafe, whose blocks the
;: unchecked recovery cannot prove.
(define (lsp-lint-recovery-unreliable? [rule-id : (& str)]) : bool
  (or
    (string.eq rule-id (lint.lint-rule-unused-import-id))
    (string.eq rule-id (lint.lint-rule-dead-code-id))
    (string.eq rule-id (lint.lint-rule-unused-unsafe-id))))

;: The findings of a recovered parse that stay reliable: per-form syntax
;: findings. Module-wide ones fail closed, as checked ones do by never running.
(define (lsp-lint-recovered-findings [findings : lint.LintFindings])
  (:cold) : lint.LintFindings
  (let
    [out : lint.LintFindings (lint.lint-findings-empty)]
    (for [index (iterator.range 0 findings.len)]
      (unless
        (lsp-lint-recovery-unreliable?
          (& (array-ref findings.slots index).rule-id))
        (set!
          out
          (lint.lint-findings-add
            (lint.clone-lint-finding (& (array-ref findings.slots index)))
            out))))
    out))

(define (lsp-compiler-diagnostics-for-uri
  [root-uri : (& str)]
  [target-uri : (& str)]
  [fallback-path : (& str)]
  [text : (& str)]
  [version : i64]
  [diagnostics : (& cdiag.CompilerDiagnosticList)]
  [index : i64]
  [tail : json.JsonSeq])
  (:cold) : json.JsonSeq
  (let
    [cursor : i64 (- (cdiag.compiler-diagnostic-list-count diagnostics) 1)]
    [out : json.JsonSeq tail]
    (while (>= cursor 0)
      (let
        [diag : cdiag.CompilerDiagnostic
          (cdiag.compiler-diagnostic-list-get diagnostics cursor)]
        (when
          (string.eq
            (lsp-diagnostic-uri root-uri fallback-path diag)
            target-uri)
          (set!
            out
            (lsp-json-list-cons
              (lsp-compiler-diagnostic-versioned
                fallback-path
                text
                version
                (+ index cursor)
                diag)
              out)))
        (-= cursor 1)))
    out))

(define (lsp-publish-external-diagnostic-groups
  [root-uri : (& str)]
  [fallback-path : (& str)]
  [text : (& str)]
  [version : i64]
  [diagnostics : (& cdiag.CompilerDiagnosticList)]
  [published : lvf.LspDiagnosticUris])
  (:cold) : lvf.LspDiagnosticUris
  (let
    [count : i64 (cdiag.compiler-diagnostic-list-count diagnostics)]
    [result : lvf.LspDiagnosticUris published]
    (for [index (iterator.range 0 count)]
      (let
        [diag : cdiag.CompilerDiagnostic
          (cdiag.compiler-diagnostic-list-get diagnostics index)]
        [diag-uri : String (lsp-diagnostic-uri root-uri fallback-path diag)]
        (unless
          (or
            (string.eq diag-uri root-uri)
            (lsp-diagnostic-uris-contains? result diag-uri))
          (lsp-publish-diagnostics
            (& diag-uri)
            (lsp-compiler-diagnostics-for-uri
              root-uri
              diag-uri
              fallback-path
              text
              version
              diagnostics
              0
              (json.list-empty)))
          (set! result (lsp-diagnostic-uris-add result diag-uri)))))
    result))

(define (lsp-analyze-validation-error
  [uri : (& str)]
  [text : (& str)]
  [version : i64]
  [line : i64]
  [col : i64]
  [msg : String]
  [ctx : String]
  [code : String])
  (:cold) : LspAnalyzeResult
  (let
    [message : String (lsp-validation-error-message line col msg ctx)]
    (lsp-publish-document-diagnostics
      uri
      version
      (lsp-json-list-cons
        (lsp-diagnostic-from-byte-position-data
          text
          line
          col
          message
          code
          version
          "parse"
          0)
        (json.list-empty)))
    (LspAnalyzeResult
      (lsp-diagnostic-uris-empty)
      (LspCheckCacheErr message)
      (sem.compiler-semantic-source-index-empty)
      false
      LspLintCacheInvalid)))

(define (lsp-analyze-diagnostic-result
  [uri : (& str)]
  [path : (& str)]
  [text : (& str)]
  [version : i64]
  [lint-diags : json.JsonSeq]
  [diag : (Box cdiag.CompilerDiagnosticList)]
  [semantic-index : sem.CompilerSemanticSourceIndex]
  [semantic-present : bool])
  (:cold) : LspAnalyzeResult
  (let
    [diagnostics : cdiag.CompilerDiagnosticList (deref diag)]
    [first-diag : cdiag.CompilerDiagnostic
      (cdiag.compiler-diagnostic-list-first diagnostics)]
    [check-cache : lvf.LspCheckCache
      (LspCheckCacheErr (cdiag.compiler-diagnostic-message first-diag))]
    [uri-diags : json.JsonSeq
      (lsp-compiler-diagnostics-for-uri
        uri
        uri
        path
        text
        version
        (& diagnostics)
        0
        lint-diags)]
    (lsp-publish-document-diagnostics uri version uri-diags)
    (LspAnalyzeResult
      (lsp-publish-external-diagnostic-groups
        uri
        path
        text
        version
        (& diagnostics)
        (lsp-diagnostic-uris-empty))
      check-cache
      semantic-index
      semantic-present
      LspLintCacheInvalid)))

(define (lsp-parse-document
  [path : (& str)]
  [text : (& str)]
  [cfgs : sym_i64_env.SymI64Env]
  [error-limit : i64]
  [session : i64]) : parser.ResultAstProgramRecovery
  ;; The parser reads the entry source synchronously. Its AST and the paths
  ;; admitted into the loader cache must outlive the request.
  (let
    [source (string.copy text)]
    (lsp-in-compiler-session
      session
      (sem.compiler-check-source-index-parse path (& source) cfgs error-limit))))

(define (lsp-check-document-index
  [path : (& str)]
  [text : (& str)]
  [parsed : parser.ResultAstProgramRecovery]
  [stdlib-roots : lsp_svec.Vec]
  [cfgs : sym_i64_env.SymI64Env]
  [project : (& compiler_check_core.CompilerCheckSourceProject)]
  [observer : compiler_check_core.CompilerCheckObserver]
  [track-unsafe? : bool]
  [error-limit : i64]
  [session : i64]) : sem.ResultCompilerCheckWithSemanticIndex
  (let
    [source (string.copy text)]
    (lsp-in-compiler-session
      session
      (sem.compiler-check-source-index-in-project
        (string.copy path)
        source
        parsed
        stdlib-roots
        cfgs
        project
        observer
        track-unsafe?
        error-limit))))

(define (lsp-lint-syntax
  [path : (& str)]
  [text : (& str)]
  [program : (& ast.AstProgram)]
  [stdlib-roots : (& lsp_svec.Vec)]
  [cfgs : sym_i64_env.SymI64Env]
  [policy : (& lint_policy.LintPolicyResolution)]
  [session : i64]) : lint_driver_core.SelfhostLintSyntax
  ;; Never let a prior request's unsafe-surface cache survive into this one,
  ;; and leave neither an enabled classifier nor a cache pointer into the
  ;; session after the pass.
  (lsp-in-compiler-session
    session
    (lint_driver_core.selfhost-lint-unsafe-surface-cache-reset!)
    (let
      [syntax : lint_driver_core.SelfhostLintSyntax
        (lint_driver_core.selfhost-lint-program-syntax
          path
          text
          program
          stdlib-roots
          cfgs
          policy)]
      (lint.lint-unused-unsafe-classifier-disable!)
      (lint_driver_core.selfhost-lint-unsafe-surface-cache-release!)
      syntax)))

(define (lsp-parse-clean? [parsed : (& parser.ResultAstProgramRecovery)]) : bool
  (match parsed
    [(Parsed _ diagnostics)
      (= (cdiag.compiler-diagnostic-list-count (deref diagnostics)) 0)]
    [(Fatal _) false]))

(define (lsp-lint-baseline-diagnostic
  [text : (& str)]
  [version : i64]
  [baseline : (& LspLintBaseline)]
  [tail : json.JsonSeq])
  (:cold) : json.JsonSeq
  (if (string.eq (& baseline.error) "")
    tail
    (lsp-json-list-cons
      (lsp-diagnostic-from-byte-position-data
        text
        1
        1
        (& baseline.error)
        "lint-config"
        version
        "lint-config"
        0)
      tail)))

;; One analysis is one parse and one checked session: the compiler
;; diagnostics, the semantic index and the configured lint result all come
;; from the same recovery parse and index check. Lint's syntax collectors read
;; that parse; must-use, the configured baseline's identities and
;; unused-unsafe come from that check. A parse that needed recovery keeps its
;; reliable syntax findings; semantic and module-wide findings fail closed.
(define (lsp-analyze-document
  [uri : (& str)]
  [path : (& str)]
  [text : (& str)]
  [version : i64]
  [stdlib-roots : lsp_svec.Vec]
  [cfgs : sym_i64_env.SymI64Env]
  [project : (& compiler_check_core.CompilerCheckSourceProject)]
  [lint-input : (& LspLint)]
  [error-limit : i64]
  [session : i64])
  (:cold) : LspAnalyzeResult
  (match lint-input
    [(Rejected diag)
      (lsp-analyze-diagnostic-result
        uri
        path
        text
        version
        (json.list-empty)
        (box
          (cdiag.compiler-diagnostic-list-single
            (cdiag.clone-compiler-diagnostic diag)))
        (sem.compiler-semantic-source-index-empty)
        false)]
    [(Resolved config root cwd)
      (let
        [parsed : parser.ResultAstProgramRecovery
          (lsp-parse-document path text cfgs error-limit session)]
        [clean? : bool (lsp-parse-clean? (& parsed))]
        [baseline : LspLintBaseline (lsp-lint-baseline-prepare config root cwd)]
        [collector : lint_driver_core.SelfhostLintMustUseCollector
          (lint_driver_core.selfhost-lint-must-use-baseline-collector
            path
            baseline.run
            text)]
        ;; The parse's syntax findings seed the collector with the scans of
        ;; the semantic rules its check observes; the unused-unsafe blocks
        ;; the classifier cannot decide are tracked in that same check.
        [unknown-unsafe : i64
          (match (& parsed)
            [(Parsed program _)
              (let
                [syntax : lint_driver_core.SelfhostLintSyntax
                  (lsp-lint-syntax
                    path
                    text
                    program
                    (& stdlib-roots)
                    cfgs
                    (& config.policy)
                    session)]
                [unknown : i64 syntax.unknown-unsafe]
                (unless
                  clean?
                  (set!
                    syntax.findings
                    (lsp-lint-recovered-findings syntax.findings)))
                (lint_driver_core.selfhost-lint-collector-add-syntax!
                  (&mut collector)
                  syntax)
                unknown)]
            [(Fatal _) 0])]
        [track-unsafe? : bool (and clean? (> unknown-unsafe 0))]
        [facts-arena : arena.Arena (arena.make)]
        [checked : sem.ResultCompilerCheckWithSemanticIndex
          (lsp-check-document-index
            path
            text
            parsed
            stdlib-roots
            cfgs
            project
            (if (and
              clean?
              (or
                (lint_policy.lint-policy-rule-enabled?
                  (& config.policy)
                  "unused-must-use-value")
                (lint_driver_core.selfhost-lint-collector-scanning?
                  (& collector))
                (!= baseline.run 0)))
              (compiler_check_core.CompilerCheckObserver.Observed
                (lint_driver_core.selfhost-lint-must-use-observation
                  (& collector)
                  (arena.raw-handle facts-arena)))
              compiler_check_core.CompilerCheckObserver.Unobserved)
            track-unsafe?
            error-limit
            session)]
        [_facts : unit (arena.destroy-safe! facts-arena)]
        [unsafe-findings : lint.LintFindings
          (if track-unsafe?
            (lint_driver_core.selfhost-lint-unused-unsafe-tracked!
              (tc.tc-serial-job-state)
              path
              text
              (match (& checked)
                [(Ok _ _) true]
                [_ false]))
            (lint.lint-findings-empty))]
        [lint-result : lint_result.LintResult
          (lint_driver_core.selfhost-lint-collector-result
            collector
            unsafe-findings
            (& config.policy))]
        [lint-diags : json.JsonSeq
          (lsp-lint-baseline-diagnostic
            text
            version
            (& baseline)
            (lsp-lint-result-to-json text version (& lint-result)))]
        [analysis : LspAnalyzeResult
          (match checked
            [(Ok _ semantic-index)
              (lsp-publish-document-diagnostics uri version lint-diags)
              (LspAnalyzeResult
                (lsp-diagnostic-uris-empty)
                LspCheckCacheOk
                semantic-index
                true
                LspLintCacheInvalid)]
            [(Partial diag semantic-index)
              (lsp-analyze-diagnostic-result
                uri
                path
                text
                version
                lint-diags
                diag
                semantic-index
                true)]
            [(Err failure)
              (when
                (and (not clean?) (not failure.parser-budget-exhausted))
                ;; A parse the recovery parser could not carry: report the
                ;; first rejected form as `typelisp check` reports it.
                (match (lsp-validate-forms-for-session text session)
                  [(Invalid line col msg ctx code)
                    (return
                      (lsp-analyze-validation-error
                        uri
                        text
                        version
                        line
                        col
                        msg
                        ctx
                        code))]
                  [(Valid) unit]))
              (lsp-analyze-diagnostic-result
                uri
                path
                text
                version
                lint-diags
                failure.diagnostics
                (sem.compiler-semantic-source-index-empty)
                false)])]
        (set!
          analysis.lint
          (LspLintCacheReady
            lint-result
            (lsp-lint-identity lint-input version (& baseline.stamp))))
        analysis)]))

(define (lsp-first-change-text [params : json.Json])
  (:cold) : LspJsonText
  (match (json.object-get params "contentChanges")
    [(JsonFound value)
      (match value
        [(JsonArray items)
          (match (json.list-get-index (deref items) 0)
            [(JsonFound first) (lsp-json-string-field first "text")]
            [(JsonMissing) Missing])]
        [_ Missing])]
    [(JsonMissing) Missing]))

(define (lsp-reanalyze-document
  [docs : lsp_document_vec.Vec]
  [uri : String]
  [path : String]
  [text : String]
  [version : i64]
  [stdlib-roots : lsp_svec.Vec]
  [cfgs : sym_i64_env.SymI64Env]
  [project : (& compiler_check_core.CompilerCheckSourceProject)]
  [lint-input : (& LspLint)]
  [error-limit : i64]) : lsp_document_vec.Vec
  (let
    [analysis : LspAnalyzeResult
      (lsp-analyze-document
        (& uri)
        (& path)
        (& text)
        version
        stdlib-roots
        cfgs
        project
        lint-input
        error-limit
        (arena.tl_arena_current))]
    (lsp-clear-stale-diagnostics
      docs
      (string.copy (& uri))
      (lsp-diagnostic-uris-copy (& analysis.diagnostic-uris)))
    (let
      [updated : lsp_document_vec.Vec
        (lsp-documents-set-check-cache
          (lsp-documents-set-versioned
            docs
            (string.copy (& uri))
            path
            text
            version
            analysis.diagnostic-uris)
          uri
          analysis.check-cache)]
      (lsp-documents-set-lint! (&mut updated) (& uri) analysis.lint)
      (if analysis.semantic-present
        (lsp-documents-set-semantic-index
          updated
          (& uri)
          version
          analysis.semantic-index)
        updated))))

(define (lsp-did-open
  [params : json.Json]
  [docs : lsp_document_vec.Vec]
  [stdlib-roots : lsp_svec.Vec]
  [cfgs : sym_i64_env.SymI64Env]
  [project : (& compiler_check_core.CompilerCheckSourceProject)]
  [lint-input : (& LspLint)]
  [error-limit : i64])
  (:cold) : LspDocumentHandleResult
  (match (json.object-get params "textDocument")
    [(JsonFound document)
      (match (lsp-json-string-field document "uri")
        [(Ok uri)
          (let
            [text : String
              (match (lsp-json-string-field document "text")
                [(Ok text) text]
                [(Missing) (return (Continue docs))])]
            [version : i64 (lsp-json-int-field-default document "version" -1)]
            (match (lsp-file-uri-to-path uri)
              [(Ok path)
                (Continue
                  (lsp-reanalyze-document
                    docs
                    uri
                    path
                    text
                    version
                    stdlib-roots
                    cfgs
                    project
                    lint-input
                    error-limit))]
              [(Err message)
                (lsp-publish-uri-diagnostic uri message)
                (Continue docs)]))]
        [(Missing) (Continue docs)])]
    [(JsonMissing) (Continue docs)]))

(define (lsp-document-version-stale?
  [docs : (& docs lsp_document_vec.Vec)]
  [uri : (& str)]
  [version : i64])
  (:cold) : bool
  (let
    [index : i64 (lsp-documents-find-index docs uri)]
    (and
      (>= index 0)
      (>= version 0)
      (< version (array-ref docs.slots index).version))))

(define (lsp-did-change
  [params : json.Json]
  [docs : lsp_document_vec.Vec]
  [stdlib-roots : lsp_svec.Vec]
  [cfgs : sym_i64_env.SymI64Env]
  [project : (& compiler_check_core.CompilerCheckSourceProject)]
  [lint-input : (& LspLint)]
  [error-limit : i64])
  (:cold) : LspDocumentHandleResult
  (match (json.object-get-value-owned-ref (& params) "textDocument")
    [(JsonFound document)
      (match (lsp-json-string-field document "uri")
        [(Ok uri)
          (let
            [version : i64 (lsp-json-int-field-default document "version" -1)]
            ;; A change older than the retained version arrived out of order:
            ;; analyzing it would publish results for superseded text.
            (when
              (lsp-document-version-stale? (& docs) (& uri) version)
              (return (Continue docs)))
            (match (lsp-first-change-text params)
              [(Ok text)
                (match (lsp-file-uri-to-path uri)
                  [(Ok path)
                    (Continue
                      (lsp-reanalyze-document
                        docs
                        uri
                        path
                        text
                        version
                        stdlib-roots
                        cfgs
                        project
                        lint-input
                        error-limit))]
                  [(Err message)
                    (lsp-publish-uri-diagnostic uri message)
                    (Continue docs)])]
              [(Missing)
                (let
                  [idx : i64 (lsp-documents-find-index docs uri)]
                  (if (< idx 0)
                    (Continue docs)
                    (let
                      [doc-path : String
                        (string.copy (& (array-ref docs.slots idx).path))]
                      [doc-text : String
                        (string.copy (& (array-ref docs.slots idx).text))]
                      [doc-version : i64 (array-ref docs.slots idx).version]
                      (Continue
                        (lsp-reanalyze-document
                          docs
                          uri
                          doc-path
                          doc-text
                          doc-version
                          stdlib-roots
                          cfgs
                          project
                          lint-input
                          error-limit)))))]))]
        [(Missing) (Continue docs)])]
    [(JsonMissing) (Continue docs)]))

(define (lsp-did-close [params : json.Json] [docs : lsp_document_vec.Vec])
  (:cold) : LspDocumentHandleResult
  (match (json.object-get params "textDocument")
    [(JsonFound document)
      (match (lsp-json-string-field document "uri")
        [(Ok uri)
          (lsp-clear-close-diagnostics docs uri)
          (Continue (lsp-documents-remove docs uri))]
        [(Missing) (Continue docs)])]
    [(JsonMissing) (Continue docs)]))

;; --------------------------------------------------------------------------
;; Quick fixes (textDocument/codeAction).
;;
;; Diagnostics carry only an opaque source-version/kind/index token. The
;; provider recomputes the compiler diagnostic and reads the cached lint result for the
;; current overlay, then uses that token to associate the client's diagnostic
;; with structured data. It never parses a rendered diagnostic message.
;; --------------------------------------------------------------------------
(define (lsp-code-action-position-key [line : i64] [character : i64])
  (:cold) : i64
  (+ (* line 2147483648) character))

(define (lsp-code-action-range-field
  [range : (& json.Json)]
  [endpoint : String]
  [coordinate : String])
  (:cold) : i64
  (match (json.object-get-value-owned-ref range (& endpoint))
    [(JsonFound position) (lsp-json-int-field-default position coordinate -1)]
    [(JsonMissing) -1]))

(define (lsp-code-action-ranges-intersect?
  [left : (& json.Json)]
  [right : json.Json])
  (:cold) : bool
  (let
    [left-start-line : i64 (lsp-code-action-range-field left "start" "line")]
    [left-start-char : i64
      (lsp-code-action-range-field left "start" "character")]
    [left-end-line : i64 (lsp-code-action-range-field left "end" "line")]
    [left-end-char : i64 (lsp-code-action-range-field left "end" "character")]
    [right-start-line : i64
      (lsp-code-action-range-field (& right) "start" "line")]
    [right-start-char : i64
      (lsp-code-action-range-field (& right) "start" "character")]
    [right-end-line : i64 (lsp-code-action-range-field (& right) "end" "line")]
    [right-end-char : i64
      (lsp-code-action-range-field (& right) "end" "character")]
    (if (or
      (< left-start-line 0)
      (< left-start-char 0)
      (< left-end-line 0)
      (< left-end-char 0)
      (< right-start-line 0)
      (< right-start-char 0)
      (< right-end-line 0)
      (< right-end-char 0)
      (> left-start-line 2147483647)
      (> left-start-char 2147483647)
      (> left-end-line 2147483647)
      (> left-end-char 2147483647)
      (> right-start-line 2147483647)
      (> right-start-char 2147483647)
      (> right-end-line 2147483647)
      (> right-end-char 2147483647))
      false
      (let
        [left-start : i64
          (lsp-code-action-position-key left-start-line left-start-char)]
        [left-end : i64
          (lsp-code-action-position-key left-end-line left-end-char)]
        [right-start : i64
          (lsp-code-action-position-key right-start-line right-start-char)]
        [right-end : i64
          (lsp-code-action-position-key right-end-line right-end-char)]
        (and
          (<= left-start left-end)
          (<= right-start right-end)
          (if (= left-start left-end)
            (if (= right-start right-end)
              (= left-start right-start)
              (and (<= right-start left-start) (< left-start right-end)))
            (if (= right-start right-end)
              (and (<= left-start right-start) (< right-start left-end))
              (and (< left-start right-end) (< right-start left-end)))))))))

(define (lsp-code-action-array-has-quickfix? [items : json.JsonSeq])
  (:cold) : bool
  (for [index (iterator.range 0 (json.list-count-ref (& items)))]
    (match (json.list-get-index-owned (& items) index)
      [(JsonFound item)
        (match item
          [(JsonString kind) (when (string.eq kind "quickfix") (return true))]
          [_ unit])]
      [(JsonMissing) (break)]))
  false)

(define (lsp-code-action-kind-requested? [context : (& json.Json)])
  (:cold) : bool
  (match (json.object-get-value-owned-ref context "only")
    [(JsonMissing) true]
    [(JsonFound only)
      (match only
        [(JsonArray items) (lsp-code-action-array-has-quickfix? (deref items))]
        [_ false])]))

(define (lsp-code-action-data-matches?
  [diagnostic : (& json.Json)]
  [version : i64]
  [kind : (& kind str)]
  [index : i64])
  (:cold) : bool
  (match (json.object-get-value-owned-ref diagnostic "data")
    [(JsonMissing) false]
    [(JsonFound data)
      (and
        (= (lsp-json-int-field-default data "version" -1) version)
        (= (lsp-json-int-field-default data "index" -1) index)
        (string.eq (lsp-json-string-field-default (& data) "kind" "") kind))]))

(define (lsp-code-action-context-has-kind-from?
  [items : (& json.JsonSeq)]
  [request-range : (& json.Json)]
  [version : i64]
  [kind : String])
  (:cold) : bool
  (for [index (iterator.range 0 (json.list-count-ref items))]
    (match (json.list-get-index-owned items index)
      [(JsonMissing) (break)]
      [(JsonFound diagnostic)
        (match (json.object-get-value-owned-ref (& diagnostic) "data")
          [(JsonMissing) unit]
          [(JsonFound data)
            (match (json.object-get diagnostic "range")
              [(JsonMissing) unit]
              [(JsonFound diagnostic-range)
                (when
                  (and
                    (= (lsp-json-int-field-default data "version" -1) version)
                    (>= (lsp-json-int-field-default data "index" -1) 0)
                    (string.eq
                      (lsp-json-string-field-default (& data) "kind" "")
                      kind)
                    (lsp-code-action-ranges-intersect?
                      request-range
                      diagnostic-range))
                  (return true))])])]))
  false)

(define (lsp-code-action-find-diagnostic-from
  [items : json.JsonSeq]
  [request-range : json.Json]
  [version : i64]
  [kind : String]
  [wanted-index : i64]
  [index : i64])
  (:cold) : LspJsonValue
  (lsp-code-action-find-diagnostic-from-ref
    (& items)
    (& request-range)
    version
    kind
    wanted-index
    index))

(define (lsp-code-action-find-diagnostic-from-ref
  [items : (& json.JsonSeq)]
  [request-range : (& json.Json)]
  [version : i64]
  [kind : String]
  [wanted-index : i64]
  [index : i64])
  (:cold) : LspJsonValue
  (if (>= index (json.list-count-ref items))
    Missing
    (match (json.list-get-index-owned items index)
      [(JsonMissing) Missing]
      [(JsonFound diagnostic)
        (match (json.object-get-value-owned-ref (& diagnostic) "range")
          [(JsonFound diagnostic-range)
            (if (and
              (lsp-code-action-data-matches?
                (& diagnostic)
                version
                kind
                wanted-index)
              (lsp-code-action-ranges-intersect? request-range diagnostic-range))
              (Found diagnostic)
              (lsp-code-action-find-diagnostic-from-ref
                items
                request-range
                version
                kind
                wanted-index
                (+ index 1)))]
          [(JsonMissing)
            (lsp-code-action-find-diagnostic-from-ref
              items
              request-range
              version
              kind
              wanted-index
              (+ index 1))])])))

(define (lsp-code-action-context-diagnostics [context : json.Json])
  (:cold) : json.JsonSeq
  (match (json.object-get context "diagnostics")
    [(JsonFound value)
      (match value
        [(JsonArray items) (__tl-box-place items)]
        [_ (json.list-empty)])]
    [(JsonMissing) (json.list-empty)]))

(define (lsp-code-action-request-range [params : json.Json])
  (:cold) : LspJsonValue
  (match (json.object-get params "range")
    [(JsonFound range) (Found range)]
    [(JsonMissing) Missing]))

(define (lsp-code-action-path [path : String] [fallback-path : String])
  (:cold) : String
  (let
    [selected : String
      (if (string.eq path "")
        fallback-path
        path)]
    (fs.path-normalize (& selected))))

(define (lsp-code-action-document-for-path
  [docs : (& docs lsp_document_vec.Vec)]
  [path : String])
  (:cold) : LspCodeActionDocument
  (let
    [wanted : String (fs.path-normalize (& path))]
    [index : i64 0]
    [result : LspCodeActionDocument Missing]
    [done : bool false]
    (while (and (not done) (< index (lsp_document_vec.len docs)))
      (let
        [view : (& docs (Slice lvf.LspDocument)) (lsp_document_vec.view docs)]
        [doc : (& docs lvf.LspDocument) (& (array-ref view index))]
        [candidate : String (fs.path-normalize (& doc.path))]
        (if (string.eq candidate wanted)
          (begin
            (set!
              result
              (Found
                (string.copy (& doc.uri))
                (string.copy (& doc.text))
                doc.version))
            (set! done true))
          (+= index 1))))
    result))

(define (lsp-code-action-all-edits-open?
  [docs : (& docs lsp_document_vec.Vec)]
  [fallback-path : String]
  [edits : (& edits cdiag.CompilerDiagnosticTextEditSeq)])
  (:cold) : bool
  (let
    [count : i64 edits.len]
    [index : i64 0]
    [ok : bool (> count 0)]
    (while (and ok (< index count))
      (let
        [edit : (& edits cdiag.CompilerDiagnosticTextEdit)
          (& (array-ref edits.slots index))]
        [path : String
          (lsp-code-action-path
            (cdiag.compiler-diagnostic-span-path (& edit.span))
            (string.copy (& fallback-path)))]
        (match (lsp-code-action-document-for-path docs path)
          [(Found _ _ version)
            (if (>= version 0)
              (+= index 1)
              (set! ok false))]
          [(Missing) (set! ok false)])))
    ok))

(define (lsp-code-action-text-edit
  [path : (& str)]
  [text : (& str)]
  [edit : (& cdiag.CompilerDiagnosticTextEdit)])
  (:cold) : json.Json
  (let
    ;; Force conversion through the open overlay even when the diagnostic used
    ;; a different but equivalent spelling of this path.
    [overlay-span : cdiag.CompilerDiagnosticSpan
      (cdiag.CompilerDiagnosticSpan
        (string.copy path)
        (cdiag.compiler-diagnostic-span-start-line (& edit.span))
        (cdiag.compiler-diagnostic-span-start-col (& edit.span))
        (cdiag.compiler-diagnostic-span-end-line (& edit.span))
        (cdiag.compiler-diagnostic-span-end-col (& edit.span)))]
    (lsp-json-obj
      "range"
      (lsp-range-from-compiler-span path text overlay-span)
      "newText"
      (JsonString (string.copy (& edit.replacement))))))

(define (lsp-code-action-edits-for-path
  [edits : (& edits cdiag.CompilerDiagnosticTextEditSeq)]
  [fallback-path : String]
  [path : String]
  [text : String]
  [index : i64]
  [acc : json.JsonSeq])
  (:cold) : json.JsonSeq
  (if (>= index edits.len)
    acc
    (let
      [edit : (& edits cdiag.CompilerDiagnosticTextEdit)
        (& (array-ref edits.slots index))]
      [edit-path : String
        (lsp-code-action-path
          (cdiag.compiler-diagnostic-span-path (& edit.span))
          (string.copy (& fallback-path)))]
      [next : json.JsonSeq
        (if (string.eq edit-path path)
          (lsp-json-list-cons (lsp-code-action-text-edit path text edit) acc)
          acc)]
      (lsp-code-action-edits-for-path
        edits
        fallback-path
        path
        text
        (+ index 1)
        next))))

(define (lsp-code-action-document-edit
  [uri : (& str)]
  [version : i64]
  [edits : json.JsonSeq])
  (:cold) : json.Json
  (lsp-json-obj
    "textDocument"
    (lsp-json-obj
      "uri"
      (JsonString (string.copy uri))
      "version"
      (lsp-json-number version))
    "edits"
    (lsp-json-array edits)))

(define (lsp-code-action-document-changes-from
  [docs : (& docs lsp_document_vec.Vec)]
  [fallback-path : String]
  [edits : (& edits cdiag.CompilerDiagnosticTextEditSeq)]
  [index : i64]
  [acc : json.JsonSeq])
  (:cold) : json.JsonSeq
  (if (>= index (lsp_document_vec.len docs))
    acc
    (let
      [view : (& docs (Slice lvf.LspDocument)) (lsp_document_vec.view docs)]
      [doc : (& docs lvf.LspDocument) (& (array-ref view index))]
      [path : String (fs.path-normalize (& doc.path))]
      [document-edits : json.JsonSeq
        (lsp-code-action-edits-for-path
          edits
          (string.copy (& fallback-path))
          path
          (string.copy (& doc.text))
          0
          (json.list-empty))]
      [next : json.JsonSeq
        (if (> (json.list-count-ref (& document-edits)) 0)
          (lsp-json-list-cons
            (lsp-code-action-document-edit
              (string.copy (& doc.uri))
              doc.version
              document-edits)
            acc)
          acc)]
      (lsp-code-action-document-changes-from
        docs
        fallback-path
        edits
        (+ index 1)
        next))))

(define (lsp-code-action-workspace-edit
  [docs : (& docs lsp_document_vec.Vec)]
  [fallback-path : String]
  [edits : (& edits cdiag.CompilerDiagnosticTextEditSeq)])
  (:cold) : json.Json
  (lsp-json-obj
    "documentChanges"
    (lsp-json-array
      (lsp-code-action-document-changes-from
        docs
        fallback-path
        edits
        0
        (json.list-empty)))))

(define (lsp-code-action
  [title : String]
  [diagnostic : json.Json]
  [edit : json.Json])
  (:cold) : json.Json
  (lsp-json-obj
    "title"
    (JsonString title)
    "kind"
    (JsonString "quickfix")
    "diagnostics"
    (lsp-json-array (lsp-json-list-cons diagnostic (json.list-empty)))
    "isPreferred"
    (JsonBool true)
    "edit"
    edit))

(define (lsp-code-action-compiler-fixes-from
  [docs : (& docs lsp_document_vec.Vec)]
  [fallback-path : String]
  [diagnostic : json.Json]
  [fixes : (& fixes cdiag.CompilerDiagnosticFixSeq)]
  [index : i64]
  [acc : json.JsonSeq])
  (:cold) : json.JsonSeq
  (if (>= index fixes.len)
    acc
    (let
      [fix : (& fixes cdiag.CompilerDiagnosticFix)
        (& (array-ref fixes.slots index))]
      [edits : (& fixes cdiag.CompilerDiagnosticTextEditSeq) (& fix.edits)]
      [machine-applicable : bool
        (match (& fix.applicability)
          [(CompilerDiagnosticMachineApplicable) true]
          [_ false])]
      [next : json.JsonSeq
        (if (and
          machine-applicable
          (lsp-code-action-all-edits-open?
            docs
            (string.copy (& fallback-path))
            edits))
          (lsp-json-list-cons
            (lsp-code-action
              (string.copy (& fix.title))
              (json.clone-json (& diagnostic))
              (lsp-code-action-workspace-edit
                docs
                (string.copy (& fallback-path))
                edits))
            acc)
          acc)]
      (lsp-code-action-compiler-fixes-from
        docs
        fallback-path
        diagnostic
        fixes
        (+ index 1)
        next))))

(define (lsp-code-action-compiler-diagnostics
  [docs : (& docs lsp_document_vec.Vec)]
  [uri : (& str)]
  [path : String]
  [version : i64]
  [request-range : (& json.Json)]
  [context-diagnostics : (& json.JsonSeq)]
  [diagnostics : (& cdiag.CompilerDiagnosticList)]
  [index : i64]
  [acc : json.JsonSeq])
  (:cold) : json.JsonSeq
  (let
    [count : i64 (cdiag.compiler-diagnostic-list-count diagnostics)]
    [out : json.JsonSeq acc]
    (for [cursor (iterator.range index count)]
      (let
        [diagnostic : cdiag.CompilerDiagnostic
          (cdiag.compiler-diagnostic-list-get diagnostics cursor)]
        [diagnostic-uri : String (lsp-diagnostic-uri uri path diagnostic)]
        [diagnostic-kind : String (lsp-compiler-diagnostic-kind diagnostic)]
        (unless
          (not (string.eq diagnostic-uri uri))
          (match (lsp-code-action-find-diagnostic-from-ref
            context-diagnostics
            request-range
            version
            diagnostic-kind
            cursor
            0)
            [(Missing) unit]
            [(Found context-diagnostic)
              (set!
                out
                (lsp-code-action-compiler-fixes-from
                  docs
                  (string.copy (& path))
                  context-diagnostic
                  (& diagnostic.fixes)
                  0
                  out))]))))
    out))

(define (lsp-code-action-compiler
  [docs : (& docs lsp_document_vec.Vec)]
  [uri : (& str)]
  [path : String]
  [text : String]
  [version : i64]
  [request-range : (& json.Json)]
  [context-diagnostics : (& json.JsonSeq)]
  [stdlib-roots : lsp_svec.Vec]
  [acc : json.JsonSeq]
  [cfgs : sym_i64_env.SymI64Env]
  [project : (& compiler_check_core.CompilerCheckSourceProject)]
  [error-limit : i64])
  (:cold) : json.JsonSeq
  (match (compiler_check_core.compiler-check-source-in-project
    (string.copy (& path))
    text
    stdlib-roots
    cfgs
    project
    (tc.tc-serial-job-state)
    error-limit)
    [(Ok _ _) acc]
    [(Err diagnostic-box _)
      (lsp-code-action-compiler-diagnostics
        docs
        uri
        path
        version
        request-range
        context-diagnostics
        (& (deref diagnostic-box))
        0
        acc)]))

(define (lsp-code-action-leading-indent [text : (& text str)] [line : i64])
  (:cold) : String
  (let
    [start : i64
      (source_text.source-text-offset-at-byte-position text (- line 1) 0)]
    [length : i64 (string.string-length text)]
    [end : i64 start]
    (while (and
      (< end length)
      (or
        (= (string.string-ref text end) ' ')
        (= (string.string-ref text end) '\t')))
      (+= end 1))
    (string.substring text start (- end start))))

(define (lsp-code-action-newline [text : (& str)])
  (:cold) : String
  (let
    [crlf : String "\r\n"]
    (if (string.contains text (& crlf))
      crlf
      "\n")))

(define (lsp-code-action-lint-duplicate-before?
  [result : (& result lint_result.LintResult)]
  [index : i64])
  (:cold) : bool
  (let
    [wanted : (& result lint.LintFinding)
      (& (array-ref result.items index).finding)]
    (for [cursor (iterator.range 0 index)]
      (let
        [earlier : (& result lint.LintFinding)
          (& (array-ref result.items cursor).finding)]
        (when
          (and
            (= earlier.span.start-line wanted.span.start-line)
            (string.eq (& earlier.rule-id) (& wanted.rule-id)))
          (return true))))
    false))

(define (lsp-code-action-lint-edit
  [uri : (& str)]
  [version : i64]
  [text : (& str)]
  [finding : (& lint.LintFinding)])
  (:cold) : json.Json
  (let
    [line : i64 (cast finding.span.start-line : i64)]
    [indent : String (lsp-code-action-leading-indent text line)]
    [replacement : String
      (cat.str-cat
        indent
        ";; lint-allow: "
        (string.copy (& finding.rule-id))
        (lsp-code-action-newline text))]
    [edit : json.Json
      (lsp-json-obj
        "range"
        (lsp-json-obj "start" (lsp-position line 1) "end" (lsp-position line 1))
        "newText"
        (JsonString replacement))]
    (lsp-json-obj
      "documentChanges"
      (lsp-json-array
        (lsp-json-list-cons
          (lsp-code-action-document-edit
            uri
            version
            (lsp-json-list-cons edit (json.list-empty)))
          (json.list-empty))))))

;: Quick fixes for the document's cached lint result. Indices match the
;: `lint` diagnostic data published from the same result. A `forbid` finding
;: offers its fixes but no `lint-allow` suppression, which could not lower it.
(define (lsp-code-action-lint-from
  [docs : (& docs lsp_document_vec.Vec)]
  [uri : String]
  [path : String]
  [text : String]
  [version : i64]
  [result : (& result lint_result.LintResult)]
  [request-range : json.Json]
  [context-diagnostics : json.JsonSeq]
  [acc : json.JsonSeq])
  (:cold) : json.JsonSeq
  (let
    [actions : json.JsonSeq acc]
    (for [index (iterator.range 0 result.len)]
      (unless
        (lsp-code-action-lint-duplicate-before? result index)
        (match (lsp-code-action-find-diagnostic-from-ref
          (& context-diagnostics)
          (& request-range)
          version
          "lint"
          index
          0)
          [(Missing) unit]
          [(Found diagnostic)
            (let
              [item : (& result lint_policy.LintPolicyResolvedFinding)
                (& (array-ref result.items index))]
              [lint-diagnostic : cdiag.CompilerDiagnostic
                (lint_result.lint-result-diagnostic (& path) item)]
              [with-fixes : json.JsonSeq
                (lsp-code-action-compiler-fixes-from
                  docs
                  (string.copy (& path))
                  (json.clone-json (& diagnostic))
                  (& lint-diagnostic.fixes)
                  0
                  actions)]
              (set!
                actions
                (if (= (lint_result.lint-result-level-rank item) 3)
                  with-fixes
                  (lsp-json-list-cons
                    (lsp-code-action
                      (cat.str-cat
                        "Suppress "
                        (string.copy (& item.finding.rule-id))
                        " for this form")
                      diagnostic
                      (lsp-code-action-lint-edit
                        uri
                        version
                        (& text)
                        (& item.finding)))
                    with-fixes))))])))
    actions))

(define (lsp-code-action-respond
  [id : json.Json]
  [params : json.Json]
  [docs : (& docs lsp_document_vec.Vec)]
  [stdlib-roots : lsp_svec.Vec]
  [cfgs : sym_i64_env.SymI64Env]
  [project : (& compiler_check_core.CompilerCheckSourceProject)]
  [lint-input : (& LspLint)]
  [error-limit : i64])
  (:cold) : unit
  (match (json.object-get-value-owned-ref (& params) "textDocument")
    [(JsonMissing) (lsp-write-response id (lsp-json-array (json.list-empty)))]
    [(JsonFound text-document)
      (match (lsp-json-string-field text-document "uri")
        [(Missing) (lsp-write-response id (lsp-json-array (json.list-empty)))]
        [(Ok uri)
          (let
            [document-index : i64 (lsp-documents-find-index docs uri)]
            (if (< document-index 0)
              (lsp-write-response id (lsp-json-array (json.list-empty)))
              (match (json.object-get-value-owned-ref (& params) "context")
                [(JsonMissing)
                  (lsp-write-response id (lsp-json-array (json.list-empty)))]
                [(JsonFound context)
                  (match (lsp-code-action-request-range params)
                    [(Missing)
                      (lsp-write-response id (lsp-json-array (json.list-empty)))]
                    [(Found request-range)
                      (let
                        [view : (& docs (Slice lvf.LspDocument))
                          (lsp_document_vec.view docs)]
                        [doc : (& docs lvf.LspDocument)
                          (& (array-ref view document-index))]
                        [doc-path : String (string.copy (& doc.path))]
                        [doc-text : String (string.copy (& doc.text))]
                        [version : i64 doc.version]
                        (if (or
                          (< version 0)
                          (not (lsp-code-action-kind-requested? (& context))))
                          (lsp-write-response
                            id
                            (lsp-json-array (json.list-empty)))
                          (let
                            [context-diagnostics : json.JsonSeq
                              (lsp-code-action-context-diagnostics context)]
                            [has-compiler : bool
                              (or
                                (lsp-code-action-context-has-kind-from?
                                  (& context-diagnostics)
                                  (& request-range)
                                  version
                                  "compiler")
                                (lsp-code-action-context-has-kind-from?
                                  (& context-diagnostics)
                                  (& request-range)
                                  version
                                  "parse"))]
                            [has-lint : bool
                              (lsp-code-action-context-has-kind-from?
                                (& context-diagnostics)
                                (& request-range)
                                version
                                "lint")]
                            [compiler-actions : json.JsonSeq
                              (if has-compiler
                                (lsp-code-action-compiler
                                  docs
                                  uri
                                  (string.copy (& doc-path))
                                  (string.copy (& doc-text))
                                  version
                                  (& request-range)
                                  (& context-diagnostics)
                                  stdlib-roots
                                  (json.list-empty)
                                  cfgs
                                  project
                                  error-limit)
                                (json.list-empty))]
                            [actions : json.JsonSeq
                              (match (& doc.lint)
                                [(LspLintCacheReady result identity)
                                  ;; Only the result of this exact version and
                                  ;; configured lint (policy, baseline bytes,
                                  ;; cfgs) offers lint edits.
                                  (if (and
                                    has-lint
                                    (lsp-lint-identity-current?
                                      identity
                                      lint-input
                                      version))
                                    (lsp-code-action-lint-from
                                      docs
                                      uri
                                      doc-path
                                      doc-text
                                      version
                                      result
                                      request-range
                                      context-diagnostics
                                      compiler-actions)
                                    compiler-actions)]
                                [(LspLintCacheInvalid) compiler-actions])]
                            (lsp-write-response id (lsp-json-array actions)))))])])))])]))

(define (lsp-handle-code-action
  [id : json.Json]
  [params : json.Json]
  [docs : (& docs lsp_document_vec.Vec)]
  [stdlib-roots : lsp_svec.Vec]
  [cfgs : sym_i64_env.SymI64Env]
  [project : (& compiler_check_core.CompilerCheckSourceProject)]
  [lint-input : (& LspLint)]
  [error-limit : i64])
  (:cold) : unit
  (lsp-code-action-respond
    id
    params
    docs
    stdlib-roots
    cfgs
    project
    lint-input
    error-limit))

;; --------------------------------------------------------------------------
;; Go-to-definition (textDocument/definition).
;;
;; An import operand resolves to its module file; any other symbol resolves
;; through the current document's semantic snapshot. The lexical scans below
;; skip string literals, character literals, and `;` comments so fixture
;; sources that embed TypeLisp inside literals never produce a false match.
;; --------------------------------------------------------------------------
(define (lsp-ident-char? [c : char])
  (:cold) : bool
  (or
    (and (>= c 'a') (<= c 'z'))
    (and (>= c 'A') (<= c 'Z'))
    (and (>= c '0') (<= c '9'))
    (= c '-')
    (= c '+')
    (= c '*')
    (= c '/')
    (= c '?')
    (= c '!')
    (= c '>')
    (= c '<')
    (= c '=')
    (= c '&')
    (= c ':')
    (= c '_')
    (= c '.')
    (= c '%')))

(define (lsp-scan-ident [text : (& text str)] [i : i64] [n : i64])
  (:cold) : i64
  (let
    [j : i64 i]
    (while (and (< j n) (lsp-ident-char? (string.string-ref text j)))
      (+= j 1))
    j))

;; Maximal identifier token covering `off`, or "" when `off` is not on one.
(define (lsp-symbol-at-offset [text : (& text str)] [off : i64])
  (:cold) : String
  (let
    [n : i64 (string.string-length text)]
    (if (or (< off 0) (>= off n))
      ""
      (if (not (lsp-ident-char? (string.string-ref text off)))
        ""
        (let
          [start : i64 off]
          [end : i64 (lsp-scan-ident text off n)]
          (while (and
            (> start 0)
            (lsp-ident-char? (string.string-ref text (- start 1))))
            (-= start 1))
          (string.substring text start (- end start)))))))

(define (lsp-symbol-start-at-offset [text : (& text str)] [off : i64])
  (:cold) : i64
  (let
    [n : i64 (string.string-length text)]
    [start : i64 off]
    (if (or
      (< off 0)
      (>= off n)
      (not (lsp-ident-char? (string.string-ref text off))))
      off
      (begin
        (while (and
          (> start 0)
          (lsp-ident-char? (string.string-ref text (- start 1))))
          (-= start 1))
        start))))

;; Base name of a possibly module-qualified symbol (`core/cond` -> `cond`,
;; `core.cond` -> `cond`).
(define (lsp-symbol-base [s : String])
  (:cold) : String
  (let
    [n : i64 (string.string-length s)]
    [k : i64 -1]
    (for [i (iterator.range 0 n)]
      (when
        (or (= (string.string-ref s i) '/') (= (string.string-ref s i) '.'))
        (set! k i)))
    (if (>= k 0)
      (string.substring s (+ k 1) (- n (+ k 1)))
      s)))

;; Negotiated LSP character units contributed by one UTF-8 byte. In UTF-16,
;; a four-byte lead spans a surrogate pair and continuation bytes add nothing.
(define (lsp-position-units-for-byte [c : char])
  (:cold) : i64
  (source_text.source-text-column-units c (not lsp-position-encoding-utf8)))

(define (lsp-string-position-units [text : (& str)])
  (:cold) : i64
  (let
    [n : i64 (string.string-length text)]
    [units : i64 0]
    (for [i (iterator.range 0 n)]
      (+= units (lsp-position-units-for-byte (string.string-ref text i))))
    units))

(define (lsp-using-utf16-positions?)
  (:cold) : bool
  (not lsp-position-encoding-utf8))

;; Byte offset of a negotiated 0-based LSP position, clamped to the line.
(define (lsp-offset-at-position
  [text : (& text str)]
  [line0 : i64]
  [char0 : i64])
  (:cold) : i64
  (let
    [n : i64 (string.string-length text)]
    [i : i64 0]
    [ln : i64 0]
    [col : i64 0]
    (while (and (< i n) (< ln line0))
      (when (source_text.source-text-line-break-end? text i n) (+= ln 1))
      (+= i 1))
    (while (and
      (< i n)
      (not (source_text.source-text-line-break-end? text i n))
      (or
        (< col char0)
        (and
          (lsp-using-utf16-positions?)
          (source_text.source-text-utf8-continuation-byte?
            (string.string-ref text i)))))
      (+= col (lsp-position-units-for-byte (string.string-ref text i)))
      (+= i 1))
    i))

;; Exact position conversion for cursor-sensitive requests. Unlike the clamping
;; `lsp-offset-at-position`, this rejects missing lines, columns beyond the line, and a
;; UTF-16 character position in the middle of a surrogate pair.
(define (lsp-offset-at-position-checked
  [text : (& str)]
  [line0 : i64]
  [char0 : i64])
  (:cold) : LspOffsetLookup
  (if (or (< line0 0) (< char0 0))
    Missing
    (let
      [n : i64 (string.string-length text)]
      [i : i64 0]
      [ln : i64 0]
      [col : i64 0]
      (while (and (< i n) (< ln line0))
        (when (source_text.source-text-line-break-end? text i n) (+= ln 1))
        (+= i 1))
      (if (!= ln line0)
        Missing
        (begin
          (while (and
            (< i n)
            (< col char0)
            (not (source_text.source-text-line-break-end? text i n))
            (not
              (and
                (= (string.string-ref text i) '\r')
                (< (+ i 1) n)
                (= (string.string-ref text (+ i 1)) '\n'))))
            (+= col (lsp-position-units-for-byte (string.string-ref text i)))
            (+= i 1))
          (if (!= col char0)
            Missing
            (begin
              (when
                (lsp-using-utf16-positions?)
                (while (and
                  (< i n)
                  (source_text.source-text-utf8-continuation-byte?
                    (string.string-ref text i)))
                  (+= i 1)))
              (Found i))))))))

;; --------------------------------------------------------------------------
;; Shared signature-help and completion cursor context.
;;
;; This scanner intentionally stops at the cursor. It recognizes only enough
;; reader structure to find the innermost open call and count its direct
;; arguments, classify the syntactic completion position, and retain exact
;; token spans. Symbol resolution and candidate selection belong to providers.
;; --------------------------------------------------------------------------
(define (lsp-call-frame-fallback)
  (:cold) : lvf.LspCallFrame
  (lvf.LspCallFrame 0 -1 -1 -1 2 0 false false false false false))

(define (lsp-call-token-delimiter? [c : char])
  (:cold) : bool
  (or
    (source_text.source-text-space? c)
    (= c '(')
    (= c ')')
    (= c '[')
    (= c ']')
    (= c ';')
    (= c '"')
    (= c '\'')
    (= c '`')
    (= c ',')))

(define (lsp-call-scan-token [text : (& text str)] [start : i64] [limit : i64])
  (:cold) : i64
  (let
    [i : i64 start]
    (while (and
      (< i limit)
      (not (lsp-call-token-delimiter? (string.string-ref text i))))
      (+= i 1))
    i))

(define (lsp-completion-scan-token
  [text : (& text str)]
  [start : i64]
  [limit : i64])
  (:cold) : LspCompletionTokenScan
  (let
    [i : i64 start]
    [last-dot : i64 -1]
    (while (and
      (< i limit)
      (not (lsp-call-token-delimiter? (string.string-ref text i))))
      (when (= (string.string-ref text i) '.') (set! last-dot i))
      (+= i 1))
    (LspCompletionTokenScan i last-dot)))

(define (lsp-call-clamp [offset : i64] [limit : i64])
  (:cold) : i64
  (if (> offset limit)
    limit
    offset))

;; Start another direct datum. Adjacent reader forms count separately even
;; without whitespace; a chain of reader prefixes remains one incomplete
;; datum until its payload completes.
(define (lsp-call-frame-start-datum! [frame : (&mut frame lvf.LspCallFrame)])
  (:cold) : unit
  (if frame.datum-active
    (when
      frame.datum-complete
      (+= frame.argument-index 1)
      (set! frame.datum-complete false))
    (begin
      (set! frame.datum-active true)
      (set! frame.datum-complete false))))

(define (lsp-call-frame-complete-datum! [frame : (&mut frame lvf.LspCallFrame)])
  (:cold) : unit
  (when (not frame.datum-active) (lsp-call-frame-start-datum! frame))
  (set! frame.datum-complete true))

;; A separator after a completed argument moves the cursor to the next
;; zero-based argument. Separators after a quote prefix leave that datum open.
(define (lsp-call-frame-separate! [frame : (&mut frame lvf.LspCallFrame)])
  (:cold) : unit
  (when
    (and frame.datum-active frame.datum-complete)
    (+= frame.argument-index 1)
    (set! frame.datum-active false)
    (set! frame.datum-complete false)))

(define (lsp-call-frames-update-top-datum!
  [frames : (&mut frames lvf.LspCallFrames)]
  [complete : bool])
  (:cold) : unit
  (let
    [index : i64 (- frames.len 1)]
    (unless
      (< index 0)
      (let
        [frame : lvf.LspCallFrame
          (lvf.lsp-call-frames-get frames index (lsp-call-frame-fallback))]
        (if (and (= frame.kind 0) (= frame.head-state 0))
          (set! frame.head-state 2)
          (begin
            (lsp-call-frame-start-datum! (&mut frame))
            (when complete (lsp-call-frame-complete-datum! (&mut frame)))))
        (lvf.lsp-call-frames-set! frames index frame)))))

(define (lsp-call-frames-complete-top-datum!
  [frames : (&mut frames lvf.LspCallFrames)])
  (:cold) : unit
  (let
    [index : i64 (- frames.len 1)]
    (unless
      (< index 0)
      (let
        [frame : lvf.LspCallFrame
          (lvf.lsp-call-frames-get frames index (lsp-call-frame-fallback))]
        (when
          (not (and (= frame.kind 0) (= frame.head-state 0)))
          (lsp-call-frame-complete-datum! (&mut frame)))
        (lvf.lsp-call-frames-set! frames index frame)))))

(define (lsp-call-frames-separate-top!
  [frames : (&mut frames lvf.LspCallFrames)])
  (:cold) : unit
  (let
    [index : i64 (- frames.len 1)]
    (unless
      (< index 0)
      (let
        [frame : lvf.LspCallFrame
          (lvf.lsp-call-frames-get frames index (lsp-call-frame-fallback))]
        (lsp-call-frame-separate! (&mut frame))
        (lvf.lsp-call-frames-set! frames index frame)))))

(define (lsp-call-context-from-frames [frames : (& frames lvf.LspCallFrames)])
  (:cold) : LspCallContextLookup
  (let
    [index : i64 (- frames.len 1)]
    [result : LspCallContextLookup Missing]
    [found : bool false]
    (while (and (>= index 0) (not found))
      (let
        [frame : lvf.LspCallFrame
          (lvf.lsp-call-frames-get frames index (lsp-call-frame-fallback))]
        (when
          (and (= frame.kind 0) (= frame.head-state 1))
          (set!
            result
            (Found
              (LspCallContext
                frame.form-start
                frame.head-start
                frame.head-end
                frame.argument-index)))
          (set! found true))
        (-= index 1)))
    result))

(define (lsp-completion-field-head? [head : (& head str)])
  (:cold) : bool
  (or
    (string.eq head "struct-get")
    (string.eq head "struct-set")
    (string.eq head "struct-set!")
    (string.eq head "__tl_struct-get")
    (string.eq head "__tl_struct-set")))

(define (lsp-completion-context-from-scan
  [text : (& text str)]
  [limit : i64]
  [frames : (& frames lvf.LspCallFrames)]
  [has-token : bool]
  [scan-token-start : i64]
  [scan-token-end : i64]
  [scan-last-dot : i64]
  [token-suppressed : bool]
  [cursor-suppressed : bool]
  [token-type : bool]
  [quote-pending : bool])
  (:cold) : LspCompletionContextLookup
  (let
    [frame-count : i64 frames.len]
    [top-index : i64 (- frame-count 1)]
    [top-frame : lvf.LspCallFrame
      (lvf.lsp-call-frames-get frames top-index (lsp-call-frame-fallback))]
    [call-index : i64 top-index]
    [call-frame : lvf.LspCallFrame (lsp-call-frame-fallback)]
    [call-found : bool false]
    [token-start : i64 scan-token-start]
    [written-token-start : i64 scan-token-start]
    [token-end : i64 scan-token-end]
    [last-dot : i64 scan-last-dot]
    [token : String ""]
    [prefix : String ""]
    [receiver : String ""]
    [head : String ""]
    [form-start : i64 -1]
    [head-start : i64 -1]
    [head-end : i64 -1]
    [active-argument : i64 -1]
    [call-head-position : bool false]
    [type-position : bool token-type]
    [suppressed : bool
      (or
        cursor-suppressed
        token-suppressed
        quote-pending
        (and (>= top-index 0) top-frame.literal))]
    (while (and (>= call-index 0) (not call-found))
      (set!
        call-frame
        (lvf.lsp-call-frames-get frames call-index (lsp-call-frame-fallback)))
      (if (= call-frame.kind 0)
        (set! call-found true)
        (-= call-index 1)))
    (if has-token
      (set! token (string.substring text token-start (- token-end token-start)))
      (begin
        (set! token-start limit)
        (set! written-token-start limit)
        (set! token-end limit)
        (set! last-dot -1)))
    (when
      call-found
      (set! form-start call-frame.form-start)
      (set! active-argument call-frame.argument-index)
      (if (= call-frame.head-state 1)
        (begin
          (set! head-start call-frame.head-start)
          (set! head-end call-frame.head-end)
          (set! head (string.substring text head-start (- head-end head-start)))
          (when
            (and
              (= call-index top-index)
              has-token
              (= scan-token-start head-start)
              (= scan-token-end head-end))
            (set! call-head-position true)))
        (when
          (and (= call-frame.head-state 0) (= call-index top-index))
          (set! call-head-position true)
          (set! head-start token-start)
          (set! head-end token-end)
          (set! head (string.copy (& token))))))
    (when
      (and (>= top-index 0) (or top-frame.type-context top-frame.expect-type))
      (set! type-position true))
    ;; `:` introduces a type but is not itself part of the replaceable token.
    (when
      (and type-position (string.eq token ":"))
      (set! type-position true)
      (set! token "")
      (set! token-start limit)
      (set! written-token-start limit)
      (set! token-end limit)
      (set! last-dot -1))
    (if (>= last-dot token-start)
      (begin
        (set!
          receiver
          (string.substring text token-start (- last-dot token-start)))
        (set!
          prefix
          (string.substring text (+ last-dot 1) (- token-end (+ last-dot 1))))
        (set! token-start (+ last-dot 1)))
      (set! prefix (string.copy (& token))))
    (Found
      (LspCompletionContext
        (cond
          [suppressed Suppressed]
          [(string.eq head "import")
            (if (>= active-argument 2)
              ImportAlias
              ImportPathOrItem)]
          [(and (= active-argument 1) (lsp-completion-field-head? head)) Field]
          [type-position Type]
          [(>= last-dot 0) DottedMember]
          [call-head-position CallHead]
          [else Value])
        limit
        token-start
        limit
        written-token-start
        token
        prefix
        receiver
        head
        form-start
        head-start
        head-end
        active-argument))))

;; Scan bytes [0, limit). A cursor immediately before a closer therefore still
;; belongs to that call, while one immediately after it does not.
(define (lsp-cursor-context-at-offset
  [text : (& text str)]
  [limit : i64]
  [include-completion : bool])
  (:cold) : LspCursorContextScan
  (let
    [n : i64 (string.string-length text)]
    (if (or (< limit 0) (> limit n))
      (LspCursorContextScan Missing Missing)
      (let
        [frames : lvf.LspCallFrames (lvf.lsp-call-frames-new)]
        [i : i64 0]
        [has-token : bool false]
        [token-start : i64 limit]
        [token-end : i64 limit]
        [last-dot : i64 -1]
        [token-suppressed : bool false]
        [cursor-suppressed : bool false]
        [token-type : bool false]
        [quote-pending : bool false]
        (while (< i limit)
          (let
            [c : char (string.string-ref text i)]
            (cond
              [(source_text.source-text-space? c)
                (lsp-call-frames-separate-top! (&mut frames))
                (set! i (source_text.source-text-skip-space text i limit))]
              [(= c ';')
                (let
                  [past : i64
                    (lsp-call-clamp
                      (source_text.source-text-skip-line text i limit)
                      limit)]
                  (lsp-call-frames-separate-top! (&mut frames))
                  (when
                    (and
                      (= past limit)
                      (> past i)
                      (!= (string.string-ref text (- past 1)) '\n'))
                    (set! cursor-suppressed true))
                  (set! i past))]
              [(= c '"')
                (let
                  [raw-past : i64
                    (source_text.source-text-skip-string text i limit)]
                  [past : i64 (lsp-call-clamp raw-past limit)]
                  [complete : bool
                    (and
                      (<= raw-past limit)
                      (> raw-past (+ i 1))
                      (= (string.string-ref text (- raw-past 1)) '"'))]
                  (lsp-call-frames-update-top-datum! (&mut frames) complete)
                  (if complete
                    (set! quote-pending false)
                    (set! cursor-suppressed true))
                  (set! i past))]
              [(= c '\'')
                (let
                  [past : i64
                    (lsp-call-clamp
                      (source_text.source-text-skip-char-literal text i limit)
                      limit)]
                  (if (> past (+ i 1))
                    (begin
                      (lsp-call-frames-update-top-datum! (&mut frames) true)
                      (set! quote-pending false)
                      (set! i past))
                    (begin
                      (lsp-call-frames-update-top-datum! (&mut frames) false)
                      (set! quote-pending true)
                      (+= i 1))))]
              [(or (= c '`') (= c ','))
                (lsp-call-frames-update-top-datum! (&mut frames) false)
                (set! quote-pending true)
                (if (and
                  (= c ',')
                  (< (+ i 1) limit)
                  (= (string.string-ref text (+ i 1)) '@'))
                  (+= i 2)
                  (+= i 1))]
              [(or (= c '(') (= c '['))
                (let
                  [top-index : i64 (- frames.len 1)]
                  [parent : lvf.LspCallFrame
                    (lvf.lsp-call-frames-get
                      (& frames)
                      top-index
                      (lsp-call-frame-fallback))]
                  [child-literal : bool
                    (or quote-pending (and (>= top-index 0) parent.literal))]
                  [child-type : bool
                    (and
                      (>= top-index 0)
                      (or parent.type-context parent.expect-type))]
                  (when
                    (and (>= top-index 0) parent.expect-type)
                    (set! parent.expect-type false)
                    (lvf.lsp-call-frames-set! (&mut frames) top-index parent))
                  (lsp-call-frames-update-top-datum! (&mut frames) false)
                  (lvf.lsp-call-frames-push!
                    (&mut frames)
                    (lvf.LspCallFrame
                      (if (= c '(')
                        0
                        1)
                      i
                      -1
                      -1
                      (if (= c '(')
                        0
                        2)
                      0
                      false
                      false
                      child-literal
                      child-type
                      false))
                  (set! quote-pending false)
                  (+= i 1))]
              [(or (= c ')') (= c ']'))
                (let
                  [top-index : i64 (- frames.len 1)]
                  (if (< top-index 0)
                    (+= i 1)
                    (let
                      [frame : lvf.LspCallFrame
                        (lvf.lsp-call-frames-get
                          (& frames)
                          top-index
                          (lsp-call-frame-fallback))]
                      [close-kind : i64
                        (if (= c ')')
                          0
                          1)]
                      (if (= frame.kind close-kind)
                        (begin
                          (lvf.lsp-call-frames-pop! (&mut frames))
                          (lsp-call-frames-complete-top-datum! (&mut frames)))
                        (set! frames.len 0))
                      (set! quote-pending false)
                      (+= i 1))))]
              [else
                (let
                  [start : i64 i]
                  [token-scan : LspCompletionTokenScan
                    (lsp-completion-scan-token text i limit)]
                  [past : i64 token-scan.end]
                  [exact : bool
                    (or
                      (< past limit)
                      (= limit n)
                      (and
                        (< limit n)
                        (lsp-call-token-delimiter?
                          (string.string-ref text limit))))]
                  [top-index : i64 (- frames.len 1)]
                  [frame : lvf.LspCallFrame
                    (lvf.lsp-call-frames-get
                      (& frames)
                      top-index
                      (lsp-call-frame-fallback))]
                  [head-token : bool
                    (and
                      (>= top-index 0)
                      (= frame.kind 0)
                      (= frame.head-state 0))]
                  [in-literal : bool
                    (or quote-pending (and (>= top-index 0) frame.literal))]
                  [in-type : bool
                    (and
                      (>= top-index 0)
                      (or frame.type-context frame.expect-type))]
                  [colon-token : bool
                    (and
                      (not head-token)
                      (= (- past start) 1)
                      (= (string.string-ref text start) ':'))]
                  (when
                    (= past limit)
                    (set! has-token true)
                    (set! token-start start)
                    (set! token-end past)
                    (set! last-dot token-scan.last-dot)
                    (set! token-suppressed in-literal)
                    (set! token-type (or in-type colon-token)))
                  (when
                    (>= top-index 0)
                    (if head-token
                      (when
                        exact
                        (set! frame.head-start start)
                        (set! frame.head-end past)
                        (set! frame.head-state 1))
                      (begin
                        (lsp-call-frame-start-datum! (&mut frame))
                        (when
                          exact
                          (lsp-call-frame-complete-datum! (&mut frame)))
                        (if colon-token
                          (set! frame.expect-type true)
                          (when
                            frame.expect-type
                            (set! frame.expect-type false)))))
                    (lvf.lsp-call-frames-set! (&mut frames) top-index frame))
                  (set! quote-pending false)
                  (set! i past))])))
        (LspCursorContextScan
          (lsp-call-context-from-frames (& frames))
          (if include-completion
            (lsp-completion-context-from-scan
              text
              limit
              (& frames)
              has-token
              token-start
              token-end
              last-dot
              token-suppressed
              cursor-suppressed
              token-type
              quote-pending)
            Missing))))))

(define (lsp-call-context-at-offset [text : String] [limit : i64])
  (:cold) : LspCallContextLookup
  (let
    [scan : LspCursorContextScan
      (lsp-cursor-context-at-offset text limit false)]
    scan.call))

(define (lsp-completion-context-at-offset [text : (& str)] [limit : i64])
  (:cold) : LspCompletionContextLookup
  (let
    [scan : LspCursorContextScan (lsp-cursor-context-at-offset text limit true)]
    scan.completion))

(define (lsp-completion-context-at-position
  [text : (& str)]
  [line0 : i64]
  [char0 : i64])
  (:cold) : LspCompletionContextLookup
  (match (lsp-offset-at-position-checked text line0 char0)
    [(Found offset) (lsp-completion-context-at-offset text offset)]
    [(Missing) Missing]))

;; 1-based negotiated LSP line/column of a byte offset.
(define (lsp-line-col-at-offset [text : (& text str)] [off : i64])
  (:cold) : LspLineCol
  (let
    [position : source_text.SourceTextLineCol
      (source_text.source-text-line-col-at-offset
        text
        off
        (lsp-using-utf16-positions?))]
    (LspLineCol position.line position.col)))

;; 1-based byte-counted line/column of a byte offset.
(define (lsp-byte-line-col-at-offset [text : (& text str)] [off : i64])
  (:cold) : LspLineCol
  (let
    [position : source_text.SourceTextLineCol
      (source_text.source-text-line-col-at-offset text off false)]
    (LspLineCol position.line position.col)))

(define (lsp-line-col-cache-at-offset!
  [cache : (&mut cache LspLineColCache)]
  [text : (& text str)]
  [off : i64])
  (:cold) : LspLineCol
  (if (= off cache.offset)
    (LspLineCol cache.line cache.col)
    (let
      [n : i64 (string.string-length text)]
      [resume : bool (and (>= cache.offset 0) (< cache.offset off))]
      [start : i64
        (if resume
          cache.offset
          0)]
      [line : i64
        (if resume
          cache.line
          1)]
      [col : i64
        (if resume
          cache.col
          1)]
      [i : i64 start]
      (while (and (< i n) (< i off))
        (if (source_text.source-text-line-break-end? text i n)
          (begin
            (+= line 1)
            (set! col 1))
          (+= col (lsp-position-units-for-byte (string.string-ref text i))))
        (+= i 1))
      (set! cache.offset off)
      (set! cache.line line)
      (set! cache.col col)
      (LspLineCol line col))))

(define (lsp-def-keyword? [kw : (& str)])
  (:cold) : bool
  (or
    (string.eq kw "define")
    (string.eq kw "defmacro")
    (string.eq kw "defstruct")
    (string.eq kw "defenum")
    (string.eq kw "defdispatch")
    (string.eq kw "extern")))

;; When `text[i]` opens a top-level definition form, return the byte offset of
;; the defined name (skipping an optional `(` for function/extern forms);
;; otherwise -1.
(define (lsp-def-name-offset-at [text : (& text str)] [i : i64] [n : i64])
  (:cold) : i64
  (let
    [after-open : i64 (source_text.source-text-skip-space text (+ i 1) n)]
    [kw-end : i64 (lsp-scan-ident text after-open n)]
    (if (<= kw-end after-open)
      -1
      (let
        [kw : String (string.substring text after-open (- kw-end after-open))]
        (if (lsp-def-keyword? kw)
          (let
            [after-kw : i64 (source_text.source-text-skip-space text kw-end n)]
            [name-start : i64
              (if (and (< after-kw n) (= (string.string-ref text after-kw) '('))
                (source_text.source-text-skip-space text (+ after-kw 1) n)
                after-kw)]
            (if (< name-start n)
              (if (lsp-ident-char? (string.string-ref text name-start))
                name-start
                -1)
              -1))
          -1)))))

(define (lsp-dotted-import-name-kind
  [name : (& name str)]
  [token-complete : bool])
  (:cold) : LspDottedImportNameKind
  (cond
    [(module_name.compiler-module-name-valid? name) Complete]
    [(not token-complete)
      (let
        [continued : String (cat.str-cat (string.copy name) "x" "")]
        (if (module_name.compiler-module-name-valid? (& continued))
          Prefix
          Invalid))]
    [else Invalid]))

;; An identifier scanner stop at an unsupported byte is not a token boundary.
(define (lsp-dotted-import-token-boundary? [text : (& text str)] [end : i64])
  (:cold) : bool
  (if (= end (string.string-length text))
    true
    (let
      [c : char (string.string-ref text end)]
      (or
        (source_text.source-text-space? c)
        (= c '(')
        (= c ')')
        (= c '[')
        (= c ']')
        (= c '"')
        (= c '\'')
        (= c ';')))))

(define (lsp-resolve-module-import-target
  [path : (& str)]
  [module-name : String]
  [stdlib-roots : (& lsp_svec.Vec)])
  (:cold) : String
  (match (compiler_load.compiler-load-resolve-module-import-with-roots
    path
    (compiler_load.compiler-load-dirname path)
    (& module-name)
    stdlib-roots)
    [(Ok resolved) (compiler_load.compiler-load-normalize-path resolved)]
    [_ module-name]))

(define (lsp-resolve-import-target-at
  [text : (& text str)]
  [path : (& str)]
  [stdlib-roots : lsp_svec.Vec]
  [operand-start : i64])
  (:cold) : LspImportTarget
  (lsp-resolve-import-target-at-ref text path (& stdlib-roots) operand-start))

(define (lsp-resolve-import-target-at-ref
  [text : (& text str)]
  [path : (& str)]
  [stdlib-roots : (& lsp_svec.Vec)]
  [operand-start : i64])
  (:cold) : LspImportTarget
  (let
    [n : i64 (string.string-length text)]
    (if (>= operand-start n)
      Missing
      (let
        [c : char (string.string-ref text operand-start)]
        (cond
          [(= c '"')
            (let
              [str-end : i64
                (source_text.source-text-skip-string text operand-start n)]
              [content-start : i64 (+ operand-start 1)]
              [content-end : i64 (- str-end 1)]
              [spec : String
                (string.substring
                  text
                  content-start
                  (- content-end content-start))]
              [resolved : String
                (compiler_load.compiler-load-normalize-path
                  (compiler_load.compiler-load-resolve-import-with-roots
                    path
                    spec
                    stdlib-roots))]
              (Found resolved content-start content-end))]
          [(lsp-ident-char? c)
            (let
              [module-end : i64 (lsp-scan-ident text operand-start n)]
              [module-name : String
                (string.substring
                  text
                  operand-start
                  (- module-end operand-start))]
              (match (if (lsp-dotted-import-token-boundary? text module-end)
                (lsp-dotted-import-name-kind (& module-name) (< module-end n))
                LspDottedImportNameKind.Invalid)
                [(Complete)
                  (Found
                    (lsp-resolve-module-import-target
                      path
                      module-name
                      stdlib-roots)
                    operand-start
                    module-end)]
                [_ Missing]))]
          [else Missing])))))

;; Collect every import target from the document, skipping strings and comments
;; so embedded source never yields a false import.
(define (lsp-import-target-at-offset
  [text : (& text str)]
  [path : String]
  [stdlib-roots : (& lsp_svec.Vec)]
  [off : i64])
  (:cold) : LspImportTarget
  (let
    [n : i64 (string.string-length text)]
    [i : i64 0]
    [target : LspImportTarget Missing]
    (while (and
      (< i n)
      (match (& target)
        [(Found _ _ _) false]
        [(Missing) true]))
      (let
        [c : char (string.string-ref text i)]
        (cond
          [(= c ';') (set! i (source_text.source-text-skip-line text i n))]
          [(= c '\'')
            (set! i (source_text.source-text-skip-char-literal text i n))]
          [(= c '"') (set! i (source_text.source-text-skip-string text i n))]
          [(= c '(')
            (let
              [kw-start : i64
                (source_text.source-text-skip-space text (+ i 1) n)]
              [kw-end : i64 (lsp-scan-ident text kw-start n)]
              (if (and
                (> kw-end kw-start)
                (string.eq
                  (string.substring text kw-start (- kw-end kw-start))
                  "import"))
                (let
                  [operand-start : i64
                    (source_text.source-text-skip-space text kw-end n)]
                  (match (lsp-resolve-import-target-at-ref
                    text
                    (& path)
                    stdlib-roots
                    operand-start)
                    [(Found resolved start end)
                      (when
                        (and (>= off start) (< off end))
                        (set! target (Found resolved start end)))
                      (set! i end)]
                    [(Missing) (+= i 1)]))
                (+= i 1)))]
          [else (+= i 1)])))
    target))

(define (lsp-json-int-field-default
  [value : (& value json.Json)]
  [key : String]
  [fallback : i64])
  (:cold) : i64
  (match (lsp-json-field-ref value (& key))
    [(Found field)
      (match field
        [(JsonNumber text)
          (match (json.number->i64 text)
            [(OkJsonNumberI64 number) number]
            [(ErrJsonNumberI64 _) fallback])]
        [_ fallback])]
    [(Missing) fallback]))

(define (lsp-definition-location
  [uri : String]
  [line : i64]
  [col : i64]
  [len : i64])
  (:cold) : json.Json
  (lsp-json-obj
    "uri"
    (JsonString uri)
    "range"
    (lsp-json-obj
      "start"
      (lsp-position line col)
      "end"
      (lsp-position line (+ col len)))))

(define (lsp-semantic-span-position
  [span : (& sem.CompilerSemanticSpan)]
  [start : bool])
  (:cold) : json.Json
  (let
    [line : i64
      (if start
        (cast span.source.start-line : i64)
        (cast span.source.end-line : i64))]
    [byte-col : i64
      (if start
        (cast span.source.start-col : i64)
        (cast span.source.end-col : i64))]
    [utf16-col : i64
      (if start
        span.utf16-start-col
        span.utf16-end-col)]
    (lsp-position
      line
      (if lsp-position-encoding-utf8
        byte-col
        utf16-col))))

(define (lsp-semantic-definition-location [record : sem.CompilerSemanticRecord])
  (:cold) : json.Json
  (let
    [span : sem.CompilerSemanticSpan record.span]
    (lsp-json-obj
      "uri"
      (JsonString (lsp-resolved-path-to-file-uri span.path))
      "range"
      (lsp-json-obj
        "start"
        (lsp-semantic-span-position (& span) true)
        "end"
        (lsp-semantic-span-position (& span) false)))))

(define (lsp-definition-respond
  [id : json.Json]
  [uri : String]
  [position : json.Json]
  [docs : (& docs lsp_document_vec.Vec)]
  [stdlib-roots : (& lsp_svec.Vec)])
  (:cold) : unit
  (let
    [doc-index : i64 (lsp-documents-find-index docs uri)]
    (if (< doc-index 0)
      (lsp-write-response id JsonNull)
      (let
        [view : (& docs (Slice lvf.LspDocument)) (lsp_document_vec.view docs)]
        [doc : (& docs lvf.LspDocument) (& (array-ref view doc-index))]
        [path : String (string.copy (& doc.path))]
        [text : String (string.copy (& doc.text))]
        [line0 : i64 (lsp-json-int-field-default position "line" 0)]
        [char0 : i64 (lsp-json-int-field-default position "character" 0)]
        [off : i64 (lsp-offset-at-position text line0 char0)]
        [import-target : LspImportTarget
          (lsp-import-target-at-offset text path stdlib-roots off)]
        (match import-target
          [(Found resolved _ _)
            (lsp-write-response
              id
              (lsp-definition-location
                (lsp-resolved-path-to-file-uri resolved)
                1
                1
                1))]
          [(Missing)
            (match (lsp-document-semantic-symbol-query doc off)
              [(Found _ definition)
                (lsp-write-response
                  id
                  (lsp-semantic-definition-location definition))]
              [(Missing) (lsp-write-response id JsonNull)])])))))

(define (lsp-handle-definition
  [id : json.Json]
  [params : json.Json]
  [docs : (& docs lsp_document_vec.Vec)]
  [stdlib-roots : (& lsp_svec.Vec)])
  (:cold) : unit
  (match (json.object-get-value-owned-ref (& params) "textDocument")
    [(JsonFound document)
      (match (lsp-json-string-field document "uri")
        [(Ok uri)
          (match (json.object-get params "position")
            [(JsonFound position)
              (lsp-definition-respond id uri position docs stdlib-roots)]
            [(JsonMissing) (lsp-write-response id JsonNull)])]
        [(Missing) (lsp-write-response id JsonNull)])]
    [(JsonMissing) (lsp-write-response id JsonNull)]))

;; --------------------------------------------------------------------------
;; Signature help (textDocument/signatureHelp).
;;
;; The lexical scanner identifies the innermost call and its direct argument.
;; Resolution remains identity-first: the exact call-head span must be a use in
;; the current document-owned semantic snapshot, and its definition must carry
;; a callable rendered type. No spelling-based fallback is permitted.
;; --------------------------------------------------------------------------
(define (lsp-signature-space? [c : char])
  (:cold) : bool
  (or (= c ' ') (= c '\t') (= c '\n') (= c '\r')))

;; Split `(-> parameter ... result)` at balanced top-level boundaries. A valid
;; zero-parameter signature has one component (the result); an empty vector is
;; therefore an unambiguous malformed/non-callable result.
(define (lsp-signature-type-components [type-text : (& str)])
  (:cold) : lsp_svec.Vec
  (let
    [parts : lsp_svec.Vec (lsp_svec.new)]
    [n : i64 (string.string-length type-text)]
    [limit : i64 (- n 1)]
    [i : i64 3]
    [valid : bool
      (and
        (>= n 6)
        (= (string.string-ref type-text 0) '(')
        (= (string.string-ref type-text 1) '-')
        (= (string.string-ref type-text 2) '>')
        (lsp-signature-space? (string.string-ref type-text 3))
        (= (string.string-ref type-text limit) ')'))]
    (while (and valid (< i limit))
      (while (and
        (< i limit)
        (lsp-signature-space? (string.string-ref type-text i)))
        (+= i 1))
      (when
        (< i limit)
        (let
          [start : i64 i]
          [depth : i64 0]
          [done : bool false]
          (while (and valid (< i limit) (not done))
            (let
              [c : char (string.string-ref type-text i)]
              (cond
                [(= c '(')
                  (+= depth 1)
                  (+= i 1)]
                [(= c ')')
                  (if (= depth 0)
                    (set! valid false)
                    (begin
                      (-= depth 1)
                      (+= i 1)))]
                [(and (= depth 0) (lsp-signature-space? c)) (set! done true)]
                [else (+= i 1)])))
          (if (or (not valid) (!= depth 0) (= i start))
            (set! valid false)
            (lsp_svec.push-ref!
              (&mut parts)
              (string.substring type-text start (- i start)))))))
    (if (and valid (> (lsp_svec.len (& parts)) 0))
      parts
      (lsp_svec.new))))

(define (lsp-signature-record-use? [record : sem.CompilerSemanticRecord])
  (:cold) : bool
  (match record.role
    [(Use) true]
    [_ false]))

(define (lsp-signature-callable-kind? [kind : sem.CompilerSemanticSymbolKind])
  (:cold) : bool
  (match kind
    [(or (Value) (Function) (Macro) (ExternValue) (ExternFunction) (Parameter)
         (Local))
      true]
    [_ false]))

(define (lsp-signature-named-parameter-owner?
  [record : (& record sem.CompilerSemanticRecord)])
  (:cold) : bool
  (and
    (= record.symbol.local-ordinal -1)
    (match record.kind
      [(or (Function) (Macro) (ExternFunction)) true]
      [_ false])))

;; Return names only when the semantic index proves a complete ordered
;; association: same owning declaration identity/path, dense parameter ordinal,
;; and the same rendered type as the callable signature. Otherwise the caller
;; uses type-only labels for every parameter rather than mixing confidence.
(define (lsp-signature-parameter-names
  [index : (& index sem.CompilerSemanticSourceIndex)]
  [definition : (& definition sem.CompilerSemanticRecord)]
  [components : (& components lsp_svec.Vec)])
  (:cold) : lsp_svec.Vec
  (let
    [names : lsp_svec.Vec (lsp_svec.new)]
    [parameter-count : i64 (- (lsp_svec.len components) 1)]
    [record-index : i64 0]
    [found : i64 0]
    [valid : bool (lsp-signature-named-parameter-owner? definition)]
    [owner : sem.CompilerSemanticSymbolId definition.symbol]
    [definition-span : sem.CompilerSemanticSpan definition.span]
    (while (and
      valid
      (< found parameter-count)
      (< record-index (sem.compiler-semantic-source-index-len index)))
      (let
        [record : sem.CompilerSemanticRecord
          (sem.compiler-semantic-source-index-get index record-index)]
        [symbol : sem.CompilerSemanticSymbolId record.symbol]
        [span : sem.CompilerSemanticSpan record.span]
        (when
          (and
            (match record.role
              [(Definition) true]
              [_ false])
            (match record.kind
              [(Parameter) true]
              [_ false])
            record.editable
            (= symbol.module-id owner.module-id)
            (= symbol.declaration-ordinal owner.declaration-ordinal)
            (= symbol.local-ordinal found)
            (string.eq span.path definition-span.path)
            (> span.start-byte definition-span.end-byte))
          (if (string.eq
            record.resolved-type
            (lsp_svec.get components found ""))
            (begin
              (lsp_svec.push-ref! (&mut names) record.display-name)
              (+= found 1))
            (set! valid false)))
        (+= record-index 1)))
    (if (and valid (= found parameter-count))
      names
      (lsp_svec.new))))

(define (lsp-signature-parameter-labels
  [components : (& components lsp_svec.Vec)]
  [names : (& names lsp_svec.Vec)])
  (:cold) : lsp_svec.Vec
  (let
    [labels : lsp_svec.Vec (lsp_svec.new)]
    [parameter-count : i64 (- (lsp_svec.len components) 1)]
    [named : bool (= (lsp_svec.len names) parameter-count)]
    (for [index (iterator.range 0 parameter-count)]
      (let
        [type-label : String (lsp_svec.get components index "")]
        (lsp_svec.push-ref!
          (&mut labels)
          (if named
            (cat.str-cat "[" (lsp_svec.get names index "") " : " type-label "]")
            type-label))))
    labels))

(define (lsp-signature-label
  [call-name : (& str)]
  [parameter-labels : (& parameter-labels lsp_svec.Vec)]
  [result-label : String])
  (:cold) : String
  (let
    [label : String (string.concat3-borrowed "(" call-name "")]
    (for [index (iterator.range 0 (lsp_svec.len parameter-labels))]
      (set!
        label
        (string.concat3-borrowed
          label
          " "
          (lsp_svec.get parameter-labels index ""))))
    (string.concat3-borrowed label ") : " result-label)))

;; Parameter label offsets are always UTF-16 code units by the LSP 3.17
;; SignatureInformation contract, regardless of negotiated document positions.
(define (lsp-signature-utf16-length [text : String])
  (:cold) : i64
  (-
    (sem.compiler-semantic-source-utf16-col-at-offset
      (string.copy (& text))
      (string.string-length text))
    1))

(define (lsp-signature-parameter-information-list
  [labels : (& labels lsp_svec.Vec)]
  [index : i64]
  [prior-end : i64])
  (:cold) : json.JsonSeq
  (if (>= index (lsp_svec.len labels))
    (json.list-empty)
    (let
      [label : String (lsp_svec.get labels index "")]
      [start : i64 (+ prior-end 1)]
      [end : i64 (+ start (lsp-signature-utf16-length label))]
      (lsp-json-list-cons
        (lsp-json-obj
          "label"
          (lsp-json-array
            (lsp-json-list-cons
              (lsp-json-number start)
              (lsp-json-list-cons (lsp-json-number end) (json.list-empty)))))
        (lsp-signature-parameter-information-list labels (+ index 1) end)))))

(define (lsp-signature-information
  [call-name : String]
  [definition : sem.CompilerSemanticRecord]
  [parameter-labels : (& parameter-labels lsp_svec.Vec)]
  [result-label : String])
  (:cold) : json.Json
  (let
    [label : String
      (lsp-signature-label call-name parameter-labels result-label)]
    [parameters : json.Json
      (lsp-json-array
        (lsp-signature-parameter-information-list
          parameter-labels
          0
          (lsp-signature-utf16-length
            (string.concat3-borrowed "(" call-name ""))))]
    (lsp-json-object
      (lsp-json-member
        "label"
        (JsonString label)
        (if (string.eq definition.documentation "")
          (lsp-json-member "parameters" parameters (json.member-list-empty))
          (lsp-json-member
            "documentation"
            (JsonString definition.documentation)
            (lsp-json-member "parameters" parameters (json.member-list-empty))))))))

(define (lsp-signature-help-result
  [index : (& index sem.CompilerSemanticSourceIndex)]
  [text : String]
  [context : LspCallContext]
  [definition : sem.CompilerSemanticRecord]
  [components : (& components lsp_svec.Vec)])
  (:cold) : json.Json
  (let
    [parameter-count : i64 (- (lsp_svec.len components) 1)]
    [call-name : String
      (string.substring
        text
        context.head-start
        (- context.head-end context.head-start))]
    [names : lsp_svec.Vec
      (lsp-signature-parameter-names index definition components)]
    [labels : lsp_svec.Vec
      (lsp-signature-parameter-labels components (& names))]
    [result-label : String (lsp_svec.get components parameter-count "")]
    [signature : json.Json
      (lsp-signature-information call-name definition (& labels) result-label)]
    [active-valid : bool
      (and
        (> parameter-count 0)
        (>= context.active-argument 0)
        (< context.active-argument parameter-count))]
    (lsp-json-object
      (lsp-json-member
        "signatures"
        (lsp-json-array (lsp-json-list-cons signature (json.list-empty)))
        (lsp-json-member
          "activeSignature"
          (lsp-json-number 0)
          (if active-valid
            (lsp-json-member
              "activeParameter"
              (lsp-json-number context.active-argument)
              (json.member-list-empty))
            (json.member-list-empty)))))))

(define (lsp-signature-help-at
  [doc : (& doc lvf.LspDocument)]
  [line0 : i64]
  [char0 : i64])
  (:cold) : json.Json
  (match (lsp-offset-at-position-checked
    (& (string.copy (& doc.text)))
    line0
    char0)
    [(Missing) JsonNull]
    [(Found offset)
      (match (lsp-call-context-at-offset (string.copy (& doc.text)) offset)
        [(Missing) JsonNull]
        [(Found context)
          (match (lsp-document-semantic-symbol-query doc context.head-start)
            [(Missing) JsonNull]
            [(Found cursor definition)
              (let
                [cursor-start : i64 cursor.span.start-byte]
                [cursor-end : i64 cursor.span.end-byte]
                [components : lsp_svec.Vec
                  (lsp-signature-type-components definition.resolved-type)]
                (if (and
                  (lsp-signature-record-use? cursor)
                  (lsp-signature-callable-kind? definition.kind)
                  (= cursor-start context.head-start)
                  (= cursor-end context.head-end)
                  (> (lsp_svec.len (& components)) 0))
                  (lsp-signature-help-result
                    (& doc.semantic.index)
                    (string.copy (& doc.text))
                    context
                    definition
                    (& components))
                  JsonNull))])])]))

(define (lsp-signature-help-uri-result
  [params : json.Json]
  [docs : (& docs lsp_document_vec.Vec)]
  [uri : String])
  (:cold) : json.Json
  (let
    [doc-index : i64 (lsp-documents-find-index docs uri)]
    (if (< doc-index 0)
      JsonNull
      (match (json.object-get params "position")
        [(JsonMissing) JsonNull]
        [(JsonFound position)
          (let
            [view : (& docs (Slice lvf.LspDocument))
              (lsp_document_vec.view docs)]
            [doc : (& docs lvf.LspDocument) (& (array-ref view doc-index))]
            [line0 : i64 (lsp-json-int-field-default position "line" -1)]
            [char0 : i64 (lsp-json-int-field-default position "character" -1)]
            (lsp-signature-help-at doc line0 char0))]))))

(define (lsp-signature-help-document-result
  [params : json.Json]
  [docs : (& docs lsp_document_vec.Vec)])
  (:cold) : json.Json
  (match (json.object-get-value-owned-ref (& params) "textDocument")
    [(JsonMissing) JsonNull]
    [(JsonFound text-document)
      (match (lsp-json-string-field text-document "uri")
        [(Missing) JsonNull]
        [(Ok uri) (lsp-signature-help-uri-result params docs uri)])]))

(define (lsp-signature-help-respond
  [id : json.Json]
  [params : json.Json]
  [docs : (& docs lsp_document_vec.Vec)])
  (:cold) : unit
  (lsp-write-response id (lsp-signature-help-document-result params docs)))

;; --------------------------------------------------------------------------
;; Completion (textDocument/completion).
;;
;; Offers the language's special forms, builtins, and primitive types, plus
;; semantic and workspace declarations. Candidates must match the typed prefix
;; and only the best-ranked rows are returned (`lsp-completion-results-insert!`).
;; --------------------------------------------------------------------------
(define (lsp-completion-keywords)
  (:cold) : String
  "define lambda let if begin while set! return match foreach cond when unless and or with-arena with-escape with-scratch try unsafe quote quasiquote unquote ann init cast type defstruct defenum defmacro defdispatch import export extern module comptime include-str include-bin test spmd-reduce spmd-scan spmd-broadcast spmd-shuffle program-index program-count")

(define (lsp-completion-builtins)
  (:cold) : String
  "c-fn-check ptr-null ptr-read ptr-write! ptr-offset ptr-cast ptr->int int->ptr ptr-null? ptr-addr-of array-ref tuple-ref deref string-data string-from-bytes program-argc program-argv program-envp cpuid-eax cpuid-ebx cpuid-ecx cpuid-edx xgetbv syscall box array tuple slice fields")

(define (lsp-completion-types)
  (:cold) : String
  "i64 i32 i16 i8 u64 u32 u16 u8 f64 f32 bool char String str unit never Array Tuple CFunc Box Ptr MutPtr")

(define (lsp-split-spaces [s : String])
  (:cold) : lsp_svec.Vec
  (let
    [n : i64 (string.string-length s)]
    [start : i64 0]
    [acc : lsp_svec.Vec (lsp_svec.new)]
    (for [i (iterator.range 0 n)]
      (when
        (= (string.string-ref s i) ' ')
        (when
          (> i start)
          (lsp_svec.push-ref! (&mut acc) (string.substring s start (- i start))))
        (set! start (+ i 1))))
    (when
      (> n start)
      (lsp_svec.push-ref! (&mut acc) (string.substring s start (- n start))))
    acc))

(define lsp-completion-result-limit : i64
  256)

(define (lsp-completion-candidate-fallback)
  (:cold) : LspCompletionCandidate
  (LspCompletionCandidate 2 9 9 1 "" "" "" "" "" 0 0 "" ""))

(define (lsp-completion-results-new)
  (:cold) : LspCompletionResults
  (LspCompletionResults
    (__tl_make-array LspCompletionCandidate lsp-completion-result-limit)
    0
    false))

(define (lsp-completion-results-get
  [results : (& results LspCompletionResults)]
  [index : i64])
  (:cold) : LspCompletionCandidate
  (if (and (>= index 0) (< index results.len))
    (owned_view.compiler-owned-element-view (& results.slots) index)
    (lsp-completion-candidate-fallback)))

(define (lsp-completion-match-rank [label : (& label str)] [prefix : (& str)])
  (:cold) : i64
  (cond
    [(string.eq label prefix) 0]
    [(or
        (= (string.string-length prefix) 0)
        (string.is-string-prefix-at label prefix 0))
      1]
    [else -1]))

(define (lsp-completion-candidate-less?
  [left : (& LspCompletionCandidate)]
  [right : (& LspCompletionCandidate)])
  (:cold) : bool
  (cond
    [(< left.match-rank right.match-rank) true]
    [(> left.match-rank right.match-rank) false]
    [(< left.source-rank right.source-rank) true]
    [(> left.source-rank right.source-rank) false]
    [(not (string.eq left.label right.label))
      (stdlib.sort.string-less-borrowed? (& left.label) (& right.label))]
    [(< left.namespace-rank right.namespace-rank) true]
    [(> left.namespace-rank right.namespace-rank) false]
    [(< left.kind right.kind) true]
    [(> left.kind right.kind) false]
    [(not (string.eq left.module right.module))
      (stdlib.sort.string-less-borrowed? (& left.module) (& right.module))]
    [(not (string.eq left.path right.path))
      (stdlib.sort.string-less-borrowed? (& left.path) (& right.path))]
    [(< left.line right.line) true]
    [(> left.line right.line) false]
    [(< left.col right.col) true]
    [(> left.col right.col) false]
    [else
      (stdlib.sort.string-less-borrowed?
        (& left.stable-key)
        (& right.stable-key))]))

(define (lsp-completion-results-contain-key?
  [results : (& results LspCompletionResults)]
  [stable-key : (& str)])
  (:cold) : bool
  (let
    [index : i64 0]
    [found : bool false]
    (while (and (< index results.len) (not found))
      (when
        (string.eq
          (lsp-completion-results-get results index).stable-key
          stable-key)
        (set! found true))
      (+= index 1))
    found))

;; Insert into the sorted live prefix, retaining the best 256 unique semantic
;; identities.  Seeing any further match marks the CompletionList incomplete,
;; even when that match ranks below every retained row.
(define (lsp-completion-results-insert!
  [results : (&mut results LspCompletionResults)]
  [candidate : LspCompletionCandidate])
  (:cold) : unit
  (unless
    (lsp-completion-results-contain-key? results candidate.stable-key)
    (let
      [len : i64 results.len]
      [position : i64 0]
      (while (and
        (< position len)
        (not
          (lsp-completion-candidate-less?
            (& candidate)
            (& (array-ref results.slots position)))))
        (+= position 1))
      (if (>= position lsp-completion-result-limit)
        (set! results.incomplete true)
        (let
          [write : i64
            (if (< len lsp-completion-result-limit)
              len
              (- lsp-completion-result-limit 1))]
          ;; Rotate the candidate in: each later row moves up one slot and the
          ;; row pushed past `write` (an unused slot or the evicted last row)
          ;; is dropped.
          [carry : LspCompletionCandidate candidate]
          [cursor : i64 position]
          (while (<= cursor write)
            (set! carry (replace! (array-ref results.slots cursor) carry))
            (+= cursor 1))
          (if (< len lsp-completion-result-limit)
            (set! results.len (+ len 1))
            (set! results.incomplete true)))))))

(define (lsp-completion-symbol-kind
  [kind : (& kind sem.CompilerSemanticSymbolKind)])
  (:cold) : i64
  (match (deref kind)
    [(or (Function) (ExternFunction) (Macro)) 3]
    [(Field) 5]
    [(or (Value) (ExternValue) (Parameter) (Local)) 6]
    [(Module) 9]
    [(Enum) 13]
    [(EnumMember) 20]
    [(Struct) 22]))

(define (lsp-completion-namespace-rank
  [namespace : (& namespace sem.CompilerSemanticBindingNamespace)])
  (:cold) : i64
  (match (deref namespace)
    [(Value) 0]
    [(Type) 1]
    [(Macro) 2]))

(define (lsp-completion-kind-name
  [kind : (& kind sem.CompilerSemanticSymbolKind)])
  (:cold) : String
  (match (deref kind)
    [(Value) "value"]
    [(Function) "function"]
    [(Macro) "macro"]
    [(ExternValue) "extern value"]
    [(ExternFunction) "extern function"]
    [(Struct) "struct"]
    [(Enum) "enum"]
    [(Module) "module"]
    [(Field) "field"]
    [(EnumMember) "enum member"]
    [(Parameter) "parameter"]
    [_ "local"]))

(define (lsp-completion-semantic-stable-key
  [binding : (& binding sem.CompilerSemanticVisibleBinding)])
  (:cold) : String
  (string.concat3-borrowed
    (string.concat3-borrowed
      "semantic:"
      (string.int->string binding.symbol.module-id)
      ":")
    (string.concat3-borrowed
      (string.int->string binding.symbol.declaration-ordinal)
      ":"
      (string.int->string binding.symbol.local-ordinal))
    (string.concat3-borrowed
      ":"
      (string.int->string (lsp-completion-namespace-rank (& binding.namespace)))
      "")))

(define (lsp-completion-source-rank
  [kind : sem.CompilerSemanticSymbolKind]
  [definition-path : (& definition-path str)]
  [current-path : String])
  (:cold) : i64
  (match kind
    [(or (Parameter) (Local)) 0]
    [_
      (if (string.eq definition-path current-path)
        1
        2)]))

(define (lsp-completion-add-visible!
  [results : (&mut results LspCompletionResults)]
  [binding : sem.CompilerSemanticVisibleBinding]
  [prefix : String]
  [current-path : String])
  (:cold) : unit
  (let
    [rank : i64 (lsp-completion-match-rank binding.display-name prefix)]
    (unless
      (or (< rank 0) (not binding.editable))
      (let
        [detail : String
          (if (= (string.string-length binding.resolved-type) 0)
            (lsp-completion-kind-name (& binding.kind))
            (string.copy (& binding.resolved-type)))]
        (lsp-completion-results-insert!
          results
          (LspCompletionCandidate
            rank
            (lsp-completion-source-rank
              binding.kind
              binding.definition-span.path
              current-path)
            (lsp-completion-namespace-rank (& binding.namespace))
            (lsp-completion-symbol-kind (& binding.kind))
            (string.copy (& binding.display-name))
            (string.copy (& detail))
            (string.copy (& binding.documentation))
            ""
            (string.copy (& binding.definition-span.path))
            (cast binding.definition-span.source.start-line : i64)
            (cast binding.definition-span.source.start-col : i64)
            (lsp-completion-semantic-stable-key (& binding))
            (string.copy (& binding.display-name))))))))

(define (lsp-completion-collect-visible!
  [results : (&mut results LspCompletionResults)]
  [doc : (& doc lvf.LspDocument)]
  [context : (& context LspCompletionContext)]
  [namespace-mask : i64])
  (:cold) : unit
  (match (sem.compiler-semantic-source-index-query
    (& doc.semantic.index)
    (string.copy (& doc.path))
    context.cursor-byte)
    [(None) unit]
    [(Some query)
      (let
        [cursor : sem.CompilerSemanticVisibleBindingCursor
          (sem.compiler-semantic-visible-binding-cursor
            (& doc.semantic.index)
            query
            namespace-mask)]
        [done : bool false]
        (while (not done)
          (match (sem.compiler-semantic-visible-binding-cursor-step
            (& doc.semantic.index)
            cursor)
            [(Some binding next)
              (lsp-completion-add-visible!
                results
                binding
                (string.copy (& context.prefix))
                (string.copy (& doc.path)))
              (set! cursor next)]
            [(Done) (set! done true)])))]))

(define (lsp-completion-add-language-labels!
  [results : (&mut results LspCompletionResults)]
  [labels : String]
  [prefix : String]
  [kind : i64]
  [source-rank : i64]
  [identity-prefix : String]
  [detail : String])
  (:cold) : unit
  (let
    [split : lsp_svec.Vec (lsp-split-spaces labels)]
    (for [index (iterator.range 0 (lsp_svec.len (& split)))]
      (let
        [label : String (lsp_svec.get (& split) index "")]
        [rank : i64 (lsp-completion-match-rank label prefix)]
        (when
          (>= rank 0)
          (lsp-completion-results-insert!
            results
            (LspCompletionCandidate
              rank
              source-rank
              8
              kind
              (string.copy (& label))
              (string.copy (& detail))
              ""
              ""
              ""
              0
              0
              (string.concat3-borrowed identity-prefix ":" label)
              (string.copy (& label)))))))))

(define (lsp-completion-record-definition?
  [record : (& record sem.CompilerSemanticRecord)])
  (:cold) : bool
  (match record.role
    [(Definition) true]
    [_ false]))

(define (lsp-completion-record-kind-allowed?
  [kind : sem.CompilerSemanticSymbolKind]
  [type-context : bool]
  [member-context : bool])
  (:cold) : bool
  (if member-context
    (if type-context
      false
      (or
        (match kind
          [(Field) true]
          [_ false])
        (match kind
          [(EnumMember) true]
          [_ false])))
    (if type-context
      (or
        (match kind
          [(Struct) true]
          [_ false])
        (match kind
          [(Enum) true]
          [_ false]))
      (or
        (match kind
          [(Value) true]
          [_ false])
        (match kind
          [(Function) true]
          [_ false])
        (match kind
          [(ExternValue) true]
          [_ false])
        (match kind
          [(ExternFunction) true]
          [_ false])
        (match kind
          [(Macro) true]
          [_ false])
        (match kind
          [(Struct) true]
          [_ false])
        (match kind
          [(EnumMember) true]
          [_ false])))))

(define (lsp-completion-record-stable-key
  [record : (& record sem.CompilerSemanticRecord)])
  (:cold) : String
  (string.concat3-borrowed
    (string.concat3-borrowed
      "record:"
      (string.int->string record.symbol.module-id)
      ":")
    (string.concat3-borrowed
      (string.int->string record.symbol.declaration-ordinal)
      ":"
      (string.int->string record.symbol.local-ordinal))
    (string.concat3-borrowed
      ":"
      (string.int->string (lsp-completion-symbol-kind (& record.kind)))
      "")))

(define (lsp-completion-add-record!
  [results : (&mut results LspCompletionResults)]
  [record : sem.CompilerSemanticRecord]
  [prefix : (& str)]
  [source-rank : i64]
  [module : (& module str)])
  (:cold) : unit
  (let
    [rank : i64 (lsp-completion-match-rank record.display-name prefix)]
    (unless
      (or (< rank 0) (not record.editable))
      (lsp-completion-results-insert!
        results
        (LspCompletionCandidate
          rank
          source-rank
          3
          (lsp-completion-symbol-kind (& record.kind))
          (string.copy (& record.display-name))
          (if (= (string.string-length record.resolved-type) 0)
            (lsp-completion-kind-name (& record.kind))
            (string.copy (& record.resolved-type)))
          (string.copy (& record.documentation))
          (string.copy module)
          (string.copy (& record.span.path))
          (cast record.span.source.start-line : i64)
          (cast record.span.source.start-col : i64)
          (lsp-completion-record-stable-key (& record))
          (string.copy (& record.display-name)))))))

(define (lsp-completion-workspace-item-kind [symbol-kind : i64])
  (:cold) : i64
  (cond
    [(= symbol-kind 12) 3]
    [(= symbol-kind 23) 22]
    [(= symbol-kind 10) 13]
    [else 6]))

(define (lsp-completion-add-workspace-decl!
  [results : (&mut results LspCompletionResults)]
  [source : (& source lvf.LspWorkspaceSource)]
  [decl : (& lvf.LspDeclEntry)]
  [prefix : (& str)]
  [source-rank : i64])
  (:cold) : unit
  (let
    [rank : i64 (lsp-completion-match-rank decl.name prefix)]
    (unless
      (< rank 0)
      (lsp-completion-results-insert!
        results
        (LspCompletionCandidate
          rank
          source-rank
          4
          (lsp-completion-workspace-item-kind decl.symbol-kind)
          (string.copy (& decl.name))
          (string.concat3-borrowed
            decl.kind
            " from "
            (string.copy (& source.module)))
          ""
          (string.copy (& source.module))
          (string.copy (& source.path))
          decl.name-line
          decl.name-col
          (cat.str-cat
            "workspace:"
            (string.copy (& source.path))
            ":"
            (string.int->string decl.name-line)
            ":"
            (string.int->string decl.name-col)
            (string.concat3-borrowed ":" decl.kind ""))
          (string.copy (& decl.name)))))))

(define (lsp-completion-first-module-segment [text : String])
  (:cold) : String
  (let
    [index : i64 0]
    [n : i64 (string.string-length text)]
    (while (and (< index n) (!= (string.string-ref text index) '.'))
      (+= index 1))
    (string.substring text 0 index)))

;; Return the next bare module component after `receiver`, or empty when the
;; indexed module is outside that subtree.
(define (lsp-completion-module-next-segment
  [module : String]
  [receiver : String])
  (:cold) : String
  (if (= (string.string-length receiver) 0)
    (lsp-completion-first-module-segment module)
    (let
      [prefix : String (string.concat3-borrowed receiver "." "")]
      (if (not (string.is-string-prefix-at (& module) (& prefix) 0))
        ""
        (lsp-completion-first-module-segment
          (string.substring
            module
            (string.string-length prefix)
            (- (string.string-length module) (string.string-length prefix))))))))

(define (lsp-completion-collect-import!
  [results : (&mut results LspCompletionResults)]
  [workspace : (& workspace lvf.LspWorkspaceIndex)]
  [context : (& context LspCompletionContext)])
  (:cold) : unit
  (let
    [sources : lvf.LspWorkspaceSources workspace.sources]
    (for [source-index
      (iterator.range 0 (lsp-workspace-sources-len (& sources)))]
      (let
        [source : lvf.LspWorkspaceSource
          (lsp-workspace-sources-get (& sources) source-index)]
        [segment : String
          (lsp-completion-module-next-segment
            (string.copy (& source.module))
            (string.copy (& context.receiver)))]
        (when
          (> (string.string-length segment) 0)
          (let
            [rank : i64
              (lsp-completion-match-rank
                segment
                (string.copy (& context.prefix)))]
            (when
              (>= rank 0)
              (lsp-completion-results-insert!
                results
                (LspCompletionCandidate
                  rank
                  4
                  4
                  9
                  (string.copy (& segment))
                  (string.concat3-borrowed "module " source.module "")
                  ""
                  (string.copy (& source.module))
                  (string.copy (& source.path))
                  0
                  0
                  (cat.str-cat
                    "module-segment:"
                    (string.copy (& context.receiver))
                    ":"
                    (string.copy (& segment))
                    "")
                  segment)))))
        (when
          (string.eq source.module (string.copy (& context.receiver)))
          (let
            [decls (& source.decls)]
            (for [decl-index (iterator.range 0 (lsp_decl_vec.len decls))]
              (lsp-completion-add-workspace-decl!
                results
                (& source)
                (lvf.lsp-decl-vec-ref decls decl-index)
                (string.copy (& context.prefix))
                4))))))))

(define (lsp-completion-record-is-value-receiver?
  [record : (& record sem.CompilerSemanticRecord)])
  (:cold) : bool
  (or
    (match record.kind
      [(Value) true]
      [_ false])
    (match record.kind
      [(Local) true]
      [_ false])
    (match record.kind
      [(Parameter) true]
      [_ false])
    (match record.kind
      [(Field) true]
      [_ false])))

(define (lsp-completion-rendered-type-tail [type-text : String])
  (:cold) : String
  ;; `tc-type-render` emits wrapper types as S-expressions. Find their final
  ;; top-level component so reference and region wrappers can be peeled without
  ;; confusing a lifetime argument with the nominal referent.
  (let
    [end : i64 (- (string.string-length type-text) 1)]
    [start : i64 -1]
    [depth : i64 0]
    (while (and
      (> end 0)
      (source_text.source-text-space? (string.string-ref type-text (- end 1))))
      (-= end 1))
    (if (and (> end 0) (= (string.string-ref type-text (- end 1)) ')'))
      (let
        [cursor : i64 (- end 1)]
        (set! depth 1)
        (-= cursor 1)
        (while (and (>= cursor 0) (> depth 0))
          (cond
            [(= (string.string-ref type-text cursor) ')') (+= depth 1)]
            [(= (string.string-ref type-text cursor) '(') (-= depth 1)]
            [else unit])
          (when (= depth 0) (set! start cursor))
          (-= cursor 1)))
      (let
        [cursor : i64 (- end 1)]
        (while (and
          (> cursor 0)
          (not
            (source_text.source-text-space?
              (string.string-ref type-text (- cursor 1))))
          (!= (string.string-ref type-text (- cursor 1)) '('))
          (-= cursor 1))
        (set! start cursor)))
    (if (and (>= start 0) (> end start))
      (string.substring type-text start (- end start))
      "")))

(define (lsp-completion-rendered-type-owner-name [type-text : String])
  (:cold) : String
  ;; A field receiver can be a nominal value, a lifetime-instantiated nominal,
  ;; or a shared/mutable reference (possibly carrying an outer Region tag).
  ;; Extract only that nominal head. A raw substring match is not semantic:
  ;; e.g. type `app.main/AB` must not resolve to an earlier struct named `A`.
  (let
    [n : i64 (string.string-length type-text)]
    (if (= n 0)
      ""
      (if (!= (string.string-ref type-text 0) '(')
        (string.copy (& type-text))
        (let
          [head-end : i64 1]
          (while (and
            (< head-end n)
            (not
              (source_text.source-text-space?
                (string.string-ref type-text head-end)))
            (!= (string.string-ref type-text head-end) ')'))
            (+= head-end 1))
          (let
            [head : String (string.substring type-text 1 (- head-end 1))]
            (if (or
              (string.eq head "&")
              (string.eq head "&mut")
              (string.eq head "Region"))
              (lsp-completion-rendered-type-owner-name
                (lsp-completion-rendered-type-tail type-text))
              head)))))))

(define (lsp-completion-record-owns-rendered-type?
  [index : (& index sem.CompilerSemanticSourceIndex)]
  [record : (& record sem.CompilerSemanticRecord)]
  [owner-name : (& owner-name str)])
  (:cold) : bool
  (when (string.eq owner-name record.display-name) (return true))
  ;; Module IDs are local to the analysis that produced this index.
  (let
    [owner : i64
      (sem.compiler-semantic-module-index-find
        (& index.modules)
        index.module-len
        record.symbol.module-id)]
    (when (< owner 0) (return false))
    (let
      [module : (& index str) (& (array-ref index.modules owner).name)]
      [module-len : i64 (string.string-length module)]
      [display-len : i64 (string.string-length record.display-name)]
      (and
        (> module-len 0)
        (= (string.string-length owner-name) (+ module-len (+ display-len 1)))
        (string.is-string-prefix-at owner-name module 0)
        (or
          (= (string.string-ref owner-name module-len) '/')
          (= (string.string-ref owner-name module-len) '.'))
        (string.is-string-prefix-at
          owner-name
          (& record.display-name)
          (+ module-len 1))))))

(define (lsp-completion-find-type-owner
  [index : (& index sem.CompilerSemanticSourceIndex)]
  [type-text : String])
  (:cold) : i64
  (let
    [record-index : i64 0]
    [found : i64 -1]
    [owner-name : String (lsp-completion-rendered-type-owner-name type-text)]
    (while (and
      (< found 0)
      (< record-index (sem.compiler-semantic-source-index-len index)))
      (let
        [record : sem.CompilerSemanticRecord
          (sem.compiler-semantic-source-index-get index record-index)]
        (when
          (and
            (lsp-completion-record-definition? (& record))
            (or
              (match record.kind
                [(Struct) true]
                [_ false])
              (match record.kind
                [(Enum) true]
                [_ false]))
            (lsp-completion-record-owns-rendered-type?
              index
              (& record)
              owner-name))
          (set! found record-index))
        (+= record-index 1)))
    found))

(define (lsp-completion-find-module-record
  [index : (& index sem.CompilerSemanticSourceIndex)]
  [path : String]
  [start : i64]
  [end : i64])
  (:cold) : i64
  (let
    [found : i64 -1]
    [best-start : i64 -1]
    (for [record-index
      (iterator.range 0 (sem.compiler-semantic-source-index-len index))]
      (let
        [record : sem.CompilerSemanticRecord
          (sem.compiler-semantic-source-index-get index record-index)]
        (when
          (and
            (match record.kind
              [(Module) true]
              [_ false])
            record.editable
            (string.eq record.span.path path)
            (>= record.span.start-byte start)
            (<= record.span.end-byte end)
            (> record.span.start-byte best-start))
          (set! found record-index)
          (set! best-start record.span.start-byte))))
    found))

(define (lsp-completion-find-member-owner
  [index : (& index sem.CompilerSemanticSourceIndex)]
  [member-index : i64])
  (:cold) : i64
  (if (< member-index 0)
    -1
    (let
      [member : sem.CompilerSemanticRecord
        (sem.compiler-semantic-source-index-get index member-index)]
      [record-index : i64 0]
      [found : i64 -1]
      (when
        (not
          (or
            (match member.kind
              [(Field) true]
              [_ false])
            (match member.kind
              [(EnumMember) true]
              [_ false])))
        (return -1))
      (while (and
        (< found 0)
        (< record-index (sem.compiler-semantic-source-index-len index)))
        (let
          [record : sem.CompilerSemanticRecord
            (sem.compiler-semantic-source-index-get index record-index)]
          (when
            (and
              (lsp-completion-record-definition? (& record))
              (or
                (match record.kind
                  [(Struct) true]
                  [_ false])
                (match record.kind
                  [(Enum) true]
                  [_ false]))
              (sem.compiler-semantic-member-symbol-owned-by?
                (& record.symbol)
                (& member.symbol)))
            (set! found record-index))
          (+= record-index 1)))
      found)))

(define (lsp-completion-find-visible-receiver-owner
  [index : (& index sem.CompilerSemanticSourceIndex)]
  [path : String]
  [cursor-byte : i64]
  [receiver : String])
  (:cold) : i64
  (match (sem.compiler-semantic-source-index-query index path cursor-byte)
    [(None) -1]
    [(Some query)
      (let
        [cursor : sem.CompilerSemanticVisibleBindingCursor
          (sem.compiler-semantic-visible-binding-cursor
            index
            query
            (sem.compiler-semantic-binding-namespace-value-mask))]
        [found : i64 -1]
        [done : bool false]
        (while (and (< found 0) (not done))
          (match (sem.compiler-semantic-visible-binding-cursor-step
            index
            cursor)
            [(Some binding next)
              (when
                (string.eq binding.display-name receiver)
                (set!
                  found
                  (lsp-completion-find-type-owner index binding.resolved-type)))
              (set! cursor next)]
            [(Done) (set! done true)]))
        found)]))

(define (lsp-completion-find-field-receiver
  [index : (& index sem.CompilerSemanticSourceIndex)]
  [path : String]
  [context : (& context LspCompletionContext)])
  (:cold) : i64
  (let
    [found : i64 -1]
    [best-end : i64 -1]
    (for [record-index
      (iterator.range 0 (sem.compiler-semantic-source-index-len index))]
      (let
        [record : sem.CompilerSemanticRecord
          (sem.compiler-semantic-source-index-get index record-index)]
        (when
          (and
            (lsp-completion-record-is-value-receiver? (& record))
            (string.eq record.span.path path)
            (>= record.span.start-byte context.form-start)
            (<= record.span.end-byte context.token-start)
            (> record.span.end-byte best-end))
          (set! found record-index)
          (set! best-end record.span.end-byte))))
    found))

(define (lsp-completion-workspace-module-exists?
  [workspace : (& workspace lvf.LspWorkspaceIndex)]
  [module : (& str)])
  (:cold) : bool
  (let
    [sources : lvf.LspWorkspaceSources workspace.sources]
    [source-index : i64 0]
    [found : bool false]
    (while (and
      (< source-index (lsp-workspace-sources-len (& sources)))
      (not found))
      (when
        (string.eq
          (lsp-workspace-sources-get (& sources) source-index).module
          module)
        (set! found true))
      (+= source-index 1))
    found))

(define (lsp-completion-collect-workspace-module-decls!
  [results : (&mut results LspCompletionResults)]
  [index : (& index sem.CompilerSemanticSourceIndex)]
  [query : sem.CompilerSemanticVisibleBindingQuery]
  [workspace : (& workspace lvf.LspWorkspaceIndex)]
  [module : String]
  [prefix : String]
  [type-context : bool])
  (:cold) : unit
  (let
    [sources : lvf.LspWorkspaceSources workspace.sources]
    (for [source-index
      (iterator.range 0 (lsp-workspace-sources-len (& sources)))]
      (let
        [source : lvf.LspWorkspaceSource
          (lsp-workspace-sources-get (& sources) source-index)]
        (when
          (string.eq source.module module)
          (let
            [decls (& source.decls)]
            (for [decl-index (iterator.range 0 (lsp_decl_vec.len decls))]
              (let
                [decl (lvf.lsp-decl-vec-ref decls decl-index)]
                [allowed : bool
                  (if type-context
                    (or (= decl.symbol-kind 23) (= decl.symbol-kind 10))
                    (and
                      (!= decl.symbol-kind 10)
                      (or
                        (not decl.restricted-constructor?)
                        (sem.compiler-semantic-path-family-visible?
                          index
                          query
                          (& source.path)))))]
                (when
                  allowed
                  (lsp-completion-add-workspace-decl!
                    results
                    (& source)
                    decl
                    prefix
                    3))))))))))

(define (lsp-completion-collect-owned-members!
  [results : (&mut results LspCompletionResults)]
  [query : sem.CompilerSemanticVisibleBindingQuery]
  [index : (& index sem.CompilerSemanticSourceIndex)]
  [owner-index : i64]
  [prefix : String])
  (:cold) : unit
  (unless
    (< owner-index 0)
    (let
      [owner : sem.CompilerSemanticRecord
        (sem.compiler-semantic-source-index-get index owner-index)]
      (for [record-index
        (iterator.range 0 (sem.compiler-semantic-source-index-len index))]
        (let
          [record : sem.CompilerSemanticRecord
            (sem.compiler-semantic-source-index-get index record-index)]
          (when
            (and
              (lsp-completion-record-definition? (& record))
              (sem.compiler-semantic-representation-visible?
                index
                query
                (& record))
              (lsp-completion-record-kind-allowed? record.kind false true)
              (sem.compiler-semantic-member-symbol-owned-by?
                (& owner.symbol)
                (& record.symbol)))
            (lsp-completion-add-record!
              results
              record
              prefix
              3
              owner.display-name)))))))

(define (lsp-completion-collect-module-records!
  [results : (&mut results LspCompletionResults)]
  [query : sem.CompilerSemanticVisibleBindingQuery]
  [index : (& index sem.CompilerSemanticSourceIndex)]
  [module-id : i64]
  [module : (& module str)]
  [prefix : String]
  [type-context : bool])
  (:cold) : unit
  (for [record-index
    (iterator.range 0 (sem.compiler-semantic-source-index-len index))]
    (let
      [record : sem.CompilerSemanticRecord
        (sem.compiler-semantic-source-index-get index record-index)]
      (when
        (and
          (= record.module-id module-id)
          (lsp-completion-record-definition? (& record))
          (or
            type-context
            (sem.compiler-semantic-representation-visible?
              index
              query
              (& record)))
          (lsp-completion-record-kind-allowed? record.kind type-context false))
        (lsp-completion-add-record! results record prefix 3 module)))))

(define (lsp-completion-collect-qualified!
  [results : (&mut results LspCompletionResults)]
  [doc : (& doc lvf.LspDocument)]
  [workspace : (& workspace lvf.LspWorkspaceIndex)]
  [context : (& context LspCompletionContext)]
  [type-context : bool])
  (:cold) : unit
  (let
    [index : sem.CompilerSemanticSourceIndex doc.semantic.index]
    [query
      (match (sem.compiler-semantic-source-index-query
        (& index)
        (string.copy (& doc.path))
        context.cursor-byte)
        [(Some query) query]
        [(None) (return unit)])]
    [receiver-end : i64 (- context.replace-start 1)]
    [point-index : i64
      (if (> receiver-end context.token-start)
        (sem.compiler-semantic-source-index-find-editable-record-at
          (& index)
          (& doc.path)
          (- receiver-end 1))
        -1)]
    [point : sem.CompilerSemanticRecord
      (sem.compiler-semantic-source-index-get (& index) point-index)]
    [suffix-index : i64
      (if (> context.cursor-byte context.replace-start)
        (sem.compiler-semantic-source-index-find-editable-record-at
          (& index)
          (& doc.path)
          (- context.cursor-byte 1))
        -1)]
    [member-owner-index : i64
      (lsp-completion-find-member-owner (& index) suffix-index)]
    [visible-owner-index : i64
      (lsp-completion-find-visible-receiver-owner
        (& index)
        (string.copy (& doc.path))
        context.cursor-byte
        (string.copy (& context.receiver)))]
    [local-receiver : bool
      (and
        (>= point-index 0)
        (lsp-completion-record-is-value-receiver? (& point))
        ;; A whole qualified-use record may overlap its leading module
        ;; component.  Only a value fact whose own spelling is the receiver
        ;; wins the SPEC §4.4.3 local-field precedence rule.
        (string.eq point.display-name context.receiver))]
    (if (>= member-owner-index 0)
      (lsp-completion-collect-owned-members!
        results
        query
        (& index)
        member-owner-index
        (string.copy (& context.prefix)))
      (if (or local-receiver (>= visible-owner-index 0))
        (lsp-completion-collect-owned-members!
          results
          query
          (& index)
          (if local-receiver
            (lsp-completion-find-type-owner (& index) point.resolved-type)
            visible-owner-index)
          (string.copy (& context.prefix)))
        (let
          [module-index : i64
            (lsp-completion-find-module-record
              (& index)
              (string.copy (& doc.path))
              context.token-start
              receiver-end)]
          (if (>= module-index 0)
            (let
              [module-record : sem.CompilerSemanticRecord
                (sem.compiler-semantic-source-index-get (& index) module-index)]
              [module : String module-record.resolved-type]
              [workspace-backed : bool
                (lsp-completion-workspace-module-exists? workspace module)]
              (if workspace-backed
                (lsp-completion-collect-workspace-module-decls!
                  results
                  (& index)
                  query
                  workspace
                  module
                  (string.copy (& context.prefix))
                  type-context)
                (lsp-completion-collect-module-records!
                  results
                  query
                  (& index)
                  module-record.module-id
                  module
                  (string.copy (& context.prefix))
                  type-context)))
            (when
              (and
                (>= point-index 0)
                (or
                  (match point.kind
                    [(Struct) true]
                    [_ false])
                  (match point.kind
                    [(Enum) true]
                    [_ false])))
              (lsp-completion-collect-owned-members!
                results
                query
                (& index)
                point-index
                (string.copy (& context.prefix))))))))))

(define (lsp-completion-collect-field!
  [results : (&mut results LspCompletionResults)]
  [doc : (& doc lvf.LspDocument)]
  [context : (& context LspCompletionContext)])
  (:cold) : unit
  (let
    [index : sem.CompilerSemanticSourceIndex doc.semantic.index]
    [query
      (match (sem.compiler-semantic-source-index-query
        (& index)
        (string.copy (& doc.path))
        context.cursor-byte)
        [(Some query) query]
        [(None) (return unit)])]
    [receiver-index : i64
      (lsp-completion-find-field-receiver
        (& index)
        (string.copy (& doc.path))
        context)]
    [receiver : sem.CompilerSemanticRecord
      (sem.compiler-semantic-source-index-get (& index) receiver-index)]
    (when
      (>= receiver-index 0)
      (lsp-completion-collect-owned-members!
        results
        query
        (& index)
        (lsp-completion-find-type-owner (& index) receiver.resolved-type)
        (string.copy (& context.prefix))))))

(define (lsp-completion-collect
  [doc : (& doc lvf.LspDocument)]
  [workspace : (& workspace lvf.LspWorkspaceIndex)]
  [context : (& context LspCompletionContext)])
  (:cold) : LspCompletionResults
  (let
    [results : LspCompletionResults (lsp-completion-results-new)]
    (match context.kind
      [(or (Suppressed) (ImportAlias)) unit]
      [(ImportPathOrItem)
        (lsp-completion-collect-import! (&mut results) workspace context)]
      [(DottedMember)
        (lsp-completion-collect-qualified!
          (&mut results)
          doc
          workspace
          context
          false)]
      [(Field) (lsp-completion-collect-field! (&mut results) doc context)]
      [(Type)
        (if (> (string.string-length context.receiver) 0)
          (lsp-completion-collect-qualified!
            (&mut results)
            doc
            workspace
            context
            true)
          (begin
            (lsp-completion-collect-visible!
              (&mut results)
              doc
              context
              (sem.compiler-semantic-binding-namespace-type-mask))
            (lsp-completion-add-language-labels!
              (&mut results)
              (lsp-completion-types)
              (string.copy (& context.prefix))
              7
              5
              "type"
              "primitive type")))]
      [(CallHead)
        (lsp-completion-collect-visible!
          (&mut results)
          doc
          context
          (bit-or
            (sem.compiler-semantic-binding-namespace-value-mask)
            (sem.compiler-semantic-binding-namespace-macro-mask)))
        (lsp-completion-add-language-labels!
          (&mut results)
          (lsp-completion-builtins)
          (string.copy (& context.prefix))
          3
          5
          "builtin"
          "builtin form")
        (lsp-completion-add-language-labels!
          (&mut results)
          (lsp-completion-keywords)
          (string.copy (& context.prefix))
          14
          6
          "keyword"
          "language form")]
      [(Value)
        (lsp-completion-collect-visible!
          (&mut results)
          doc
          context
          (sem.compiler-semantic-binding-namespace-value-mask))])
    results))

(define (lsp-completion-text-edit
  [candidate : (& candidate LspCompletionCandidate)]
  [text : (& text str)]
  [context : (& context LspCompletionContext)])
  (:cold) : json.Json
  (let
    [start : LspLineCol (lsp-line-col-at-offset text context.replace-start)]
    [end : LspLineCol (lsp-line-col-at-offset text context.replace-end)]
    (lsp-json-obj
      "range"
      (lsp-json-obj
        "start"
        (lsp-position start.line start.col)
        "end"
        (lsp-position end.line end.col))
      "newText"
      (JsonString (string.copy (& candidate.new-text))))))

(define (lsp-completion-item-json
  [candidate : (& candidate LspCompletionCandidate)]
  [text : (& text str)]
  [context : (& context LspCompletionContext)])
  (:cold) : json.Json
  (lsp-json-object
    (lsp-json-member
      "label"
      (JsonString (string.copy (& candidate.label)))
      (lsp-json-member
        "kind"
        (lsp-json-number candidate.kind)
        (if (> (string.string-length candidate.detail) 0)
          (lsp-json-member
            "detail"
            (JsonString (string.copy (& candidate.detail)))
            (if (> (string.string-length candidate.documentation) 0)
              (lsp-json-member
                "documentation"
                (JsonString (string.copy (& candidate.documentation)))
                (lsp-json-member
                  "textEdit"
                  (lsp-completion-text-edit candidate text context)
                  (json.member-list-empty)))
              (lsp-json-member
                "textEdit"
                (lsp-completion-text-edit candidate text context)
                (json.member-list-empty))))
          (if (> (string.string-length candidate.documentation) 0)
            (lsp-json-member
              "documentation"
              (JsonString (string.copy (& candidate.documentation)))
              (lsp-json-member
                "textEdit"
                (lsp-completion-text-edit candidate text context)
                (json.member-list-empty)))
            (lsp-json-member
              "textEdit"
              (lsp-completion-text-edit candidate text context)
              (json.member-list-empty))))))))

(define (lsp-completion-items-json
  [results : (& results LspCompletionResults)]
  [text : String]
  [context : (& context LspCompletionContext)]
  [index : i64])
  (:cold) : json.JsonSeq
  (if (>= index results.len)
    (json.list-empty)
    (lsp-json-list-cons
      (lsp-completion-item-json
        (& (array-ref results.slots index))
        text
        context)
      (lsp-completion-items-json results text context (+ index 1)))))

(define (lsp-completion-empty-result)
  (:cold) : json.Json
  (lsp-json-obj
    "isIncomplete"
    (JsonBool false)
    "items"
    (lsp-json-array (json.list-empty))))

(define (lsp-completion-result-json
  [doc : (& doc lvf.LspDocument)]
  [workspace : (& workspace lvf.LspWorkspaceIndex)]
  [context : (& context LspCompletionContext)])
  (:cold) : json.Json
  (let
    [results : LspCompletionResults
      (lsp-completion-collect doc workspace context)]
    (lsp-json-obj
      "isIncomplete"
      (JsonBool results.incomplete)
      "items"
      (lsp-json-array
        (lsp-completion-items-json
          (& results)
          (string.copy (& doc.text))
          context
          0)))))

(define (lsp-completion-result-for-params
  [params : json.Json]
  [state : (&mut lvf.LspServerState)])
  (:cold) : json.Json
  (match (lsp-get-semantic-document params (&mut state.documents))
    [(Missing) (lsp-completion-empty-result)]
    [(Found doc)
      (match (json.object-get params "position")
        [(JsonMissing) (lsp-completion-empty-result)]
        [(JsonFound position)
          (if (not
            (and
              (lsp-json-int-field-usable? (& position) "line")
              (lsp-json-int-field-usable? (& position) "character")))
            (lsp-completion-empty-result)
            (match (lsp-completion-context-at-position
              doc.text
              (lsp-json-int-field-default position "line" -1)
              (lsp-json-int-field-default position "character" -1))
              [(Missing) (lsp-completion-empty-result)]
              [(Found context)
                (match (lsp-document-semantic-snapshot-status (& doc))
                  [(Current _ _)
                    (lsp-completion-result-json
                      (& doc)
                      (& state.workspace)
                      (& context))]
                  [_ (lsp-completion-empty-result)])]))])]))

(define (lsp-handle-completion-message
  [message : json.Json]
  [state : lvf.LspServerState])
  (:cold) : LspHandleResult
  (match (json.object-get-value-owned-ref (& message) "id")
    [(JsonMissing) (Continue state)]
    [(JsonFound id)
      (let
        [previous : i64 (arena.tl_arena_current)]
        [scratch : i64 (arena.tl_arena_make)]
        [_install : unit
          (unsafe
            (arena.tl_arena_set scratch))]
        (match (json.object-get message "params")
          [(JsonMissing) (lsp-write-response id (lsp-completion-empty-result))]
          [(JsonFound params)
            (lsp-write-response
              id
              (lsp-completion-result-for-params params (&mut state)))])
        (unsafe
          (arena.tl_arena_set previous)
          (arena.tl_arena_destroy scratch))
        (Continue state))]))

;; --------------------------------------------------------------------------
;; Inlay hints (textDocument/inlayHint) for inferred types.
;;
;; The typechecker records the inferred type + position of each un-annotated
;; `let` binding value (see tc-inlay-hint-* in compiler_typecheck_core). Here we
;; re-check the document with collection enabled, then emit a `: <type>` hint at
;; each recorded position that the open document confirms is a real un-annotated
;; binding within the requested range.
;; --------------------------------------------------------------------------
;; True when `off` is the start of the value in an un-annotated `[name value]`
;; binding: the char before (past whitespace) is the name, preceded by `[`.
(define (lsp-inlay-valid-binding? [text : (& text str)] [off : i64])
  (:cold) : bool
  (let
    [p : i64 (- off 1)]
    (while (and
      (>= p 0)
      (source_text.source-text-space? (string.string-ref text p)))
      (-= p 1))
    (if (< p 0)
      false
      (if (not (lsp-ident-char? (string.string-ref text p)))
        false
        (begin
          (while (and (>= p 0) (lsp-ident-char? (string.string-ref text p)))
            (-= p 1))
          (while (and
            (>= p 0)
            (source_text.source-text-space? (string.string-ref text p)))
            (-= p 1))
          (and (>= p 0) (= (string.string-ref text p) '[')))))))

(define (lsp-inlay-valid-expr? [text : (& text str)] [off : i64])
  (:cold) : bool
  (let
    [p : i64 (- off 1)]
    (while (and
      (>= p 0)
      (source_text.source-text-space? (string.string-ref text p)))
      (-= p 1))
    (if (< p 0)
      false
      (= (string.string-ref text p) '('))))

(define (lsp-inlay-range-line
  [range : (& json.Json)]
  [which : String]
  [fallback : i64])
  (:cold) : i64
  (match (json.object-get-value-owned-ref range (& which))
    [(JsonFound endpoint) (lsp-json-int-field-default endpoint "line" fallback)]
    [(JsonMissing) fallback]))

(define (lsp-inlay-hint-json
  [text : (& text str)]
  [line : i64]
  [col : i64]
  [ty : String])
  (:cold) : json.Json
  (let
    [offset : i64
      (source_text.source-text-offset-at-byte-position
        text
        (lsp-zero-based line)
        (lsp-zero-based col))]
    [lc : LspLineCol (lsp-line-col-at-offset text offset)]
    (lsp-json-obj
      "position"
      (lsp-position lc.line lc.col)
      "label"
      (JsonString (cat.str-cat ": " ty))
      "kind"
      (lsp-json-number 1)
      "paddingRight"
      (JsonBool true))))

(define (lsp-inlay-build
  [inlay-state : tc.TcInlayHintState]
  [text : (& text str)]
  [start-line : i64]
  [end-line : i64])
  (:cold) : json.JsonSeq
  (let
    [size : i64 (tc.tc-inlay-hints-size-for-state inlay-state)]
    [acc : json.JsonSeq (json.list-empty)]
    (for [i (iterator.range 0 size)]
      (let
        [line1 : i64 (tc.tc-inlay-hint-line-at-for-state inlay-state i)]
        [col1 : i64 (tc.tc-inlay-hint-col-at-for-state inlay-state i)]
        [line0 : i64 (- line1 1)]
        [off : i64
          (source_text.source-text-offset-at-byte-position
            text
            line0
            (- col1 1))]
        (when
          (and
            (>= line0 start-line)
            (<= line0 end-line)
            (or
              (lsp-inlay-valid-binding? text off)
              (lsp-inlay-valid-expr? text off)))
          (set!
            acc
            (lsp-json-list-cons
              (lsp-inlay-hint-json
                text
                line1
                col1
                (tc.tc-inlay-hint-type-at-for-state inlay-state i))
              acc)))))
    acc))

(define (lsp-inlay-respond
  [id : json.Json]
  [uri : String]
  [range : json.Json]
  [docs : (& docs lsp_document_vec.Vec)]
  [stdlib-roots : lsp_svec.Vec]
  [job-state : tc.TcJobState]
  [cfgs : sym_i64_env.SymI64Env]
  [project : (& compiler_check_core.CompilerCheckSourceProject)]
  [error-limit : i64])
  (:cold) : unit
  (match (lsp-documents-lookup docs uri)
    [(Found path text _)
      (let
        [start-line : i64 (lsp-inlay-range-line range "start" 0)]
        [end-line : i64 (lsp-inlay-range-line range "end" 1000000000)]
        [inlay-state : tc.TcInlayHintState
          (tc.tc-job-state-inlay-hints job-state)]
        [load-state : compiler_load.CompilerLoadSessionState
          (compiler_load.compiler-load-serial-test-session-state)]
        [program-cache-enabled : bool
          (compiler_load.compiler-load-session-state-program-cache-enabled?
            load-state)]
        ;; Cached imported programs were typechecked before collection was
        ;; enabled and can leave the entry document ahead of the only bodies
        ;; visited by this pass. Bypass (but retain) the program cache for the
        ;; collector pass so the requested document's spans are recorded.
        (lsp-typecheck-tool-session-before!)
        (compiler_load.compiler-load-session-state-program-cache-set-enabled-cell!
          (compiler_load.compiler-load-serial-test-session-state)
          false)
        (tc.tc-inlay-hints-enable-for-state! inlay-state)
        (match (compiler_check_core.compiler-check-source-in-project
          path
          (string.copy (& text))
          stdlib-roots
          cfgs
          project
          job-state
          error-limit)
          [(or (Ok _ _) (Err _ _)) unit])
        (let
          [hints : json.JsonSeq
            (lsp-inlay-build inlay-state text start-line end-line)]
          (tc.tc-inlay-hints-disable-for-state! inlay-state)
          (lsp-write-response id (lsp-json-array hints))
          (compiler_load.compiler-load-session-state-program-cache-set-enabled-cell!
            (compiler_load.compiler-load-serial-test-session-state)
            program-cache-enabled)
          (lsp-typecheck-tool-session-after!)))]
    [(Missing) (lsp-write-response id (lsp-json-array (json.list-empty)))]))

(define (lsp-handle-inlay
  [id : json.Json]
  [params : json.Json]
  [docs : (& docs lsp_document_vec.Vec)]
  [stdlib-roots : lsp_svec.Vec]
  [job-state : tc.TcJobState]
  [cfgs : sym_i64_env.SymI64Env]
  [project : (& compiler_check_core.CompilerCheckSourceProject)]
  [error-limit : i64])
  (:cold) : unit
  (match (json.object-get-value-owned-ref (& params) "textDocument")
    [(JsonFound document)
      (match (lsp-json-string-field document "uri")
        [(Ok uri)
          (match (json.object-get params "range")
            [(JsonFound range)
              (lsp-inlay-respond
                id
                uri
                range
                docs
                stdlib-roots
                job-state
                cfgs
                project
                error-limit)]
            [(JsonMissing)
              (lsp-write-response id (lsp-json-array (json.list-empty)))])]
        [(Missing) (lsp-write-response id (lsp-json-array (json.list-empty)))])]
    [(JsonMissing) (lsp-write-response id (lsp-json-array (json.list-empty)))]))

;; --------------------------------------------------------------------------
;; Document formatting (textDocument/formatting), enabling format-on-save.
;;
;; Reuses the `typelisp fmt` formatter (format-rules, width 80). On a parse
;; error the document is left untouched (empty edit list) so saving never
;; mangles in-progress code.
;; --------------------------------------------------------------------------
(define (lsp-formatting-edit [text : (& text str)] [formatted : String])
  (:cold) : json.Json
  (let
    [end : LspLineCol (lsp-line-col-at-offset text (string.string-length text))]
    (lsp-json-obj
      "range"
      (lsp-json-obj
        "start"
        (lsp-position 1 1)
        "end"
        (lsp-position end.line end.col))
      "newText"
      (JsonString formatted))))

(define (lsp-formatting-respond
  [id : json.Json]
  [uri : String]
  [docs : (& docs lsp_document_vec.Vec)])
  (:cold) : unit
  (match (lsp-documents-lookup docs uri)
    [(Found _ text _)
      (match (format_rules.format-rules-render-source-width-result
        (string.copy (& text))
        80)
        [(Ok formatted)
          (lsp-write-response
            id
            (lsp-json-array
              (lsp-json-list-cons
                (lsp-formatting-edit text formatted)
                (json.list-empty))))]
        [(Err _) (lsp-write-response id (lsp-json-array (json.list-empty)))])]
    [(Missing) (lsp-write-response id (lsp-json-array (json.list-empty)))]))

(define (lsp-format-edit-text [text : String])
  (:cold) : String
  (match (format_rules.format-rules-render-source-width-result
    (string.copy (& text))
    80)
    [(Ok formatted) formatted]
    [(Err _) text]))

(define (lsp-handle-formatting
  [id : json.Json]
  [params : json.Json]
  [docs : (& docs lsp_document_vec.Vec)])
  (:cold) : unit
  (match (json.object-get params "textDocument")
    [(JsonFound document)
      (match (lsp-json-string-field document "uri")
        [(Ok uri) (lsp-formatting-respond id uri docs)]
        [(Missing) (lsp-write-response id (lsp-json-array (json.list-empty)))])]
    [(JsonMissing) (lsp-write-response id (lsp-json-array (json.list-empty)))]))

;; --------------------------------------------------------------------------
;; Hover (textDocument/hover).
;;
;; Resolved through the current document's semantic snapshot: the definition's
;; name and resolved type, plus its recorded documentation. Builtins, operators
;; and special forms have no semantic identity and use the curated table below.
;; --------------------------------------------------------------------------
;; Offset just past a balanced ( ... ) group starting at `i`.
(define (lsp-skip-paren-group [text : (& text str)] [i : i64] [n : i64])
  (:cold) : i64
  (let
    [j : i64 i]
    [depth : i64 0]
    [done : bool false]
    (while (and (< j n) (not done))
      (let
        [c : char (string.string-ref text j)]
        (cond
          [(= c ';') (set! j (source_text.source-text-skip-line text j n))]
          [(= c '\'')
            (set! j (source_text.source-text-skip-char-literal text j n))]
          [(= c '"') (set! j (source_text.source-text-skip-string text j n))]
          [(= c '(')
            (+= depth 1)
            (+= j 1)]
          [(= c ')')
            (-= depth 1)
            (+= j 1)
            (when (<= depth 0) (set! done true))]
          [else (+= j 1)])))
    j))

;; End offset of one type expression (a ( ... ) group or a single token).
(define (lsp-scan-type [text : (& text str)] [i : i64] [n : i64])
  (:cold) : i64
  (if (and (< i n) (= (string.string-ref text i) '('))
    (lsp-skip-paren-group text i n)
    (lsp-scan-ident text i n)))

(define (lsp-text-has-form-content? [text : (& text str)])
  (:cold) : bool
  (let
    [n : i64 (string.string-length text)]
    [i : i64 0]
    [done : bool false]
    (while (not done)
      (set! i (source_text.source-text-skip-space text i n))
      (if (and (< i n) (= (string.string-ref text i) ';'))
        (set! i (source_text.source-text-skip-line text i n))
        (set! done true)))
    (< i n)))

;; Validate that text contains one or more complete parenthesized forms.
;; Returns true if all non-comment content consists of valid forms, using the
;; real compiler parser.
(define (lsp-text-is-valid-forms [text : (& str)])
  (:cold) : bool
  (if (not (lsp-text-has-form-content? text))
    false
    (match (lsp-validate-forms-result text)
      [(Valid) true]
      [(Invalid _ _ _ _ _) false])))

(define (lsp-validation-error-message
  [line : i64]
  [col : i64]
  [msg : String]
  [ctx : String])
  (:cold) : String
  (cat.str-cat
    msg
    " at line "
    (string.int->string line)
    ", col "
    (string.int->string col)
    " | "
    ctx))

(define (lsp-replace-body-validation-message [new-body : (& str)])
  (:cold) : String
  (let
    [detail : String
      (if (lsp-text-has-form-content? new-body)
        (match (lsp-validate-forms-result new-body)
          [(Valid) ""]
          [(Invalid line col msg ctx _)
            (lsp-validation-error-message line col msg ctx)])
        (lsp-validation-error-message
          1
          1
          "expected one or more complete TypeLisp expressions"
          "<empty body>"))]
    (if (= (string.string-length detail) 0)
      ""
      (string.concat3-borrowed
        "replaceBody rejected before writing: newBody is not a complete TypeLisp body. "
        detail
        " No changes were written."))))

(define (lsp-replace-body-validation-data-at
  [line : i64]
  [col : i64]
  [msg : String]
  [ctx : String])
  (:cold) : json.Json
  (lsp-json-obj
    "operation"
    (JsonString "replaceBody")
    "parameter"
    (JsonString "newBody")
    "expected"
    (JsonString
      "one or more complete TypeLisp expression(s), without the define/defmacro header")
    "errorCode"
    (JsonString "invalidBody")
    "location"
    (lsp-json-obj "line" (lsp-json-number line) "column" (lsp-json-number col))
    "parserMessage"
    (JsonString msg)
    "context"
    (JsonString ctx)
    "written"
    (JsonBool false)))

(define (lsp-replace-body-validation-data [new-body : String])
  (:cold) : json.Json
  (if (lsp-text-has-form-content? new-body)
    (match (lsp-validate-forms-result new-body)
      [(Valid) JsonNull]
      [(Invalid line col msg ctx _)
        (lsp-replace-body-validation-data-at line col msg ctx)])
    (lsp-replace-body-validation-data-at
      1
      1
      "expected one or more complete TypeLisp expressions"
      "<empty body>")))

;; Return a formatted error message, or empty string if valid.
(define (lsp-validate-forms-error [text : (& str)])
  (:cold) : String
  (match (lsp-validate-forms-result text)
    [(Valid) ""]
    [(Invalid line col msg ctx _)
      (lsp-validation-error-message line col msg ctx)]))

(define (lsp-validate-edited-document [text : (& str)])
  (:cold) : LspEditResult
  (match (lsp-validate-forms-result text)
    [(Valid) (Ok (string.copy text))]
    [(Invalid line col msg ctx _)
      (Err
        (string.concat3-borrowed
          "Edited document is not valid TypeLisp source: "
          (lsp-validation-error-message line col msg ctx)
          ""))]))

;; Text of 1-based line `line1`, without its terminator, or "" past the end.
(define (lsp-line-at [text : (& text str)] [line1 : i64])
  (:cold) : String
  (lsp-line-text-at text (- line1 1)))

;; Validate forms using real parser. Returns `LspValidationResult.Valid` on
;; success, or `Invalid` with line, col, message, and context on failure.
(define (lsp-validate-forms-result [text : (& str)])
  (:cold) : LspValidationResult
  (lsp-validate-forms-for-session text (arena.tl_arena_current)))

(define (lsp-validate-forms-for-session [text : (& str)] [session : i64])
  (:cold) : LspValidationResult
  (let
    [dispatch : sym_i64_env.SymI64Env
      (lsp-in-compiler-session
        session
        (cbi.compiler-builtin-initialize-for-parse!)
        (parser.compiler-parse-dispatch-env))]
    (with-scratch
      (unsafe
        ;; unsafe: validation discards its private AST pools and rewinds both
        ;; parser origin records and reader rows before the scratch scope ends.
        (lsp-validate-forms-in-scratch text dispatch)))))

;; A rejected form, reported as `typelisp check` reports the same parse error:
;; the compiler's canonical parse diagnostic gives its message and its parse
;; family's code.
(define (lsp-validation-invalid
  [text : (& str)]
  [diag : cdiag.CompilerDiagnostic])
  (:cold) : LspValidationResult
  (let
    [canonical : cdiag.CompilerDiagnostic
      (parser.parse-ast-canonical-diagnostic (& diag))]
    [line : i64 (cdiag.compiler-diagnostic-line (& canonical))]
    (Invalid
      line
      (cdiag.compiler-diagnostic-col (& canonical))
      (cdiag.compiler-diagnostic-message (& canonical))
      (lsp-line-at text line)
      (cdiag.compiler-diagnostic-code-or-empty (& canonical)))))

(define (lsp-validate-forms-in-scratch
  [text : (& str)]
  [dispatch : sym_i64_env.SymI64Env]) : LspValidationResult
  (match (lexer.spanned-result text)
    [(Err err)
      (lsp-validation-invalid
        text
        (cdiag.compiler-diagnostic-from-source-error "" err))]
    [(Ok toks)
      (let
        [cur : (__tl_dyn-array i64) (__tl_make-array i64 1)]
        [pools : ast.AstNodePoolContext
          (ast.ast-node-pool-context-new-with-capacities 1 1)]
        [rows : i64 (reader.sp-node-pool-len)]
        [storage : i64
          (parser.compiler-parse-origin-storage
            (parser.compiler-parse-control-from-cfg dispatch))]
        [mark : parser.CompilerParseOriginCheckpoint
          (parser.compiler-parse-origin-checkpoint storage)]
        [done : bool false]
        [result : LspValidationResult Valid]
        (set! (array-ref cur 0) 0)
        (while (and
          (not done)
          (!= (reader.peek-spanned-tag (& toks) (& cur)) (token.tag-end)))
          (match (reader.form-spanned-result (& toks) (&mut cur))
            [(Err err)
              (set!
                result
                (lsp-validation-invalid
                  text
                  (cdiag.compiler-diagnostic-from-source-error "" err)))
              (set! done true)]
            [(Ok sexpr)
              (match (parser.parse-ast-decl-maybe-with-pools
                dispatch
                pools
                sexpr)
                [(Err msg)
                  (match (parser.parse-ast-expr-with-pools dispatch pools sexpr)
                    [(Err _)
                      (set!
                        result
                        (lsp-validation-invalid
                          text
                          (cdiag.compiler-diagnostic-from-span
                            ""
                            (reader.spanned-sexpr-span sexpr)
                            msg)))
                      (set! done true)]
                    [(Ok _) unit])]
                [(NoDecl)
                  (match (parser.parse-ast-expr-with-pools dispatch pools sexpr)
                    [(Err msg)
                      (set!
                        result
                        (lsp-validation-invalid
                          text
                          (cdiag.compiler-diagnostic-from-span
                            ""
                            (reader.spanned-sexpr-span sexpr)
                            msg)))
                      (set! done true)]
                    [(Ok _) unit])]
                [(or (SomeDecl _) (Decls _)) unit])]))
        (parser.compiler-parse-origin-rollback! storage mark)
        (reader.sp-node-pool-truncate! rows)
        (ast.ast-node-pool-context-destroy-storage! pools)
        result)]))

;; Find the byte offset where the body of a define/defmacro begins,
;; given the offset of the opening '(' of the form.
(define (lsp-find-body-start-offset [text : (& text str)] [form-start : i64])
  (:cold) : i64
  (let
    [n : i64 (string.string-length text)]
    [i : i64 form-start]
    ; skip '('
    (+= i 1)
    ; skip keyword (define / defmacro)
    (set! i (lsp-scan-ident text i n))
    ; skip whitespace
    (set! i (source_text.source-text-skip-space text i n))
    ; skip param list '(...)'
    (set! i (lsp-skip-paren-group text i n))
    ; skip whitespace
    (set! i (source_text.source-text-skip-space text i n))
    ; if type annotation ': type', skip it
    (when
      (and (< i n) (= (string.string-ref text i) ':'))
      (+= i 1)
      ; skip ':'
      (set! i (source_text.source-text-skip-space text i n))
      (set! i (lsp-scan-type text i n))
      (set! i (source_text.source-text-skip-space text i n)))
    i))

;; Declared type of the nearest [sym : TYPE] binding whose name starts at or
;; before `limit`, or "" if none (function params and let bindings).
(define (lsp-binding-type [text : (& text str)] [sym : String] [limit : i64])
  (:cold) : String
  (let
    [n : i64 (string.string-length text)]
    [i : i64 0]
    [result : String ""]
    (while (< i n)
      (let
        [c : char (string.string-ref text i)]
        (cond
          [(= c ';') (set! i (source_text.source-text-skip-line text i n))]
          [(= c '\'')
            (set! i (source_text.source-text-skip-char-literal text i n))]
          [(= c '"') (set! i (source_text.source-text-skip-string text i n))]
          [(= c '[')
            (let
              [name-start : i64
                (source_text.source-text-skip-space text (+ i 1) n)]
              [name-end : i64 (lsp-scan-ident text name-start n)]
              (when
                (and
                  (> name-end name-start)
                  (<= name-start limit)
                  (string.eq
                    (string.substring text name-start (- name-end name-start))
                    sym))
                (let
                  [after : i64
                    (source_text.source-text-skip-space text name-end n)]
                  (when
                    (and (< after n) (= (string.string-ref text after) ':'))
                    (let
                      [ty-start : i64
                        (source_text.source-text-skip-space text (+ after 1) n)]
                      [ty-end : i64 (lsp-scan-type text ty-start n)]
                      (set!
                        result
                        (string.substring text ty-start (- ty-end ty-start)))))))
              (+= i 1))]
          [else (+= i 1)])))
    result))

(define (lsp-hover-markdown [body : String] [docs : String])
  (:cold) : String
  (if (string.eq docs "")
    (cat.str-cat "```typelisp\n" body "\n```")
    (cat.str-cat "```typelisp\n" body "\n```\n\n" docs)))

(define (lsp-hover-result
  [markdown : String]
  [text : String]
  [start : i64]
  [end : i64])
  (:cold) : json.Json
  (lsp-json-obj
    "contents"
    (lsp-json-obj "kind" (JsonString "markdown") "value" (JsonString markdown))
    "range"
    (lsp-offset-range-json text start end)))

(define (lsp-semantic-hover-body
  [doc : (& doc lvf.LspDocument)]
  [offset : i64]
  [record : (& record sem.CompilerSemanticRecord)])
  (:cold) : String
  (let
    [name : String (string.copy (& record.display-name))]
    [resolved-type : String (string.copy (& record.resolved-type))]
    [index : (& doc sem.CompilerSemanticSourceIndex) (& doc.semantic.index)]
    [signature : String
      (sem.compiler-semantic-representation-signature index record)]
    (when
      (not (string.eq signature ""))
      (let
        [family? : bool
          (match (sem.compiler-semantic-source-index-query
            index
            (string.copy (& doc.path))
            offset)
            [(Some query)
              (sem.compiler-semantic-representation-visible? index query record)]
            [(None) false])]
        (return
          (if family?
            signature
            (match record.kind
              [(Struct)
                (doc_extract.doc-public-aggregate-signature
                  signature
                  "defstruct"
                  name
                  true)]
              [(Enum)
                (doc_extract.doc-public-aggregate-signature
                  signature
                  "defenum"
                  name
                  false)]
              [_ signature])))))
    (match record.kind
      [(Struct)
        (if (string.eq resolved-type "")
          (cat.str-cat "struct " name)
          resolved-type)]
      [(Enum)
        (if (string.eq resolved-type "")
          (cat.str-cat "enum " name)
          resolved-type)]
      [_
        (if (string.eq resolved-type "")
          name
          (cat.str-cat name " : " resolved-type))])))

;; Curated hover for builtins, operators, and special forms (no source
;; (define ...) exists for these). Returns markdown, or "" when unknown.
(define (lsp-builtin-hover [name : String])
  (:cold) : String
  (cond
    [(or
        (string.eq name "i64")
        (string.eq name "i32")
        (string.eq name "i16")
        (string.eq name "i8"))
      (lsp-hover-markdown
        (string.copy name)
        "Signed integer (two's complement) of the named bit width.")]
    [(or
        (string.eq name "u64")
        (string.eq name "u32")
        (string.eq name "u16")
        (string.eq name "u8"))
      (lsp-hover-markdown
        (string.copy name)
        "Unsigned integer of the named bit width.")]
    [(or (string.eq name "f64") (string.eq name "f32"))
      (lsp-hover-markdown
        (string.copy name)
        "IEEE-754 floating-point number (64- or 32-bit).")]
    [(string.eq name "bool")
      (lsp-hover-markdown "bool" "Boolean: `true` or `false`.")]
    [(string.eq name "char")
      (lsp-hover-markdown "char" "A character value (written like `'a'`).")]
    [(string.eq name "String")
      (lsp-hover-markdown "String" "Owned, heap-allocated UTF-8 string.")]
    [(string.eq name "str")
      (lsp-hover-markdown "str" "Borrowed string slice (used as `(& str)`).")]
    [(string.eq name "unit")
      (lsp-hover-markdown "unit" "The unit type; its only value is `unit`.")]
    [(string.eq name "never")
      (lsp-hover-markdown
        "never"
        "The empty type, for expressions that never return (e.g. `panic`).")]
    [(string.eq name "Array")
      (lsp-hover-markdown
        "(Array T N)"
        "Fixed-size inline array of `N` elements of `T`.")]
    [(string.eq name "Tuple")
      (lsp-hover-markdown
        "(Tuple A B ...)"
        "Fixed-size tuple of the given element types.")]
    [(string.eq name "CFunc")
      (lsp-hover-markdown
        "(CFunc mode (-> Arg ... Result))"
        "Raw C function pointer retaining its signature and call effect. Modes: nullable, non-null, unsafe-nullable, unsafe-non-null. Use c-fn-check before calling a nullable value; unsafe modes require an unsafe context.")]
    [(string.eq name "Box")
      (lsp-hover-markdown
        "(Box T)"
        "Heap-allocated `T`; used for recursive data structures.")]
    [(string.eq name "Ptr")
      (lsp-hover-markdown
        "(Ptr T)"
        "Raw immutable pointer to `T` (unsafe to dereference).")]
    [(string.eq name "MutPtr")
      (lsp-hover-markdown
        "(MutPtr T)"
        "Raw mutable pointer to `T` (unsafe to dereference).")]
    [(or
        (string.eq name "+")
        (string.eq name "-")
        (string.eq name "*")
        (string.eq name "/"))
      (lsp-hover-markdown
        (cat.str-cat name " : (-> num num num)")
        "Arithmetic on two integers or floats of the same numeric type.")]
    [(string.eq name "%")
      (lsp-hover-markdown "% : (-> int int int)" "Integer remainder (modulo).")]
    [(or (string.eq name "=") (string.eq name "!="))
      (lsp-hover-markdown
        (cat.str-cat name " : (-> a a bool)")
        "Equality / inequality comparison.")]
    [(or
        (string.eq name "<")
        (string.eq name "<=")
        (string.eq name ">")
        (string.eq name ">="))
      (lsp-hover-markdown
        (cat.str-cat name " : (-> a a bool)")
        "Ordering comparison.")]
    [(or (string.eq name "shl") (string.eq name "shr"))
      (lsp-hover-markdown
        (cat.str-cat name " : (-> int int int)")
        "Bit shift left / right.")]
    [(or
        (string.eq name "bit-and")
        (string.eq name "bit-or")
        (string.eq name "bit-xor"))
      (lsp-hover-markdown
        (cat.str-cat name " : (-> int int int)")
        "Bitwise and / or / xor.")]
    [(string.eq name "bit-not")
      (lsp-hover-markdown "bit-not : (-> int int)" "Bitwise complement.")]
    [(string.eq name "not")
      (lsp-hover-markdown "not : (-> bool bool)" "Logical negation.")]
    [(string.eq name "neg")
      (lsp-hover-markdown "neg : (-> num num)" "Numeric negation.")]
    [(string.eq name "string-length")
      (lsp-hover-markdown
        "string-length : (-> String i64)"
        "Number of bytes in a string.")]
    [(string.eq name "string-ref")
      (lsp-hover-markdown
        "string-ref : (-> String i64 char)"
        "Byte at the given index.")]
    [(string.eq name "string-data")
      (lsp-hover-markdown
        "string-data : (-> String (Ptr u8))"
        "Pointer to a string's bytes.")]
    [(string.eq name "array-ref")
      (lsp-hover-markdown
        "array-ref : (-> (Array T N) i64 T)"
        "Read an array element (bounds-checked).")]
    [(string.eq name "tuple-ref")
      (lsp-hover-markdown
        "tuple-ref : (-> Tuple i64 T)"
        "Read a tuple element by constant index.")]
    [(string.eq name "deref")
      (lsp-hover-markdown
        "deref : (-> (Box T | &T | &mut T) T)"
        "Project through a Box or safe reference place.")]
    [(string.eq name "c-fn-check")
      (lsp-hover-markdown
        "c-fn-check : CFunc -> non-null CFunc"
        "Checks once for null, exiting with status 134 on failure. Preserves the C signature and unsafe-call effect.")]
    [(string.eq name "ptr-null")
      (lsp-hover-markdown
        "ptr-null : (-> (Ptr T))"
        "Null pointer of the given type. CFunc requires nullable or unsafe-nullable mode.")]
    [(string.eq name "ptr-null?")
      (lsp-hover-markdown
        "ptr-null? : (-> (Ptr T) bool)"
        "Whether a raw pointer or CFunc is null. Does not call it or refine its type.")]
    [(string.eq name "ptr-read")
      (lsp-hover-markdown
        "ptr-read : (-> (Ptr T) i64 T)"
        "Read the element at an offset from a pointer (unsafe).")]
    [(string.eq name "ptr-write!")
      (lsp-hover-markdown
        "ptr-write! : (-> (MutPtr T) i64 T unit)"
        "Write the element at an offset through a pointer (unsafe).")]
    [(string.eq name "ptr-offset")
      (lsp-hover-markdown
        "ptr-offset : (-> (Ptr T) i64 (Ptr T))"
        "Offset a pointer by N elements (unsafe).")]
    [(string.eq name "ptr-cast")
      (lsp-hover-markdown
        "ptr-cast : (-> (Ptr A) Type (Ptr B))"
        "Reinterpret a pointer's element type (unsafe).")]
    [(string.eq name "ptr->int")
      (lsp-hover-markdown
        "ptr->int : (-> (Ptr T) u64)"
        "Pointer to integer address (unsafe).")]
    [(string.eq name "int->ptr")
      (lsp-hover-markdown
        "int->ptr : (-> u64 Type (Ptr T))"
        "Integer address to pointer (unsafe).")]
    [(string.eq name "if")
      (lsp-hover-markdown
        "(if cond then else)"
        "Conditional expression; both branches must have the same type.")]
    [(string.eq name "let")
      (lsp-hover-markdown
        "(let [name : T value] ... body...)"
        "Introduce local bindings, then evaluate the body expressions.")]
    [(string.eq name "begin")
      (lsp-hover-markdown
        "(begin expr ...)"
        "Evaluate expressions in sequence; the result is the last.")]
    [(string.eq name "while")
      (lsp-hover-markdown
        "(while cond body...)"
        "Loop while the condition is true.")]
    [(string.eq name "set!")
      (lsp-hover-markdown "(set! name value)" "Mutate an existing binding.")]
    [(string.eq name "match")
      (lsp-hover-markdown
        "(match value [pattern body] ...)"
        "Pattern match on an enum value.")]
    [(string.eq name "return")
      (lsp-hover-markdown
        "(return value)"
        "Return early from the enclosing function.")]
    [(string.eq name "lambda")
      (lsp-hover-markdown "(lambda [p : T] ... body...)" "Anonymous function.")]
    [(string.eq name "cast")
      (lsp-hover-markdown
        "(cast value : Type)"
        "Convert a value to another numeric or pointer type.")]
    [(string.eq name "unsafe")
      (lsp-hover-markdown
        "(unsafe body)"
        "Permit unsafe operations (raw pointers, syscalls) within the body.")]
    [else ""]))

(define (lsp-semantic-hover-respond
  [id : json.Json]
  [uri : String]
  [position : json.Json]
  [docs : (& docs lsp_document_vec.Vec)])
  (:cold) : unit
  (let
    [doc-index : i64 (lsp-documents-find-index docs uri)]
    (if (< doc-index 0)
      (lsp-write-response id JsonNull)
      (let
        [view : (& docs (Slice lvf.LspDocument)) (lsp_document_vec.view docs)]
        [doc : (& docs lvf.LspDocument) (& (array-ref view doc-index))]
        [text : String (string.copy (& doc.text))]
        [line0 : i64 (lsp-json-int-field-default position "line" 0)]
        [char0 : i64 (lsp-json-int-field-default position "character" 0)]
        [off : i64 (lsp-offset-at-position text line0 char0)]
        (match (lsp-document-semantic-symbol-query-with-hover doc off true)
          [(Found cursor definition)
            (let
              [cursor-span : sem.CompilerSemanticSpan cursor.span]
              (lsp-write-response
                id
                (lsp-hover-result
                  (lsp-hover-markdown
                    (lsp-semantic-hover-body doc off (& definition))
                    definition.documentation)
                  text
                  cursor-span.start-byte
                  cursor-span.end-byte)))]
          [(Missing)
            ;; Builtins intentionally have no semantic identity. Keep curated
            ;; hover only for a current snapshot and a real, unquoted code
            ;; token; stale text never falls back to a lexical answer.
            (match (lsp-document-semantic-snapshot-status doc)
              [(Current _ _)
                (let
                  [symbol : String (lsp-code-symbol-at-offset text off)]
                  [symbol-start : i64 (lsp-symbol-start-at-offset text off)]
                  [builtin : String
                    (if (or
                      (string.eq symbol "")
                      (not
                        (string.eq
                          symbol
                          (lsp-symbol-base (string.copy (& symbol)))))
                      (lsp-symbol-in-quoted-data? text symbol-start))
                      ""
                      (lsp-builtin-hover (string.copy (& symbol))))]
                  (if (string.eq builtin "")
                    (lsp-write-response id JsonNull)
                    (lsp-write-response
                      id
                      (lsp-hover-result
                        builtin
                        text
                        symbol-start
                        (+ symbol-start (string.string-length symbol))))))]
              [_ (lsp-write-response id JsonNull)])])))))

(define (lsp-handle-hover
  [id : json.Json]
  [params : json.Json]
  [docs : (& docs lsp_document_vec.Vec)])
  (:cold) : unit
  (match (json.object-get-value-owned-ref (& params) "textDocument")
    [(JsonFound document)
      (match (lsp-json-string-field document "uri")
        [(Ok uri)
          (match (json.object-get params "position")
            [(JsonFound position)
              (lsp-semantic-hover-respond id uri position docs)]
            [(JsonMissing) (lsp-write-response id JsonNull)])]
        [(Missing) (lsp-write-response id JsonNull)])]
    [(JsonMissing) (lsp-write-response id JsonNull)]))

;; --------------------------------------------------------------------------
;; Document links (textDocument/documentLink): make import operands clickable,
;; navigating to the resolved module file.
;; --------------------------------------------------------------------------
(define (lsp-document-link-json
  [text : (& text str)]
  [resolved : String]
  [content-start : i64]
  [content-end : i64])
  (:cold) : json.Json
  (let
    [start-lc : LspLineCol (lsp-line-col-at-offset text content-start)]
    [end-lc : LspLineCol (lsp-line-col-at-offset text content-end)]
    (lsp-json-obj
      "range"
      (lsp-json-obj
        "start"
        (lsp-position start-lc.line start-lc.col)
        "end"
        (lsp-position end-lc.line end-lc.col))
      "target"
      (JsonString (lsp-resolved-path-to-file-uri resolved)))))

(define (lsp-document-links
  [text : (& text str)]
  [path : String]
  [stdlib-roots : (& lsp_svec.Vec)])
  (:cold) : json.JsonSeq
  (let
    [n : i64 (string.string-length text)]
    [i : i64 0]
    [acc : json.JsonSeq (json.list-empty)]
    (while (< i n)
      (let
        [c : char (string.string-ref text i)]
        (cond
          [(= c ';') (set! i (source_text.source-text-skip-line text i n))]
          [(= c '\'')
            (set! i (source_text.source-text-skip-char-literal text i n))]
          [(= c '"') (set! i (source_text.source-text-skip-string text i n))]
          [(= c '(')
            (let
              [kw-start : i64
                (source_text.source-text-skip-space text (+ i 1) n)]
              [kw-end : i64 (lsp-scan-ident text kw-start n)]
              (if (and
                (> kw-end kw-start)
                (string.eq
                  (string.substring text kw-start (- kw-end kw-start))
                  "import"))
                (let
                  [operand-start : i64
                    (source_text.source-text-skip-space text kw-end n)]
                  (match (lsp-resolve-import-target-at-ref
                    text
                    (& path)
                    stdlib-roots
                    operand-start)
                    [(Found resolved start end)
                      (set!
                        acc
                        (lsp-json-list-cons
                          (lsp-document-link-json text resolved start end)
                          acc))
                      (set! i end)]
                    [(Missing) (+= i 1)]))
                (+= i 1)))]
          [else (+= i 1)])))
    acc))

(define (lsp-document-link-respond
  [id : json.Json]
  [uri : String]
  [docs : (& docs lsp_document_vec.Vec)]
  [stdlib-roots : (& lsp_svec.Vec)])
  (:cold) : unit
  (match (lsp-documents-lookup docs uri)
    [(Found path text _)
      (lsp-write-response
        id
        (lsp-json-array (lsp-document-links text path stdlib-roots)))]
    [(Missing) (lsp-write-response id (lsp-json-array (json.list-empty)))]))

(define (lsp-handle-document-link
  [id : json.Json]
  [params : json.Json]
  [docs : (& docs lsp_document_vec.Vec)]
  [stdlib-roots : (& lsp_svec.Vec)])
  (:cold) : unit
  (match (json.object-get params "textDocument")
    [(JsonFound document)
      (match (lsp-json-string-field document "uri")
        [(Ok uri) (lsp-document-link-respond id uri docs stdlib-roots)]
        [(Missing) (lsp-write-response id (lsp-json-array (json.list-empty)))])]
    [(JsonMissing) (lsp-write-response id (lsp-json-array (json.list-empty)))]))

(define (lsp-maybe-write-method-not-found [message : json.Json])
  (:cold) : unit
  (match (json.object-get message "id")
    [(JsonFound id) (lsp-write-error id -32601 "Method not found")]
    [(JsonMissing) unit]))

(define (lsp-decl-entry-fallback)
  (:cold) : lvf.LspDeclEntry
  (lvf.LspDeclEntry "" "" 0 0 0 0 0 0 0 13 false))

(define (lsp-decl-kind-at [text : (& text str)] [i : i64] [n : i64])
  (:cold) : String
  (let
    [after-open : i64 (source_text.source-text-skip-space text (+ i 1) n)]
    [kw-end : i64 (lsp-scan-ident text after-open n)]
    (if (<= kw-end after-open)
      "unknown"
      (let
        [kw : String (string.substring text after-open (- kw-end after-open))]
        (cond
          [(string.eq kw "define") "function"]
          [(string.eq kw "defmacro") "macro"]
          [(string.eq kw "defstruct") "struct"]
          [(string.eq kw "defenum") "enum"]
          [(string.eq kw "defdispatch") "dispatch"]
          [(string.eq kw "extern") "extern"]
          [else "unknown"])))))

;; LSP SymbolKind values are protocol-facing and intentionally separate from
;; the custom declaration kind strings consumed by the tl/* tools (for example
;; the tl/findPosition kind filter). In particular, those tools continue to
;; classify every define as "function", while the standard outline
;; distinguishes function-head and value declarations.
(define (lsp-decl-symbol-kind [kw : (& str)] [function-head : bool])
  (:cold) : i64
  (cond
    [(string.eq kw "defstruct") 23]
    [(string.eq kw "defenum") 10]
    [(or (string.eq kw "defmacro") (string.eq kw "defdispatch")) 12]
    [(or (string.eq kw "define") (string.eq kw "extern"))
      (if function-head
        12
        13)]
    [else 13]))

(define (lsp-decl-symbol-kind-at [text : (& text str)] [i : i64] [n : i64])
  (:cold) : i64
  (let
    [after-open : i64 (source_text.source-text-skip-space text (+ i 1) n)]
    [kw-end : i64 (lsp-scan-ident text after-open n)]
    (if (<= kw-end after-open)
      13
      (let
        [kw : String (string.substring text after-open (- kw-end after-open))]
        [after-kw : i64 (source_text.source-text-skip-space text kw-end n)]
        [function-head : bool
          (and (< after-kw n) (= (string.string-ref text after-kw) '('))]
        (lsp-decl-symbol-kind (& kw) function-head)))))

(define (lsp-scan-decls [text : (& str)])
  (:cold) : lsp_decl_vec.Vec
  (let
    [n : i64 (string.string-length text)]
    [i : i64 0]
    [depth : i64 0]
    [result : lsp_decl_vec.Vec (lsp_decl_vec.with-capacity 16)]
    [lc-cache : LspLineColCache (LspLineColCache -1 1 1)]
    (while (< i n)
      (let
        [c : char (string.string-ref text i)]
        (cond
          [(= c ';') (set! i (source_text.source-text-skip-line text i n))]
          [(= c '\'')
            (set! i (source_text.source-text-skip-char-literal text i n))]
          [(= c '"') (set! i (source_text.source-text-skip-string text i n))]
          [(= c '(')
            (+= depth 1)
            (when
              (= depth 1)
              (let
                [name-off : i64 (lsp-def-name-offset-at text i n)]
                (when
                  (>= name-off 0)
                  (let
                    [name : String (lsp-symbol-at-offset text name-off)]
                    [kind : String (lsp-decl-kind-at text i n)]
                    [symbol-kind : i64 (lsp-decl-symbol-kind-at text i n)]
                    [form-end : i64 (lsp-skip-paren-group text i n)]
                    [form-start-lc : LspLineCol
                      (lsp-line-col-cache-at-offset! (&mut lc-cache) text i)]
                    [name-lc : LspLineCol
                      (lsp-line-col-cache-at-offset!
                        (&mut lc-cache)
                        text
                        name-off)]
                    [form-end-lc : LspLineCol
                      (lsp-line-col-cache-at-offset!
                        (&mut lc-cache)
                        text
                        form-end)]
                    [restricted-constructor? : bool
                      (and
                        (= symbol-kind 23)
                        (doc_extract.doc-struct-constructor-restricted?
                          text
                          (+ name-off (string.string-length (& name)))
                          form-end))]
                    (lsp_decl_vec.push-ref!
                      (&mut result)
                      (lvf.LspDeclEntry
                        kind
                        (string.copy (& name))
                        name-lc.line
                        name-lc.col
                        (lsp-string-position-units name)
                        form-start-lc.line
                        form-start-lc.col
                        form-end-lc.line
                        form-end-lc.col
                        symbol-kind
                        restricted-constructor?))))))
            (+= i 1)]
          [(= c ')')
            (-= depth 1)
            (+= i 1)]
          [else (+= i 1)])))
    result))

(define (lsp-explicit-module-name [text : (& text str)])
  (:cold) : String
  (let
    [n : i64 (string.string-length text)]
    [index : i64 0]
    [depth : i64 0]
    [module-name : String ""]
    [found : bool false]
    (while (and (< index n) (not found))
      (let
        [c : char (string.string-ref text index)]
        (cond
          [(= c ';')
            (set! index (source_text.source-text-skip-line text index n))]
          [(= c '\'')
            (set!
              index
              (source_text.source-text-skip-char-literal text index n))]
          [(= c '"')
            (set! index (source_text.source-text-skip-string text index n))]
          [(= c '(')
            (let
              [after-open : i64
                (source_text.source-text-skip-space text (+ index 1) n)]
              [keyword-end : i64 (lsp-scan-ident text after-open n)]
              [keyword : String
                (if (> keyword-end after-open)
                  (string.substring text after-open (- keyword-end after-open))
                  "")]
              (when
                (and (= depth 0) (string.eq keyword "module"))
                (let
                  [name-start : i64
                    (source_text.source-text-skip-space text keyword-end n)]
                  [name-end : i64 (lsp-scan-ident text name-start n)]
                  (when
                    (> name-end name-start)
                    (set!
                      module-name
                      (string.substring text name-start (- name-end name-start)))
                    (set! found true))))
              (+= depth 1)
              (+= index 1))]
          [(= c ')')
            (when (> depth 0) (-= depth 1))
            (+= index 1)]
          [else (+= index 1)])))
    module-name))

(define (lsp-decls-copy [decls : (& decls lsp_decl_vec.Vec)])
  (:cold) : lsp_decl_vec.Vec
  (let
    [count : i64 (lsp_decl_vec.len decls)]
    [copy : lsp_decl_vec.Vec (lsp_decl_vec.with-capacity count)]
    (for [index (iterator.range 0 count)]
      (lsp_decl_vec.push-ref!
        (&mut copy)
        (lvf.lsp-decl-entry-clone (lvf.lsp-decl-vec-ref decls index))))
    copy))

(define (lsp-check-cache-copy [cache : (& cache lvf.LspCheckCache)])
  (:cold) : lvf.LspCheckCache
  (match cache
    [(LspCheckCacheInvalid) LspCheckCacheInvalid]
    [(LspCheckCacheOk) LspCheckCacheOk]
    [(LspCheckCacheErr message) (LspCheckCacheErr (string.copy message))]))

(define (lsp-lint-cache-copy [cache : (& cache lvf.LspLintCache)])
  (:cold) : lvf.LspLintCache
  (match cache
    [(LspLintCacheInvalid) LspLintCacheInvalid]
    [(LspLintCacheReady result identity)
      (LspLintCacheReady
        (lint_result.lint-result-clone result)
        (lvf.LspLintIdentity
          (string.copy (& identity.key))
          (string.copy (& identity.baseline))))]))

(define (lsp-document-copy [doc : (& doc lvf.LspDocument)])
  (:cold) : lvf.LspDocument
  (let
    [sem-ref : (& doc lvf.LspSemanticSnapshot) (& doc.semantic)]
    [sem-cell : (Array (& doc lvf.LspSemanticSnapshot) 1) (array sem-ref)]
    (lvf.LspDocument
      (string.copy (& doc.uri))
      (string.copy (& doc.path))
      (string.copy (& doc.text))
      doc.version
      (lsp-diagnostic-uris-copy (& doc.diagnostic-uris))
      (lsp-decls-copy (& doc.decls))
      doc.decls-valid
      (string.copy (& doc.outline))
      (lsp-check-cache-copy (& doc.check-cache))
      (lsp-lint-cache-copy (& doc.lint))
      ;; The semantic snapshot owns its index and source identity in the index
      ;; arena, so server-state arena swaps transfer this value without copying.
      (unsafe
        (ptr-read
          (ptr-read
            (ptr-cast
              (__tl_array-data sem-cell)
              : (Ptr (Ptr lvf.LspSemanticSnapshot)))))))))

(define (lsp-documents-copy [docs : (& docs lsp_document_vec.Vec)])
  (:cold) : lsp_document_vec.Vec
  (let
    [view : (& docs (Slice lvf.LspDocument)) (lsp_document_vec.view docs)]
    [count : i64 (array-length view)]
    [copy : lsp_document_vec.Vec (lsp_document_vec.with-capacity count)]
    (for [index (iterator.range 0 count)]
      (lsp_document_vec.push-ref!
        (&mut copy)
        (lsp-document-copy (& (array-ref view index)))))
    copy))

(define (lsp-workspace-root-copy [root : lvf.LspWorkspaceRoot])
  (:cold) : lvf.LspWorkspaceRoot
  (lvf.LspWorkspaceRoot (string.copy (& root.uri)) (string.copy (& root.path))))

(define (lsp-workspace-roots-copy [roots : (& roots lvf.LspWorkspaceRoots)])
  (:cold) : lvf.LspWorkspaceRoots
  (let
    [copy : lvf.LspWorkspaceRoots (lsp-workspace-roots-new)]
    (for [index (iterator.range 0 (lsp-workspace-roots-len roots))]
      (lsp-workspace-roots-push!
        (&mut copy)
        (lsp-workspace-root-copy (lsp-workspace-roots-get roots index))))
    copy))

(define (lsp-workspace-source-copy [source : lvf.LspWorkspaceSource])
  (:cold) : lvf.LspWorkspaceSource
  (lvf.LspWorkspaceSource
    (string.copy (& source.root-uri))
    (string.copy (& source.root-path))
    (string.copy (& source.uri))
    (string.copy (& source.path))
    (string.copy (& source.module))
    source.explicit-module
    source.overlay
    (lsp-decls-copy source.decls)))

(define (lsp-workspace-sources-copy
  [sources : (& sources lvf.LspWorkspaceSources)])
  (:cold) : lvf.LspWorkspaceSources
  (let
    [copy : lvf.LspWorkspaceSources (lsp-workspace-sources-new)]
    (for [index (iterator.range 0 (lsp-workspace-sources-len sources))]
      (lsp-workspace-sources-push!
        (&mut copy)
        (lsp-workspace-source-copy (lsp-workspace-sources-get sources index))))
    copy))

(define (lsp-workspace-index-copy [index : (& index lvf.LspWorkspaceIndex)])
  (:cold) : lvf.LspWorkspaceIndex
  (lvf.LspWorkspaceIndex
    (lsp-workspace-roots-copy index.roots)
    (lsp-workspace-sources-copy index.sources)
    (cli_option.clone-cli-compile-options (& index.options))))

(define (lsp-workspace-semantic-cache-new)
  (:cold) : lvf.LspWorkspaceSemanticCache
  (lvf.LspWorkspaceSemanticCache
    ""
    (__tl_make-array lvf.LspWorkspaceSemanticCacheEntry 0)
    0
    0))

(define (lsp-workspace-semantic-cache-find-uri
  [cache : (& cache lvf.LspWorkspaceSemanticCache)]
  [uri : (& str)])
  (:cold) : i64
  (let
    [index : i64 0]
    [found : i64 -1]
    (while (and (< index cache.len) (< found 0))
      (if (string.eq (& (array-ref cache.slots index).uri) uri)
        (set! found index)
        (+= index 1)))
    found))

(define (lsp-workspace-semantic-cache-remove-index!
  [cache : (&mut cache lvf.LspWorkspaceSemanticCache)]
  [index : i64])
  (:cold) : unit
  (unless
    (or (< index 0) (>= index cache.len))
    (let
      [last : i64 (- cache.len 1)]
      (when
        (> (array-ref cache.slots index).index.owner-arena 0)
        (sem.compiler-semantic-source-index-release!
          (&mut (array-ref cache.slots index).index)))
      (for [cursor (iterator.range index last)]
        (unsafe
          (ptr-write!
            (ptr-offset (__tl_array-data cache.slots) cursor)
            (array-ref cache.slots (+ cursor 1)))))
      (set! cache.len last))))

(define (lsp-workspace-semantic-cache-release-all!
  [cache : (&mut cache lvf.LspWorkspaceSemanticCache)])
  (:cold) : unit
  (for [index (iterator.range 0 cache.len)]
    (when
      (> (array-ref cache.slots index).index.owner-arena 0)
      (sem.compiler-semantic-source-index-release!
        (&mut (array-ref cache.slots index).index))))
  (set! cache.len 0)
  (set! cache.context-key "")
  (set! cache.source-checks 0))

(define (lsp-workspace-semantic-cache-copy
  [cache : (& cache lvf.LspWorkspaceSemanticCache)])
  (:cold) : lvf.LspWorkspaceSemanticCache
  (let
    [copy : lvf.LspWorkspaceSemanticCache (lsp-workspace-semantic-cache-new)]
    (set!
      copy.slots
      (__tl_make-array lvf.LspWorkspaceSemanticCacheEntry cache.len))
    (set! copy.len cache.len)
    (set! copy.context-key (string.copy (& cache.context-key)))
    (set! copy.source-checks cache.source-checks)
    (for [index (iterator.range 0 cache.len)]
      (let
        [entry : lvf.LspWorkspaceSemanticCacheEntry
          (owned_view.compiler-owned-array-element-shared-view
            cache.slots
            index)]
        ;; Move the independent owner; old state destruction never walks
        ;; stale cache rows.
        (unsafe
          (ptr-write!
            (ptr-offset (__tl_array-data copy.slots) index)
            (lvf.LspWorkspaceSemanticCacheEntry
              (string.copy (& entry.uri))
              (string.copy (& entry.path))
              entry.source-fingerprint
              entry.source-len
              entry.index)))))
    copy))

;; Invalidate the changed entry and every retained entry whose compiler import
;; closure contains it. Negative cache entries have no dependency table, so a
;; protocol source change conservatively drops them; they are bounded and will
;; be recomputed once rather than risking a stale negative result.
(define (lsp-workspace-semantic-cache-invalidate-path!
  [cache : (&mut cache lvf.LspWorkspaceSemanticCache)]
  [path : (& str)])
  (:cold) : unit
  (let
    [normalized : String (lsp-normalized-absolute-path path)]
    [index : i64 0]
    (while (< index cache.len)
      (let
        [entry : (& cache lvf.LspWorkspaceSemanticCacheEntry)
          (& (array-ref cache.slots index))]
        [affected : bool
          (or
            (string.eq (& entry.path) normalized)
            (<= entry.index.owner-arena 0)
            (sem.compiler-semantic-source-index-contains-path?
              (& entry.index)
              (string.copy (& normalized))))]
        (if affected
          (lsp-workspace-semantic-cache-remove-index! cache index)
          (+= index 1))))))

(define (lsp-workspace-root-for-path
  [roots : (& roots lvf.LspWorkspaceRoots)]
  [path : (& path str)]
  [require-file : bool])
  (:cold) : lvf.LspWorkspaceRootLookup
  (let
    [index : i64 0]
    [found : lvf.LspWorkspaceRootLookup Missing]
    [done : bool false]
    (while (and (< index (lsp-workspace-roots-len roots)) (not done))
      (let
        [root : lvf.LspWorkspaceRoot (lsp-workspace-roots-get roots index)]
        [eligible : bool
          (if require-file
            (package_source_core.package-source-path-eligible-for-root?
              root.path
              path)
            (package_source_core.package-source-path-location-eligible-for-root?
              root.path
              path))]
        (if eligible
          (begin
            (set! found (Found root))
            (set! done true))
          (+= index 1))))
    found))

(define (lsp-workspace-source-module
  [root-path : (& root-path str)]
  [path : (& path str)]
  [text : (& text str)])
  (:cold) : String
  (let
    [explicit : String (lsp-explicit-module-name text)]
    (if (> (string.string-length explicit) 0)
      explicit
      (compiler_load.compiler-load-canonical-module-id-from-path
        (if (> (string.string-length root-path) 0)
          (compiler_load.compiler-load-root-relative-path root-path path)
          (fs.basename path))))))

(define (lsp-workspace-source-from-text
  [root : (& lvf.LspWorkspaceRootLookup)]
  [path : String]
  [text : String]
  [overlay : bool])
  (:cold) : lvf.LspWorkspaceSource
  (let
    [normalized-path : String (lsp-normalized-absolute-path path)]
    [uri : String (lsp-path-to-file-uri normalized-path)]
    [explicit : String (lsp-explicit-module-name text)]
    [root-uri : String ""]
    [root-path : String ""]
    [_root : unit
      (match root
        [(Found found)
          (set! root-uri (string.copy (& found.uri)))
          (set! root-path (string.copy (& found.path)))]
        [(Missing) unit])]
    [module : String
      (if (> (string.string-length explicit) 0)
        (string.copy (& explicit))
        (lsp-workspace-source-module root-path normalized-path text))]
    (lvf.LspWorkspaceSource
      root-uri
      root-path
      (string.copy (& uri))
      (string.copy (& normalized-path))
      (string.copy (& module))
      (> (string.string-length explicit) 0)
      overlay
      (lsp-scan-decls text))))

(define (lsp-workspace-index-add-text-source!
  [index : (&mut index lvf.LspWorkspaceIndex)]
  [root : (& lvf.LspWorkspaceRootLookup)]
  [path : String]
  [text : String]
  [overlay : bool])
  (:cold) : unit
  (let
    [source : lvf.LspWorkspaceSource
      (lsp-workspace-source-from-text root path text overlay)]
    [uri : String (string.copy (& source.uri))]
    (unless
      (>= (lsp-workspace-sources-find-uri (& index.sources) (& uri)) 0)
      (lsp-workspace-sources-push! (&mut index.sources) source))))

(define (lsp-workspace-index-set-text-source!
  [index : (&mut index lvf.LspWorkspaceIndex)]
  [root : (& lvf.LspWorkspaceRootLookup)]
  [path : String]
  [text : String]
  [overlay : bool])
  (:cold) : unit
  (let
    [source : lvf.LspWorkspaceSource
      (lsp-workspace-source-from-text root path text overlay)]
    [existing : i64
      (lsp-workspace-sources-find-uri (& index.sources) (& source.uri))]
    (if (>= existing 0)
      (lsp-workspace-sources-set! (&mut index.sources) existing source)
      (lsp-workspace-sources-push! (&mut index.sources) source))))

(define (lsp-workspace-index-add-path!
  [index : (&mut index lvf.LspWorkspaceIndex)]
  [docs : (& docs lsp_document_vec.Vec)]
  [root : (& lvf.LspWorkspaceRootLookup)]
  [path : String])
  (:cold) : unit
  (let
    [doc-index : i64 (lsp-documents-find-path-index docs path)]
    (if (>= doc-index 0)
      (let
        [view : (& docs (Slice lvf.LspDocument)) (lsp_document_vec.view docs)]
        [doc : (& docs lvf.LspDocument) (& (array-ref view doc-index))]
        (lsp-workspace-index-add-text-source!
          index
          root
          path
          (string.copy (& doc.text))
          true))
      (match (io.try-read-file (& path))
        [(OkIoBytes contents)
          (let
            [text : String (byte_buf.to-string contents)]
            (lsp-workspace-index-add-text-source! index root path text false))]
        [(ErrIoBytes _) unit]))))

(define (lsp-workspace-index-build-root!
  [index : (&mut index lvf.LspWorkspaceIndex)]
  [docs : (& docs lsp_document_vec.Vec)]
  [root : lvf.LspWorkspaceRoot])
  (:cold) : unit
  (match (package_source_core.package-source-discover-root-for "lsp" root.path)
    [(Err _) unit]
    [(Ok paths)
      (let
        [lookup : lvf.LspWorkspaceRootLookup (Found root)]
        (for [path-index (iterator.range 0 (lsp_svec.len (& paths)))]
          (lsp-workspace-index-add-path!
            index
            docs
            (& lookup)
            (lsp_svec.get (& paths) path-index ""))))]))

(define (lsp-workspace-index-add-rootless-overlays!
  [index : (&mut index lvf.LspWorkspaceIndex)]
  [docs : (& docs lsp_document_vec.Vec)])
  (:cold) : unit
  (for [doc-index (iterator.range 0 (lsp_document_vec.len docs))]
    (let
      [view : (& docs (Slice lvf.LspDocument)) (lsp_document_vec.view docs)]
      [doc : (& docs lvf.LspDocument) (& (array-ref view doc-index))]
      [path : String (string.copy (& doc.path))]
      [uri : String
        (if (> (string.string-length path) 0)
          (lsp-resolved-path-to-file-uri path)
          "")]
      (when
        (and
          (> (string.string-length path) 0)
          (< (lsp-workspace-sources-find-uri (& index.sources) (& uri)) 0))
        (lsp-workspace-index-add-text-source!
          index
          (& Missing)
          path
          (string.copy (& doc.text))
          true)))))

(define (lsp-workspace-index-build-sources!
  [index : (&mut index lvf.LspWorkspaceIndex)]
  [docs : (& docs lsp_document_vec.Vec)])
  (:cold) : unit
  (let
    [root-index : i64 0]
    (while (< root-index (lsp-workspace-roots-len (& index.roots)))
      (lsp-workspace-index-build-root!
        index
        docs
        (lsp-workspace-roots-get (& index.roots) root-index))
      (+= root-index 1))
    (lsp-workspace-index-add-rootless-overlays! index docs)))

(define (lsp-server-state-copy-in-current
  [state : (& state lvf.LspServerState)])
  (:cold) : lvf.LspServerState
  (lvf.LspServerState
    0
    (lsp-documents-copy state.documents)
    (lsp-workspace-index-copy state.workspace)
    (lsp-workspace-semantic-cache-copy state.semantic-cache)))

(define (lsp-server-state-finish-swap
  [old-state : (& old-state lvf.LspServerState)]
  [draft : lvf.LspServerState]
  [owner : i64]
  [previous-arena : i64])
  (:cold) : lvf.LspServerState
  (let
    [next : lvf.LspServerState
      (lvf.LspServerState
        owner
        draft.documents
        draft.workspace
        draft.semantic-cache)]
    (unsafe
      (arena.tl_arena_set previous-arena))
    (when
      (> old-state.owner-arena 0)
      (unsafe
        (arena.tl_arena_destroy old-state.owner-arena)))
    (set! lsp-document-cache-arena owner)
    next))

(define (lsp-server-state-new)
  (:cold) : lvf.LspServerState
  (let
    [previous : i64 (arena.tl_arena_current)]
    [owner : i64 (arena.tl_arena_make)]
    [_install : unit
      (unsafe
        (arena.tl_arena_set owner))]
    [docs : lsp_document_vec.Vec (lsp_document_vec.new)]
    [workspace : lvf.LspWorkspaceIndex
      (lvf.LspWorkspaceIndex
        (lsp-workspace-roots-new)
        (lsp-workspace-sources-new)
        (lsp-default-compiler-options))]
    [semantic-cache : lvf.LspWorkspaceSemanticCache
      (lsp-workspace-semantic-cache-new)]
    [_restore : unit
      (unsafe
        (arena.tl_arena_set previous))]
    (set! lsp-document-cache-arena owner)
    (lvf.LspServerState owner docs workspace semantic-cache)))

(define (lsp-server-state-destroy! [state : lvf.LspServerState])
  (:cold) : unit
  (let
    [state : lvf.LspServerState state]
    [owner : i64 state.owner-arena]
    (lsp-documents-release-all! (&mut state.documents))
    (lsp-workspace-semantic-cache-release-all! (&mut state.semantic-cache))
    (set! lsp-document-cache-arena 0)
    (when
      (> owner 0)
      (unsafe
        (arena.tl_arena_destroy owner)))))

(define (lsp-workspace-semantic-key-field [value : String])
  (:cold) : String
  (cat.str-cat (string.int->string (string.string-length value)) ":" value))

;; Exact framing avoids accidental cache reuse when roots/cfgs are reordered or
;; contain punctuation. Position encoding is intentionally absent: semantic
;; indexes retain both UTF-8 bytes and UTF-16 columns and do not depend on the
;; negotiated rendering choice.
(define (lsp-workspace-semantic-context-key
  [workspace : (& workspace lvf.LspWorkspaceIndex)]
  [stdlib-roots : (& stdlib-roots lsp_svec.Vec)])
  (:cold) : String
  (let
    [key : String "lsp-semantic-v1|"]
    [index : i64 0]
    (set!
      key
      (cat.str-cat
        key
        (string.int->string (lsp_svec.len stdlib-roots))
        "|stdlib|"))
    (while (< index (lsp_svec.len stdlib-roots))
      (set!
        key
        (cat.str-cat
          key
          (lsp-workspace-semantic-key-field
            (lsp-normalized-absolute-path (lsp_svec.get stdlib-roots index "")))
          ""))
      (+= index 1))
    (set! index 0)
    (set!
      key
      (cat.str-cat
        key
        (string.int->string (lsp-workspace-roots-len (& workspace.roots)))
        "|workspace|"))
    (while (< index (lsp-workspace-roots-len (& workspace.roots)))
      (let
        [root : lvf.LspWorkspaceRoot
          (lsp-workspace-roots-get (& workspace.roots) index)]
        (set!
          key
          (cat.str-cat
            key
            (lsp-workspace-semantic-key-field root.uri)
            (lsp-workspace-semantic-key-field root.path)))
        (+= index 1)))
    (cat.str-cat
      key
      "|max-errors|"
      (string.int->string workspace.options.paths.max-errors))))

(define (lsp-workspace-semantic-source-fingerprint [text : (& text str)])
  (:cold) : i64
  (let
    ;; Two independent 31-bit polynomial hashes fit losslessly in one i64.
    ;; Keeping the byte length beside this value makes accidental reuse far
    ;; less plausible than the declaration-index hash used for internal maps,
    ;; without retaining unopened disk text in long-lived workspace state.
    [modulus-a : i64 2147483647]
    [modulus-b : i64 2147483629]
    [hash-a : i64 17]
    [hash-b : i64 29]
    (for [index (iterator.range 0 (string.string-length text))]
      (let
        [value : i64 (cast (string.string-ref text index) : i64)]
        (set! hash-a (% (+ (* hash-a 131) value) modulus-a))
        (set! hash-b (% (+ (* hash-b 137) value) modulus-b))))
    (+ (* hash-a modulus-b) hash-b)))

(define (lsp-workspace-semantic-index-overlay-mismatch?
  [index : (& index sem.CompilerSemanticSourceIndex)]
  [docs : (& docs lsp_document_vec.Vec)])
  (:cold) : bool
  (let
    [doc-index : i64 0]
    [mismatch : bool false]
    (while (and (< doc-index (lsp_document_vec.len docs)) (not mismatch))
      (let
        [view : (& docs (Slice lvf.LspDocument)) (lsp_document_vec.view docs)]
        [doc : (& docs lvf.LspDocument) (& (array-ref view doc-index))]
        (when
          (and
            (>= doc.version 0)
            (sem.compiler-semantic-source-index-contains-path?
              index
              (string.copy (& doc.path))))
          (match (io.try-read-file (& doc.path))
            [(OkIoBytes contents)
              (let
                [text : String (byte_buf.to-string contents)]
                (unless
                  (and
                    (=
                      (lsp-workspace-semantic-source-fingerprint text)
                      (lsp-workspace-semantic-source-fingerprint doc.text))
                    (=
                      (string.string-length text)
                      (string.string-length doc.text)))
                  (set! mismatch true)))]
            [(ErrIoBytes _) (set! mismatch true)]))
        (+= doc-index 1)))
    mismatch))

(define (lsp-workspace-semantic-cache-install!
  [cache : (&mut cache lvf.LspWorkspaceSemanticCache)]
  [source : lvf.LspWorkspaceSource]
  [fingerprint : i64]
  [source-len : i64]
  [semantic-index : sem.CompilerSemanticSourceIndex])
  (:cold) : unit
  (unsafe
    (ptr-write!
      (ptr-offset (__tl_array-data cache.slots) cache.len)
      (lvf.LspWorkspaceSemanticCacheEntry
        (string.copy (& source.uri))
        (string.copy (& source.path))
        fingerprint
        source-len
        semantic-index)))
  (+= cache.len 1))

(defenum LspResolvedCompilerConfig
  (:must-use)
  (Ok
    compiler_load.ResolvedCompilerConfig
    compiler_check_core.CompilerCheckSourceProject
    LspLintSource)
  (Err (Box cdiag.CompilerDiagnostic)))

;: The manifest layers a document's lint policy is resolved from. Only the
;: analysis paths resolve it; other messages discard it unresolved.
(defstruct LspLintSource
  (settings compiler_load.CompilerPkgSettings)
  (package String)
  (manifest String)
  (source String))

;: Resolve the effective lint policy the way `typelisp lint` does for this
;: document: the package manifest's lint layers, or built-in defaults for a
;: loose file. Editors have no CLI lint switches, so compatibility is default.
(define (lsp-lint-policy
  [lint-source : LspLintSource]
  [compiler : compiler_load.ResolvedCompilerConfig]
  [options : (& cli_option.CliCompileOptions)]) : lint_config.ResolvedLintConfig
  (lint_config.resolve-lint-config
    (& lint-source.settings)
    compiler
    lint-source.package
    lint-source.manifest
    lint-source.source
    (& options.paths.cwd)
    (& options.paths.debug-path-remap)
    true
    (& (lint_config.lint-compatibility))))

;: A document's analysis inputs: the stdlib bindings and interned cfgs of its
;: check, its check project and its configured lint. Baseline census paths are
;: relative to the package root, as `typelisp lint` keys them.
(defstruct LspAnalysisConfig
  (stdlib-bindings lsp_svec.Vec)
  (cfgs sym_i64_env.SymI64Env)
  (project compiler_check_core.CompilerCheckSourceProject)
  (lint LspLint)
  (error-limit i64))

;: The configured lint of a document whose compiler config resolved.
(define (lsp-resolved-lint
  [config : compiler_load.ResolvedCompilerConfig]
  [lint-source : LspLintSource]
  [options : (& cli_option.CliCompileOptions)]) : LspLint
  (let
    [lint : lint_config.ResolvedLintConfig
      (lsp-lint-policy lint-source config options)]
    [root : String
      (if (string.eq (& lint.manifest) "")
        "."
        (compiler_load.compiler-load-dirname (& lint.manifest)))]
    (Resolved lint root (string.copy (& options.paths.cwd)))))

(define (lsp-analysis-config
  [resolved : LspResolvedCompilerConfig]
  [options : (& cli_option.CliCompileOptions)]) : LspAnalysisConfig
  (match resolved
    [(Ok config project lint-source)
      (let
        [lint : LspLint (lsp-resolved-lint config lint-source options)]
        [stdlib-bindings : lsp_svec.Vec (lsp_svec.new)]
        [cfgs : sym_i64_env.SymI64Env (sym_i64_env.sym-i64-empty)]
        (match (& lint)
          [(Resolved resolved _ _)
            (set!
              stdlib-bindings
              (lsp_svec.clone-vec (& resolved.compiler.stdlib-bindings)))
            (set! cfgs (lsp-begin-semantic-check! (& resolved.compiler.values)))]
          [(Rejected _) unit])
        (LspAnalysisConfig
          stdlib-bindings
          cfgs
          project
          lint
          options.paths.max-errors))]
    [(Err error)
      (LspAnalysisConfig
        (lsp_svec.new)
        (sym_i64_env.sym-i64-empty)
        compiler_check_core.CompilerCheckSourceProject.File
        (Rejected error)
        options.paths.max-errors)]))

;; Only ancestors belonging to an opened workspace can supply project settings.
(define (lsp-compiler-manifest
  [workspace : (& lvf.LspWorkspaceIndex)]
  [path : (& str)]) : compiler_load.CompilerLoadMaybePath
  (if (= (string.string-length path) 0)
    CompilerLoadNoPath
    (let
      [absolute : String
        (cli_option.compiler-invocation-path
          path
          (& workspace.options.paths.cwd))]
      [boundary : String ""]
      (for [index
        (iterator.range 0 (lsp-workspace-roots-len (& workspace.roots)))]
        (let
          [root : lvf.LspWorkspaceRoot
            (lsp-workspace-roots-get (& workspace.roots) index)]
          (when
            (and
              (>
                (string.string-length (& root.path))
                (string.string-length (& boundary)))
              (not
                (fs.path-absolute?
                  (&
                    (compiler_load.compiler-load-root-relative-path
                      (& root.path)
                      (& absolute))))))
            (set! boundary root.path))))
      (if (= (string.string-length (& boundary)) 0)
        CompilerLoadNoPath
        (compiler_load.compiler-load-discover-manifest-up-to
          (compiler_load.compiler-load-dirname (& absolute))
          (& boundary)
          256)))))

(define (lsp-resolve-compiler-config
  [workspace : (& lvf.LspWorkspaceIndex)]
  [path : (& str)]
  [stdlib-roots : (& lsp_svec.Vec)]) : LspResolvedCompilerConfig
  (let
    [options : cli_option.CliCompileOptions
      (cli_option.clone-cli-compile-options (& workspace.options))]
    (set! options.stdlib-roots (lsp_svec.clone-vec stdlib-roots))
    (match (lsp-compiler-manifest workspace path)
      [(CompilerLoadNoPath)
        (let
          [resolved : compiler_load.ResolvedCompilerConfig
            (compiler_load.compiler-resolve-source-config (& options))]
          (match (compiler_load.compiler-resolved-target-cfg-conflict
            (& resolved.values))
            [(None)
              (Ok
                resolved
                compiler_check_core.CompilerCheckSourceProject.File
                (LspLintSource
                  (compiler_load.compiler-pkg-settings-empty)
                  "sources"
                  ""
                  (string.copy path)))]
            [(OpposingAlias alias target required-target)
              (Err
                (box
                  (cdiag.compiler-diagnostic-tool
                    (ToolUsage)
                    (cdiag.compiler-diagnostic-at-start
                      (string.copy path)
                      (target_cfg.compiler-target-cfg-conflict-message
                        alias
                        target
                        required-target)))))]))]
      [(CompilerLoadSomePath manifest-path)
        (match (compiler_load.compiler-load-read-manifest (& manifest-path))
          [(Err diag) (Err diag)]
          [(Ok manifest)
            (let
              [directory : String
                (compiler_load.compiler-load-dirname (& manifest-path))]
              [resolved : compiler_load.ResolvedCompilerConfig
                (compiler_load.compiler-pkg-resolve-root-config
                  (& manifest.settings)
                  (& directory)
                  (& options))]
              [_validated : unit
                (match (compiler_load.compiler-resolved-target-cfg-conflict
                  (& resolved.values))
                  [(None) unit]
                  [(OpposingAlias alias target required-target)
                    (return
                      (Err
                        (box
                          (compiler_load.compiler-package-target-cfg-diagnostic
                            (& manifest-path)
                            alias
                            target
                            required-target))))])]
              ;; Only the dependencies active for this document's check are
              ;; resolved, acquired or read.
              [_deps-view : unit
                (set!
                  manifest.deps
                  (build_run_core.source-tool-package-deps-view
                    (& manifest.deps)
                    (lsp-package-dep-context
                      (&
                        (compiler_load.compiler-load-normalize-path
                          (compiler_load.compiler-load-join-root-path
                            (string.copy (& directory))
                            (string.copy (& manifest.entry)))))
                      path)
                    (target_cfg.clone-compiler-target-cfg
                      (& resolved.values.target))))]
              [manifests : (__tl_dyn-array
                compiler_load.CompilerPackageManifestInput)
                (compiler_load.compiler-package-acquire-local-manifests
                  (& manifest-path)
                  (& manifest))]
              [check-config : compiler_check_core.CompilerCheckPackageConfig
                (compiler_check_core.compiler-check-package-config
                  (lsp-resolved-cfgs (& resolved.values))
                  (compiler_load.compiler-pkg-graph-cfgs
                    (target_cfg.clone-compiler-target-cfg
                      (& resolved.values.target))
                    (& options.cfgs)
                    options.debug)
                  options.stdlib-roots)]
              (set!
                check-config.graph.disable-debug
                (and options.has-debug (not options.debug)))
              (let
                [project : compiler_check_core.CompilerCheckSourceProject
                  (Package
                    directory
                    manifest.deps
                    (pkg_profile.clone-package-profile
                      (& resolved.values.profile))
                    check-config
                    options.paths
                    manifests)]
                (Ok
                  resolved
                  project
                  (LspLintSource
                    manifest.settings
                    (string.copy (& manifest.name))
                    manifest-path
                    ""))))])])))

;: The dependency view of an editor check of `path`. The editor checks a
;: document without `cfg test`; the manifest entry is production source, as
;: `check` checks it, and resolves in the normal view (the modules it loads
;: resolve with it). Any other document may be test material, reached only
;: under `cfg test`, so it sees test-only dependencies.
(define (lsp-package-dep-context [entry-path : (& str)] [path : (& str)]) : package_dep_core.PackageDepContext
  (if (string.eq
    entry-path
    (& (compiler_load.compiler-load-normalize-path path)))
    (package_dep_core.PackageDepContext.NormalContext)
    (package_dep_core.PackageDepContext.TestContext)))

(define (lsp-resolved-cfgs [values : (& compiler_load.ResolvedCompilerValues)]) : sym_i64_env.SymI64Env
  (compiler_load.compiler-pkg-graph-cfgs
    (target_cfg.clone-compiler-target-cfg (& values.target))
    (& values.cfgs)
    values.debug))

(define (lsp-begin-semantic-check!
  [values : (& compiler_load.ResolvedCompilerValues)]) : sym_i64_env.SymI64Env
  ;; Rewind names interned while expanding the previous document to the
  ;; loader's cached import floor. Bind cfg names in the new generation.
  (compiler_check_core.compiler-check-reset-interns!)
  (lsp-resolved-cfgs values))

(define (lsp-resolve-uri-compiler-config
  [workspace : (& lvf.LspWorkspaceIndex)]
  [uri : (& str)]
  [stdlib-roots : (& lsp_svec.Vec)]) : LspResolvedCompilerConfig
  (match (lsp-file-uri-to-path uri)
    [(Ok path) (lsp-resolve-compiler-config workspace (& path) stdlib-roots)]
    [(Err _) (lsp-resolve-compiler-config workspace "" stdlib-roots)]))

(define (lsp-message-document-uri [message : (& json.Json)]) : String
  (match (lsp-json-field-ref message "params")
    [(Missing) ""]
    [(Found params)
      (match (lsp-json-string-field params "uri")
        [(Ok uri) uri]
        [(Missing)
          (match (lsp-json-field-ref params "textDocument")
            [(Missing) ""]
            [(Found document)
              (match (lsp-json-string-field document "uri")
                [(Ok uri) uri]
                [(Missing) ""])])])]))

(define (lsp-workspace-semantic-cache-refresh-source!
  [cache : (&mut cache lvf.LspWorkspaceSemanticCache)]
  [source : lvf.LspWorkspaceSource]
  [docs : (& docs lsp_document_vec.Vec)]
  [stdlib-roots : (& lsp_svec.Vec)]
  [workspace : (& lvf.LspWorkspaceIndex)])
  (:cold) : i64
  (match (io.try-read-file (& source.path))
    [(ErrIoBytes _)
      (let
        [existing : i64
          (lsp-workspace-semantic-cache-find-uri cache source.uri)]
        (when
          (>= existing 0)
          (lsp-workspace-semantic-cache-remove-index! cache existing))
        0)]
    [(OkIoBytes contents)
      (let
        [text : String (byte_buf.to-string contents)]
        [fingerprint : i64 (lsp-workspace-semantic-source-fingerprint text)]
        [source-len : i64 (string.string-length text)]
        [existing : i64
          (lsp-workspace-semantic-cache-find-uri cache source.uri)]
        [fresh : bool
          (if (< existing 0)
            false
            (let
              [entry : (& cache lvf.LspWorkspaceSemanticCacheEntry)
                (& (array-ref cache.slots existing))]
              (and
                (= entry.source-fingerprint fingerprint)
                (= entry.source-len source-len))))]
        (if fresh
          (let
            [entry : (& cache lvf.LspWorkspaceSemanticCacheEntry)
              (& (array-ref cache.slots existing))]
            (if (and
              (> entry.index.owner-arena 0)
              (lsp-workspace-semantic-index-overlay-mismatch?
                (& entry.index)
                docs))
              (begin
                (lsp-workspace-semantic-cache-remove-index! cache existing)
                (lsp-workspace-semantic-cache-install!
                  cache
                  source
                  fingerprint
                  source-len
                  (sem.compiler-semantic-source-index-empty))
                0)
              0))
          (begin
            (when
              (>= existing 0)
              (lsp-workspace-semantic-cache-remove-index! cache existing))
            (let
              [semantic-index : sem.CompilerSemanticSourceIndex
                (match (lsp-resolve-compiler-config
                  workspace
                  (& source.path)
                  stdlib-roots)
                  [(Err _) (sem.compiler-semantic-source-index-empty)]
                  [(Ok resolved project _)
                    (match (let
                      [cfgs : sym_i64_env.SymI64Env
                        (lsp-begin-semantic-check! (& resolved.values))]
                      [error-limit : i64 workspace.options.paths.max-errors]
                      [parsed : parser.ResultAstProgramRecovery
                        (sem.compiler-check-source-index-parse
                          (& source.path)
                          (& text)
                          cfgs
                          error-limit)]
                      (sem.compiler-check-source-index-in-project
                        (string.copy (& source.path))
                        text
                        parsed
                        (lsp_svec.clone-vec (& resolved.stdlib-bindings))
                        cfgs
                        (& project)
                        compiler_check_core.CompilerCheckObserver.Unobserved
                        false
                        error-limit))
                      [(Ok _ index) index]
                      [(Partial _ index) index]
                      [(Err _) (sem.compiler-semantic-source-index-empty)])])]
              (when
                (and
                  (> semantic-index.owner-arena 0)
                  (lsp-workspace-semantic-index-overlay-mismatch?
                    (& semantic-index)
                    docs))
                (sem.compiler-semantic-source-index-release!
                  (&mut semantic-index))
                (set! semantic-index (sem.compiler-semantic-source-index-empty)))
              (lsp-workspace-semantic-cache-install!
                cache
                source
                fingerprint
                source-len
                semantic-index))
            1)))]))

(define (lsp-workspace-semantic-cache-refresh!
  [cache : (&mut cache lvf.LspWorkspaceSemanticCache)]
  [workspace : (& workspace lvf.LspWorkspaceIndex)]
  [docs : (& docs lsp_document_vec.Vec)]
  [stdlib-roots : (& lsp_svec.Vec)])
  (:cold) : i64
  (let
    [context-key : String
      (lsp-workspace-semantic-context-key workspace stdlib-roots)]
    [source-checks : i64 0]
    (unless
      (string.eq cache.context-key context-key)
      (lsp-workspace-semantic-cache-release-all! cache)
      (set! cache.context-key (string.copy (& context-key))))
    (let
      [prune-index : i64 0]
      (while (< prune-index cache.len)
        (let
          [live-index : i64
            (lsp-workspace-sources-find-uri
              (& workspace.sources)
              (& (array-ref cache.slots prune-index).uri))]
          (if (and
            (>= live-index 0)
            (not
              (__tl-project-field
                (lsp-workspace-sources-get (& workspace.sources) live-index)
                overlay)))
            (+= prune-index 1)
            (lsp-workspace-semantic-cache-remove-index! cache prune-index)))))
    (when
      (<
        (array-length cache.slots)
        (lsp-workspace-sources-len (& workspace.sources)))
      (let
        [bigger : (__tl_dyn-array lvf.LspWorkspaceSemanticCacheEntry)
          (__tl_make-array
            lvf.LspWorkspaceSemanticCacheEntry
            (lsp-workspace-sources-len (& workspace.sources)))]
        (for [copy-index (iterator.range 0 cache.len)]
          (unsafe
            (ptr-write!
              (ptr-offset (__tl_array-data bigger) copy-index)
              (array-ref cache.slots copy-index))))
        (set! cache.slots bigger)))
    (for [source-index
      (iterator.range 0 (lsp-workspace-sources-len (& workspace.sources)))]
      (let
        [source : lvf.LspWorkspaceSource
          (lsp-workspace-source-copy
            (lsp-workspace-sources-get (& workspace.sources) source-index))]
        (unless
          source.overlay
          (+=
            source-checks
            (lsp-workspace-semantic-cache-refresh-source!
              cache
              source
              docs
              stdlib-roots
              workspace)))))
    source-checks))

;; Refresh returns a new arena-swapped state. A cold call checks each missing or
;; stale unopened entry once; a warm call performs fingerprint validation but
;; reports zero source checks and retains the same bounded owners.
(define (lsp-server-state-refresh-semantic-cache
  [state : (& state lvf.LspServerState)]
  [stdlib-roots : lsp_svec.Vec])
  (:cold) : lvf.LspServerState
  (lsp-server-state-refresh-semantic-cache-ref state (& stdlib-roots)))

(define (lsp-server-state-refresh-semantic-cache-ref
  [state : (& state lvf.LspServerState)]
  [stdlib-roots : (& lsp_svec.Vec)])
  (:cold) : lvf.LspServerState
  (let
    [previous : i64 (arena.tl_arena_current)]
    [owner : i64 (arena.tl_arena_make)]
    [_install : unit
      (unsafe
        (arena.tl_arena_set owner))]
    [draft : lvf.LspServerState (lsp-server-state-copy-in-current state)]
    [source-checks : i64
      (lsp-workspace-semantic-cache-refresh!
        (&mut draft.semantic-cache)
        (& draft.workspace)
        draft.documents
        stdlib-roots)]
    [next : lvf.LspServerState
      (lsp-server-state-finish-swap state draft owner previous)]
    (set! next.semantic-cache.source-checks source-checks)
    next))

(define (lsp-workspace-semantic-fact-fallback)
  (:cold) : lvf.LspWorkspaceSemanticFact
  (lvf.LspWorkspaceSemanticFact
    ""
    false
    -1
    Definition
    ""
    Value
    (sem.CompilerSemanticSpan "" -1 -1 (ast.ast-source-span 1 1 1 1) -1 -1)
    false))

(define (lsp-workspace-semantic-facts-get
  [facts : (& facts LspWorkspaceSemanticQuery)]
  [index : i64])
  (:cold) : lvf.LspWorkspaceSemanticFact
  (if (and (>= index 0) (< index facts.len))
    (owned_view.compiler-owned-array-element-shared-view facts.slots index)
    (lsp-workspace-semantic-fact-fallback)))

(define (lsp-workspace-semantic-facts-contain?
  [facts : (& facts LspWorkspaceSemanticQuery)]
  [candidate : (& candidate lvf.LspWorkspaceSemanticFact)])
  (:cold) : bool
  (let
    [index : i64 0]
    [found : bool false]
    (while (and (< index facts.len) (not found))
      (let
        [existing : (& facts lvf.LspWorkspaceSemanticFact)
          (& (array-ref facts.slots index))]
        (when
          (and
            (string.eq candidate.span.path existing.span.path)
            (= candidate.span.start-byte existing.span.start-byte)
            (= candidate.span.end-byte existing.span.end-byte)
            (match candidate.role
              [(Definition)
                (match existing.role
                  [(Definition) true]
                  [_ false])]
              [(Use)
                (match existing.role
                  [(Use) true]
                  [_ false])]))
          (set! found true))
        (+= index 1)))
    found))

(define (lsp-workspace-semantic-role-order
  [role : (& role sem.CompilerSemanticRecordRole)])
  (:cold) : i64
  (match (deref role)
    [(Definition) 0]
    [(Use) 1]))

(define (lsp-workspace-semantic-fact-less?
  [left : (& left lvf.LspWorkspaceSemanticFact)]
  [right : (& right lvf.LspWorkspaceSemanticFact)])
  (:cold) : bool
  (cond
    [(not (string.eq left.uri right.uri))
      (stdlib.sort.string-less-borrowed? (& left.uri) (& right.uri))]
    [(< left.span.start-byte right.span.start-byte) true]
    [(> left.span.start-byte right.span.start-byte) false]
    [(< left.span.end-byte right.span.end-byte) true]
    [(> left.span.end-byte right.span.end-byte) false]
    [else
      (<
        (lsp-workspace-semantic-role-order (& left.role))
        (lsp-workspace-semantic-role-order (& right.role)))]))

;; Insert new facts directly into deterministic provider order. The candidate
;; is independent of the result storage, so shifting the live prefix cannot
;; alias or overwrite it.
(define (lsp-workspace-semantic-facts-insert!
  [facts : (&mut facts LspWorkspaceSemanticQuery)]
  [candidate : lvf.LspWorkspaceSemanticFact])
  (:cold) : unit
  (unless
    (lsp-workspace-semantic-facts-contain? facts candidate)
    (when
      (>= facts.len (array-length facts.slots))
      (let
        [old-cap : i64 (array-length facts.slots)]
        [new-cap : i64
          (if (< old-cap 16)
            16
            (* old-cap 2))]
        [bigger : (__tl_dyn-array lvf.LspWorkspaceSemanticFact)
          (__tl_make-array lvf.LspWorkspaceSemanticFact new-cap)]
        (for [copy-index (iterator.range 0 facts.len)]
          (unsafe
            (ptr-write!
              (ptr-offset (__tl_array-data bigger) copy-index)
              (array-ref facts.slots copy-index))))
        (set! facts.slots bigger)))
    (let
      [position : i64 0]
      [write : i64 facts.len]
      (while (and
        (< position facts.len)
        (not
          (lsp-workspace-semantic-fact-less?
            (& candidate)
            (& (array-ref facts.slots position)))))
        (+= position 1))
      ;; Rotate the candidate in: each later fact moves up one slot into the
      ;; unused slot at `write`, whose stale value is dropped.
      (let
        [carry : lvf.LspWorkspaceSemanticFact candidate]
        [cursor : i64 position]
        (while (<= cursor write)
          (set! carry (replace! (array-ref facts.slots cursor) carry))
          (+= cursor 1)))
      (+= facts.len 1))))

(define (lsp-workspace-semantic-facts-add-index!
  [facts : (&mut facts LspWorkspaceSemanticQuery)]
  [semantic-index : (& semantic-index sem.CompilerSemanticSourceIndex)]
  [docs : (& docs lsp_document_vec.Vec)]
  [canonical-key : (& canonical-key str)])
  (:cold) : unit
  (for [record-index
    (iterator.range 0 (sem.compiler-semantic-source-index-len semantic-index))]
    (let
      [record : sem.CompilerSemanticRecord
        (sem.compiler-semantic-source-index-get semantic-index record-index)]
      [record-key : String
        (sem.compiler-semantic-source-index-record-canonical-key
          semantic-index
          (& record))]
      (when
        (and
          (> (string.string-length canonical-key) 0)
          (string.eq canonical-key record-key))
        (let
          [path : String
            (if (> (string.string-length record.span.path) 0)
              (lsp-normalized-absolute-path record.span.path)
              "")]
          [doc-index : i64
            (if (> (string.string-length path) 0)
              (lsp-documents-find-path-index docs path)
              -1)]
          [open : bool (>= doc-index 0)]
          [version : i64
            (if open
              (let
                [view : (& docs (Slice lvf.LspDocument))
                  (lsp_document_vec.view docs)]
                (array-ref view doc-index).version)
              -1)]
          [candidate : lvf.LspWorkspaceSemanticFact
            (lvf.LspWorkspaceSemanticFact
              (if (> (string.string-length path) 0)
                (lsp-path-to-file-uri path)
                "")
              open
              version
              (match record.role
                [(Definition) Definition]
                [(Use) Use])
              (string.copy (& record.display-name))
              (match record.kind
                [(Value) Value]
                [(Function) Function]
                [(Macro) Macro]
                [(ExternValue) ExternValue]
                [(ExternFunction) ExternFunction]
                [(Struct) Struct]
                [(Enum) Enum]
                [(Module) Module]
                [(Field) Field]
                [(EnumMember) EnumMember]
                [(Parameter) Parameter]
                [(Local) Local])
              (sem.CompilerSemanticSpan
                (string.copy (& path))
                record.span.start-byte
                record.span.end-byte
                (ast.ast-source-span
                  (cast record.span.source.start-line : i64)
                  (cast record.span.source.start-col : i64)
                  (cast record.span.source.end-line : i64)
                  (cast record.span.source.end-col : i64))
                record.span.utf16-start-col
                record.span.utf16-end-col)
              record.editable)]
          (lsp-workspace-semantic-facts-insert! facts candidate))))))

(define (lsp-document-semantic-canonical-key-at
  [doc : (& doc lvf.LspDocument)]
  [byte-position : i64])
  (:cold) : String
  (let
    [record-index : i64 (lsp-document-semantic-record-at doc byte-position)]
    (if (< record-index 0)
      ""
      (let
        [record : sem.CompilerSemanticRecord
          (sem.compiler-semantic-source-index-get
            (& doc.semantic.index)
            record-index)]
        (sem.compiler-semantic-source-index-record-canonical-key
          (& doc.semantic.index)
          (& record))))))

;; Read-only provider boundary. It never checks source: missing or stale disk
;; entries are omitted and reported as refreshable, while current partial or
;; unavailable open/negative entries are reported as currently incomplete.
(define (lsp-workspace-semantic-query
  [state : (& state lvf.LspServerState)]
  [stdlib-roots : (& stdlib-roots lsp_svec.Vec)]
  [canonical-key : (& canonical-key str)])
  (:cold) : LspWorkspaceSemanticQuery
  (let
    [facts : LspWorkspaceSemanticQuery
      (LspWorkspaceSemanticQuery
        (__tl_make-array lvf.LspWorkspaceSemanticFact 0)
        0
        0)]
    ;; 0 complete, 1 refreshable, 2 currently incomplete.
    [completeness : i64 0]
    [doc-index : i64 0]
    [source-index : i64 0]
    [context-current : bool
      (string.eq
        state.semantic-cache.context-key
        (lsp-workspace-semantic-context-key (& state.workspace) stdlib-roots))]
    ;; Open buffers are authoritative and scanned first, so exact duplicate
    ;; dependency records from unopened entry closures collapse onto them.
    (while (< doc-index (lsp_document_vec.len (& state.documents)))
      (let
        [view : (& state (Slice lvf.LspDocument))
          (lsp_document_vec.view (& state.documents))]
        [doc : (& state lvf.LspDocument) (& (array-ref view doc-index))]
        (match (lsp-document-semantic-snapshot-status doc)
          [(Current _ complete)
            (lsp-workspace-semantic-facts-add-index!
              (&mut facts)
              (& doc.semantic.index)
              (& state.documents)
              canonical-key)
            (unless complete (set! completeness 2))]
          [_ (set! completeness 2)])
        (+= doc-index 1)))
    (while (<
      source-index
      (lsp-workspace-sources-len (& state.workspace.sources)))
      (let
        [source : lvf.LspWorkspaceSource
          (lsp-workspace-sources-get (& state.workspace.sources) source-index)]
        (unless
          source.overlay
          (let
            [cache-index : i64
              (if context-current
                (lsp-workspace-semantic-cache-find-uri
                  (& state.semantic-cache)
                  source.uri)
                -1)]
            (if (< cache-index 0)
              (when (= completeness 0) (set! completeness 1))
              (let
                [entry : (& state lvf.LspWorkspaceSemanticCacheEntry)
                  (& (array-ref state.semantic-cache.slots cache-index))]
                (match (io.try-read-file (& source.path))
                  [(ErrIoBytes _)
                    (when (= completeness 0) (set! completeness 1))]
                  [(OkIoBytes contents)
                    (let
                      [text : String (byte_buf.to-string contents)]
                      [fingerprint : i64
                        (lsp-workspace-semantic-source-fingerprint text)]
                      [source-len : i64 (string.string-length text)]
                      (if (or
                        (!= fingerprint entry.source-fingerprint)
                        (!= source-len entry.source-len))
                        (when (= completeness 0) (set! completeness 1))
                        (if (> entry.index.owner-arena 0)
                          (begin
                            (lsp-workspace-semantic-facts-add-index!
                              (&mut facts)
                              (& entry.index)
                              (& state.documents)
                              canonical-key)
                            (unless
                              (sem.compiler-semantic-source-index-complete?
                                (& entry.index))
                              (set! completeness 2)))
                          (set! completeness 2))))])))))
        (+= source-index 1)))
    (set! facts.completeness completeness)
    facts))

(define (lsp-workspace-semantic-fact-real-location?
  [fact : (& lvf.LspWorkspaceSemanticFact)])
  (:cold) : bool
  (and
    (> (string.string-length fact.uri) 0)
    (> (string.string-length fact.span.path) 0)
    (>= fact.span.start-byte 0)
    (> fact.span.end-byte fact.span.start-byte)
    (> fact.span.source.start-line 0)
    (> fact.span.source.start-col 0)
    (> fact.span.source.end-line 0)
    (> fact.span.source.end-col 0)
    (> fact.span.utf16-start-col 0)
    (> fact.span.utf16-end-col 0)))

(define (lsp-workspace-semantic-fact-definition?
  [fact : (& fact lvf.LspWorkspaceSemanticFact)])
  (:cold) : bool
  (match fact.role
    [(Definition) true]
    [(Use) false]))

(define (lsp-reference-location [fact : lvf.LspWorkspaceSemanticFact])
  (:cold) : json.Json
  (lsp-json-obj
    "uri"
    (JsonString fact.uri)
    "range"
    (lsp-json-obj
      "start"
      (lsp-semantic-span-position (& fact.span) true)
      "end"
      (lsp-semantic-span-position (& fact.span) false))))

(define (lsp-reference-result-json
  [query : (& query LspWorkspaceSemanticQuery)]
  [include-declaration : bool])
  (:cold) : json.Json
  (let
    [index : i64 (- query.len 1)]
    [locations : json.JsonSeq (json.list-empty)]
    (while (>= index 0)
      (let
        [fact : lvf.LspWorkspaceSemanticFact
          (lsp-workspace-semantic-facts-get query index)]
        (when
          (and
            (lsp-workspace-semantic-fact-real-location? (& fact))
            (or
              include-declaration
              (not (lsp-workspace-semantic-fact-definition? fact))))
          (set!
            locations
            (lsp-json-list-cons (lsp-reference-location fact) locations)))
        (-= index 1)))
    (lsp-json-array locations)))

(define (lsp-rename-bounds-real? [start : i64] [end : i64] [text : (& str)])
  (:cold) : bool
  (and (>= start 0) (> end start) (<= end (string.string-length text))))

;; Value/function facts preserve a whole qualified token for navigation. A
;; rename edits only its final identifier component; aliases have a different
;; source spelling and therefore keep their exact alias span. Returns the start
;; byte of that final component, or -1 when the span is kept as is.
(define (lsp-rename-component-start
  [span : (& sem.CompilerSemanticSpan)]
  [display-name : (& display-name str)]
  [text : (& text str)])
  (:cold) : i64
  (if (not (lsp-rename-bounds-real? span.start-byte span.end-byte text))
    -1
    (let
      [name-len : i64 (string.string-length display-name)]
      [candidate-start : i64 (- span.end-byte name-len)]
      [suffix : bool
        (and
          (> name-len 0)
          (>= candidate-start span.start-byte)
          (string.eq
            (string.substring text candidate-start name-len)
            display-name))]
      [component : bool
        (and
          suffix
          (or
            (= candidate-start span.start-byte)
            (= (string.string-ref text (- candidate-start 1)) '.')
            (= (string.string-ref text (- candidate-start 1)) '/')))]
      (if component
        candidate-start
        -1))))

(define (lsp-rename-effective-span
  [span : sem.CompilerSemanticSpan]
  [display-name : (& display-name str)]
  [text : (& text str)])
  (:cold) : sem.CompilerSemanticSpan
  (let
    [candidate-start : i64
      (lsp-rename-component-start (& span) display-name text)]
    (if (< candidate-start 0)
      span
      (let
        [name-len : i64 (- span.end-byte candidate-start)]
        [source : ast.AstSourceSpan span.source]
        [end-line : i64 (ast.ast-source-span-end-line source)]
        [end-col : i64 (ast.ast-source-span-end-col source)]
        (sem.CompilerSemanticSpan
          (string.copy (& span.path))
          candidate-start
          span.end-byte
          (ast.ast-source-span end-line (- end-col name-len) end-line end-col)
          (- span.utf16-end-col name-len)
          span.utf16-end-col)))))

(define (lsp-rename-bounds-text [start : i64] [end : i64] [text : (& str)])
  (:cold) : String
  (if (lsp-rename-bounds-real? start end text)
    (string.substring text start (- end start))
    ""))

(define (lsp-rename-target-at
  [doc : (& doc lvf.LspDocument)]
  [byte-position : i64])
  (:cold) : LspRenameTargetLookup
  (match (lsp-document-semantic-snapshot-status doc)
    [(Current _ complete)
      (if (not complete)
        Missing
        (let
          [index : sem.CompilerSemanticSourceIndex doc.semantic.index]
          [best-width : i64 999999999]
          [result : LspRenameTargetLookup Missing]
          [source-text : String (string.copy (& doc.text))]
          (for [record-index
            (iterator.range
              0
              (sem.compiler-semantic-source-index-len (& index)))]
            (let
              [record : sem.CompilerSemanticRecord
                (sem.compiler-semantic-source-index-get (& index) record-index)]
              [component-start : i64
                (lsp-rename-component-start
                  (& record.span)
                  record.display-name
                  source-text)]
              [edit-start : i64
                (if (< component-start 0)
                  record.span.start-byte
                  component-start)]
              [edit-end : i64 record.span.end-byte]
              [width : i64 (- edit-end edit-start)]
              (when
                (and
                  (lsp-semantic-record-exact-editable? record)
                  (string.eq
                    (lsp-normalized-absolute-path
                      (string.copy (& record.span.path)))
                    (lsp-normalized-absolute-path (string.copy (& doc.path))))
                  (lsp-rename-bounds-real? edit-start edit-end source-text)
                  (>= byte-position edit-start)
                  (< byte-position edit-end)
                  (< width best-width))
                (let
                  [canonical-key : String
                    (sem.compiler-semantic-source-index-record-canonical-key
                      (& index)
                      (& record))]
                  [surface-name : String
                    (lsp-rename-bounds-text edit-start edit-end source-text)]
                  (when
                    (and
                      (> (string.string-length canonical-key) 0)
                      (> (string.string-length surface-name) 0))
                    (set! best-width width)
                    (set!
                      result
                      (Found
                        (LspRenameTarget
                          canonical-key
                          surface-name
                          record.kind
                          (lsp-rename-effective-span
                            record.span
                            record.display-name
                            source-text)))))))))
          result))]
    [_ Missing]))

(define (lsp-rename-source-for-fact
  [state : (& state lvf.LspServerState)]
  [fact : (& fact lvf.LspWorkspaceSemanticFact)])
  (:cold) : LspRenameSourceLookup
  (let
    [doc-index : i64
      (lsp-documents-find-path-index (& state.documents) fact.span.path)]
    (if (>= doc-index 0)
      (let
        [view : (& state (Slice lvf.LspDocument))
          (lsp_document_vec.view (& state.documents))]
        [doc : (& state lvf.LspDocument) (& (array-ref view doc-index))]
        (Found (string.copy (& doc.text))))
      (match (io.try-read-file (& fact.span.path))
        [(OkIoBytes contents) (Found (byte_buf.to-string contents))]
        [(ErrIoBytes _) Missing]))))

(define (lsp-rename-fact-surface-span
  [fact : lvf.LspWorkspaceSemanticFact]
  [text : (& text str)])
  (:cold) : sem.CompilerSemanticSpan
  (lsp-rename-effective-span fact.span fact.display-name text))

;; The start byte of the fact's rename surface; it ends at the fact span's end.
(define (lsp-rename-fact-surface-start
  [fact : (& lvf.LspWorkspaceSemanticFact)]
  [text : (& text str)])
  (:cold) : i64
  (let
    [component-start : i64
      (lsp-rename-component-start (& fact.span) fact.display-name text)]
    (if (< component-start 0)
      fact.span.start-byte
      component-start)))

(define (lsp-rename-fact-selected?
  [fact : (& lvf.LspWorkspaceSemanticFact)]
  [text : (& text str)]
  [surface-name : (& surface-name str)])
  (:cold) : bool
  (string.eq
    (lsp-rename-bounds-text
      (lsp-rename-fact-surface-start fact text)
      fact.span.end-byte
      text)
    surface-name))

(define (lsp-rename-module-kind?
  [kind : (& kind sem.CompilerSemanticSymbolKind)])
  (:cold) : bool
  (match (deref kind)
    [(Module) true]
    [_ false]))

(define (lsp-rename-path-leaf-start [path : (& path str)] [name : (& str)])
  (:cold) : i64
  (let
    [path-len : i64 (string.string-length path)]
    [leaf-len : i64 (+ (string.string-length name) 3)]
    [start : i64 (- path-len leaf-len)]
    (if (and
      (>= start 0)
      (string.eq
        (string.substring path start leaf-len)
        (string.concat3-borrowed name ".tl" ""))
      (or
        (= start 0)
        (= (string.string-ref path (- start 1)) '/')
        (= (string.string-ref path (- start 1)) '\\')))
      start
      -1)))

(define (lsp-rename-module-new-path
  [path : (& path str)]
  [old-name : (& str)]
  [new-name : (& str)])
  (:cold) : String
  (let
    [start : i64 (lsp-rename-path-leaf-start path old-name)]
    (if (< start 0)
      ""
      (string.concat3-borrowed (string.substring path 0 start) new-name ".tl"))))

;; Keep workspace-boundary and filesystem-probe decisions deterministic and
;; directly testable. Callers pass a dummy successful probe for an outside
;; path; the value is ignored, so no filesystem access occurs in that branch.
(define (lsp-rename-module-move-from-probe
  [old-path : String]
  [new-path : String]
  [inside-workspace : bool]
  [probe : io.ResultIoBool])
  (:cold) : LspRenameModuleMoveLookup
  (if (not inside-workspace)
    (Err "Renamed module path would leave the editable workspace")
    (match probe
      [(ErrIoBool _) (Err "Cannot validate the renamed module destination")]
      [(OkIoBool exists)
        (if exists
          (Err "Renamed module source path already exists")
          (Ok (Found old-path new-path)))])))

;; A real module declaration is source-addressed by its final component. Its
;; file must move after all TextDocumentEdits have applied to the old URI;
;; selected import aliases have no matching source leaf and therefore need no
;; resource operation.
(define (lsp-rename-module-move
  [state : (& state lvf.LspServerState)]
  [query : (& query LspWorkspaceSemanticQuery)]
  [target : (& LspRenameTarget)]
  [new-name : (& str)])
  (:cold) : LspRenameModuleMoveLookup
  (if (not (lsp-rename-module-kind? (& target.kind)))
    (Ok Missing)
    (let
      [old-path : String ""]
      [new-path : String ""]
      (for [index (iterator.range 0 query.len)]
        (let
          [fact : lvf.LspWorkspaceSemanticFact
            (lsp-workspace-semantic-facts-get query index)]
          (when
            (and
              (lsp-workspace-semantic-fact-definition? fact)
              (lsp-rename-module-kind? (& fact.kind))
              (>=
                (lsp-rename-path-leaf-start fact.span.path target.surface-name)
                0))
            (match (lsp-rename-source-for-fact state fact)
              [(Found text)
                (when
                  (lsp-rename-fact-selected? (& fact) text target.surface-name)
                  (let
                    [candidate : String
                      (lsp-rename-module-new-path
                        fact.span.path
                        target.surface-name
                        new-name)]
                    (cond
                      [(= (string.string-length old-path) 0)
                        (set! old-path (string.copy (& fact.span.path)))
                        (set! new-path candidate)]
                      [(not (string.eq old-path fact.span.path))
                        (return
                          (Err
                            "Rename resolves to multiple module source files"))]
                      [else unit])))]
              [(Missing) unit]))))
      (if (= (string.string-length old-path) 0)
        (Ok Missing)
        (match (lsp-workspace-root-for-path
          (& state.workspace.roots)
          new-path
          false)
          [(Missing)
            (lsp-rename-module-move-from-probe
              old-path
              new-path
              false
              (OkIoBool false))]
          [(Found _)
            (let
              [probe : io.ResultIoBool (io.try-file-exists? (& new-path))]
              (lsp-rename-module-move-from-probe old-path new-path true probe))])))))

(define (lsp-rename-space-list-contains? [items : String] [name : (& name str)])
  (:cold) : bool
  (let
    [len : i64 (string.string-length items)]
    [name-len : i64 (string.string-length name)]
    [index : i64 0]
    (while (<= (+ index name-len) len)
      (if (and
        (or (= index 0) (= (string.string-ref items (- index 1)) ' '))
        (or
          (= (+ index name-len) len)
          (= (string.string-ref items (+ index name-len)) ' '))
        (string.is-string-prefix-at (& items) name index))
        (return true)
        (+= index 1)))
    false))

(define (lsp-rename-valid-new-name? [name : (& name str)])
  (:cold) : bool
  (let
    [len : i64 (string.string-length name)]
    [index : i64 0]
    [valid : bool (> len 0)]
    (when
      (and
        valid
        (or
          (and
            (>= (string.string-ref name 0) '0')
            (<= (string.string-ref name 0) '9'))
          (string.eq name "_")
          (string.contains name ".")
          (string.contains name ":")))
      (set! valid false))
    (while (and valid (< index len))
      (if (lsp-ident-char? (string.string-ref name index))
        (+= index 1)
        (set! valid false)))
    (and
      valid
      (not
        (lsp-rename-space-list-contains?
          (string.concat3-borrowed
            (lsp-completion-keywords)
            " "
            (string.concat3-borrowed
              (lsp-completion-types)
              " "
              "true false unit"))
          name)))))

(define (lsp-rename-valid-new-name-for-target?
  [target : (& target LspRenameTarget)]
  [name : (& name str)])
  (:cold) : bool
  (and
    (lsp-rename-valid-new-name? name)
    (if (lsp-rename-module-kind? (& target.kind))
      (not (string.contains name "/"))
      true)))

(define (lsp-rename-fact-workspace-editable?
  [state : (& state lvf.LspServerState)]
  [fact : (& lvf.LspWorkspaceSemanticFact)])
  (:cold) : bool
  (and
    fact.editable
    (lsp-workspace-semantic-fact-real-location? fact)
    (if fact.open
      (>= fact.version 0)
      (match (lsp-workspace-root-for-path
        (& state.workspace.roots)
        (& fact.span.path)
        true)
        [(Found _) true]
        [(Missing) false]))))

(define (lsp-rename-fact-collision-in-index?
  [index : (& index sem.CompilerSemanticSourceIndex)]
  [fact : (& lvf.LspWorkspaceSemanticFact)]
  [canonical-key : (& canonical-key str)]
  [new-name : (& new-name str)])
  (:cold) : bool
  (sem.compiler-semantic-source-index-rename-collision?
    index
    canonical-key
    (& fact.span.path)
    fact.span.start-byte
    fact.span.end-byte
    new-name))

(define (lsp-rename-fact-collision?
  [state : (& state lvf.LspServerState)]
  [fact : (& lvf.LspWorkspaceSemanticFact)]
  [canonical-key : (& canonical-key str)]
  [new-name : (& new-name str)])
  (:cold) : bool
  (for [doc-index (iterator.range 0 (lsp_document_vec.len (& state.documents)))]
    (let
      [view : (& state (Slice lvf.LspDocument))
        (lsp_document_vec.view (& state.documents))]
      [doc : (& state lvf.LspDocument) (& (array-ref view doc-index))]
      (when
        (lsp-rename-fact-collision-in-index?
          (& doc.semantic.index)
          fact
          canonical-key
          new-name)
        (return true))))
  (for [cache-index (iterator.range 0 state.semantic-cache.len)]
    (when
      (lsp-rename-fact-collision-in-index?
        (& (array-ref state.semantic-cache.slots cache-index).index)
        fact
        canonical-key
        new-name)
      (return true)))
  false)

(define (lsp-rename-validate-query
  [state : (& state lvf.LspServerState)]
  [query : (& query LspWorkspaceSemanticQuery)]
  [target : (& target LspRenameTarget)]
  [new-name : (& str)]
  [check-collisions : bool])
  (:cold) : LspRenameValidation
  (if (!= query.completeness 0)
    (Err "Workspace semantic rename information is currently incomplete")
    (let
      [index : i64 0]
      [selected : i64 0]
      [definitions : i64 0]
      [error : String ""]
      (while (and (< index query.len) (= (string.string-length error) 0))
        (let
          [fact : lvf.LspWorkspaceSemanticFact
            (lsp-workspace-semantic-facts-get query index)]
          (match (lsp-rename-source-for-fact state fact)
            [(Missing)
              (when
                (string.eq fact.display-name target.surface-name)
                (set! error "A rename occurrence has no current source text"))]
            [(Found text)
              (when
                (lsp-rename-fact-selected? (& fact) text target.surface-name)
                (+= selected 1)
                (when
                  (lsp-workspace-semantic-fact-definition? fact)
                  (+= definitions 1))
                (cond
                  [(not (lsp-rename-fact-workspace-editable? state (& fact)))
                    (set!
                      error
                      "Rename would modify generated, stale, or non-workspace source")]
                  [(not
                      (lsp-rename-bounds-real?
                        (lsp-rename-fact-surface-start (& fact) text)
                        fact.span.end-byte
                        text))
                    (set! error "Rename occurrence has an invalid source range")]
                  [(and
                      check-collisions
                      (lsp-rename-fact-collision?
                        state
                        (& fact)
                        target.canonical-key
                        new-name))
                    (set! error "New name collides with a visible binding")]
                  [else unit]))])
          (+= index 1)))
      (cond
        [(> (string.string-length error) 0) (Err error)]
        [(= selected 0) (Err "No editable rename occurrences were found")]
        [(= definitions 0) (Err "Rename target has no editable definition")]
        [else (Ok selected)]))))

(define (lsp-rename-text-edit
  [span : sem.CompilerSemanticSpan]
  [new-name : (& str)])
  (:cold) : json.Json
  (lsp-json-obj
    "range"
    (lsp-json-obj
      "start"
      (lsp-semantic-span-position (& span) true)
      "end"
      (lsp-semantic-span-position (& span) false))
    "newText"
    (JsonString (string.copy new-name))))

(define (lsp-rename-document-edit
  [uri : String]
  [open : bool]
  [version : i64]
  [edits : json.JsonSeq])
  (:cold) : json.Json
  (lsp-json-obj
    "textDocument"
    (lsp-json-obj
      "uri"
      (JsonString uri)
      "version"
      (if open
        (lsp-json-number version)
        JsonNull))
    "edits"
    (lsp-json-array edits)))

(define (lsp-rename-file-operation [old-path : String] [new-path : String])
  (:cold) : json.Json
  (lsp-json-obj
    "kind"
    (JsonString "rename")
    "oldUri"
    (JsonString (lsp-path-to-file-uri old-path))
    "newUri"
    (JsonString (lsp-path-to-file-uri new-path))))

(define (lsp-rename-append-module-move
  [changes : json.JsonSeq]
  [module-move : LspRenameModuleMove])
  (:cold) : json.JsonSeq
  (match module-move
    [(Found old-path new-path)
      (json.list-concat
        changes
        (lsp-json-list-cons
          (lsp-rename-file-operation old-path new-path)
          (json.list-empty)))]
    [(Missing) changes]))

(define (lsp-rename-workspace-edit
  [state : (& state lvf.LspServerState)]
  [query : (& query LspWorkspaceSemanticQuery)]
  [target : LspRenameTarget]
  [new-name : String]
  [module-move : LspRenameModuleMove])
  (:cold) : json.Json
  (let
    [index : i64 (- query.len 1)]
    [changes : json.JsonSeq (json.list-empty)]
    (while (>= index 0)
      (let
        [last : lvf.LspWorkspaceSemanticFact
          (lsp-workspace-semantic-facts-get query index)]
        [uri : String last.uri]
        [open : bool last.open]
        [version : i64 last.version]
        [edits : json.JsonSeq (json.list-empty)]
        [previous-start : i64 -1]
        [previous-end : i64 -1]
        (while (and
          (>= index 0)
          (string.eq (lsp-workspace-semantic-facts-get query index).uri uri))
          (let
            [fact : lvf.LspWorkspaceSemanticFact
              (lsp-workspace-semantic-facts-get query index)]
            (match (lsp-rename-source-for-fact state fact)
              [(Missing) unit]
              [(Found text)
                (when
                  (lsp-rename-fact-selected? (& fact) text target.surface-name)
                  (let
                    [span : sem.CompilerSemanticSpan
                      (lsp-rename-fact-surface-span fact text)]
                    (unless
                      (and
                        (= span.start-byte previous-start)
                        (= span.end-byte previous-end))
                      (set! previous-start span.start-byte)
                      (set! previous-end span.end-byte)
                      (set!
                        edits
                        (lsp-json-list-cons
                          (lsp-rename-text-edit span new-name)
                          edits)))))])
            (-= index 1)))
        (when
          (> (json.list-count-ref (& edits)) 0)
          (set!
            changes
            (lsp-json-list-cons
              (lsp-rename-document-edit uri open version edits)
              changes)))))
    (set! changes (lsp-rename-append-module-move changes module-move))
    (lsp-json-obj "documentChanges" (lsp-json-array changes))))

(define (lsp-prepare-rename-result [target : LspRenameTarget])
  (:cold) : json.Json
  (lsp-json-obj
    "range"
    (lsp-json-obj
      "start"
      (lsp-semantic-span-position (& target.edit-span) true)
      "end"
      (lsp-semantic-span-position (& target.edit-span) false))
    "placeholder"
    (JsonString target.surface-name)))

(define (lsp-server-state-initialize-workspaces
  [state : lvf.LspServerState]
  [message : json.Json]
  [options : (& cli_option.CliCompileOptions)])
  (:cold) : lvf.LspServerState
  (let
    [previous : i64 (arena.tl_arena_current)]
    [owner : i64 (arena.tl_arena_make)]
    [_install : unit
      (unsafe
        (arena.tl_arena_set owner))]
    [docs : lsp_document_vec.Vec (lsp-documents-copy state.documents)]
    [workspace : lvf.LspWorkspaceIndex
      (lvf.LspWorkspaceIndex
        (lsp-initialize-workspace-roots message)
        (lsp-workspace-sources-new)
        (cli_option.clone-cli-compile-options options))]
    [_clear-outline : unit
      (for [i (iterator.range 0 (lsp_document_vec.len (& docs)))]
        (set! (array-ref docs.slots i).outline ""))]
    [_build : unit (lsp-workspace-index-build-sources! (&mut workspace) docs)]
    [semantic-cache : lvf.LspWorkspaceSemanticCache
      (lsp-workspace-semantic-cache-copy state.semantic-cache)]
    [_invalidate : unit
      (lsp-workspace-semantic-cache-release-all! (&mut semantic-cache))]
    [draft : lvf.LspServerState
      (lvf.LspServerState 0 docs workspace semantic-cache)]
    (lsp-server-state-finish-swap state draft owner previous)))

(define lsp-workspace-symbol-result-limit : i64
  256)

(define (lsp-workspace-decl-row-fallback)
  (:cold) : lvf.LspWorkspaceDeclRow
  (lvf.LspWorkspaceDeclRow "" "" "" "" "" false false (lsp-decl-entry-fallback)))

(define (lsp-workspace-symbol-candidate-fallback)
  (:cold) : LspWorkspaceSymbolCandidate
  (LspWorkspaceSymbolCandidate 3 (lsp-workspace-decl-row-fallback)))

(define (lsp-workspace-symbol-results-new)
  (:cold) : LspWorkspaceSymbolResults
  (LspWorkspaceSymbolResults
    (__tl_make-array
      LspWorkspaceSymbolCandidate
      lsp-workspace-symbol-result-limit)
    0))

(define (lsp-workspace-symbol-results-len
  [results : (& results LspWorkspaceSymbolResults)])
  (:cold) : i64
  results.len)

(define (lsp-workspace-symbol-results-get
  [results : (& results LspWorkspaceSymbolResults)]
  [index : i64])
  (:cold) : LspWorkspaceSymbolCandidate
  (if (and (>= index 0) (< index results.len))
    (owned_view.compiler-owned-element-view (& results.slots) index)
    (lsp-workspace-symbol-candidate-fallback)))

(define (lsp-workspace-symbol-match-rank
  [name : (& name str)]
  [query : (& query str)])
  (:cold) : i64
  (cond
    [(= (string.string-length query) 0) 0]
    [(string.eq name query) 0]
    [(string.is-string-prefix-at name query 0) 1]
    [(string.contains name query) 2]
    [else -1]))

(define (lsp-workspace-symbol-candidate-less?
  [left : (& LspWorkspaceSymbolCandidate)]
  [right : (& LspWorkspaceSymbolCandidate)])
  (:cold) : bool
  (cond
    [(< left.rank right.rank) true]
    [(> left.rank right.rank) false]
    [(not (string.eq left.row.decl.name right.row.decl.name))
      (stdlib.sort.string-less-borrowed?
        (& left.row.decl.name)
        (& right.row.decl.name))]
    [(not (string.eq left.row.module right.row.module))
      (stdlib.sort.string-less-borrowed?
        (& left.row.module)
        (& right.row.module))]
    [(not (string.eq left.row.uri right.row.uri))
      (stdlib.sort.string-less-borrowed? (& left.row.uri) (& right.row.uri))]
    [(< left.row.decl.name-line right.row.decl.name-line) true]
    [(> left.row.decl.name-line right.row.decl.name-line) false]
    [else (< left.row.decl.name-col right.row.decl.name-col)]))

;; A source range is the stable editable identity. Overlapping workspace roots
;; are already URI-deduplicated by the index, and this final guard also keeps a
;; malformed duplicate summary from producing two protocol results.
(define (lsp-workspace-symbol-candidate-same?
  [left : (& LspWorkspaceSymbolCandidate)]
  [right : (& LspWorkspaceSymbolCandidate)])
  (:cold) : bool
  (and
    (string.eq left.row.uri right.row.uri)
    (string.eq left.row.decl.name right.row.decl.name)
    (= left.row.decl.name-line right.row.decl.name-line)
    (= left.row.decl.name-col right.row.decl.name-col)))

(define (lsp-workspace-symbol-results-contain?
  [results : (& results LspWorkspaceSymbolResults)]
  [candidate : (& candidate LspWorkspaceSymbolCandidate)])
  (:cold) : bool
  (let
    [index : i64 0]
    [found : bool false]
    (while (and (< index results.len) (not found))
      (when
        (lsp-workspace-symbol-candidate-same?
          candidate
          (& (array-ref results.slots index)))
        (set! found true))
      (+= index 1))
    found))

;; Insert into the sorted live prefix and retain only the best 256 candidates.
;; Since the cap is fixed by the protocol contract, this remains linear in the
;; number of indexed declarations and uses constant request-local storage.
(define (lsp-workspace-symbol-results-insert!
  [results : (&mut results LspWorkspaceSymbolResults)]
  [candidate : LspWorkspaceSymbolCandidate])
  (:cold) : unit
  (unless
    (lsp-workspace-symbol-results-contain? results candidate)
    (let
      [len : i64 results.len]
      [position : i64 0]
      (while (and
        (< position len)
        (not
          (lsp-workspace-symbol-candidate-less?
            (& candidate)
            (& (array-ref results.slots position)))))
        (+= position 1))
      (unless
        (>= position lsp-workspace-symbol-result-limit)
        (let
          [write : i64
            (if (< len lsp-workspace-symbol-result-limit)
              len
              (- lsp-workspace-symbol-result-limit 1))]
          ;; Rotate the candidate in: each later row moves up one slot and the
          ;; row pushed past `write` (an unused slot or the evicted last row)
          ;; is dropped.
          [carry : LspWorkspaceSymbolCandidate candidate]
          [cursor : i64 position]
          (while (<= cursor write)
            (set! carry (replace! (array-ref results.slots cursor) carry))
            (+= cursor 1))
          (when
            (< len lsp-workspace-symbol-result-limit)
            (set! results.len (+ len 1))))))))

(define (lsp-workspace-symbol-query
  [index : (& index lvf.LspWorkspaceIndex)]
  [query : String])
  (:cold) : LspWorkspaceSymbolResults
  (let
    [results : LspWorkspaceSymbolResults (lsp-workspace-symbol-results-new)]
    [sources : lvf.LspWorkspaceSources index.sources]
    (for [source-index
      (iterator.range 0 (lsp-workspace-sources-len (& sources)))]
      (let
        [source : lvf.LspWorkspaceSource
          (lsp-workspace-sources-get (& sources) source-index)]
        [decls (& source.decls)]
        (for [decl-index (iterator.range 0 (lsp_decl_vec.len decls))]
          (let
            [decl (lvf.lsp-decl-vec-ref decls decl-index)]
            [rank : i64 (lsp-workspace-symbol-match-rank decl.name query)]
            (when
              (>= rank 0)
              (lsp-workspace-symbol-results-insert!
                (&mut results)
                (LspWorkspaceSymbolCandidate
                  rank
                  (lvf.LspWorkspaceDeclRow
                    (string.copy (& source.root-uri))
                    (string.copy (& source.root-path))
                    (string.copy (& source.uri))
                    (string.copy (& source.path))
                    (string.copy (& source.module))
                    source.explicit-module
                    source.overlay
                    (lvf.lsp-decl-entry-clone decl)))))))))
    results))

(define (lsp-workspace-index-refresh-path!
  [index : (&mut index lvf.LspWorkspaceIndex)]
  [docs : (& docs lsp_document_vec.Vec)]
  [path : (& str)]
  [deleted : bool])
  (:cold) : unit
  (let
    [normalized : String (lsp-normalized-absolute-path path)]
    [uri : String (lsp-path-to-file-uri normalized)]
    [existing : i64 (lsp-workspace-sources-find-uri (& index.sources) (& uri))]
    [doc-index : i64 (lsp-documents-find-path-index docs normalized)]
    (if (>= doc-index 0)
      (let
        [view : (& docs (Slice lvf.LspDocument)) (lsp_document_vec.view docs)]
        [doc : (& docs lvf.LspDocument) (& (array-ref view doc-index))]
        [root : lvf.LspWorkspaceRootLookup
          (lsp-workspace-root-for-path (& index.roots) normalized false)]
        (lsp-workspace-index-set-text-source!
          index
          (& root)
          normalized
          (string.copy (& doc.text))
          true))
      (if deleted
        (when
          (>= existing 0)
          (lsp-workspace-sources-remove-index! (&mut index.sources) existing))
        (match (lsp-workspace-root-for-path (& index.roots) normalized true)
          [(Missing)
            (when
              (>= existing 0)
              (lsp-workspace-sources-remove-index!
                (&mut index.sources)
                existing))]
          [(Found root)
            (match (io.try-read-file (& normalized))
              [(OkIoBytes contents)
                (let
                  [text : String (byte_buf.to-string contents)]
                  (lsp-workspace-index-set-text-source!
                    index
                    (& (Found root))
                    normalized
                    text
                    false))]
              [(ErrIoBytes _)
                (when
                  (>= existing 0)
                  (lsp-workspace-sources-remove-index!
                    (&mut index.sources)
                    existing))])])))))

(define (lsp-workspace-index-refresh-documents!
  [index : (&mut index lvf.LspWorkspaceIndex)]
  [docs : (& docs lsp_document_vec.Vec)])
  (:cold) : unit
  (let
    [doc-index : i64 0]
    (while (< doc-index (lsp_document_vec.len docs))
      (let
        [view : (& docs (Slice lvf.LspDocument)) (lsp_document_vec.view docs)]
        [doc : (& docs lvf.LspDocument) (& (array-ref view doc-index))]
        (when
          (> (string.string-length (& doc.path)) 0)
          (lsp-workspace-index-refresh-path!
            index
            docs
            (string.copy (& doc.path))
            false))
        (+= doc-index 1)))))

(define (lsp-server-state-refresh-document-result
  [state : lvf.LspServerState]
  [result : LspDocumentHandleResult]
  [uri : String]
  [deleted : bool])
  (:cold) : LspHandleResult
  (match result
    [(Continue next-documents)
      (match (lsp-file-uri-to-path uri)
        [(Err _) (Continue state)]
        [(Ok path)
          (let
            [previous : i64 (arena.tl_arena_current)]
            [owner : i64 (arena.tl_arena_make)]
            [_install : unit
              (unsafe
                (arena.tl_arena_set owner))]
            [docs : lsp_document_vec.Vec (lsp-documents-copy next-documents)]
            [workspace : lvf.LspWorkspaceIndex
              (lsp-workspace-index-copy state.workspace)]
            [semantic-cache : lvf.LspWorkspaceSemanticCache
              (lsp-workspace-semantic-cache-copy state.semantic-cache)]
            [_refresh : unit
              (lsp-workspace-index-refresh-path!
                (&mut workspace)
                docs
                path
                deleted)]
            [_invalidate : unit
              (lsp-workspace-semantic-cache-invalidate-path!
                (&mut semantic-cache)
                path)]
            [draft : lvf.LspServerState
              (lvf.LspServerState 0 docs workspace semantic-cache)]
            (Continue (lsp-server-state-finish-swap state draft owner previous)))])]
    [(Exit next-documents)
      (match (lsp-server-state-refresh-document-result
        state
        (Continue next-documents)
        uri
        deleted)
        [(Continue next) (Exit next)]
        [(Exit next) (Exit next)])]))

(define (lsp-server-state-copy-document-result
  [state : lvf.LspServerState]
  [result : LspDocumentHandleResult]
  [refresh-documents : bool])
  (:cold) : LspHandleResult
  (match result
    [(Continue next-documents)
      (let
        [previous : i64 (arena.tl_arena_current)]
        [owner : i64 (arena.tl_arena_make)]
        [_install : unit
          (unsafe
            (arena.tl_arena_set owner))]
        [docs : lsp_document_vec.Vec (lsp-documents-copy next-documents)]
        [workspace : lvf.LspWorkspaceIndex
          (lsp-workspace-index-copy state.workspace)]
        [semantic-cache : lvf.LspWorkspaceSemanticCache
          (lsp-workspace-semantic-cache-copy state.semantic-cache)]
        [_refresh : unit
          (when
            refresh-documents
            (lsp-workspace-index-refresh-documents! (&mut workspace) docs))]
        [_invalidate : unit
          (when
            refresh-documents
            (lsp-workspace-semantic-cache-release-all! (&mut semantic-cache)))]
        [draft : lvf.LspServerState
          (lvf.LspServerState 0 docs workspace semantic-cache)]
        (Continue (lsp-server-state-finish-swap state draft owner previous)))]
    [(Exit next-documents)
      (match (lsp-server-state-copy-document-result
        state
        (Continue next-documents)
        refresh-documents)
        [(Continue next) (Exit next)]
        [(Exit next) (Exit next)])]))

(define (lsp-watched-files-refresh-items!
  [workspace : (&mut workspace lvf.LspWorkspaceIndex)]
  [semantic-cache : (&mut semantic-cache lvf.LspWorkspaceSemanticCache)]
  [docs : (& docs lsp_document_vec.Vec)]
  [items : json.JsonSeq])
  (:cold) : unit
  (let
    [count : i64 (json.list-count-ref (& items))]
    (for [index (iterator.range 0 count)]
      (match (json.list-get-index-owned (& items) index)
        [(JsonMissing) unit]
        [(JsonFound change)
          (match (lsp-json-string-field change "uri")
            [(Missing) unit]
            [(Ok uri)
              (match (lsp-file-uri-to-path uri)
                [(Err _) unit]
                [(Ok path)
                  (when
                    (string.eq (fs.extension (& path)) "tl")
                    (lsp-workspace-semantic-cache-invalidate-path!
                      semantic-cache
                      path)
                    (lsp-workspace-index-refresh-path!
                      workspace
                      docs
                      path
                      (= (lsp-json-int-field-default change "type" 2) 3)))])])]))))

(define (lsp-server-state-did-change-watched-files
  [state : (& state lvf.LspServerState)]
  [params : json.Json])
  (:cold) : lvf.LspServerState
  (let
    [previous : i64 (arena.tl_arena_current)]
    [owner : i64 (arena.tl_arena_make)]
    [_install : unit
      (unsafe
        (arena.tl_arena_set owner))]
    [draft : lvf.LspServerState (lsp-server-state-copy-in-current state)]
    [_refresh : unit
      (match (json.object-get params "changes")
        [(JsonMissing) unit]
        [(JsonFound changes)
          (match changes
            [(JsonArray items)
              (lsp-watched-files-refresh-items!
                (&mut draft.workspace)
                (&mut draft.semantic-cache)
                draft.documents
                (deref items))]
            [_ unit])])]
    (lsp-server-state-finish-swap state draft owner previous)))

(define (lsp-workspace-index-remove-root-uri!
  [workspace : (&mut workspace lvf.LspWorkspaceIndex)]
  [uri : String])
  (:cold) : unit
  (let
    [root-index : i64
      (lsp-workspace-roots-find-uri (& workspace.roots) (& uri))]
    (unless
      (< root-index 0)
      (lsp-workspace-roots-remove-index! (&mut workspace.roots) root-index)
      (let
        [source-index : i64 0]
        (while (<
          source-index
          (lsp-workspace-sources-len (& workspace.sources)))
          (let
            [source : lvf.LspWorkspaceSource
              (lsp-workspace-sources-get (& workspace.sources) source-index)]
            (if (string.eq source.root-uri uri)
              (lsp-workspace-sources-remove-index!
                (&mut workspace.sources)
                source-index)
              (+= source-index 1))))))))

(define (lsp-workspace-index-recover-live-paths!
  [workspace : (&mut workspace lvf.LspWorkspaceIndex)]
  [docs : (& docs lsp_document_vec.Vec)]
  [paths : lsp_svec.Vec])
  (:cold) : unit
  (for [index (iterator.range 0 (lsp_svec.len (& paths)))]
    (lsp-workspace-index-refresh-path!
      workspace
      docs
      (lsp_svec.get (& paths) index "")
      false)))

(define (lsp-workspace-index-remove-root!
  [workspace : (&mut workspace lvf.LspWorkspaceIndex)]
  [docs : (& docs lsp_document_vec.Vec)]
  [root : lvf.LspWorkspaceRoot])
  (:cold) : unit
  (let
    [paths : lsp_svec.Vec (lsp_svec.new)]
    (for [source-index
      (iterator.range 0 (lsp-workspace-sources-len (& workspace.sources)))]
      (let
        [source : lvf.LspWorkspaceSource
          (lsp-workspace-sources-get (& workspace.sources) source-index)]
        (when
          (string.eq source.root-uri root.uri)
          (lsp_svec.push-ref! (&mut paths) (string.copy (& source.path))))))
    (lsp-workspace-index-remove-root-uri! workspace root.uri)
    ;; Only paths whose owning root disappeared are reconsidered. They may
    ;; transfer to an overlapping remaining root, remain as open rootless
    ;; overlays, or disappear.
    (lsp-workspace-index-recover-live-paths! workspace docs paths)))

(define (lsp-workspace-index-adopt-rootless-overlays!
  [workspace : (&mut workspace lvf.LspWorkspaceIndex)]
  [docs : (& docs lsp_document_vec.Vec)]
  [root : (& root lvf.LspWorkspaceRoot)])
  (:cold) : unit
  (let
    [paths : lsp_svec.Vec (lsp_svec.new)]
    (for [source-index
      (iterator.range 0 (lsp-workspace-sources-len (& workspace.sources)))]
      (let
        [source : lvf.LspWorkspaceSource
          (lsp-workspace-sources-get (& workspace.sources) source-index)]
        (when
          (and
            (string.eq source.root-uri "")
            (package_source_core.package-source-path-location-eligible-for-root?
              root.path
              source.path))
          (lsp_svec.push-ref! (&mut paths) (string.copy (& source.path))))))
    (lsp-workspace-index-recover-live-paths! workspace docs paths)))

(define (lsp-workspace-index-add-root!
  [workspace : (&mut workspace lvf.LspWorkspaceIndex)]
  [docs : (& docs lsp_document_vec.Vec)]
  [root : lvf.LspWorkspaceRoot])
  (:cold) : unit
  (unless
    (>= (lsp-workspace-roots-find-uri (& workspace.roots) (& root.uri)) 0)
    (lsp-workspace-roots-push!
      (&mut workspace.roots)
      (owned_view.compiler-owned-shared-view root))
    (lsp-workspace-index-adopt-rootless-overlays! workspace docs root)
    ;; Discover only the added root. URI de-duplication preserves the first
    ;; root in client order when roots overlap.
    (lsp-workspace-index-build-root! workspace docs root)))

(define (lsp-workspace-folders-remove-items!
  [workspace : (&mut workspace lvf.LspWorkspaceIndex)]
  [docs : (& docs lsp_document_vec.Vec)]
  [items : json.JsonSeq])
  (:cold) : unit
  (let
    [count : i64 (json.list-count-ref (& items))]
    (for [index (iterator.range 0 count)]
      (match (json.list-get-index-owned (& items) index)
        [(JsonMissing) unit]
        [(JsonFound folder)
          (match (lsp-json-string-field folder "uri")
            [(Missing) unit]
            [(Ok uri)
              (match (lsp-workspace-root-from-uri uri)
                [(Missing) unit]
                [(Found root)
                  (lsp-workspace-index-remove-root! workspace docs root)])])]))))

(define (lsp-workspace-folders-add-items!
  [workspace : (&mut workspace lvf.LspWorkspaceIndex)]
  [docs : (& docs lsp_document_vec.Vec)]
  [items : json.JsonSeq])
  (:cold) : unit
  (let
    [count : i64 (json.list-count-ref (& items))]
    (for [index (iterator.range 0 count)]
      (match (json.list-get-index-owned (& items) index)
        [(JsonMissing) unit]
        [(JsonFound folder)
          (match (lsp-json-string-field folder "uri")
            [(Missing) unit]
            [(Ok uri)
              (match (lsp-workspace-root-from-uri uri)
                [(Missing) unit]
                [(Found root)
                  (lsp-workspace-index-add-root! workspace docs root)])])]))))

(define (lsp-workspace-folders-apply-event!
  [workspace : (&mut workspace lvf.LspWorkspaceIndex)]
  [docs : (& docs lsp_document_vec.Vec)]
  [event : json.Json])
  (:cold) : unit
  (let
    [added-key : String "added"]
    (match (json.object-get-value-owned-ref (& event) "removed")
      [(JsonMissing) unit]
      [(JsonFound removed)
        (match removed
          [(JsonArray items)
            (lsp-workspace-folders-remove-items! workspace docs (deref items))]
          [_ unit])])
    (match (json.object-get event (& added-key))
      [(JsonMissing) unit]
      [(JsonFound added)
        (match added
          [(JsonArray items)
            (lsp-workspace-folders-add-items! workspace docs (deref items))]
          [_ unit])])))

(define (lsp-server-state-did-change-workspace-folders
  [state : (& state lvf.LspServerState)]
  [params : json.Json])
  (:cold) : lvf.LspServerState
  (let
    [previous : i64 (arena.tl_arena_current)]
    [owner : i64 (arena.tl_arena_make)]
    [_install : unit
      (unsafe
        (arena.tl_arena_set owner))]
    [draft : lvf.LspServerState (lsp-server-state-copy-in-current state)]
    [_update : unit
      (match (json.object-get params "event")
        [(JsonMissing) unit]
        [(JsonFound event)
          (lsp-workspace-folders-apply-event!
            (&mut draft.workspace)
            draft.documents
            event)])]
    [_invalidate : unit
      (lsp-workspace-semantic-cache-release-all! (&mut draft.semantic-cache))]
    (lsp-server-state-finish-swap state draft owner previous)))

;; Helper: extract document from params
(define (lsp-get-document [params : json.Json] [docs : lsp_document_vec.Vec])
  (:cold) : LspDocumentLookup
  (lsp-get-document-ref (& params) (&mut docs)))

(define (lsp-get-document-ref
  [params : (& json.Json)]
  [docs : (&mut lsp_document_vec.Vec)])
  (:cold) : LspDocumentLookup
  (match (json.object-get-value-owned-ref params "textDocument")
    [(JsonFound document)
      (match (lsp-json-string-field document "uri")
        [(Ok uri) (lsp-documents-lookup-resynced docs uri)]
        [(Missing) Missing])]
    [(JsonMissing) Missing]))

(define (lsp-get-semantic-document
  [params : (& json.Json)]
  [docs : (&mut lsp_document_vec.Vec)])
  (:cold) : LspSemanticDocumentLookup
  (match (json.object-get-value-owned-ref params "textDocument")
    [(JsonMissing) Missing]
    [(JsonFound document)
      (match (lsp-json-string-field document "uri")
        [(Missing) Missing]
        [(Ok uri)
          (let
            [index : i64 (lsp-documents-find-index docs uri)]
            (if (>= index 0)
              (Found (lsp-document-refresh-from-disk docs index))
              Missing))])]))

;; --------------------------------------------------------------------------
;; Full semantic tokens (textDocument/semanticTokens/full).
;;
;; Lexical candidates come from the formatter's recovering, comment-preserving
;; lexer over the authoritative current text. Exact records are overlaid only
;; from a current document-owned semantic snapshot. A fixed-pass radix sort
;; keeps construction linear in source tokens plus semantic records without a
;; generated collection family or per-token source rescans.
;; --------------------------------------------------------------------------
(define lsp-semantic-token-type-namespace : i64
  0)
(define lsp-semantic-token-type-type : i64
  1)
(define lsp-semantic-token-type-enum-member : i64
  2)
(define lsp-semantic-token-type-function : i64
  3)
(define lsp-semantic-token-type-macro : i64
  4)
(define lsp-semantic-token-type-parameter : i64
  5)
(define lsp-semantic-token-type-variable : i64
  6)
(define lsp-semantic-token-type-property : i64
  7)
(define lsp-semantic-token-type-keyword : i64
  8)
(define lsp-semantic-token-type-comment : i64
  9)
(define lsp-semantic-token-type-string : i64
  10)
(define lsp-semantic-token-type-number : i64
  11)
(define lsp-semantic-token-type-operator : i64
  12)
(define lsp-semantic-token-modifier-declaration : i64
  1)
(define lsp-semantic-token-modifier-definition : i64
  2)

(define (lsp-semantic-token-candidates-new)
  (:cold) : LspSemanticTokenCandidates
  (LspSemanticTokenCandidates (__tl_make-array LspSemanticTokenCandidate 32) 0))

(define (lsp-semantic-token-candidate-copy-one!
  [dst : (&mut dst (__tl_dyn-array LspSemanticTokenCandidate))]
  [dst-index : i64]
  [src : (& src (__tl_dyn-array LspSemanticTokenCandidate))]
  [src-index : i64])
  (:cold) : unit
  (set! (array-ref dst dst-index) (array-ref src src-index)))

(define (lsp-semantic-token-candidate-copy-range!
  [dst : (&mut dst (__tl_dyn-array LspSemanticTokenCandidate))]
  [src : (& src (__tl_dyn-array LspSemanticTokenCandidate))]
  [index : i64]
  [count : i64])
  (:cold) : unit
  (when
    (< index count)
    (lsp-semantic-token-candidate-copy-one! dst index src index)
    (lsp-semantic-token-candidate-copy-range! dst src (+ index 1) count)))

(define (lsp-semantic-token-candidates-grow!
  [tokens : (&mut tokens LspSemanticTokenCandidates)])
  (:cold) : unit
  (let
    [old-cap : i64 (array-length tokens.slots)]
    [new-cap : i64
      (if (< old-cap 32)
        32
        (* old-cap 2))]
    [bigger : (__tl_dyn-array LspSemanticTokenCandidate)
      (__tl_make-array LspSemanticTokenCandidate new-cap)]
    (lsp-semantic-token-candidate-copy-range!
      (&mut bigger)
      (& tokens.slots)
      0
      tokens.len)
    (set! tokens.slots bigger)))

(define (lsp-semantic-token-candidates-push!
  [tokens : (&mut tokens LspSemanticTokenCandidates)]
  [candidate : LspSemanticTokenCandidate])
  (:cold) : unit
  (when
    (>= tokens.len (array-length tokens.slots))
    (lsp-semantic-token-candidates-grow! tokens))
  (set! (array-ref tokens.slots tokens.len) candidate)
  (+= tokens.len 1))

;; LSP semantic tokens cannot cross a line. CR is excluded from a CRLF line
;; segment even though byte offsets continue through both terminator bytes.
(define (lsp-semantic-token-add-split-span!
  [tokens : (&mut tokens LspSemanticTokenCandidates)]
  [text : (& text str)]
  [start : i64]
  [end : i64]
  [token-type : i64]
  [modifiers : i64]
  [priority : i64])
  (:cold) : unit
  (let
    [n : i64 (string.string-length text)]
    [safe-start : i64
      (if (< start 0)
        0
        start)]
    [safe-end : i64
      (if (> end n)
        n
        end)]
    [segment-start : i64 safe-start]
    (for [index (iterator.range safe-start safe-end)]
      (when
        (source_text.source-text-line-break-end? text index n)
        (let
          [segment-end : i64
            (if (and
              (> index segment-start)
              (= (string.string-ref text (- index 1)) '\r'))
              (- index 1)
              index)]
          (when
            (> segment-end segment-start)
            (lsp-semantic-token-candidates-push!
              tokens
              (LspSemanticTokenCandidate
                segment-start
                segment-end
                token-type
                modifiers
                priority)))
          (set! segment-start (+ index 1)))))
    (let
      [final-end : i64
        (if (and
          (> safe-end segment-start)
          (< safe-end n)
          (= (string.string-ref text safe-end) '\n')
          (= (string.string-ref text (- safe-end 1)) '\r'))
          (- safe-end 1)
          safe-end)]
      (when
        (> final-end segment-start)
        (lsp-semantic-token-candidates-push!
          tokens
          (LspSemanticTokenCandidate
            segment-start
            final-end
            token-type
            modifiers
            priority))))))

(define (lsp-semantic-token-keyword? [name : (& name str)])
  (:cold) : bool
  (lsp-rename-space-list-contains?
    "define lambda let if begin while break continue set! return match foreach cond when unless and or with-arena with-escape with-scratch in-arena try unsafe quote quasiquote unquote ann init cast type defstruct defenum defmacro defdispatch import export extern module comptime include-str include-bin test cfg spmd-reduce spmd-scan spmd-broadcast spmd-shuffle program-index program-count else"
    name))

(define (lsp-semantic-token-operator? [name : (& name str)])
  (:cold) : bool
  (lsp-rename-space-list-contains?
    "+ - * / % = != < <= > >= neg bit-and bit-or bit-xor bit-not shl shr"
    name))

(define (lsp-semantic-token-add-lexical!
  [tokens : (&mut tokens LspSemanticTokenCandidates)]
  [text : (& str)])
  (:cold) : unit
  (let
    [stream : format_tokens.FormatTokenStream
      (format_tokens.format-lex-recover (string.copy text))]
    ;; 0 is an ordinary datum, 1 is a parenthesized form head, and 2 is the
    ;; first datum in a bracket arm. Brackets also introduce parameters and let
    ;; bindings, so only `else` is a keyword in their head position. A
    ;; colon in a parenthesized head starts a metadata keyword.
    [head-position : i64 0]
    [metadata-colon : i64 -1]
    (for [index (iterator.range 0 (format_tokens.format-token-count stream))]
      (let
        [start : i64 (format_tokens.format-token-start stream index)]
        [tok : format_tokens.FormatToken
          (format_tokens.format-token-at stream index)]
        (match tok
          [(LParen) (set! head-position 1)]
          [(LBracket) (set! head-position 2)]
          [(Colon)
            (if (= head-position 1)
              (begin
                (set! metadata-colon start)
                (set! head-position 3))
              (set! head-position 0))]
          [(Comment spelling)
            (lsp-semantic-token-add-split-span!
              tokens
              text
              start
              (+ start (string.string-length spelling))
              lsp-semantic-token-type-comment
              0
              1)]
          [(or (String spelling) (Char spelling))
            (lsp-semantic-token-add-split-span!
              tokens
              text
              start
              (+ start (string.string-length spelling))
              lsp-semantic-token-type-string
              0
              1)
            (set! head-position 0)]
          [(Int spelling)
            (lsp-semantic-token-add-split-span!
              tokens
              text
              start
              (+ start (string.string-length spelling))
              lsp-semantic-token-type-number
              0
              1)
            (set! head-position 0)]
          [(Symbol spelling)
            (if (= head-position 1)
              (cond
                [(lsp-semantic-token-keyword? spelling)
                  (lsp-semantic-token-add-split-span!
                    tokens
                    text
                    start
                    (+ start (string.string-length spelling))
                    lsp-semantic-token-type-keyword
                    0
                    0)]
                [(lsp-semantic-token-operator? spelling)
                  (lsp-semantic-token-add-split-span!
                    tokens
                    text
                    start
                    (+ start (string.string-length spelling))
                    lsp-semantic-token-type-operator
                    0
                    0)]
                [else unit])
              (when
                (and (= head-position 2) (string.eq spelling "else"))
                (lsp-semantic-token-add-split-span!
                  tokens
                  text
                  start
                  (+ start (string.string-length spelling))
                  lsp-semantic-token-type-keyword
                  0
                  0)))
            (when
              (and
                (= head-position 3)
                (= start (+ metadata-colon 1))
                (or
                  (string.eq spelling "cold")
                  (string.eq spelling "ignore")
                  (string.eq spelling "slow")
                  (string.eq spelling "should-fail")
                  (string.eq spelling "timeout-ms")))
              (lsp-semantic-token-add-split-span!
                tokens
                text
                metadata-colon
                (+ start (string.string-length spelling))
                lsp-semantic-token-type-keyword
                0
                0))
            (set! head-position 0)]
          [(End) unit]
          [_ (set! head-position 0)])))
    unit))

(define (lsp-semantic-token-type-for-kind
  [kind : sem.CompilerSemanticSymbolKind])
  (:cold) : i64
  (match kind
    [(Module) lsp-semantic-token-type-namespace]
    [(or (Struct) (Enum)) lsp-semantic-token-type-type]
    [(EnumMember) lsp-semantic-token-type-enum-member]
    [(or (Function) (ExternFunction)) lsp-semantic-token-type-function]
    [(Macro) lsp-semantic-token-type-macro]
    [(Parameter) lsp-semantic-token-type-parameter]
    [(Field) lsp-semantic-token-type-property]
    [_ lsp-semantic-token-type-variable]))

(define (lsp-semantic-token-modifiers-for-record
  [record : sem.CompilerSemanticRecord])
  (:cold) : i64
  (match record.role
    [(Use) 0]
    [(Definition)
      (match record.kind
        [(or (ExternValue) (ExternFunction))
          lsp-semantic-token-modifier-declaration]
        [_ lsp-semantic-token-modifier-definition])]))

(define (lsp-semantic-token-add-records!
  [tokens : (&mut tokens LspSemanticTokenCandidates)]
  [doc : (& doc lvf.LspDocument)])
  (:cold) : unit
  (match (lsp-document-semantic-snapshot-status doc)
    [(Current _ _)
      (let
        [index : sem.CompilerSemanticSourceIndex doc.semantic.index]
        [source-text : String (string.copy (& doc.text))]
        (for [record-index
          (iterator.range 0 (sem.compiler-semantic-source-index-len (& index)))]
          (let
            [record : sem.CompilerSemanticRecord
              (sem.compiler-semantic-source-index-get (& index) record-index)]
            ;; The rename-effective span: a qualified token's final component
            ;; is a single-line suffix of the record span.
            [component-start : i64
              (lsp-rename-component-start
                (& record.span)
                record.display-name
                source-text)]
            [start : i64
              (if (< component-start 0)
                record.span.start-byte
                component-start)]
            [end : i64 record.span.end-byte]
            [exact-editable? : bool
              (lsp-semantic-record-exact-editable? (& record))]
            [path-match? : bool (string.eq record.span.path doc.path)]
            [single-line? : bool
              (or
                (>= component-start 0)
                (= record.span.source.start-line record.span.source.end-line))]
            (when
              (and
                exact-editable?
                path-match?
                (lsp-rename-bounds-real? start end source-text)
                single-line?)
              (lsp-semantic-token-candidates-push!
                tokens
                (LspSemanticTokenCandidate
                  start
                  end
                  (lsp-semantic-token-type-for-kind record.kind)
                  (lsp-semantic-token-modifiers-for-record record)
                  3))))))]
    [_ unit]))

(define (lsp-semantic-token-radix-copy-back!
  [tokens : (&mut tokens LspSemanticTokenCandidates)]
  [scratch : (& scratch (__tl_dyn-array LspSemanticTokenCandidate))])
  (:cold) : unit
  (lsp-semantic-token-candidate-copy-range!
    (&mut tokens.slots)
    scratch
    0
    tokens.len))

(define (lsp-semantic-token-sort!
  [tokens : (&mut tokens LspSemanticTokenCandidates)])
  (:cold) : unit
  (let
    [scratch : (__tl_dyn-array LspSemanticTokenCandidate)
      (__tl_make-array LspSemanticTokenCandidate tokens.len)]
    [counts : (__tl_dyn-array i64) (__tl_make-array i64 256)]
    [index : i64 0]
    [sum : i64 0]
    ;; Stable secondary key: larger priority comes first at an equal start.
    (while (< index tokens.len)
      (let
        [key : i64 (- 3 (array-ref tokens.slots index).priority)]
        (set! (array-ref counts key) (+ (array-ref counts key) 1))
        (+= index 1)))
    (set! index 0)
    (set! sum 0)
    (while (< index 4)
      (let
        [count : i64 (array-ref counts index)]
        (set! (array-ref counts index) sum)
        (+= sum count)
        (+= index 1)))
    (set! index 0)
    (while (< index tokens.len)
      (let
        [candidate : LspSemanticTokenCandidate (array-ref tokens.slots index)]
        [key : i64 (- 3 candidate.priority)]
        [out : i64 (array-ref counts key)]
        (lsp-semantic-token-candidate-copy-one!
          (&mut scratch)
          out
          (& tokens.slots)
          index)
        (set! (array-ref counts key) (+ out 1))
        (+= index 1)))
    (lsp-semantic-token-radix-copy-back! tokens (& scratch))
    ;; Stable primary key: non-negative byte start, least-significant byte
    ;; first. Eight fixed passes preserve linear complexity on i64 targets.
    (for [pass (iterator.range 0 8)]
      (set! index 0)
      (while (< index 256)
        (set! (array-ref counts index) 0)
        (+= index 1))
      (set! index 0)
      (while (< index tokens.len)
        (let
          [candidate : LspSemanticTokenCandidate (array-ref tokens.slots index)]
          [key : i64 (bit-and (shr candidate.start-byte (* pass 8)) 255)]
          (set! (array-ref counts key) (+ (array-ref counts key) 1))
          (+= index 1)))
      (set! index 0)
      (set! sum 0)
      (while (< index 256)
        (let
          [count : i64 (array-ref counts index)]
          (set! (array-ref counts index) sum)
          (+= sum count)
          (+= index 1)))
      (set! index 0)
      (while (< index tokens.len)
        (let
          [candidate : LspSemanticTokenCandidate (array-ref tokens.slots index)]
          [key : i64 (bit-and (shr candidate.start-byte (* pass 8)) 255)]
          [out : i64 (array-ref counts key)]
          (lsp-semantic-token-candidate-copy-one!
            (&mut scratch)
            out
            (& tokens.slots)
            index)
          (set! (array-ref counts key) (+ out 1))
          (+= index 1)))
      (lsp-semantic-token-radix-copy-back! tokens (& scratch)))))

(define (lsp-semantic-tokens-for-document [doc : (& doc lvf.LspDocument)])
  (:cold) : json.Json
  (let
    [source-text : String (string.copy (& doc.text))]
    [tokens : LspSemanticTokenCandidates (lsp-semantic-token-candidates-new)]
    [_lexical : unit
      (lsp-semantic-token-add-lexical! (&mut tokens) source-text)]
    [_semantic : unit (lsp-semantic-token-add-records! (&mut tokens) doc)]
    [_sort : unit (lsp-semantic-token-sort! (&mut tokens))]
    [encoded : (__tl_dyn-array json.Json)
      (__tl_make-array json.Json (* tokens.len 5))]
    [cache : LspLineColCache (LspLineColCache -1 1 1)]
    [encoded-len : i64 0]
    [last-end : i64 -1]
    [previous-line : i64 0]
    [previous-start : i64 0]
    (for [candidate-index (iterator.range 0 tokens.len)]
      (let
        [candidate : LspSemanticTokenCandidate
          (array-ref tokens.slots candidate-index)]
        (when
          (>= candidate.start-byte last-end)
          (let
            [start : LspLineCol
              (lsp-line-col-cache-at-offset!
                (&mut cache)
                source-text
                candidate.start-byte)]
            [end : LspLineCol
              (lsp-line-col-cache-at-offset!
                (&mut cache)
                source-text
                candidate.end-byte)]
            [line : i64 (- start.line 1)]
            [start-character : i64 (- start.col 1)]
            [length : i64 (- end.col start.col)]
            [delta-line : i64 (- line previous-line)]
            [delta-start : i64
              (if (= delta-line 0)
                (- start-character previous-start)
                start-character)]
            (when
              (and (= start.line end.line) (> length 0))
              (set!
                (array-ref encoded encoded-len)
                (lsp-json-number delta-line))
              (set!
                (array-ref encoded (+ encoded-len 1))
                (lsp-json-number delta-start))
              (set!
                (array-ref encoded (+ encoded-len 2))
                (lsp-json-number length))
              (set!
                (array-ref encoded (+ encoded-len 3))
                (lsp-json-number candidate.token-type))
              (set!
                (array-ref encoded (+ encoded-len 4))
                (lsp-json-number candidate.modifiers))
              (+= encoded-len 5)
              (set! previous-line line)
              (set! previous-start start-character)
              (set! last-end candidate.end-byte))))))
    (lsp-json-obj "data" (lsp-json-array (json.JsonSeq encoded encoded-len)))))

(define (lsp-handle-semantic-tokens-with-params!
  [id : json.Json]
  [params : json.Json]
  [docs : (&mut lsp_document_vec.Vec)])
  (:cold) : unit
  (match (lsp-get-semantic-document params docs)
    [(Found doc)
      (lsp-write-response id (lsp-semantic-tokens-for-document (& doc)))]
    [(Missing) (lsp-write-response id JsonNull)]))

(define (lsp-get-document-decls
  [params : (& params json.Json)]
  [docs : (&mut docs lsp_document_vec.Vec)])
  (:cold) : LspDocumentDeclsLookup
  (match (lsp-json-field-ref params "textDocument")
    [(Found document)
      (match (lsp-json-string-field document "uri")
        [(Ok uri)
          (let
            [idx : i64 (lsp-documents-find-index docs uri)]
            (if (>= idx 0)
              (begin
                (lsp-document-refresh-disk-text!
                  (&mut (array-ref docs.slots idx)))
                (lsp-document-decls! docs idx)
                (let
                  [doc : lvf.LspDocument
                    (lsp-document-copy (& (array-ref docs.slots idx)))]
                  (Found doc.path doc.text doc.diagnostic-uris doc.decls)))
              Missing))]
        [(Missing) Missing])]
    [(Missing) Missing]))

;; Helper: scan a document's decls on the current arena and cache them in it.
(define (lsp-document-decls-cache-on-current-arena!
  [doc : (&mut lvf.LspDocument)])
  (:cold) : unit
  (set! doc.decls (lsp-scan-decls (& (string.copy (& doc.text)))))
  (set! doc.decls-valid true))

;; Helper: get a document slot's cached decls, scanning and caching them first
;; (on the document cache arena when one is installed) when they are stale.
(define (lsp-document-decls!
  [docs : (&mut docs lsp_document_vec.Vec)]
  [index : i64])
  (:cold) : (& docs lsp_decl_vec.Vec)
  (unless
    (array-ref docs.slots index).decls-valid
    (if (> lsp-document-cache-arena 0)
      (in-arena
        (unsafe
          (arena.from-raw-handle lsp-document-cache-arena))
        (lsp-document-decls-cache-on-current-arena!
          (&mut (array-ref docs.slots index))))
      (lsp-document-decls-cache-on-current-arena!
        (&mut (array-ref docs.slots index)))))
  (& (array-ref docs.slots index).decls))

;; Helper: build a json.Json array of names from the canonical declaration vector.
(define (lsp-decls-to-name-list [decls : lsp_decl_vec.Vec] [idx : i64])
  (:cold) : json.JsonSeq
  (if (>= idx (lsp_decl_vec.len (& decls)))
    (json.list-empty)
    (let
      [entry (lvf.lsp-decl-vec-ref decls idx)]
      [name : String (string.copy (& entry.name))]
      (lsp-json-list-cons
        (JsonString name)
        (lsp-decls-to-name-list decls (+ idx 1))))))

(define (lsp-decl-selection-range-json [entry : (& entry lvf.LspDeclEntry)])
  (:cold) : json.Json
  (lsp-json-obj
    "start"
    (lsp-position entry.name-line entry.name-col)
    "end"
    (lsp-position entry.name-line (+ entry.name-col entry.name-len))))

(define (lsp-workspace-symbol-information-json
  [candidate : LspWorkspaceSymbolCandidate])
  (:cold) : json.Json
  (let
    [row : lvf.LspWorkspaceDeclRow candidate.row]
    [decl : lvf.LspDeclEntry row.decl]
    (lsp-json-obj
      "name"
      (JsonString (string.copy (& decl.name)))
      "kind"
      (lsp-json-number decl.symbol-kind)
      "location"
      (lsp-json-obj
        "uri"
        (JsonString row.uri)
        "range"
        (lsp-decl-selection-range-json decl))
      "containerName"
      (JsonString row.module))))

(define (lsp-workspace-symbol-information-list
  [results : (& results LspWorkspaceSymbolResults)]
  [index : i64])
  (:cold) : json.JsonSeq
  (if (>= index (lsp-workspace-symbol-results-len results))
    (json.list-empty)
    (lsp-json-list-cons
      (lsp-workspace-symbol-information-json
        (lsp-workspace-symbol-results-get results index))
      (lsp-workspace-symbol-information-list results (+ index 1)))))

(define (lsp-workspace-symbol-result-json
  [index : (& index lvf.LspWorkspaceIndex)]
  [query : String])
  (:cold) : json.Json
  (let
    [results : LspWorkspaceSymbolResults
      (lsp-workspace-symbol-query index query)]
    (lsp-json-array (lsp-workspace-symbol-information-list (& results) 0))))

(define (lsp-project-search-result-list
  [results : (& results LspWorkspaceSymbolResults)]
  [index : i64])
  (:cold) : json.JsonSeq
  (if (>= index (lsp-workspace-symbol-results-len results))
    (json.list-empty)
    (let
      [candidate : LspWorkspaceSymbolCandidate
        (lsp-workspace-symbol-results-get results index)]
      (if (!= candidate.rank 0)
        (json.list-empty)
        (let
          [row : lvf.LspWorkspaceDeclRow candidate.row]
          [decl : lvf.LspDeclEntry row.decl]
          (lsp-json-list-cons
            (lsp-json-obj
              "uri"
              (JsonString row.uri)
              "name"
              (JsonString decl.name))
            (lsp-project-search-result-list results (+ index 1))))))))

(define (lsp-project-search-result-json
  [index : (& index lvf.LspWorkspaceIndex)]
  [name : String])
  (:cold) : json.Json
  (let
    [results : LspWorkspaceSymbolResults
      (lsp-workspace-symbol-query index name)]
    (lsp-json-obj
      "success"
      (JsonBool true)
      "results"
      (lsp-json-array (lsp-project-search-result-list (& results) 0)))))

;; One slot per source token. Delimiter pairs supply full ranges while checked
;; definitions supply binding identity. Only balanced forms enter the outline.
(defstruct LspOutlineSlot
  (group i64)
  (head i64)
  (quoted bool)
  (generator String)
  (module-header bool)
  (in-test bool)
  (close i64)
  (position LspLineCol)
  (name String)
  (selection i64)
  (kind i64)
  (owner i64)
  (first-child i64)
  (next-sibling i64)
  (child-count i64))

(defstruct LspOutline
  (stream format_tokens.FormatTokenStream)
  (slots (__tl_dyn-array LspOutlineSlot))
  (token-at (__tl_dyn-array i64)))

(define (lsp-outline-init [text : (& str)])
  (:cold) : LspOutline
  (let
    [stream (format_tokens.format-lex-recover (string.copy text))]
    [slots (__tl_make-array LspOutlineSlot (+ stream.count 1))]
    [at (__tl_make-array i64 (+ (string.string-length text) 1))]
    [group : i64 0]
    [cache (LspLineColCache -1 1 1)]
    [prefix : bool false]
    ;; Slot zero is the implicit document root.
    (for [t (iterator.range 0 stream.count)]
      (let
        [i (+ t 1)]
        [offset (array-ref stream.starts t)]
        (set! (array-ref at offset) i)
        (set! (array-ref slots i).group group)
        (set!
          (array-ref slots i).position
          (lsp-line-col-cache-at-offset! (&mut cache) text offset))
        (unless
          (match (& (array-ref stream.tokens t))
            [(Comment _) true]
            [_ false])
          (when
            (and (> group 0) (= (array-ref slots group).head 0))
            (set! (array-ref slots group).head i))
          (set!
            (array-ref slots i).quoted
            (or prefix (array-ref slots group).quoted))
          (set!
            prefix
            (match (& (array-ref stream.tokens t))
              [(or (Quote) (Backtick)) true]
              [_ false])))
        (match (& (array-ref stream.tokens t))
          [(or (LParen) (LBracket)) (set! group i)]
          [(or (RParen) (RBracket))
            (when
              (> group 0)
              (if (match (& (array-ref stream.tokens (- group 1)))
                [(LParen)
                  (match (& (array-ref stream.tokens t))
                    [(RParen) true]
                    [_ false])]
                [_
                  (match (& (array-ref stream.tokens t))
                    [(RBracket) true]
                    [_ false])])
                (begin
                  (set! (array-ref slots group).close i)
                  (set! group (array-ref slots group).group))
                ;; Discard the malformed top-level form and resume at the next.
                (set! group 0)))]
          [_ unit])))
    (LspOutline stream slots at)))

(define (lsp-outline-name!
  [tree : (&mut LspOutline)]
  [node : i64]
  [token-index : i64]
  [name : String]
  [kind : i64])
  (:cold) : unit
  (set! (array-ref tree.slots node).selection token-index)
  (set! (array-ref tree.slots node).name name)
  (set! (array-ref tree.slots node).kind kind))

(define (lsp-outline-next-datum
  [tree : (& LspOutline)]
  [start : i64]
  [limit : i64])
  (:cold) : i64
  (let
    [i start]
    (while (and
      (< i limit)
      (match (& (array-ref tree.stream.tokens (- i 1)))
        [(Comment _) true]
        [_ false]))
      (+= i 1))
    i))

(define (lsp-outline-forms! [tree : (&mut LspOutline)] [text : (& str)])
  (:cold) : unit
  (for [i (iterator.range 1 (+ tree.stream.count 1))]
    (let
      [close (array-ref tree.slots i).close]
      [group (array-ref tree.slots i).group]
      [head (array-ref tree.slots i).head]
      (set!
        (array-ref tree.slots i).in-test
        (array-ref tree.slots group).in-test)
      ;; Inline test bodies are checked by the test runner, outside the document
      ;; semantic index. Leading bracket bindings of a written let have exact
      ;; source ranges even in that case.
      (when
        (and
          lsp-hierarchical-symbols
          (array-ref tree.slots i).in-test
          (not (array-ref tree.slots i).quoted)
          (> close head)
          (> head 0)
          (match (& (array-ref tree.stream.tokens (- i 1)))
            [(LParen) true]
            [_ false])
          (match (& (array-ref tree.stream.tokens (- head 1)))
            [(Symbol kw) (string.eq kw "let")]
            [_ false]))
        (let
          [binding (lsp-outline-next-datum tree (+ head 1) close)]
          (while (and
            (< binding close)
            (> (array-ref tree.slots binding).close 0)
            (match (& (array-ref tree.stream.tokens (- binding 1)))
              [(LBracket) true]
              [_ false]))
            (let
              [binder (array-ref tree.slots binding).head]
              (match (& (array-ref tree.stream.tokens (- binder 1)))
                [(Symbol name)
                  (lsp-outline-name! tree binding binder (string.copy name) 13)]
                [_ unit]))
            (set!
              binding
              (lsp-outline-next-datum
                tree
                (+ (array-ref tree.slots binding).close 1)
                close)))))
      (when
        (and
          (> close head)
          (> head 0)
          (not (array-ref tree.slots i).quoted)
          (or (= group 0) (= (array-ref tree.slots group).kind 2))
          (match (& (array-ref tree.stream.tokens (- i 1)))
            [(LParen) true]
            [_ false]))
        (match (& (array-ref tree.stream.tokens (- head 1)))
          [(Symbol kw)
            (when
              (or
                (lsp-def-keyword? kw)
                (string.eq kw "module")
                (string.eq kw "test"))
              (let
                [next (lsp-outline-next-datum tree (+ head 1) close)]
                [function-head
                  (match (& (array-ref tree.stream.tokens (- next 1)))
                    [(LParen) true]
                    [_ false])]
                [sel
                  (if function-head
                    (array-ref tree.slots next).head
                    next)]
                [kind
                  (cond
                    [(string.eq kw "module") 2]
                    [(string.eq kw "test") 12]
                    [else (lsp-decl-symbol-kind kw function-head)])]
                (when
                  (and
                    (> sel 0)
                    (< sel close)
                    (match (& (array-ref tree.stream.tokens (- sel 1)))
                      [(Symbol _) true]
                      [_ false]))
                  (let
                    [start (array-ref tree.stream.starts (- sel 1))]
                    [end
                      (lexer.scan-symbol-end
                        text
                        start
                        (array-ref tree.stream.starts (- close 1)))]
                    (when
                      (> end start)
                      (set!
                        (array-ref tree.slots i).in-test
                        (string.eq kw "test"))
                      (when
                        (= kind 2)
                        (let
                          [after-name (+ sel 1)]
                          ;; Dotted names may span several formatter tokens.
                          (while (and
                            (< after-name close)
                            (<
                              (array-ref tree.stream.starts (- after-name 1))
                              end))
                            (+= after-name 1))
                          (set!
                            (array-ref tree.slots i).module-header
                            (=
                              (lsp-outline-next-datum tree after-name close)
                              close))))
                      (lsp-outline-name!
                        tree
                        i
                        sel
                        (string.substring text start (- end start))
                        kind))))))]
          [_ unit])))))

(define (lsp-outline-record-kind [record : (& sem.CompilerSemanticRecord)])
  (:cold) : i64
  (match record.kind
    [(Field) 8]
    [(EnumMember) 22]
    [(or (Local) (Parameter) (Value) (ExternValue)) 13]
    [(Struct) 23]
    [(Enum) 10]
    [(or (Function) (Macro) (ExternFunction)) 12]
    [_ 0]))

(define (lsp-outline-record!
  [tree : (&mut LspOutline)]
  [index : (& sem.CompilerSemanticSourceIndex)]
  [text : (& str)]
  [record : (& sem.CompilerSemanticRecord)])
  (:cold) : unit
  (let
    [start record.span.start-byte]
    [end record.span.end-byte]
    (unless
      (and (>= start 0) (> end start) (<= end (string.string-length text)))
      (return unit))
    (let
      [idx (array-ref tree.token-at start)]
      (unless (> idx 0) (return unit))
      (let
        [group (array-ref tree.slots idx).group]
        (unless
          (and (> group 0) (> (array-ref tree.slots group).close 0))
          (return unit))
        ;; Keep the resolved macro owner, including through an import alias.
        (when
          (and
            lsp-hierarchical-symbols
            (= idx (array-ref tree.slots group).head)
            (or
              (= (array-ref tree.slots group).group 0)
              (=
                (array-ref tree.slots (array-ref tree.slots group).group).kind
                2))
            (match record.kind
              [(Macro) true]
              [_ false])
            (match record.role
              [(Use) true]
              [_ false])
            (lsp-semantic-record-exact-editable? record))
          (let
            [m
              (sem.compiler-semantic-module-index-find
                (& index.modules)
                index.module-len
                record.symbol.module-id)]
            (when
              (>= m 0)
              (let
                [module-name (string.copy (& (array-ref index.modules m).name))]
                (set!
                  (array-ref tree.slots group).generator
                  (if (string.eq module-name "")
                    (string.copy (& record.display-name))
                    (string.concat3-borrowed
                      module-name
                      "/"
                      (string.copy (& record.display-name))))))))
          (return unit))
        (let
          [kind (lsp-outline-record-kind record)]
          (unless
            (and
              (> kind 0)
              (string.eq
                (& record.display-name)
                (string.substring text start (- end start))))
            (return unit))
          (match record.provenance
            [(EditableSource)
              (unless
                (and
                  (lsp-semantic-record-exact-editable? record)
                  (match record.role
                    [(Definition) true]
                    [_ false]))
                (return unit))
              (unless
                (match record.kind
                  [(or (Field) (EnumMember) (Parameter) (Local)) true]
                  [_ false])
                ;; The checked binder also identifies active declarations inside
                ;; cfg wrappers, which the recovery pass cannot decide alone.
                (let
                  [form
                    (if (= idx (array-ref tree.slots group).head)
                      (array-ref tree.slots group).group
                      group)]
                  (when
                    (and
                      (> form 0)
                      (> (array-ref tree.slots form).close 0)
                      (not (array-ref tree.slots form).quoted)
                      (match (&
                        (array-ref
                          tree.stream.tokens
                          (- (array-ref tree.slots form).head 1)))
                        [(Symbol kw) (lsp-def-keyword? kw)]
                        [_ false]))
                    (lsp-outline-name!
                      tree
                      form
                      idx
                      (string.copy (& record.display-name))
                      kind)))
                (return unit))
              (unless lsp-hierarchical-symbols (return unit))
              (let
                [node
                  (if (and
                    (= idx (array-ref tree.slots group).head)
                    (= (array-ref tree.slots group).kind 0))
                    group
                    idx)]
                (lsp-outline-name!
                  tree
                  node
                  idx
                  (string.copy (& record.display-name))
                  kind))]
            [(Generated generator item _)
              ;; A generated name needs an actual written operand of its own
              ;; invocation. Synthetic names and template-only helpers have no row.
              (when
                (and
                  lsp-hierarchical-symbols
                  (match record.role
                    [(Definition) true]
                    [_ false])
                  (string.eq item (& record.display-name))
                  (> record.span.utf16-start-col 0))
                (set!
                  (array-ref tree.slots idx).generator
                  (string.copy generator))
                (lsp-outline-name!
                  tree
                  idx
                  idx
                  (string.copy (& record.display-name))
                  kind))]))))))

;; Promote a macro invocation only when a generated definition has both an
;; exact user-written operand and the same resolved generator as its call.
(define (lsp-outline-generated! [tree : (&mut LspOutline)] [text : (& str)])
  (:cold) : unit
  (for [i (iterator.range 1 (+ tree.stream.count 1))]
    (when
      (and
        (> (array-ref tree.slots i).kind 0)
        (= (array-ref tree.slots i).close 0)
        (> (string.string-length (& (array-ref tree.slots i).generator)) 0))
      (let
        [group (array-ref tree.slots i).group]
        (while (and
          (> group 0)
          (not
            (string.eq
              (& (array-ref tree.slots i).generator)
              (& (array-ref tree.slots group).generator))))
          (set! group (array-ref tree.slots group).group))
        (if (and
          (> group 0)
          (not (array-ref tree.slots group).quoted)
          (> i (array-ref tree.slots group).head))
          (let
            [head (array-ref tree.slots group).head]
            ;; The invocation is the complete user-facing declaration range.
            ;; The selection still points to the exact spliced identifier.
            (set! (array-ref tree.slots i).group group)
            (lsp-outline-name!
              tree
              group
              head
              (lsp-symbol-at-offset
                text
                (array-ref tree.stream.starts (- head 1)))
              12))
          (set! (array-ref tree.slots i).kind 0))))))

(define (lsp-outline-link! [tree : (&mut LspOutline)])
  (:cold) : unit
  (let
    [module : i64 0]
    [n tree.stream.count]
    (for [i (iterator.range 1 (+ n 1))]
      (let
        [group (array-ref tree.slots i).group]
        [owner
          (if (= group 0)
            module
            (array-ref tree.slots group).owner)]
        [kind (array-ref tree.slots i).kind]
        ;; An unfinished ancestor cannot prove containment.
        (when
          (and (> group 0) (= (array-ref tree.slots group).close 0))
          (set! owner -1))
        (when
          (and
            (> owner 0)
            (= kind 0)
            (> (array-ref tree.slots i).close 0)
            (not (array-ref tree.slots i).quoted)
            (or
              (= (array-ref tree.slots owner).kind 12)
              (= (array-ref tree.slots owner).kind 13))
            (match (&
              (array-ref tree.stream.tokens (- (array-ref tree.slots i).head 1)))
              [(Symbol name) (string.eq name "lambda")]
              [_ false]))
          (lsp-outline-name! tree i (array-ref tree.slots i).head "lambda" 12)
          (set! kind 12))
        (when
          (and (array-ref tree.slots i).module-header (= group 0))
          (when (> module 0) (set! (array-ref tree.slots module).close i))
          (set! owner 0)
          (set! module i))
        (if (and (> kind 0) (>= owner 0))
          (begin
            (set! (array-ref tree.slots i).owner i)
            (set! (array-ref tree.slots i).next-sibling owner)
            (set!
              (array-ref tree.slots owner).child-count
              (+ (array-ref tree.slots owner).child-count 1)))
          (set! (array-ref tree.slots i).owner owner))))
    (when (> module 0) (set! (array-ref tree.slots module).close n))
    ;; Prepend in reverse source order. No sort or recursive sibling walk.
    (let
      [i n]
      (while (> i 0)
        (when
          (= (array-ref tree.slots i).owner i)
          (let
            [parent (array-ref tree.slots i).next-sibling]
            (set!
              (array-ref tree.slots i).next-sibling
              (array-ref tree.slots parent).first-child)
            (set! (array-ref tree.slots parent).first-child i)))
        (-= i 1)))))

(define (lsp-outline-range
  [start : (& LspLineCol)]
  [end : (& LspLineCol)]
  [width : i64])
  (:cold) : json.Json
  (lsp-json-obj
    "start"
    (lsp-position start.line start.col)
    "end"
    (lsp-position end.line (+ end.col width))))

(define (lsp-outline-children [tree : (& tree LspOutline)] [parent : i64])
  (:cold) : json.Json
  (let
    [count (array-ref tree.slots parent).child-count]
    [items (__tl_make-array json.Json count)]
    [i (array-ref tree.slots parent).first-child]
    (for [j (iterator.range 0 count)]
      (let
        [slot : (& tree LspOutlineSlot) (& (array-ref tree.slots i))]
        [name (string.copy (& slot.name))]
        [width (lsp-string-position-units name)]
        [sel (array-ref tree.slots slot.selection).position]
        [form
          (if (and
            (= slot.close 0)
            (> (string.string-length (& slot.generator)) 0))
            slot.group
            i)]
        [close (array-ref tree.slots form).close]
        [end
          (if (> close 0)
            (array-ref tree.slots close).position
            sel)]
        [end-width (cond [slot.module-header 0] [(> close 0) 1] [else width])]
        [members (__tl_make-array json.JsonMember 5)]
        [len : i64 4]
        (set! (array-ref members 0) (json.JsonMember "name" (JsonString name)))
        (set!
          (array-ref members 1)
          (json.JsonMember "kind" (lsp-json-number slot.kind)))
        (set!
          (array-ref members 2)
          (json.JsonMember
            "range"
            (lsp-outline-range
              (& (array-ref tree.slots form).position)
              (& end)
              end-width)))
        (set!
          (array-ref members 3)
          (json.JsonMember
            "selectionRange"
            (lsp-outline-range (& sel) (& sel) width)))
        (when
          (> slot.child-count 0)
          (set!
            (array-ref members 4)
            (json.JsonMember "children" (lsp-outline-children tree i)))
          (set! len 5))
        (set!
          (array-ref items j)
          (lsp-json-object (json.JsonMemberSeq members len)))
        (set! i slot.next-sibling)))
    (lsp-json-array (json.JsonSeq items count))))

(define (lsp-outline-json [doc : (& doc lvf.LspDocument)])
  (:cold) : json.Json
  (let
    [tree (lsp-outline-init (& doc.text))]
    (lsp-outline-forms! (&mut tree) (& doc.text))
    (match (lsp-document-semantic-snapshot-status doc)
      [(Current _ _)
        (for [i (iterator.range 0 doc.semantic.index.len)]
          (let
            [record : (& doc sem.CompilerSemanticRecord)
              (& (array-ref doc.semantic.index.records i))]
            (when
              (string.eq (& record.span.path) (& doc.path))
              (lsp-outline-record!
                (&mut tree)
                (& doc.semantic.index)
                (& doc.text)
                record))))]
      [_ unit])
    (unless
      lsp-hierarchical-symbols
      (return (lsp-flat-outline-json (& tree) (& doc.uri))))
    (lsp-outline-generated! (&mut tree) (& doc.text))
    (lsp-outline-link! (&mut tree))
    (lsp-outline-children (& tree) 0)))

(define (lsp-flat-outline-json [tree : (& tree LspOutline)] [uri : (& str)])
  (:cold) : json.Json
  ;; Legacy SymbolInformation uses locations and lists completed declarations
  ;; in source order.
  (let
    [count : i64 0]
    (for [i (iterator.range 1 (+ tree.stream.count 1))]
      (when (> (array-ref tree.slots i).kind 0) (+= count 1)))
    (let
      [items (__tl_make-array json.Json count)]
      [j : i64 0]
      (for [i (iterator.range 1 (+ tree.stream.count 1))]
        (let
          [slot : (& tree LspOutlineSlot) (& (array-ref tree.slots i))]
          (when
            (> slot.kind 0)
            (let
              [sel (array-ref tree.slots slot.selection).position]
              (set!
                (array-ref items j)
                (lsp-json-obj
                  "name"
                  (JsonString (string.copy (& slot.name)))
                  "kind"
                  (lsp-json-number slot.kind)
                  "location"
                  (lsp-json-obj
                    "uri"
                    (JsonString (string.copy uri))
                    "range"
                    (lsp-outline-range
                      (& sel)
                      (& sel)
                      (lsp-string-position-units (& slot.name))))))
              (+= j 1)))))
      (lsp-json-array (json.JsonSeq items count)))))

(define (lsp-handle-document-symbol
  [id : json.Json]
  [params : json.Json]
  [docs : (&mut docs lsp_document_vec.Vec)])
  (:cold) : unit
  (match (lsp-tl-request-uri params)
    [(Ok uri)
      (let
        [i (lsp-documents-find-index docs uri)]
        (when
          (>= i 0)
          (let
            [doc : (&mut docs lvf.LspDocument) (&mut (array-ref docs.slots i))]
            (unless
              (lsp-document-refresh-disk-text! doc)
              (lsp-write-response id (lsp-json-array (json.list-empty)))
              (return unit))
            (when
              (string.eq (& doc.outline) "")
              (let
                [result (lsp-outline-json doc)]
                (set!
                  doc.outline
                  (lsp-cache-string-copy (json.stringify result)))))
            (lsp-frame-write-body
              (cat.str-cat
                "{\"jsonrpc\":\"2.0\",\"id\":"
                (json.stringify id)
                ",\"result\":"
                (string.copy (& doc.outline))
                "}"))
            (return unit))))]
    [_ unit])
  (lsp-write-response id (lsp-json-array (json.list-empty))))

(define (lsp-decls-to-position-map-members
  [decls : lsp_decl_vec.Vec]
  [idx : i64])
  (:cold) : json.JsonMemberSeq
  (if (>= idx (lsp_decl_vec.len (& decls)))
    (json.member-list-empty)
    (let
      [entry (lvf.lsp-decl-vec-ref decls idx)]
      (lsp-json-member
        (string.copy (& entry.name))
        (lsp-position entry.name-line entry.name-col)
        (lsp-decls-to-position-map-members decls (+ idx 1))))))

(define (lsp-position-map-for-text [text : String])
  (:cold) : json.Json
  (lsp-json-object (lsp-decls-to-position-map-members (lsp-scan-decls text) 0)))

;; Helper: replace text from (sl,sc) to (el,ec) with new-text
;; Positions are 1-based (from scanner), convert to 0-based for offset-at-position
(define (lsp-edit-range-at-offset
  [text : (& str)]
  [start-off : i64]
  [end-off : i64]
  [new-text : (& str)])
  (:cold) : String
  (let
    [n : i64 (string.string-length text)]
    [new-len : i64 (string.string-length new-text)]
    [removed-len : i64 (- end-off start-off)]
    [capacity : i64 (+ (- n removed-len) new-len)]
    [buf : byte_buf.ByteBuf (byte_buf.with-capacity capacity)]
    (set!
      buf
      (byte_buf.append-bytes-range buf (byte_buf.str-as-bytes text) 0 start-off))
    (set! buf (byte_buf.append-bytes buf (byte_buf.str-as-bytes new-text)))
    (set!
      buf
      (byte_buf.append-bytes-range
        buf
        (byte_buf.str-as-bytes text)
        end-off
        (- n end-off)))
    (byte_buf.to-string buf)))

(define (lsp-edit-at-pos
  [text : (& str)]
  [sl : i64]
  [sc : i64]
  [el : i64]
  [ec : i64]
  [new-text : (& str)])
  (:cold) : String
  (let
    [start-off : i64 (lsp-offset-at-position text (- sl 1) (- sc 1))]
    [end-off : i64 (lsp-offset-at-position text (- el 1) (- ec 1))]
    (lsp-edit-range-at-offset text start-off end-off new-text)))

;; tl/listFunctions - List all top-level function names in a document
(define (lsp-handle-tl-list-functions
  [id : json.Json]
  [params : json.Json]
  [docs : lsp_document_vec.Vec])
  (:cold) : LspDocumentHandleResult
  (match (lsp-get-document-decls params (&mut docs))
    [(Found path text _ decls)
      (let
        [items : json.JsonSeq (lsp-decls-to-name-list decls 0)]
        (lsp-write-response id (lsp-json-array items))
        (Continue docs))]
    [(Missing) (lsp-document-request-error id "Document not found" docs)]))

;; tl/findPosition - Find the name position {line, character} of a top-level form
(define (lsp-handle-tl-find-position
  [id : json.Json]
  [params : json.Json]
  [docs : lsp_document_vec.Vec])
  (:cold) : LspDocumentHandleResult
  (match (lsp-get-document-decls params (&mut docs))
    [(Found path text _ decls)
      (match (lsp-json-string-field params "name")
        [(Ok name)
          (let
            [kind-param : String
              (lsp-json-string-field-default (& params) "kind" "")]
            [i : i64 0]
            [n : i64 (lsp_decl_vec.len (& decls))]
            [found : bool false]
            [result-line : i64 0]
            [result-col : i64 0]
            (while (and (< i n) (not found))
              (let
                [entry (lvf.lsp-decl-vec-ref decls i)]
                (if (and
                  (string.eq entry.name name)
                  (or
                    (= (string.string-length kind-param) 0)
                    (string.eq entry.kind kind-param)))
                  (begin
                    (set! result-line entry.name-line)
                    (set! result-col entry.name-col)
                    (set! found true))
                  (+= i 1))))
            (if found
              (begin
                (lsp-write-response
                  id
                  (lsp-json-obj
                    "line"
                    (lsp-json-number (- result-line 1))
                    "character"
                    (lsp-json-number (- result-col 1))))
                (Continue docs))
              (begin
                (lsp-write-declaration-not-found-error id decls name)
                (Continue docs))))]
        [(Missing)
          (lsp-document-request-error id "Missing name parameter" docs)])]
    [(Missing) (lsp-document-request-error id "Document not found" docs)]))

;; tl/replace - Replace a top-level declaration by name, with position fallback
;; Helper: get offset from LspDeclEntry start position
(define (lsp-offset-from-entry-start
  [text : (& text str)]
  [entry : (& entry lvf.LspDeclEntry)])
  (:cold) : i64
  (lsp-offset-at-position
    text
    (- entry.form-start-line 1)
    (- entry.form-start-col 1)))

;; Helper: move a form after another form
(define (lsp-move-form-after
  [text : (& text str)]
  [source : (& lvf.LspDeclEntry)]
  [dest : (& lvf.LspDeclEntry)])
  (:cold) : String
  (let
    [source-start : i64 (lsp-offset-from-entry-start text source)]
    [source-end : i64 (lsp-offset-from-entry-end text source)]
    [dest-start : i64 (lsp-offset-from-entry-start text dest)]
    [dest-end : i64 (lsp-offset-from-entry-end text dest)]
    [source-text : String
      (string.substring text source-start (- source-end source-start))]
    [text-without-source : String
      (cat.str-cat
        (string.substring text 0 source-start)
        (string.substring
          text
          source-end
          (- (string.string-length text) source-end)))]
    [dest-end-new : i64
      (if (< source-start dest-start)
        (- dest-end (- source-end source-start))
        dest-end)]
    [before : String (string.substring text-without-source 0 dest-end-new)]
    [after : String
      (string.substring
        text-without-source
        dest-end-new
        (- (string.string-length text-without-source) dest-end-new))]
    (cat.str-cat before "
" source-text after)))

;; Helper: get offset from LspDeclEntry end position
(define (lsp-offset-from-entry-end
  [text : (& text str)]
  [entry : (& lvf.LspDeclEntry)])
  (:cold) : i64
  (lsp-offset-at-position
    text
    (- entry.form-end-line 1)
    (- entry.form-end-col 1)))

(define (lsp-decl-entry-contains-offset?
  [text : (& text str)]
  [entry : (& lvf.LspDeclEntry)]
  [offset : i64])
  (:cold) : bool
  (let
    [start : i64 (lsp-offset-from-entry-start text entry)]
    [end : i64 (lsp-offset-from-entry-end text entry)]
    (and (>= offset start) (< offset end))))

(define (lsp-decl-index-at-position
  [text : (& text str)]
  [decls : (& decls lsp_decl_vec.Vec)]
  [line : i64]
  [col : i64])
  (:cold) : i64
  (if (or (< line 0) (< col 0))
    -1
    (let
      [offset : i64 (lsp-offset-at-position text line col)]
      (if (>= offset (string.string-length text))
        -1
        (let
          [i : i64 0]
          [n : i64 (lsp_decl_vec.len decls)]
          [found : i64 -1]
          (while (and (< i n) (= found -1))
            (let
              [entry (lvf.lsp-decl-vec-ref decls i)]
              (if (lsp-decl-entry-contains-offset? text entry offset)
                (set! found i)
                (+= i 1))))
          found)))))

;; Helper: resolve a structural edit target from a position parameter.
(define (lsp-structural-name-from-position-with-decls
  [params : (& json.Json)]
  [text : (& str)]
  [decls : (& decls lsp_decl_vec.Vec)])
  (:cold) : String
  (match (json.object-get-value-owned-ref params "position")
    [(JsonFound position)
      (let
        [line : i64 (lsp-json-int-field-default position "line" 0)]
        [col : i64 (lsp-json-int-field-default position "character" 0)]
        [idx : i64 (lsp-decl-index-at-position text decls line col)]
        (if (= idx -1)
          ""
          (let
            [entry (lvf.lsp-decl-vec-ref decls idx)]
            (string.copy (& entry.name)))))]
    [(JsonMissing) ""]))

;; Helper: resolve a structural edit target by name first, then position.
(define (lsp-structural-move-name-with-decls
  [params : (& json.Json)]
  [text : (& str)]
  [decls : (& decls lsp_decl_vec.Vec)])
  (:cold) : String
  (match (lsp-json-string-field params "name")
    [(Ok name)
      (if (= (string.string-length name) 0)
        (lsp-structural-name-from-position-with-decls params text decls)
        name)]
    [(Missing) (lsp-structural-name-from-position-with-decls params text decls)]))

(define (lsp-structural-move-name [params : (& json.Json)] [text : (& str)])
  (:cold) : String
  (let
    [decls (lsp-scan-decls text)]
    (lsp-structural-move-name-with-decls params text decls)))

(define (lsp-decl-list-find-name
  [decls : (& decls lsp_decl_vec.Vec)]
  [name : (& str)])
  (:cold) : i64
  (let
    [i : i64 0]
    [n : i64 (lsp_decl_vec.len decls)]
    [found : i64 -1]
    (while (and (< i n) (= found -1))
      (let
        [entry (lvf.lsp-decl-vec-ref decls i)]
        (if (string.eq entry.name name)
          (set! found i)
          (+= i 1))))
    found))

(define (lsp-line-text-at [text : (& text str)] [line0 : i64])
  (:cold) : String
  (if (< line0 0)
    ""
    (let
      [n : i64 (string.string-length text)]
      [i : i64 0]
      [line : i64 0]
      [start : i64 0]
      (while (and (< i n) (< line line0))
        (when (source_text.source-text-line-break-end? text i n) (+= line 1))
        (+= i 1))
      (if (< line line0)
        ""
        (begin
          (set! start i)
          (while (and
            (< i n)
            (not (source_text.source-text-line-break-end? text i n)))
            (+= i 1))
          (if (and (> i start) (= (string.string-ref text (- i 1)) '\r'))
            (string.substring text start (- (- i 1) start))
            (string.substring text start (- i start))))))))

(define (lsp-decl-range-distance [offset : i64] [start : i64] [end : i64])
  (:cold) : i64
  (if (< offset start)
    (- start offset)
    (if (> offset end)
      (- offset end)
      0)))

(define (lsp-nearest-decl-index
  [text : (& text str)]
  [decls : (& decls lsp_decl_vec.Vec)]
  [offset : i64])
  (:cold) : i64
  (let
    [n : i64 (lsp_decl_vec.len decls)]
    [best : i64 -1]
    [best-distance : i64 (+ (string.string-length text) 1)]
    (for [i (iterator.range 0 n)]
      (let
        [entry (lvf.lsp-decl-vec-ref decls i)]
        [start : i64 (lsp-offset-from-entry-start text entry)]
        [end : i64 (lsp-offset-from-entry-end text entry)]
        [distance : i64 (lsp-decl-range-distance offset start end)]
        (when
          (< distance best-distance)
          (set! best i)
          (set! best-distance distance))))
    best))

(define (lsp-decl-entry-form-range-json [entry : (& entry lvf.LspDeclEntry)])
  (:cold) : json.Json
  (lsp-json-obj
    "start"
    (lsp-position entry.form-start-line entry.form-start-col)
    "end"
    (lsp-position entry.form-end-line entry.form-end-col)))

(define (lsp-position-context-json [text : String] [line : i64] [col : i64])
  (:cold) : json.Json
  (let
    [decls : lsp_decl_vec.Vec (lsp-scan-decls text)]
    [offset : i64
      (if (or (< line 0) (< col 0))
        -1
        (lsp-offset-at-position text line col))]
    [nearest-index : i64 (lsp-nearest-decl-index text decls offset)]
    [nearest-line : i64 -1]
    [nearest-col : i64 -1]
    [nearest-name : String ""]
    [nearest-kind : String ""]
    [nearest-range : json.Json JsonNull]
    (when
      (>= nearest-index 0)
      (let
        [entry (lvf.lsp-decl-vec-ref decls nearest-index)]
        (set! nearest-line (- entry.form-start-line 1))
        (set! nearest-col (- entry.form-start-col 1))
        (set! nearest-name (string.copy (& entry.name)))
        (set! nearest-kind (string.copy (& entry.kind)))
        (set! nearest-range (lsp-decl-entry-form-range-json entry))))
    (lsp-json-obj
      "requestedLine"
      (lsp-json-number line)
      "requestedCol"
      (lsp-json-number col)
      "lineText"
      (JsonString (lsp-line-text-at text line))
      "nearestFormLine"
      (lsp-json-number nearest-line)
      "nearestFormCol"
      (lsp-json-number nearest-col)
      "nearestFormName"
      (JsonString nearest-name)
      "nearestFormKind"
      (JsonString nearest-kind)
      "nearestFormRange"
      nearest-range)))

(define (lsp-position-error-message [base : String] [line : i64] [col : i64])
  (:cold) : String
  (cat.str-cat
    base
    " (line "
    (string.int->string line)
    ", col "
    (string.int->string col)
    ")"
    ""))

(define (lsp-write-position-context-error
  [id : json.Json]
  [text : String]
  [line : i64]
  [col : i64]
  [base-message : String])
  (:cold) : unit
  (let
    [message : String (lsp-position-error-message base-message line col)]
    (lsp-write-error-with-context
      id
      -32600
      message
      (lsp-position-context-json text line col))))

(define lsp-declaration-context-name-cap : i64
  32)

(define (lsp-decls-to-name-list-capped
  [decls : lsp_decl_vec.Vec]
  [idx : i64]
  [remaining : i64])
  (:cold) : json.JsonSeq
  (if (or (>= idx (lsp_decl_vec.len (& decls))) (<= remaining 0))
    (json.list-empty)
    (let
      [entry (lvf.lsp-decl-vec-ref decls idx)]
      [name : String (string.copy (& entry.name))]
      (lsp-json-list-cons
        (JsonString name)
        (lsp-decls-to-name-list-capped decls (+ idx 1) (- remaining 1))))))

(define (lsp-common-prefix-len [left : String] [right : (& str)])
  (:cold) : i64
  (let
    [left-len : i64 (string.string-length left)]
    [right-len : i64 (string.string-length right)]
    [limit : i64
      (if (< left-len right-len)
        left-len
        right-len)]
    [i : i64 0]
    [done : bool false]
    (while (and (< i limit) (not done))
      (if (= (string.string-ref left i) (string.string-ref right i))
        (+= i 1)
        (set! done true)))
    i))

(define (lsp-decl-name-similar? [needle : String] [name : (& str)])
  (:cold) : bool
  (if (or (= (string.string-length needle) 0) (= (string.string-length name) 0))
    false
    (or
      (string.contains name (& needle))
      (string.contains (& needle) name)
      (>= (lsp-common-prefix-len needle name) 2))))

(define (lsp-decls-to-similar-name-list
  [decls : (& decls lsp_decl_vec.Vec)]
  [idx : i64]
  [needle : String])
  (:cold) : json.JsonSeq
  (if (>= idx (lsp_decl_vec.len decls))
    (json.list-empty)
    (let
      [entry (lvf.lsp-decl-vec-ref decls idx)]
      [name : String (string.copy (& entry.name))]
      [rest : json.JsonSeq
        (lsp-decls-to-similar-name-list
          decls
          (+ idx 1)
          (string.copy (& needle)))]
      (if (lsp-decl-name-similar? needle name)
        (lsp-json-list-cons (JsonString name) rest)
        rest))))

(define (lsp-declaration-context-json
  [decls : lsp_decl_vec.Vec]
  [name : String])
  (:cold) : json.Json
  (let
    [all-name-count : i64 (lsp_decl_vec.len (& decls))]
    (lsp-json-obj
      "requestedName"
      (JsonString (string.copy (& name)))
      "similarNames"
      (lsp-json-array (lsp-decls-to-similar-name-list decls 0 name))
      "allNames"
      (lsp-json-array
        (lsp-decls-to-name-list-capped decls 0 lsp-declaration-context-name-cap))
      "allNameCount"
      (lsp-json-number all-name-count)
      "allNamesTruncated"
      (JsonBool (> all-name-count lsp-declaration-context-name-cap))
      "allNameLimit"
      (lsp-json-number lsp-declaration-context-name-cap)
      "declarationCount"
      (lsp-json-number all-name-count))))

(define (lsp-declaration-not-found-message [name : String])
  (:cold) : String
  (if (= (string.string-length name) 0)
    "Declaration not found"
    (string.concat3-borrowed "Declaration '" name "' not found")))

(define (lsp-write-declaration-context-error
  [id : json.Json]
  [decls : lsp_decl_vec.Vec]
  [name : String]
  [message : String])
  (:cold) : unit
  (lsp-write-error-with-context
    id
    -32600
    message
    (lsp-declaration-context-json decls name)))

(define (lsp-write-declaration-not-found-error
  [id : json.Json]
  [decls : lsp_decl_vec.Vec]
  [name : String])
  (:cold) : unit
  (lsp-write-declaration-context-error
    id
    decls
    (string.copy (& name))
    (lsp-declaration-not-found-message name)))

(define (lsp-tl-request-uri [params : (& json.Json)])
  (:cold) : LspJsonText
  (match (json.object-get-value-owned-ref params "textDocument")
    [(JsonFound document) (lsp-json-string-field document "uri")]
    [(JsonMissing) Missing]))

(define (lsp-cache-string-copy [text : (& str)])
  (:cold) : String
  (if (> lsp-document-cache-arena 0)
    (in-arena
      (unsafe
        (arena.from-raw-handle lsp-document-cache-arena))
      (string.copy text))
    (string.copy text)))

(define (lsp-diagnostic-uris-copy [uris : (& uris lvf.LspDiagnosticUris)])
  (:cold) : lvf.LspDiagnosticUris
  (let
    [n : i64 uris.len]
    [slots : (__tl_dyn-array String) (__tl_make-array String n)]
    (for [index (iterator.range 0 n)]
      (set!
        (array-ref slots index)
        (string.copy (& (array-ref uris.slots index)))))
    (lvf.LspDiagnosticUris slots n)))

(define (lsp-cache-diagnostic-uris-copy [uris : (& uris lvf.LspDiagnosticUris)])
  (:cold) : lvf.LspDiagnosticUris
  (if (> lsp-document-cache-arena 0)
    (in-arena
      (unsafe
        (arena.from-raw-handle lsp-document-cache-arena))
      (lsp-diagnostic-uris-copy uris))
    (lsp-diagnostic-uris-copy uris)))

(define (lsp-tl-save-doc!
  [docs : (&mut lsp_document_vec.Vec)]
  [uri : String]
  [path : String]
  [diagnostic-uris : lvf.LspDiagnosticUris]
  [formatted : (& str)])
  (:cold) : LspSaveResult
  (let
    [_ (try (lsp-validate-edited-document formatted))]
    (match (io.try-write-file (& path) (byte_buf.str-as-bytes formatted))
      [(OkIoUnit)
        (let
          [cached-uri : String (lsp-cache-string-copy uri)]
          [cached-path : String (lsp-cache-string-copy path)]
          [cached-text : String (lsp-cache-string-copy formatted)]
          (lsp-documents-set-versioned!
            docs
            cached-uri
            cached-path
            cached-text
            -1
            diagnostic-uris)
          (Ok unit))]
      [(ErrIoUnit message)
        (Err
          (string.concat3-borrowed
            "Failed to write document: "
            (io.error-message message)
            ""))])))

(define (lsp-tl-save-known-and-continue
  [id : json.Json]
  [docs : lsp_document_vec.Vec]
  [uri : String]
  [path : String]
  [diagnostic-uris : lvf.LspDiagnosticUris]
  [formatted : String])
  (:cold) : LspDocumentHandleResult
  (match (lsp-tl-save-doc! (&mut docs) uri path diagnostic-uris formatted)
    [(Ok _)
      (lsp-write-response
        id
        (lsp-json-obj
          "success"
          (JsonBool true)
          "text"
          (JsonString (string.copy (& formatted)))
          "positionMap"
          (lsp-position-map-for-text formatted)))
      (Continue docs)]
    [(Err message) (lsp-document-request-error id message docs)]))

(define (lsp-tl-save-and-continue
  [id : json.Json]
  [params : (& json.Json)]
  [docs : lsp_document_vec.Vec]
  [formatted : String])
  (:cold) : LspDocumentHandleResult
  (match (lsp-tl-request-uri params)
    [(Ok uri)
      (match (lsp-documents-lookup docs uri)
        [(Found path _ diagnostic-uris)
          (lsp-tl-save-known-and-continue
            id
            docs
            uri
            path
            diagnostic-uris
            formatted)]
        [(Missing)
          (match (lsp-file-uri-to-path uri)
            [(Ok path)
              (lsp-tl-save-known-and-continue
                id
                docs
                uri
                path
                (lsp-diagnostic-uris-empty)
                formatted)]
            [(Err message) (lsp-document-request-error id message docs)])])]
    [(Missing)
      (lsp-document-request-error
        id
        "Missing uri in textDocument parameter"
        docs)]))

(define (lsp-write-structural-edit-success
  [id : json.Json]
  [params : (& json.Json)]
  [docs : lsp_document_vec.Vec]
  [result : String])
  (:cold) : LspDocumentHandleResult
  (let
    [formatted : String (lsp-format-edit-text result)]
    (lsp-tl-save-and-continue id params docs formatted)))

(define (lsp-write-position-context-error-from-params
  [id : json.Json]
  [params : (& json.Json)]
  [docs : lsp_document_vec.Vec]
  [base-message : String])
  (:cold) : LspDocumentHandleResult
  (match (lsp-get-document-ref params (&mut docs))
    [(Found _ text _)
      (match (json.object-get-value-owned-ref params "position")
        [(JsonFound position)
          (let
            [line : i64 (lsp-json-int-field-default position "line" 0)]
            [col : i64 (lsp-json-int-field-default position "character" 0)]
            (lsp-write-position-context-error id text line col base-message)
            (Continue docs))]
        [(JsonMissing) (lsp-document-request-error id base-message docs)])]
    [(Missing) (lsp-document-request-error id base-message docs)]))

(define (lsp-write-declaration-context-error-from-params
  [id : json.Json]
  [params : (& json.Json)]
  [docs : lsp_document_vec.Vec])
  (:cold) : LspDocumentHandleResult
  (match (lsp-get-document-decls params (&mut docs))
    [(Found _ text _ decls)
      (let
        [name : String (lsp-structural-move-name-with-decls params text decls)]
        (lsp-write-declaration-not-found-error id decls name)
        (Continue docs))]
    [(Missing) (lsp-document-request-error id "Declaration not found" docs)]))

(define (lsp-write-contextual-edit-error
  [id : json.Json]
  [params : (& json.Json)]
  [docs : lsp_document_vec.Vec]
  [message : String])
  (:cold) : LspDocumentHandleResult
  (cond
    [(string.eq message "No form found at position")
      (lsp-write-position-context-error-from-params id params docs message)]
    [(string.eq message "Declaration not found")
      (lsp-write-declaration-context-error-from-params id params docs)]
    [else (lsp-document-request-error id message docs)]))

(define (lsp-write-structural-edit-result
  [id : json.Json]
  [params : (& json.Json)]
  [docs : lsp_document_vec.Vec]
  [result : LspEditResult])
  (:cold) : LspDocumentHandleResult
  (match result
    [(Ok replaced) (lsp-write-structural-edit-success id params docs replaced)]
    [(Err message) (lsp-write-contextual-edit-error id params docs message)]))

(define (lsp-write-replace-body-validation-error
  [id : json.Json]
  [docs : lsp_document_vec.Vec]
  [new-body : String])
  (:cold) : LspDocumentHandleResult
  (lsp-write-error-with-data
    id
    -32600
    (lsp-replace-body-validation-message new-body)
    (lsp-replace-body-validation-data new-body))
  (Continue docs))

(define (lsp-write-read-form-success
  [id : json.Json]
  [form-text : String]
  [docs : lsp_document_vec.Vec])
  (:cold) : LspDocumentHandleResult
  (lsp-write-response
    id
    (lsp-json-obj "success" (JsonBool true) "form" (JsonString form-text)))
  (Continue docs))

(define (lsp-write-read-form-result
  [id : json.Json]
  [params : json.Json]
  [result : LspStringResult]
  [docs : lsp_document_vec.Vec])
  (:cold) : LspDocumentHandleResult
  (match result
    [(Ok form-text) (lsp-write-read-form-success id form-text docs)]
    [(Err message) (lsp-write-contextual-edit-error id params docs message)]))

(define (lsp-write-missing-structural-name-error
  [id : json.Json]
  [params : json.Json]
  [docs : lsp_document_vec.Vec])
  (:cold) : LspDocumentHandleResult
  (match (json.object-get-value-owned-ref (& params) "position")
    [(JsonFound _)
      (lsp-write-position-context-error-from-params
        id
        params
        docs
        "Could not extract function name at position")]
    [(JsonMissing)
      (lsp-document-request-error id "Missing name or position parameter" docs)]))

(define (lsp-structural-move-after-destination
  [id : json.Json]
  [params : json.Json]
  [docs : lsp_document_vec.Vec]
  [text : String]
  [decls : lsp_decl_vec.Vec]
  [name : String]
  [destination : String])
  (:cold) : LspDocumentHandleResult
  (match (lsp-structural-move-after-destination-text
    text
    decls
    name
    destination)
    [(Ok result) (lsp-write-structural-edit-success id params docs result)]
    [(Err message)
      (cond
        [(string.eq message "Declaration not found")
          (lsp-write-declaration-not-found-error id decls name)
          (Continue docs)]
        [(string.eq message "Destination declaration not found")
          (lsp-write-declaration-context-error
            id
            decls
            (string.copy (& destination))
            (string.concat3-borrowed
              "Destination declaration '"
              destination
              "' not found"))
          (Continue docs)]
        [else (lsp-document-request-error id message docs)])]))

(define (lsp-structural-move-direction
  [id : json.Json]
  [params : json.Json]
  [docs : lsp_document_vec.Vec]
  [text : String]
  [decls : lsp_decl_vec.Vec]
  [name : String]
  [direction : String])
  (:cold) : LspDocumentHandleResult
  (match (lsp-structural-move-direction-text text decls name direction)
    [(Ok result) (lsp-write-structural-edit-success id params docs result)]
    [(Err message)
      (if (string.eq message "Declaration not found")
        (begin
          (lsp-write-declaration-not-found-error id decls name)
          (Continue docs))
        (lsp-document-request-error id message docs))]))

;; tl/move - Move a form by name or position.
(define (lsp-handle-tl-structural-move
  [id : json.Json]
  [params : json.Json]
  [docs : lsp_document_vec.Vec])
  (:cold) : LspDocumentHandleResult
  (match (lsp-get-document-decls params (&mut docs))
    [(Found path text _ decls)
      (let
        [name : String (lsp-structural-move-name-with-decls params text decls)]
        (if (= (string.string-length name) 0)
          (lsp-write-missing-structural-name-error id params docs)
          (match (lsp-json-string-field params "destination")
            [(Ok destination)
              (lsp-structural-move-after-destination
                id
                params
                docs
                text
                decls
                name
                destination)]
            [(Missing)
              (match (lsp-json-string-field params "direction")
                [(Ok direction)
                  (lsp-structural-move-direction
                    id
                    params
                    docs
                    text
                    decls
                    name
                    direction)]
                [(Missing)
                  (lsp-document-request-error
                    id
                    "Missing direction or destination parameter"
                    docs)])])))]
    [(Missing) (lsp-document-request-error id "Document not found" docs)]))

;; One `tl/expandMacro` frame: the macro, its defining source and the
;; invocation range in the document.
(define (lsp-expand-frame-json
  [text : (& text str)]
  [frame : expand.CompilerExpandFrame])
  (:cold) : json.Json
  (lsp-json-obj
    "macro"
    (JsonString frame.macro-name)
    "definedIn"
    (JsonString frame.module-path)
    "range"
    (lsp-json-obj
      "start"
      (lsp-position-from-byte-line-col text frame.start-line frame.start-col)
      "end"
      (lsp-position-from-byte-line-col text frame.end-line frame.end-col))))

(define (lsp-expand-frames-json
  [text : (& text str)]
  [frames : (& frames expand.CompilerExpandFrames)])
  (:cold) : json.Json
  (let
    [items : json.JsonSeq (json.list-empty)]
    [index : i64 (- frames.len 1)]
    (while (>= index 0)
      (set!
        items
        (lsp-json-list-cons
          (lsp-expand-frame-json
            text
            (expand.compiler-expand-frame-ref frames index))
          items))
      (set! index (- index 1)))
    (lsp-json-array items)))

;; tl/expandMacro - The checked expansion of the innermost macro invocation at
;; `position`, answered by the same query as `typelisp expand` (#7067) over the
;; document's current text. The response names the selected macro and lists
;; every enclosing invocation from the outermost inward.
(define (lsp-handle-tl-expand-macro
  [id : json.Json]
  [params : json.Json]
  [docs : lsp_document_vec.Vec]
  [stdlib-roots : lsp_svec.Vec]
  [cfgs : sym_i64_env.SymI64Env]
  [session : i64])
  (:cold) : LspDocumentHandleResult
  (match (lsp-get-document-ref params (&mut docs))
    [(Found path text _)
      (match (json.object-get params "position")
        [(JsonFound position)
          (let
            [line0 : i64 (lsp-json-int-field-default position "line" -1)]
            [char0 : i64 (lsp-json-int-field-default position "character" -1)]
            (match (lsp-offset-at-position-checked (& text) line0 char0)
              [(Missing)
                (lsp-write-error id -32602 "Invalid position parameter")
                (Continue docs)]
              [(Found offset)
                (let
                  [byte-lc : LspLineCol
                    (lsp-byte-line-col-at-offset text offset)]
                  [source (string.copy (& text))]
                  (match (lsp-in-compiler-session
                    session
                    (lsp-typecheck-tool-session-before!)
                    (expand.compiler-expand-source-at
                      (string.copy (& path))
                      source
                      stdlib-roots
                      cfgs
                      byte-lc.line
                      byte-lc.col
                      expand.compiler-expand-default-max-bytes))
                    [(Expanded frames expansion truncated _)
                      (let
                        [selected : expand.CompilerExpandFrame
                          (expand.compiler-expand-frame-ref
                            (& frames)
                            (- frames.len 1))]
                        (lsp-write-response
                          id
                          (lsp-json-obj
                            "success"
                            (JsonBool true)
                            "macro"
                            (JsonString selected.macro-name)
                            "definedIn"
                            (JsonString selected.module-path)
                            "frames"
                            (lsp-expand-frames-json (& text) (& frames))
                            "expansion"
                            (JsonString (string.copy (& expansion)))
                            "truncated"
                            (JsonBool truncated))))]
                    [(NotFound _)
                      (lsp-write-response
                        id
                        (lsp-json-obj
                          "success"
                          (JsonBool false)
                          "error"
                          (JsonString "No macro invocation at this position")))]
                    [(Failed _)
                      (lsp-write-response
                        id
                        (lsp-json-obj
                          "success"
                          (JsonBool false)
                          "error"
                          (JsonString
                            "The document does not load; run tl/check for its diagnostics")))])
                  (lsp-in-compiler-session
                    session
                    (lsp-typecheck-tool-session-after!))
                  (Continue docs))]))]
        [(JsonMissing)
          (lsp-document-request-error id "Missing position parameter" docs)])]
    [(Missing) (lsp-document-request-error id "Document not found" docs)]))

(define (lsp-check-cache-valid? [check-cache : (& lvf.LspCheckCache)])
  (:cold) : bool
  (match check-cache
    [(LspCheckCacheInvalid) false]
    [_ true]))

(define (lsp-check-cache-json [check-cache : lvf.LspCheckCache])
  (:cold) : json.Json
  (match check-cache
    [(LspCheckCacheOk) (lsp-json-obj "success" (JsonBool true))]
    [(LspCheckCacheErr message)
      (lsp-json-obj "success" (JsonBool false) "error" (JsonString message))]
    [(LspCheckCacheInvalid)
      (lsp-json-obj
        "success"
        (JsonBool false)
        "error"
        (JsonString "Check cache invalid"))]))

(define (lsp-typecheck-tool-session-before!)
  (:cold) : unit
  ;; Preserve the loader program cache across interactive checks. The loader
  ;; only caches imported files and embedded stdlib programs here; unsaved
  ;; document text still goes through compiler-load-source and is reparsed.
  (compiler_check_core.compiler-check-reset-pools!)
  (compiler_check_core.compiler-check-reset-interns!))

(define (lsp-typecheck-tool-session-after!)
  (:cold) : unit
  (compiler_check_core.compiler-check-reset-pools!)
  (compiler_check_core.compiler-check-reset-interns!))

(define (lsp-write-check-cache-response
  [id : json.Json]
  [check-cache : lvf.LspCheckCache])
  (:cold) : unit
  (lsp-write-response id (lsp-check-cache-json check-cache)))

(define (lsp-check-source-cache
  [path : String]
  [text : String]
  [stdlib-roots : lsp_svec.Vec]
  [cfgs : sym_i64_env.SymI64Env]
  [project : (& compiler_check_core.CompilerCheckSourceProject)]
  [error-limit : i64]
  [session : i64])
  (:cold) : lvf.LspCheckCache
  (match (lsp-validate-forms-for-session text session)
    [(Valid)
      (match (lsp-in-compiler-session
        session
        (compiler_check_core.compiler-check-source-in-project
          (string.copy (& path))
          text
          stdlib-roots
          cfgs
          project
          (tc.tc-serial-job-state)
          error-limit))
        [(Ok _ _) LspCheckCacheOk]
        [(Err diag _)
          (let
            [first : cdiag.CompilerDiagnostic
              (cdiag.compiler-diagnostic-list-first (& (deref diag)))]
            (LspCheckCacheErr (cdiag.compiler-diagnostic-message first)))])]
    [(Invalid line col msg ctx _)
      (LspCheckCacheErr (lsp-validation-error-message line col msg ctx))]))

(define (lsp-document-cache-check-result [check-cache : (& lvf.LspCheckCache)]) : lvf.LspCheckCache
  (if (> lsp-document-cache-arena 0)
    (in-arena
      (unsafe
        (arena.from-raw-handle lsp-document-cache-arena))
      (lsp-check-cache-copy check-cache))
    (lsp-check-cache-copy check-cache)))

(define (lsp-document-cache-lint [lint-cache : (& lvf.LspLintCache)]) : lvf.LspLintCache
  (if (> lsp-document-cache-arena 0)
    (in-arena
      (unsafe
        (arena.from-raw-handle lsp-document-cache-arena))
      (lsp-lint-cache-copy lint-cache))
    (lsp-lint-cache-copy lint-cache)))

(define (lsp-run-check-and-respond
  [id : json.Json]
  [uri : String]
  [path : String]
  [text : String]
  [docs : lsp_document_vec.Vec]
  [stdlib-roots : lsp_svec.Vec]
  [cfgs : sym_i64_env.SymI64Env]
  [project : (& compiler_check_core.CompilerCheckSourceProject)]
  [error-limit : i64]
  [session : i64])
  (:cold) : LspDocumentHandleResult
  (let
    [check-cache : lvf.LspCheckCache LspCheckCacheInvalid]
    (lsp-in-compiler-session session (lsp-typecheck-tool-session-before!))
    (set!
      check-cache
      (lsp-check-source-cache
        path
        text
        stdlib-roots
        cfgs
        project
        error-limit
        session))
    (let
      [doc-index : i64 (lsp-documents-find-index docs uri)]
      (when
        (>= doc-index 0)
        (set!
          (array-ref docs.slots doc-index).check-cache
          (lsp-document-cache-check-result (& check-cache))))
      (lsp-write-check-cache-response id check-cache)
      (lsp-in-compiler-session session (lsp-typecheck-tool-session-after!))
      (Continue docs))))

(define (lsp-handle-tl-check
  [id : json.Json]
  [params : json.Json]
  [docs : lsp_document_vec.Vec]
  [stdlib-roots : lsp_svec.Vec]
  [cfgs : sym_i64_env.SymI64Env]
  [project : (& compiler_check_core.CompilerCheckSourceProject)]
  [error-limit : i64]
  [session : i64])
  (:cold) : LspDocumentHandleResult
  (let
    [uri : String
      (match (lsp-json-string-field params "uri")
        [(Ok u) u]
        [(Missing)
          (match (json.object-get params "textDocument")
            [(JsonFound document)
              (match (lsp-json-string-field document "uri")
                [(Ok u) u]
                [(Missing) ""])]
            [(JsonMissing) ""])])]
    (if (string.eq uri "")
      (lsp-document-request-error id "Missing uri parameter" docs)
      (let
        [doc-index : i64 (lsp-documents-find-index docs uri)]
        (if (>= doc-index 0)
          (if (lsp-check-cache-valid?
            (& (array-ref docs.slots doc-index).check-cache))
            (begin
              (lsp-write-check-cache-response
                id
                (lsp-check-cache-copy
                  (& (array-ref docs.slots doc-index).check-cache)))
              (Continue docs))
            (lsp-run-check-and-respond
              id
              uri
              (string.copy (& (array-ref docs.slots doc-index).path))
              (string.copy (& (array-ref docs.slots doc-index).text))
              docs
              stdlib-roots
              cfgs
              project
              error-limit
              session))
          (match (lsp-file-uri-to-path uri)
            [(Ok path)
              (let
                [text : String (lsp-read-file-text-or (& path) "")]
                (if (string.eq text "")
                  (begin
                    (lsp-write-response
                      id
                      (lsp-json-obj
                        "success"
                        (JsonBool false)
                        "error"
                        (JsonString "Could not read document")))
                    (Continue docs))
                  (lsp-run-check-and-respond
                    id
                    uri
                    path
                    text
                    docs
                    stdlib-roots
                    cfgs
                    project
                    error-limit
                    session)))]
            [(Err message)
              (lsp-write-response
                id
                (lsp-json-obj
                  "success"
                  (JsonBool false)
                  "error"
                  (JsonString message)))
              (Continue docs)]))))))

(define (lsp-nearest-inlay-hint-index
  [inlay-state : tc.TcInlayHintState]
  [text : (& text str)]
  [line1 : i64]
  [col1 : i64])
  (:cold) : i64
  (let
    [size : i64 (tc.tc-inlay-hints-size-for-state inlay-state)]
    [best-idx : i64 -1]
    [best-dist : i64 999999999]
    (for [i (iterator.range 0 size)]
      (let
        [hint-line : i64 (tc.tc-inlay-hint-line-at-for-state inlay-state i)]
        [hint-col : i64 (tc.tc-inlay-hint-col-at-for-state inlay-state i)]
        [d-line : i64
          (if (< hint-line line1)
            (- line1 hint-line)
            (- hint-line line1))]
        [d-col : i64
          (if (< hint-col col1)
            (- col1 hint-col)
            (- hint-col col1))]
        [dist : i64 (+ (* d-line 1000) d-col)]
        [off : i64
          (source_text.source-text-offset-at-byte-position
            text
            (- hint-line 1)
            (- hint-col 1))]
        [belongs-to-document : bool
          (or
            (lsp-inlay-valid-binding? text off)
            (lsp-inlay-valid-expr? text off))]
        ;; Typecheck traverses imports before the entry source and the
        ;; shared hint buffer is not file-attributed. Never select an
        ;; imported hint merely because its line/column is numerically
        ;; close to the requested document position.
        (when
          (and belongs-to-document (< dist best-dist))
          (set! best-dist dist)
          (set! best-idx i))))
    best-idx))

;; tl/getType - Type of expression at cursor
(define (lsp-handle-tl-get-type-at
  [id : json.Json]
  [params : json.Json]
  [docs : lsp_document_vec.Vec]
  [stdlib-roots : lsp_svec.Vec]
  [job-state : tc.TcJobState]
  [cfgs : sym_i64_env.SymI64Env]
  [project : (& compiler_check_core.CompilerCheckSourceProject)]
  [error-limit : i64]
  [session : i64])
  (:cold) : LspDocumentHandleResult
  (match (lsp-get-document-ref params (&mut docs))
    [(Found path text _)
      (match (json.object-get params "position")
        [(JsonFound position)
          (let
            [line0 : i64 (lsp-json-int-field-default position "line" 0)]
            [char0 : i64 (lsp-json-int-field-default position "character" 0)]
            [position-off : i64 (lsp-offset-at-position text line0 char0)]
            [byte-lc : LspLineCol
              (lsp-byte-line-col-at-offset text position-off)]
            [line1 : i64 byte-lc.line]
            [col1 : i64 byte-lc.col]
            [inlay-state : tc.TcInlayHintState
              (tc.tc-job-state-inlay-hints job-state)]
            [source (string.copy (& text))]
            (lsp-in-compiler-session
              session
              (lsp-typecheck-tool-session-before!)
              (tc.tc-inlay-hints-enable-for-state! inlay-state)
              (match (compiler_check_core.compiler-check-source-in-project
                (string.copy (& path))
                source
                stdlib-roots
                cfgs
                project
                job-state
                error-limit)
                [(or (Ok _ _) (Err _ _)) unit]))
            (let
              [found-idx : i64
                (lsp-nearest-inlay-hint-index inlay-state text line1 col1)]
              (tc.tc-inlay-hints-disable-for-state! inlay-state)
              (if (= found-idx -1)
                ;; Fallback: try to find explicit type annotation
                (let
                  [off : i64 (lsp-offset-at-position text line0 char0)]
                  [sym : String (lsp-symbol-at-offset text off)]
                  [bind-type : String
                    (if (string.eq sym "")
                      ""
                      (lsp-binding-type text (lsp-symbol-base sym) off))]
                  (if (string.eq bind-type "")
                    (lsp-write-response
                      id
                      (lsp-json-obj
                        "success"
                        (JsonBool false)
                        "error"
                        (JsonString "No type information at this position")))
                    (lsp-write-response
                      id
                      (lsp-json-obj
                        "success"
                        (JsonBool true)
                        "type"
                        (JsonString bind-type)))))
                (let
                  [found-type : String
                    (tc.tc-inlay-hint-type-at-for-state inlay-state found-idx)]
                  (lsp-write-response
                    id
                    (lsp-json-obj
                      "success"
                      (JsonBool true)
                      "type"
                      (JsonString found-type))))))
            (lsp-in-compiler-session
              session
              (lsp-typecheck-tool-session-after!))
            (Continue docs))]
        [(JsonMissing)
          (lsp-document-request-error id "Missing position parameter" docs)])]
    [(Missing) (lsp-document-request-error id "Document not found" docs)]))

(define (lsp-quoted-datum-end [text : (& text str)] [start : i64] [limit : i64])
  (:cold) : i64
  (let
    [datum-start : i64 (source_text.source-text-skip-space text start limit)]
    (if (>= datum-start limit)
      limit
      (let
        [first : char (string.string-ref text datum-start)]
        (cond
          [(= first '(') (lsp-skip-paren-group text datum-start limit)]
          [(= first '"')
            (source_text.source-text-skip-string text datum-start limit)]
          [(= first '\'')
            (let
              [past : i64
                (source_text.source-text-skip-char-literal
                  text
                  datum-start
                  limit)]
              (if (> past (+ datum-start 1))
                past
                (lsp-quoted-datum-end text (+ datum-start 1) limit)))]
          [(or (= first '`') (= first ','))
            (lsp-quoted-datum-end
              text
              (+
                datum-start
                (if (and
                  (= first ',')
                  (< (+ datum-start 1) limit)
                  (= (string.string-ref text (+ datum-start 1)) '@'))
                  2
                  1))
              limit)]
          [else (lsp-call-scan-token text datum-start limit)])))))

(define (lsp-symbol-in-quoted-data-range?
  [text : (& text str)]
  [start : i64]
  [limit : i64]
  [target : i64]
  [quoted : bool])
  (:cold) : bool
  (let
    [cursor : i64 start]
    (while (and (< cursor limit) (<= cursor target))
      (let
        [current : char (string.string-ref text cursor)]
        (cond
          [(source_text.source-text-space? current)
            (set! cursor (source_text.source-text-skip-space text cursor limit))]
          [(= current ';')
            (set! cursor (source_text.source-text-skip-line text cursor limit))]
          [(= current '"')
            (set!
              cursor
              (source_text.source-text-skip-string text cursor limit))]
          [(= current '\'')
            (let
              [past : i64
                (source_text.source-text-skip-char-literal text cursor limit)]
              (if (> past (+ cursor 1))
                (set! cursor past)
                (let
                  [datum-start : i64
                    (source_text.source-text-skip-space text (+ cursor 1) limit)]
                  [datum-end : i64
                    (lsp-quoted-datum-end text (+ cursor 1) limit)]
                  (if (and (>= target datum-start) (< target datum-end))
                    (return true)
                    (set! cursor datum-end)))))]
          [(= current '`')
            (let
              [datum-start : i64
                (source_text.source-text-skip-space text (+ cursor 1) limit)]
              [datum-end : i64 (lsp-quoted-datum-end text (+ cursor 1) limit)]
              (if (and (>= target datum-start) (< target datum-end))
                (return true)
                (set! cursor datum-end)))]
          [(= current ',')
            (let
              [prefix-end : i64
                (+
                  cursor
                  (if (and
                    (< (+ cursor 1) limit)
                    (= (string.string-ref text (+ cursor 1)) '@'))
                    2
                    1))]
              [datum-start : i64
                (source_text.source-text-skip-space text prefix-end limit)]
              [datum-end : i64 (lsp-quoted-datum-end text prefix-end limit)]
              (if (and (>= target datum-start) (< target datum-end))
                (return
                  (lsp-symbol-in-quoted-data-range?
                    text
                    datum-start
                    datum-end
                    target
                    false))
                (set! cursor datum-end)))]
          [(= current '(')
            (let
              [form-end : i64 (lsp-skip-paren-group text cursor limit)]
              [head-start : i64
                (source_text.source-text-skip-space text (+ cursor 1) form-end)]
              [head-end : i64 (lsp-scan-ident text head-start form-end)]
              (if (and (>= target cursor) (< target form-end))
                (if (and (>= target head-start) (< target head-end))
                  (return quoted)
                  (let
                    [head : String
                      (string.substring text head-start (- head-end head-start))]
                    [child-quoted : bool
                      (cond
                        [(or
                            (string.eq head "quote")
                            (string.eq head "quasiquote"))
                          true]
                        [(or
                            (string.eq head "unquote")
                            (string.eq head "unquote-splicing"))
                          false]
                        [else quoted])]
                    (return
                      (lsp-symbol-in-quoted-data-range?
                        text
                        head-end
                        form-end
                        target
                        child-quoted))))
                (set! cursor form-end)))]
          [else
            (let
              [token-end : i64 (lsp-call-scan-token text cursor limit)]
              (if (and (>= target cursor) (< target token-end))
                (return quoted)
                (set!
                  cursor
                  (if (> token-end cursor)
                    token-end
                    (+ cursor 1)))))])))
    false))

(define (lsp-symbol-in-quoted-data? [text : (& str)] [target : i64])
  (:cold) : bool
  (lsp-symbol-in-quoted-data-range?
    text
    0
    (string.string-length text)
    target
    false))

;; Maximal identifier token covering `off`, limited to source code. Comments,
;; strings, character literals, and quoted data deliberately produce no
;; semantic fallback symbol.
(define (lsp-code-symbol-at-offset [text : (& text str)] [off : i64])
  (:cold) : String
  (let
    [n : i64 (string.string-length text)]
    [i : i64 0]
    (if (or (< off 0) (>= off n))
      ""
      (begin
        (while (and (< i n) (<= i off))
          (let
            [c : char (string.string-ref text i)]
            (cond
              [(= c ';') (set! i (source_text.source-text-skip-line text i n))]
              [(= c '"')
                (set! i (source_text.source-text-skip-string text i n))]
              [(= c '\'')
                (set! i (source_text.source-text-skip-char-literal text i n))]
              [(lsp-ident-char? c)
                (let
                  [end : i64 (lsp-scan-ident text i n)]
                  (when
                    (< off end)
                    (return (string.substring text i (- end i))))
                  (set! i end))]
              [else (+= i 1)])))
        ""))))

(define (lsp-document-highlight-range
  [candidate : (& candidate LspDocumentHighlightCandidate)])
  (:cold) : json.Json
  (lsp-json-obj
    "start"
    (lsp-position
      candidate.start-line
      (if lsp-position-encoding-utf8
        candidate.start-col
        candidate.utf16-start-col))
    "end"
    (lsp-position
      candidate.end-line
      (if lsp-position-encoding-utf8
        candidate.end-col
        candidate.utf16-end-col))))

(define (lsp-document-highlight
  [candidate : (& candidate LspDocumentHighlightCandidate)])
  (:cold) : json.Json
  (lsp-json-obj
    "range"
    (lsp-document-highlight-range candidate)
    "kind"
    (lsp-json-number candidate.kind)))

(define (lsp-document-highlight-kind [access : sem.CompilerSemanticAccess])
  (:cold) : i64
  (match access
    [(None) 1]
    [(Read) 2]
    ;; LSP has no combined read/write highlight. Prefer the stronger write
    ;; classification when a future semantic producer proves both.
    [(or (Write) (ReadWrite)) 3]))

(define (lsp-document-highlight-candidate-less?
  [left : (& left LspDocumentHighlightCandidate)]
  [right : (& right LspDocumentHighlightCandidate)])
  (:cold) : bool
  (cond
    [(< left.start-byte right.start-byte) true]
    [(> left.start-byte right.start-byte) false]
    [else (< left.end-byte right.end-byte)]))

(define (lsp-document-highlight-results-insert!
  [results : (&mut results LspDocumentHighlightResults)]
  [candidate : LspDocumentHighlightCandidate])
  (:cold) : unit
  (let
    [index : i64 0]
    [duplicate : i64 -1]
    (while (and (< index results.len) (< duplicate 0))
      (let
        [existing : LspDocumentHighlightCandidate
          (array-ref results.slots index)]
        (when
          (and
            (= candidate.start-byte existing.start-byte)
            (= candidate.end-byte existing.end-byte))
          (set! duplicate index))
        (+= index 1)))
    (if (>= duplicate 0)
      (when
        (> candidate.kind (array-ref results.slots duplicate).kind)
        (set! (array-ref results.slots duplicate).kind candidate.kind))
      (begin
        (when
          (>= results.len (array-length results.slots))
          (let
            [old-capacity : i64 (array-length results.slots)]
            [new-capacity : i64
              (if (< old-capacity 8)
                8
                (* old-capacity 2))]
            [bigger : (__tl_dyn-array LspDocumentHighlightCandidate)
              (__tl_make-array LspDocumentHighlightCandidate new-capacity)]
            (for [copy-index (iterator.range 0 results.len)]
              (unsafe
                (ptr-write!
                  (ptr-offset (__tl_array-data bigger) copy-index)
                  (array-ref results.slots copy-index))))
            (set! results.slots bigger)))
        (let
          [position : i64 0]
          [write : i64 results.len]
          (while (and
            (< position results.len)
            (not
              (lsp-document-highlight-candidate-less?
                (& candidate)
                (& (array-ref results.slots position)))))
            (+= position 1))
          ;; Rotate the candidate in: each later row moves up one slot into the
          ;; unused slot at `write`, whose stale value is dropped.
          (let
            [carry : LspDocumentHighlightCandidate candidate]
            [cursor : i64 position]
            (while (<= cursor write)
              (set! carry (replace! (array-ref results.slots cursor) carry))
              (+= cursor 1)))
          (+= results.len 1))))))

(define (lsp-document-highlights-at
  [doc : (& doc lvf.LspDocument)]
  [byte-position : i64])
  (:cold) : LspDocumentHighlightResults
  (let
    [results : LspDocumentHighlightResults
      (LspDocumentHighlightResults
        (__tl_make-array LspDocumentHighlightCandidate 0)
        0
        0)]
    [cursor-index : i64 (lsp-document-semantic-record-at doc byte-position)]
    (if (< cursor-index 0)
      results
      (let
        [semantic-index : sem.CompilerSemanticSourceIndex doc.semantic.index]
        [cursor : sem.CompilerSemanticRecord
          (sem.compiler-semantic-source-index-get
            (& semantic-index)
            cursor-index)]
        [document-path : String
          (lsp-normalized-absolute-path (string.copy (& doc.path)))]
        (if (not (lsp-semantic-record-exact-editable? cursor))
          results
          (begin
            (for [record-index
              (iterator.range
                0
                (sem.compiler-semantic-source-index-len (& semantic-index)))]
              (let
                [record : sem.CompilerSemanticRecord
                  (sem.compiler-semantic-source-index-get
                    (& semantic-index)
                    record-index)]
                (+= results.record-visits 1)
                (when
                  (and
                    (sem.compiler-semantic-symbol-id-eq?
                      cursor.symbol
                      record.symbol)
                    (lsp-semantic-record-exact-editable? record)
                    (string.eq
                      (lsp-normalized-absolute-path
                        (string.copy (& record.span.path)))
                      document-path))
                  (lsp-document-highlight-results-insert!
                    (&mut results)
                    (let
                      [source : ast.AstSourceSpan record.span.source]
                      (LspDocumentHighlightCandidate
                        record.span.start-byte
                        record.span.end-byte
                        (ast.ast-source-span-start-line source)
                        (ast.ast-source-span-start-col source)
                        (ast.ast-source-span-end-line source)
                        (ast.ast-source-span-end-col source)
                        record.span.utf16-start-col
                        record.span.utf16-end-col
                        (lsp-document-highlight-kind record.access)))))))
            results))))))

(define (lsp-document-highlight-results-json
  [results : (& results LspDocumentHighlightResults)])
  (:cold) : json.Json
  (let
    [index : i64 (- results.len 1)]
    [items : json.JsonSeq (json.list-empty)]
    (while (>= index 0)
      (set!
        items
        (lsp-json-list-cons
          (lsp-document-highlight (& (array-ref results.slots index)))
          items))
      (-= index 1))
    (lsp-json-array items)))

(define (lsp-json-int-field-usable?
  [value : (& value json.Json)]
  [key : String])
  (:cold) : bool
  (match (lsp-json-field-ref value (& key))
    [(Found field)
      (match field
        [(JsonNumber text)
          (match (json.number->i64 text)
            [(OkJsonNumberI64 number)
              (and (>= number 0) (<= number 2147483647))]
            [(ErrJsonNumberI64 _) false])]
        [_ false])]
    [(Missing) false]))

(define (lsp-handle-document-highlight
  [id : json.Json]
  [params : json.Json]
  [docs : (&mut lsp_document_vec.Vec)])
  (:cold) : unit
  (match (lsp-get-semantic-document params docs)
    [(Found doc)
      (match (json.object-get params "position")
        [(JsonFound position)
          (if (and
            (lsp-json-int-field-usable? (& position) "line")
            (lsp-json-int-field-usable? (& position) "character"))
            (let
              [line : i64 (lsp-json-int-field-default position "line" 0)]
              [col : i64 (lsp-json-int-field-default position "character" 0)]
              (match (lsp-offset-at-position-checked (& doc.text) line col)
                [(Missing)
                  (lsp-write-response id (lsp-json-array (json.list-empty)))]
                [(Found off)
                  (let
                    [results : LspDocumentHighlightResults
                      (lsp-document-highlights-at (& doc) off)]
                    (lsp-write-response
                      id
                      (lsp-document-highlight-results-json (& results))))]))
            (lsp-write-response id (lsp-json-array (json.list-empty))))]
        [(JsonMissing)
          (lsp-write-response id (lsp-json-array (json.list-empty)))])]
    [(Missing) (lsp-write-response id (lsp-json-array (json.list-empty)))]))

;; --------------------------------------------------------------------------
;; Folding ranges (textDocument/foldingRange).
;;
;; One linear lexical pass over the document, sharing the skip rules used by
;; definition/document-symbol discovery, so delimiters inside
;; strings, character literals, and comments never open or close a fold.
;;
;; A multiline `(`/`[` form folds from just after its opening delimiter to just
;; before its matching closer, which keeps the closer visible in clients that
;; honour range characters (Lisp stacks closers on the last content line, so a
;; whole-line range would hide it). Single-line forms are dropped, and a form
;; that is never closed simply never produces a range.
;;
;; A run of two or more adjacent comment-only lines folds as a `comment`
;; region from the end of its first line to the end of its last. Trailing
;; comments after code do not start a run.
;;
;; Ranges come out sorted by start position because every range reserves its
;; slot in the result vector at the moment its start is scanned, and the scan
;; only moves forward. Nesting is expressed through `parent`, so no separate
;; delimiter stack is needed and deep nesting costs no host recursion.
;;
;; Character columns use the position encoding negotiated at initialization.
;; --------------------------------------------------------------------------
(define lsp-fold-kind-region : i64
  0)
(define lsp-fold-kind-comment : i64
  1)

(define (lsp-fold-range-fallback)
  (:cold) : lvf.LspFoldRange
  (lvf.LspFoldRange 0 0 0 0 lsp-fold-kind-region -1 false))

;; Advance the cursor across `[from, to)`. Used for spans the lexical skips
;; consume in one step (comments, strings, character literals), which may cross
;; line boundaries.
(define (lsp-fold-cursor-advance!
  [cursor : (&mut LspFoldCursor)]
  [text : (& text str)]
  [from : i64]
  [to : i64])
  (:cold) : unit
  (for [i (iterator.range from to)]
    (let
      [c : char (string.string-ref text i)]
      (if (source_text.source-text-line-break-end?
        text
        i
        (string.string-length text))
        (begin
          (+= cursor.line 1)
          (set! cursor.col 1)
          (set! cursor.code false))
        (begin
          (+= cursor.col (lsp-position-units-for-byte c))
          (unless (source_text.source-text-space? c) (set! cursor.code true)))))))

(define (lsp-fold-clamp [value : i64] [limit : i64])
  (:cold) : i64
  (if (> value limit)
    limit
    value))

;; Extend the running comment block, or open a new one when the previous
;; comment-only line was not the immediately preceding line.
(define (lsp-fold-comment-line!
  [folds : (&mut lvf.LspFoldRanges)]
  [slot : i64]
  [previous-line : i64]
  [line : i64]
  [end-col : i64])
  (:cold) : i64
  (if (and (>= slot 0) (= line (+ previous-line 1)))
    (let
      [open : lvf.LspFoldRange
        (lvf.lsp-fold-ranges-get folds slot (lsp-fold-range-fallback))]
      (lvf.lsp-fold-ranges-set!
        folds
        slot
        (lvf.LspFoldRange
          open.start-line
          open.start-char
          line
          end-col
          lsp-fold-kind-comment
          -1
          true))
      slot)
    (let
      [fresh : i64 folds.len]
      (lvf.lsp-fold-ranges-push!
        folds
        (lvf.LspFoldRange
          line
          end-col
          line
          end-col
          lsp-fold-kind-comment
          -1
          false))
      fresh)))

(define (lsp-fold-ranges-scan [text : (& text str)])
  (:cold) : lvf.LspFoldRanges
  (let
    [n : i64 (string.string-length text)]
    [folds : lvf.LspFoldRanges (lvf.lsp-fold-ranges-new)]
    [cursor : LspFoldCursor (LspFoldCursor 1 1 false)]
    [i : i64 0]
    [top : i64 -1]
    [comment-slot : i64 -1]
    [comment-line : i64 -2]
    (while (< i n)
      (let
        [c : char (string.string-ref text i)]
        (cond
          [(source_text.source-text-line-break-end? text i n)
            (+= cursor.line 1)
            (set! cursor.col 1)
            (set! cursor.code false)
            (+= i 1)]
          [(= c ';')
            (let
              [own-line? : bool (not cursor.code)]
              [line : i64 cursor.line]
              [past : i64
                (lsp-fold-clamp (source_text.source-text-skip-line text i n) n)]
              [eol : i64
                (if (and
                  (> past i)
                  (= (string.string-ref text (- past 1)) '\n'))
                  (- past 1)
                  past)]
              (lsp-fold-cursor-advance! (&mut cursor) text i eol)
              (when
                own-line?
                (set!
                  comment-slot
                  (lsp-fold-comment-line!
                    (&mut folds)
                    comment-slot
                    comment-line
                    line
                    cursor.col))
                (set! comment-line line))
              (lsp-fold-cursor-advance! (&mut cursor) text eol past)
              (set! i past))]
          [(= c '"')
            (let
              [past : i64
                (lsp-fold-clamp
                  (source_text.source-text-skip-string text i n)
                  n)]
              (lsp-fold-cursor-advance! (&mut cursor) text i past)
              (set! cursor.code true)
              (set! i past))]
          [(= c '\'')
            (let
              [past : i64
                (lsp-fold-clamp
                  (source_text.source-text-skip-char-literal text i n)
                  n)]
              (lsp-fold-cursor-advance! (&mut cursor) text i past)
              (set! cursor.code true)
              (set! i past))]
          [(or (= c '(') (= c '['))
            (lvf.lsp-fold-ranges-push!
              (&mut folds)
              (lvf.LspFoldRange
                cursor.line
                (+ cursor.col 1)
                0
                0
                lsp-fold-kind-region
                top
                false))
            (set! top (- folds.len 1))
            (+= cursor.col 1)
            (set! cursor.code true)
            (+= i 1)]
          [(or (= c ')') (= c ']'))
            (when
              (>= top 0)
              (let
                [open : lvf.LspFoldRange
                  (lvf.lsp-fold-ranges-get
                    (& folds)
                    top
                    (lsp-fold-range-fallback))]
                [parent : i64 open.parent]
                (when
                  (> cursor.line open.start-line)
                  (lvf.lsp-fold-ranges-set!
                    (&mut folds)
                    top
                    (lvf.LspFoldRange
                      open.start-line
                      open.start-char
                      cursor.line
                      cursor.col
                      lsp-fold-kind-region
                      -1
                      true)))
                (set! top parent)))
            (+= cursor.col 1)
            (set! cursor.code true)
            (+= i 1)]
          [else
            (+= cursor.col (lsp-position-units-for-byte c))
            (unless (source_text.source-text-space? c) (set! cursor.code true))
            (+= i 1)])))
    folds))

(define (lsp-fold-range-json [fold : lvf.LspFoldRange])
  (:cold) : json.Json
  (lsp-json-object
    (lsp-json-member
      "startLine"
      (lsp-json-number (lsp-zero-based fold.start-line))
      (lsp-json-member
        "startCharacter"
        (lsp-json-number (lsp-zero-based fold.start-char))
        (lsp-json-member
          "endLine"
          (lsp-json-number (lsp-zero-based fold.end-line))
          (lsp-json-member
            "endCharacter"
            (lsp-json-number (lsp-zero-based fold.end-char))
            (if (= fold.kind lsp-fold-kind-comment)
              (lsp-json-member
                "kind"
                (JsonString "comment")
                (json.member-list-empty))
              (json.member-list-empty))))))))

;; Start-ordered folding ranges. The result vector is already in start order,
;; so a reverse walk cons'd onto an accumulator emits forward order without
;; recursion over the document.
(define (lsp-folding-ranges-in-text [text : String])
  (:cold) : json.JsonSeq
  (let
    [folds : lvf.LspFoldRanges (lsp-fold-ranges-scan text)]
    [i : i64 (- folds.len 1)]
    [acc : json.JsonSeq (json.list-empty)]
    (while (>= i 0)
      (let
        [fold : lvf.LspFoldRange
          (lvf.lsp-fold-ranges-get (& folds) i (lsp-fold-range-fallback))]
        (when
          fold.emit
          (set! acc (lsp-json-list-cons (lsp-fold-range-json fold) acc)))
        (-= i 1)))
    acc))

(define (lsp-handle-folding-range
  [id : json.Json]
  [params : json.Json]
  [docs : (&mut lsp_document_vec.Vec)])
  (:cold) : unit
  (match (lsp-get-document-ref params docs)
    [(Found _ text _)
      (lsp-write-response id (lsp-json-array (lsp-folding-ranges-in-text text)))]
    [(Missing) (lsp-write-response id (lsp-json-array (json.list-empty)))]))

;; tl/appendFunction - Append a form at the end of the file
(define (lsp-handle-tl-append-function
  [id : json.Json]
  [params : json.Json]
  [docs : lsp_document_vec.Vec])
  (:cold) : LspDocumentHandleResult
  (match (lsp-get-document-decls params (&mut docs))
    [(Found path text _ decls)
      (match (lsp-json-string-field params "newText")
        [(Ok new-text)
          (if (not (lsp-text-is-valid-forms new-text))
            (lsp-document-request-error
              id
              (string.concat3-borrowed
                "newText is not valid form(s): "
                (lsp-validate-forms-error new-text)
                "")
              docs)
            (let
              [n : i64 (lsp_decl_vec.len (& decls))]
              [result : String ""]
              (if (= n 0)
                (set! result (string.concat3-borrowed text "\n\n" new-text))
                (let
                  [last-entry (lvf.lsp-decl-vec-ref decls (- n 1))]
                  (set!
                    result
                    (lsp-edit-at-pos
                      text
                      last-entry.form-end-line
                      last-entry.form-end-col
                      last-entry.form-end-line
                      last-entry.form-end-col
                      (string.concat3-borrowed "\n\n" new-text "")))))
              (lsp-write-structural-edit-success id params docs result)))]
        [(Missing)
          (lsp-document-request-error id "Missing newText parameter" docs)])]
    [(Missing) (lsp-document-request-error id "Document not found" docs)]))

;; Document/provider dispatch. The production wrapper below owns workspace
;; state and adapts these existing document-only handlers.
(define (lsp-document-request-method? [method : (& method str)])
  (:cold) : bool
  (or
    (string.eq method "textDocument/codeAction")
    (string.eq method "textDocument/definition")
    (string.eq method "textDocument/documentHighlight")
    (string.eq method "textDocument/signatureHelp")
    (string.eq method "textDocument/inlayHint")
    (string.eq method "textDocument/formatting")
    (string.eq method "textDocument/hover")
    (string.eq method "textDocument/documentLink")
    (string.eq method "textDocument/foldingRange")))

(define (lsp-handle-document-request
  [method : (& method str)]
  [id : json.Json]
  [params : json.Json]
  [docs : (&mut lsp_document_vec.Vec)]
  [stdlib-roots : lsp_svec.Vec]
  [job-state : tc.TcJobState]
  [cfgs : sym_i64_env.SymI64Env]
  [project : (& compiler_check_core.CompilerCheckSourceProject)]
  [lint-input : (& LspLint)]
  [error-limit : i64])
  (:cold) : unit
  (cond
    [(string.eq method "textDocument/codeAction")
      (lsp-handle-code-action
        id
        params
        docs
        stdlib-roots
        cfgs
        project
        lint-input
        error-limit)]
    [(string.eq method "textDocument/definition")
      (lsp-handle-definition id params docs stdlib-roots)]
    [(string.eq method "textDocument/documentHighlight")
      (lsp-handle-document-highlight id params docs)]
    [(string.eq method "textDocument/signatureHelp")
      (lsp-signature-help-respond id params docs)]
    [(string.eq method "textDocument/inlayHint")
      (lsp-handle-inlay
        id
        params
        docs
        stdlib-roots
        job-state
        cfgs
        project
        error-limit)]
    [(string.eq method "textDocument/formatting")
      (lsp-handle-formatting id params docs)]
    [(string.eq method "textDocument/hover") (lsp-handle-hover id params docs)]
    [(string.eq method "textDocument/documentLink")
      (lsp-handle-document-link id params docs stdlib-roots)]
    [else (lsp-handle-folding-range id params docs)]))

(define (lsp-handle-document-message
  [message : json.Json]
  [docs : lsp_document_vec.Vec]
  [stdlib-roots : lsp_svec.Vec]
  [job-state : tc.TcJobState]
  [cfgs : sym_i64_env.SymI64Env]
  [project : (& compiler_check_core.CompilerCheckSourceProject)]
  [lint-input : (& LspLint)]
  [error-limit : i64]
  [session : i64])
  (:cold) : LspDocumentHandleResult
  (match (lsp-json-string-field message "method")
    [(Ok method)
      (cond
        [(string.eq method "textDocument/didClose")
          (match (json.object-get-value-owned-ref (& message) "params")
            [(JsonFound params) (lsp-did-close params docs)]
            [(JsonMissing) (Continue docs)])]
        [(lsp-document-request-method? method)
          (match (json.object-get-value-owned-ref (& message) "id")
            [(JsonFound id)
              (match (json.object-get-value-owned-ref (& message) "params")
                [(JsonFound params)
                  (lsp-handle-document-request
                    method
                    id
                    params
                    (&mut docs)
                    stdlib-roots
                    job-state
                    cfgs
                    project
                    lint-input
                    error-limit)]
                [(JsonMissing)
                  (lsp-write-response
                    id
                    (if (or
                      (string.eq method "textDocument/definition")
                      (string.eq method "textDocument/signatureHelp")
                      (string.eq method "textDocument/hover"))
                      JsonNull
                      (lsp-json-array (json.list-empty))))])]
            [(JsonMissing) unit])
          (Continue docs)]
        [else
          (let
            [enclosing : i64 (arena.tl_arena_current)]
            [scratch : i64 (arena.tl_arena_make)]
            [old-cache-arena : i64 lsp-document-cache-arena]
            (set!
              lsp-document-cache-arena
              (if (> old-cache-arena 0)
                old-cache-arena
                session))
            (unsafe
              (arena.tl_arena_set scratch))
            (let
              [tool-result : LspDocumentHandleResult
                (lsp-handle-tool-message!
                  method
                  message
                  docs
                  stdlib-roots
                  job-state
                  cfgs
                  project
                  error-limit
                  session)]
              (unsafe
                (arena.tl_arena_set enclosing))
              (set! lsp-document-cache-arena old-cache-arena)
              (unsafe
                (arena.tl_arena_destroy scratch))
              tool-result))])]
    [(Missing) (Continue docs)]))

(define (lsp-tool-method-mutates-document? [method : (& method str)])
  (:cold) : bool
  (or
    (string.eq method "tl/replace")
    (string.eq method "tl/move")
    (string.eq method "tl/appendFunction")
    (string.eq method "tl/replaceBody")
    (string.eq method "tl/replacePattern")
    (string.eq method "tl/patch")
    (string.eq method "tl/delete")
    (string.eq method "tl/insertAfter")
    (string.eq method "tl/batch")))

(define (lsp-handle-initialize-state
  [message : json.Json]
  [state : lvf.LspServerState])
  (:cold) : LspHandleResult
  (match (json.object-get-value-owned-ref (& message) "id")
    [(JsonMissing) (Continue state)]
    [(JsonFound id)
      (match (lsp-initialize-language-config
        (& message)
        (& state.workspace.options))
        [(Err config-error)
          (lsp-write-error id -32602 config-error)
          (Continue state)]
        [(Ok options warning)
          (set!
            lsp-hierarchical-symbols
            (lsp-initialize-hierarchical-symbols? (& message)))
          (set!
            lsp-position-encoding-utf8
            (lsp-initialize-position-encoding-utf8? (& message)))
          ;; Declaration ranges are scanned only after the negotiated
          ;; encoding has been installed.
          (let
            [next : lvf.LspServerState
              (lsp-server-state-initialize-workspaces state message (& options))]
            (lsp-write-response id (lsp-initialize-result))
            (unless
              (string.eq (& warning) "")
              (lsp-write-log-message 2 (& warning)))
            (Continue next))])]))

(define (lsp-handle-document-event-in-current
  [method : String]
  [params : json.Json]
  [state : lvf.LspServerState]
  [stdlib-roots : (& lsp_svec.Vec)])
  (:cold) : LspHandleResult
  (match (lsp-tl-request-uri params)
    [(Missing) (Continue state)]
    [(Ok uri)
      (let
        [resolved : LspResolvedCompilerConfig
          (lsp-resolve-uri-compiler-config
            (& state.workspace)
            (& uri)
            stdlib-roots)]
        [analysis : LspAnalysisConfig
          (lsp-analysis-config resolved (& state.workspace.options))]
        [floor : compiler_load.CompilerLoadReaderFloor
          (compiler_load.compiler-load-session-reader-floor)]
        [result : LspHandleResult
          (cond
            [(string.eq method "textDocument/didOpen")
              (lsp-server-state-refresh-document-result
                (owned_view.compiler-owned-shared-view state)
                (lsp-did-open
                  params
                  state.documents
                  analysis.stdlib-bindings
                  analysis.cfgs
                  (& analysis.project)
                  (& analysis.lint)
                  analysis.error-limit)
                uri
                false)]
            [(string.eq method "textDocument/didChange")
              (lsp-server-state-refresh-document-result
                (owned_view.compiler-owned-shared-view state)
                (lsp-did-change
                  params
                  state.documents
                  analysis.stdlib-bindings
                  analysis.cfgs
                  (& analysis.project)
                  (& analysis.lint)
                  analysis.error-limit)
                uri
                false)]
            [else
              ;; Closing an overlay reloads the current disk file when it remains
              ;; eligible; a preceding watched delete therefore removes the row.
              (lsp-server-state-refresh-document-result
                (owned_view.compiler-owned-shared-view state)
                (lsp-did-close params state.documents)
                uri
                false)])]
        (when
          (compiler_load.compiler-load-session-cache-enabled?)
          (compiler_load.compiler-load-session-reset-pools-to-reader-floor!
            floor))
        result)]))

(define lsp-edit-arena : i64
  0)

;; Empty environments installed by the final file reset remain observable until
;; the next reset has replaced them. Keep that generation alive across frames.
(define lsp-file-reset-arena : i64
  0)

(define (lsp-reset-file-after-edit!) : unit
  (let
    [previous : i64 lsp-file-reset-arena]
    [next : i64 (arena.tl_arena_make_small)]
    (in-arena
      (unsafe
        (arena.from-raw-handle next))
      (tc.compiler-typecheck-reset-file-state!)
      (tc.tc-macro-identity-reset-for-state!
        (tc.tc-job-state-macro-state (tc.tc-serial-job-state))))
    (set! lsp-file-reset-arena next)
    (when
      (> previous 0)
      (unsafe
        (arena.tl_arena_destroy previous)))
    (cfg
      compile-profile
      (with-scratch
        (let
          [bytes (lsp_profile.compiler-driver-profile-arena-bytes next)]
          (io.print-error
            (lsp_profile.compiler-driver-profile-lifetime-line
              "lsp-edit"
              "typecheck-reset"
              "next-reset"
              bytes
              bytes
              bytes)))))))

(define (lsp-document-event-method? [method : (& str)]) : bool
  (or
    (string.eq method "textDocument/didOpen")
    (string.eq method "textDocument/didChange")
    (string.eq method "textDocument/didClose")))

(define (lsp-handle-document-event
  [method : String]
  [params : (& json.Json)]
  [state : lvf.LspServerState]
  [stdlib-roots : (& lsp_svec.Vec)])
  (:cold) : LspHandleResult
  (unless
    (compiler_load.compiler-load-session-cache-enabled?)
    (return
      (lsp-handle-document-event-in-current
        method
        (json.clone-json params)
        state
        stdlib-roots)))
  (when (= lsp-edit-arena 0) (set! lsp-edit-arena (arena.tl_arena_make)))
  (compiler_load.compiler-load-edit-begin! lsp-edit-arena)
  (let
    [_bytes : i64
      (cfg
        compile-profile
        (lsp_profile.compiler-driver-profile-arena-bytes lsp-edit-arena)
        0)]
    [result : LspHandleResult
      (in-arena
        (unsafe
          (arena.from-raw-handle lsp-edit-arena))
        (lsp-handle-document-event-in-current
          method
          (json.clone-json params)
          state
          stdlib-roots))]
    (lsp-reset-file-after-edit!)
    (let
      [_allocated : i64
        (cfg
          compile-profile
          (lsp_profile.compiler-driver-profile-owner-delta
            lsp-edit-arena
            _bytes)
          0)]
      (compiler_load.compiler-load-edit-end!)
      (cfg
        compile-profile
        (with-scratch
          (io.print-error
            (lsp_profile.compiler-driver-profile-lifetime-line
              "lsp-edit"
              "import-admission"
              "session"
              _allocated
              (lsp_profile.compiler-driver-profile-owner-delta
                lsp-edit-arena
                _bytes)
              _allocated)))))
    result))

(define (lsp-refresh-document-analysis!
  [doc : (&mut lvf.LspDocument)]
  [stdlib-roots : lsp_svec.Vec]
  [cfgs : sym_i64_env.SymI64Env]
  [project : (& compiler_check_core.CompilerCheckSourceProject)]
  [lint-input : (& LspLint)]
  [error-limit : i64]) : unit
  (let
    [session (arena.tl_arena_current)]
    [scratch (arena.tl_arena_make)]
    [_install : unit
      (unsafe
        (arena.tl_arena_set scratch))]
    ;; The draft owns the copied cache entries. The semantic snapshot owns
    ;; its index and source identity independently of both draft and scratch.
    [analysis
      (lsp-analyze-document
        (& doc.uri)
        (& doc.path)
        (& doc.text)
        doc.version
        stdlib-roots
        cfgs
        project
        lint-input
        error-limit
        session)]
    (lsp-clear-diagnostic-uris-not-in
      (& doc.diagnostic-uris)
      (& analysis.diagnostic-uris))
    (set!
      doc.diagnostic-uris
      (lsp-cache-diagnostic-uris-copy (& analysis.diagnostic-uris)))
    (set!
      doc.check-cache
      (lsp-document-cache-check-result (& analysis.check-cache)))
    (set! doc.lint (lsp-document-cache-lint (& analysis.lint)))
    (set! doc.outline "")
    (if analysis.semantic-present
      (lsp-document-install-semantic-index!
        doc
        doc.version
        analysis.semantic-index)
      (lsp-semantic-snapshot-release! (&mut doc.semantic)))
    (unsafe
      (arena.tl_arena_set session)
      (arena.tl_arena_destroy scratch))))

(define (lsp-configuration-refresh
  [state : (& lvf.LspServerState)]
  [options : (& cli_option.CliCompileOptions)]
  [stdlib-roots : (& lsp_svec.Vec)]) : lvf.LspServerState
  (let
    [previous : i64 (arena.tl_arena_current)]
    [owner : i64 (arena.tl_arena_make)]
    [draft-owner : arena.Arena
      (unsafe
        (arena.from-raw-handle owner))]
    [draft : lvf.LspServerState
      (in-arena draft-owner (lsp-server-state-copy-in-current state))]
    (set!
      draft.workspace.options
      (in-arena draft-owner (cli_option.clone-cli-compile-options options)))
    (set! lsp-document-cache-arena owner)
    (in-arena
      draft-owner
      (lsp-workspace-semantic-cache-release-all! (&mut draft.semantic-cache)))
    (compiler_load.compiler-load-program-cache-clear!)
    (compiler_load.compiler-load-runtime-prelude-cache-clear!)
    (tc.tc-prefix-snapshot-cache-clear!)
    (for [index (iterator.range 0 (lsp_document_vec.len (& draft.documents)))]
      (let
        [analysis : LspAnalysisConfig
          (lsp-analysis-config
            (lsp-resolve-compiler-config
              (& draft.workspace)
              (& (array-ref draft.documents.slots index).path)
              stdlib-roots)
            (& draft.workspace.options))]
        (lsp-refresh-document-analysis!
          (&mut (array-ref draft.documents.slots index))
          analysis.stdlib-bindings
          analysis.cfgs
          (& analysis.project)
          (& analysis.lint)
          analysis.error-limit)))
    (lsp-server-state-finish-swap state draft owner previous)))

(define (lsp-handle-configuration-change
  [params : json.Json]
  [state : lvf.LspServerState]
  [stdlib-roots : (& lsp_svec.Vec)]) : LspHandleResult
  (match (json.object-get params "settings")
    [(JsonMissing) (Continue state)]
    [(JsonFound settings)
      (match (lsp-read-typelisp-options settings (& state.workspace.options))
        [(Err error)
          (lsp-frame-stderr-write error)
          (Continue state)]
        [(Ok options warning)
          (unless
            (string.eq (& warning) "")
            (lsp-write-log-message 2 (& warning)))
          (if (lsp-compiler-options-equal?
            (& state.workspace.options)
            (& options))
            (Continue state)
            (Continue
              (lsp-configuration-refresh (& state) (& options) stdlib-roots)))])]))

(define (lsp-documents-baseline?
  [docs : (& docs lsp_document_vec.Vec)]
  [path : (& str)]) : bool
  (let
    [wanted : String (lsp-normalized-absolute-path path)]
    (for [index (iterator.range 0 (lsp_document_vec.len docs))]
      (match (& (array-ref docs.slots index).lint)
        [(LspLintCacheReady _ identity)
          (when
            (and
              (not (string.eq (& identity.baseline) ""))
              (string.eq
                (& (lsp-normalized-absolute-path (& identity.baseline)))
                (& wanted)))
            (return true))]
        [(LspLintCacheInvalid) unit]))
    false))

;: Whether a watched change touches a code-affecting lint or compiler input:
;: a package manifest (its settings, lint policy, baseline binding and remap)
;: or the bound baseline an open document's lint result was keyed against.
(define (lsp-watched-package-settings?
  [params : (& json.Json)]
  [docs : (& docs lsp_document_vec.Vec)]) : bool
  (match (lsp-json-field-ref params "changes")
    [(Missing) false]
    [(Found changes)
      (match changes
        [(JsonArray items)
          (for [index (iterator.range 0 (json.list-count-ref items))]
            (match (lsp-json-string-field
              (& (array-ref items.slots index))
              "uri")
              [(Missing) unit]
              [(Ok uri)
                (match (lsp-file-uri-to-path (& uri))
                  [(Err _) unit]
                  [(Ok path)
                    (when
                      (or
                        (string.eq (fs.basename (& path)) "typelisp.pkg")
                        (lsp-documents-baseline? docs (& path)))
                      (return true))])]))
          false]
        [_ false])]))

(define (lsp-handle-stateful-notification
  [method : String]
  [message : json.Json]
  [state : lvf.LspServerState]
  [stdlib-roots : (& lsp_svec.Vec)])
  (:cold) : LspHandleResult
  (match (json.object-get message "params")
    [(JsonMissing) (Continue state)]
    [(JsonFound params)
      (cond
        [(string.eq method "workspace/didChangeConfiguration")
          (lsp-handle-configuration-change params state stdlib-roots)]
        [(string.eq method "workspace/didChangeWatchedFiles")
          (let
            [settings? : bool
              (lsp-watched-package-settings? (& params) (& state.documents))]
            [next : lvf.LspServerState
              (lsp-server-state-did-change-watched-files state params)]
            (if settings?
              (Continue
                (lsp-configuration-refresh
                  (& next)
                  (& next.workspace.options)
                  stdlib-roots))
              (Continue next)))]
        [else
          (Continue
            (lsp-server-state-did-change-workspace-folders state params))])]))

(define (lsp-handle-workspace-symbol-with-params!
  [id : json.Json]
  [params : json.Json]
  [state : (& state lvf.LspServerState)])
  (:cold) : unit
  (match (lsp-json-string-field params "query")
    [(Missing)
      (lsp-write-error id -32602 "workspace/symbol requires a string query")]
    [(Ok query)
      (lsp-write-response
        id
        (lsp-workspace-symbol-result-json (& state.workspace) query))]))

(define (lsp-handle-project-search-with-params!
  [id : json.Json]
  [params : json.Json]
  [state : (& state lvf.LspServerState)])
  (:cold) : unit
  (match (lsp-json-string-field params "name")
    [(Missing) (lsp-write-error id -32602 "Missing name parameter")]
    [(Ok name)
      (if (= (string.string-length name) 0)
        (lsp-write-error id -32602 "name cannot be empty")
        (lsp-write-response
          id
          (lsp-project-search-result-json (& state.workspace) name)))]))

(define (lsp-reference-include-declaration? [params : json.Json])
  (:cold) : bool
  (match (json.object-get params "context")
    [(JsonMissing) false]
    [(JsonFound context)
      (match (json.object-get context "includeDeclaration")
        [(JsonMissing) false]
        [(JsonFound include)
          (match include
            [(JsonBool enabled) enabled]
            [_ false])])]))

(define (lsp-reference-write-query-result!
  [id : json.Json]
  [query : (& query LspWorkspaceSemanticQuery)]
  [include-declaration : bool])
  (:cold) : unit
  (if (= query.completeness 0)
    (lsp-write-response
      id
      (lsp-reference-result-json query include-declaration))
    (lsp-write-error
      id
      -32803
      "Workspace semantic references are currently incomplete")))

(define (lsp-reference-query-with-key!
  [id : json.Json]
  [state : lvf.LspServerState]
  [stdlib-roots : (& lsp_svec.Vec)]
  [canonical-key : (& canonical-key str)]
  [include-declaration : bool])
  (:cold) : lvf.LspServerState
  (let
    [query : LspWorkspaceSemanticQuery
      (lsp-workspace-semantic-query (& state) stdlib-roots canonical-key)]
    (if (= query.completeness 1)
      (let
        [refreshed : lvf.LspServerState
          (lsp-server-state-refresh-semantic-cache-ref state stdlib-roots)]
        [refreshed-query : LspWorkspaceSemanticQuery
          (lsp-workspace-semantic-query
            (& refreshed)
            stdlib-roots
            canonical-key)]
        (lsp-reference-write-query-result!
          id
          (& refreshed-query)
          include-declaration)
        refreshed)
      (begin
        (lsp-reference-write-query-result! id (& query) include-declaration)
        state))))

(define (lsp-handle-references-position!
  [id : json.Json]
  [position : json.Json]
  [params : json.Json]
  [state : lvf.LspServerState]
  [stdlib-roots : (& lsp_svec.Vec)]
  [doc-index : i64])
  (:cold) : lvf.LspServerState
  (if (not
    (and
      (lsp-json-int-field-usable? (& position) "line")
      (lsp-json-int-field-usable? (& position) "character")))
    (begin
      (lsp-write-response id (lsp-json-array (json.list-empty)))
      state)
    (let
      [line : i64 (lsp-json-int-field-default position "line" -1)]
      [character : i64 (lsp-json-int-field-default position "character" -1)]
      [doc-text : String
        (string.copy (& (array-ref state.documents.slots doc-index).text))]
      (match (lsp-offset-at-position-checked (& doc-text) line character)
        [(Missing)
          (lsp-write-response id (lsp-json-array (json.list-empty)))
          state]
        [(Found offset)
          (let
            [canonical-key : String
              (lsp-document-semantic-canonical-key-at
                (& (array-ref state.documents.slots doc-index))
                offset)]
            (if (= (string.string-length canonical-key) 0)
              (begin
                (lsp-write-response id (lsp-json-array (json.list-empty)))
                state)
              (lsp-reference-query-with-key!
                id
                state
                stdlib-roots
                canonical-key
                (lsp-reference-include-declaration? params))))]))))

(define (lsp-handle-references-with-params!
  [id : json.Json]
  [params : json.Json]
  [state : lvf.LspServerState]
  [stdlib-roots : (& lsp_svec.Vec)])
  (:cold) : lvf.LspServerState
  (match (lsp-tl-request-uri params)
    [(Missing)
      (lsp-write-response id (lsp-json-array (json.list-empty)))
      state]
    [(Ok uri)
      (let
        [doc-index : i64 (lsp-documents-find-index state.documents uri)]
        (if (< doc-index 0)
          (begin
            (lsp-write-response id (lsp-json-array (json.list-empty)))
            state)
          (match (json.object-get-value-owned-ref (& params) "position")
            [(JsonMissing)
              (lsp-write-response id (lsp-json-array (json.list-empty)))
              state]
            [(JsonFound position)
              (lsp-handle-references-position!
                id
                position
                params
                state
                stdlib-roots
                doc-index)])))]))

;; References may refresh the persistent unopened-source cache. Request-local
;; keys, facts, and JSON live in a scratch arena and are released after the
;; response has been framed, while a refreshed state keeps its own arena.
(define (lsp-handle-references-message
  [message : json.Json]
  [state : lvf.LspServerState]
  [stdlib-roots : (& lsp_svec.Vec)])
  (:cold) : LspHandleResult
  (match (json.object-get-value-owned-ref (& message) "id")
    [(JsonMissing) (Continue state)]
    [(JsonFound id)
      (let
        [previous : i64 (arena.tl_arena_current)]
        [scratch : i64 (arena.tl_arena_make)]
        [_install : unit
          (unsafe
            (arena.tl_arena_set scratch))]
        [next : lvf.LspServerState
          (match (json.object-get message "params")
            [(JsonMissing)
              (lsp-write-response id (lsp-json-array (json.list-empty)))
              state]
            [(JsonFound params)
              (lsp-handle-references-with-params! id params state stdlib-roots)])]
        (unsafe
          (arena.tl_arena_set previous))
        (unsafe
          (arena.tl_arena_destroy scratch))
        (Continue next))]))

(define (lsp-rename-write-result!
  [method : String]
  [id : json.Json]
  [params : json.Json]
  [state : (& state lvf.LspServerState)]
  [query : (& query LspWorkspaceSemanticQuery)]
  [target : LspRenameTarget])
  (:cold) : unit
  (if (string.eq method "textDocument/prepareRename")
    (match (lsp-rename-validate-query state query target "" false)
      [(Ok _) (lsp-write-response id (lsp-prepare-rename-result target))]
      [(Err message) (lsp-write-error id -32803 message)])
    (match (lsp-json-string-field params "newName")
      [(Missing)
        (lsp-write-error id -32602 "textDocument/rename requires newName")]
      [(Ok new-name)
        (cond
          [(not (lsp-rename-valid-new-name-for-target? target new-name))
            (lsp-write-error
              id
              -32602
              "newName is not a valid TypeLisp identifier")]
          [(string.eq new-name target.surface-name)
            (lsp-write-error id -32602 "newName is unchanged")]
          [else
            (match (lsp-rename-module-move state query target new-name)
              [(Err message) (lsp-write-error id -32803 message)]
              [(Ok module-move)
                (match (lsp-rename-validate-query
                  state
                  query
                  target
                  new-name
                  true)
                  [(Ok _)
                    (lsp-write-response
                      id
                      (lsp-rename-workspace-edit
                        state
                        query
                        target
                        new-name
                        module-move))]
                  [(Err message) (lsp-write-error id -32803 message)])])])])))

(define (lsp-handle-rename-position!
  [method : String]
  [id : json.Json]
  [position : json.Json]
  [params : json.Json]
  [state : lvf.LspServerState]
  [stdlib-roots : (& lsp_svec.Vec)]
  [doc-index : i64])
  (:cold) : lvf.LspServerState
  (if (not
    (and
      (lsp-json-int-field-usable? (& position) "line")
      (lsp-json-int-field-usable? (& position) "character")))
    (begin
      (lsp-write-error id -32602 "Rename requires a valid position")
      state)
    (match (lsp-document-semantic-snapshot-status
      (& (array-ref state.documents.slots doc-index)))
      [(Current _ complete)
        (if (not complete)
          (begin
            (lsp-write-error
              id
              -32803
              "Current document semantic snapshot is incomplete")
            state)
          (let
            [line : i64 (lsp-json-int-field-default position "line" -1)]
            [character : i64
              (lsp-json-int-field-default position "character" -1)]
            [doc-text : String
              (string.copy (& (array-ref state.documents.slots doc-index).text))]
            (match (lsp-offset-at-position-checked (& doc-text) line character)
              [(Missing)
                (lsp-write-response id JsonNull)
                state]
              [(Found offset)
                (match (lsp-rename-target-at
                  (& (array-ref state.documents.slots doc-index))
                  offset)
                  [(Missing)
                    (lsp-write-response id JsonNull)
                    state]
                  [(Found target)
                    (let
                      [query : LspWorkspaceSemanticQuery
                        (lsp-workspace-semantic-query
                          (& state)
                          stdlib-roots
                          target.canonical-key)]
                      (if (= query.completeness 1)
                        (let
                          [refreshed : lvf.LspServerState
                            (lsp-server-state-refresh-semantic-cache-ref
                              state
                              stdlib-roots)]
                          [refreshed-query : LspWorkspaceSemanticQuery
                            (lsp-workspace-semantic-query
                              (& refreshed)
                              stdlib-roots
                              target.canonical-key)]
                          (lsp-rename-write-result!
                            method
                            id
                            params
                            (& refreshed)
                            (& refreshed-query)
                            target)
                          refreshed)
                        (begin
                          (lsp-rename-write-result!
                            method
                            id
                            params
                            (& state)
                            (& query)
                            target)
                          state)))])])))]
      [_
        (lsp-write-error
          id
          -32803
          "Current document semantic snapshot is stale")
        state])))

(define (lsp-handle-rename-with-params!
  [method : String]
  [id : json.Json]
  [params : json.Json]
  [state : lvf.LspServerState]
  [stdlib-roots : (& lsp_svec.Vec)])
  (:cold) : lvf.LspServerState
  (match (lsp-tl-request-uri params)
    [(Missing)
      (lsp-write-error id -32602 "Rename requires textDocument.uri")
      state]
    [(Ok uri)
      (let
        [doc-index : i64 (lsp-documents-find-index state.documents uri)]
        (if (< doc-index 0)
          (begin
            (lsp-write-response id JsonNull)
            state)
          (match (json.object-get-value-owned-ref (& params) "position")
            [(JsonMissing)
              (lsp-write-error id -32602 "Rename requires position")
              state]
            [(JsonFound position)
              (lsp-handle-rename-position!
                method
                id
                position
                params
                state
                stdlib-roots
                doc-index)])))]))

(define (lsp-handle-rename-message
  [method : String]
  [message : json.Json]
  [state : lvf.LspServerState]
  [stdlib-roots : (& lsp_svec.Vec)])
  (:cold) : LspHandleResult
  (match (json.object-get-value-owned-ref (& message) "id")
    [(JsonMissing) (Continue state)]
    [(JsonFound id)
      (let
        [previous : i64 (arena.tl_arena_current)]
        [scratch : i64 (arena.tl_arena_make)]
        [_install : unit
          (unsafe
            (arena.tl_arena_set scratch))]
        [next : lvf.LspServerState
          (match (json.object-get message "params")
            [(JsonMissing)
              (lsp-write-error id -32602 "Rename requires params")
              state]
            [(JsonFound params)
              (lsp-handle-rename-with-params!
                method
                id
                params
                state
                stdlib-roots)])]
        (unsafe
          (arena.tl_arena_set previous))
        (unsafe
          (arena.tl_arena_destroy scratch))
        (Continue next))]))

;; Workspace queries are read-only and run in a request-local arena. Repeated
;; searches therefore retain neither candidate arrays nor JSON result graphs,
;; while the immutable state-owned declaration rows remain untouched.
(define (lsp-handle-workspace-query-message
  [method : String]
  [message : json.Json]
  [state : lvf.LspServerState])
  (:cold) : LspHandleResult
  (match (json.object-get-value-owned-ref (& message) "id")
    [(JsonMissing) (Continue state)]
    [(JsonFound id)
      (let
        [previous : i64 (arena.tl_arena_current)]
        [scratch : i64 (arena.tl_arena_make)]
        [_install : unit
          (unsafe
            (arena.tl_arena_set scratch))]
        (match (json.object-get message "params")
          [(JsonMissing)
            (if (string.eq method "workspace/symbol")
              (lsp-write-error
                id
                -32602
                "workspace/symbol requires a string query")
              (lsp-write-error id -32600 "Missing params"))]
          [(JsonFound params)
            (if (string.eq method "workspace/symbol")
              (lsp-handle-workspace-symbol-with-params! id params (& state))
              (lsp-handle-project-search-with-params! id params (& state)))])
        (unsafe
          (arena.tl_arena_set previous)
          (arena.tl_arena_destroy scratch))
        (Continue state))]))

;; Build tokens and outlines in request scratch. A document retains only its
;; serialized outline so warm requests skip lexing and semantic record visits.
(define (lsp-handle-document-index-message
  [method : (& str)]
  [message : json.Json]
  [state : lvf.LspServerState])
  (:cold) : LspHandleResult
  (let
    [state state]
    (match (json.object-get-value-owned-ref (& message) "id")
      [(JsonMissing) (Continue state)]
      [(JsonFound id)
        (let
          [previous : i64 (arena.tl_arena_current)]
          [scratch : i64 (arena.tl_arena_make)]
          [_install : unit
            (unsafe
              (arena.tl_arena_set scratch))]
          (match (json.object-get message "params")
            [(JsonMissing) (lsp-write-response id JsonNull)]
            [(JsonFound params)
              (if (string.eq method "textDocument/documentSymbol")
                (lsp-handle-document-symbol id params (&mut state.documents))
                (lsp-handle-semantic-tokens-with-params!
                  id
                  params
                  (&mut state.documents)))])
          (unsafe
            (arena.tl_arena_set previous)
            (arena.tl_arena_destroy scratch))
          (Continue state))])))

(define (lsp-json-rpc-id? [value : (& value json.Json)])
  (:cold) : bool
  (match value
    [(or (JsonString _) (JsonNumber _) (JsonNull)) true]
    [_ false]))

(define (lsp-invalid-request-id [message : (& message json.Json)])
  (:cold) : json.Json
  (match (lsp-json-field-ref message "id")
    [(Found id)
      (if (lsp-json-rpc-id? id)
        (json.clone-json id)
        JsonNull)]
    [(Missing) JsonNull]))

(define (lsp-json-rpc-error? [value : (& value json.Json)])
  (:cold) : bool
  (match (lsp-json-field-ref value "code")
    [(Found code)
      (match code
        [(JsonNumber text)
          (if (json.number-integer-text? text)
            (match (lsp-json-field-ref value "message")
              [(Found message)
                (match message
                  [(JsonString _) true]
                  [_ false])]
              [(Missing) false])
            false)]
        [_ false])]
    [(Missing) false]))

;; Only a valid request may dispatch. Valid client responses are ignored; a
;; missing method alone cannot distinguish a response from an invalid request.
(define (lsp-message-envelope [message : (& message json.Json)])
  (:cold) : LspMessageEnvelope
  (let
    [error-key : String "error"]
    (match (lsp-json-field-ref message "jsonrpc")
      [(Found version)
        (match version
          [(JsonString text)
            (when (not (string.eq text "2.0")) (return Invalid))]
          [_ (return Invalid)])]
      [(Missing) (return Invalid)])
    (match (lsp-json-field-ref message "id")
      [(Found id) (when (not (lsp-json-rpc-id? id)) (return Invalid))]
      [(Missing) unit])
    (match (lsp-json-field-ref message "method")
      [(Found method)
        (match method
          [(JsonString _) (return Request)]
          [_ (return Invalid)])]
      [(Missing) unit])
    (match (lsp-json-field-ref message "id")
      [(Missing) (return Invalid)]
      [(Found _) unit])
    (match (lsp-json-field-ref message "result")
      [(Found _)
        (match (lsp-json-field-ref message (& error-key))
          [(Missing) Response]
          [(Found _) Invalid])]
      [(Missing)
        (match (lsp-json-field-ref message (& error-key))
          [(Found error)
            (if (lsp-json-rpc-error? error)
              Response
              Invalid)]
          [(Missing) Invalid])])))

(define (lsp-params-string? [params : (& params json.Json)] [key : (& key str)])
  (:cold) : bool
  (match (lsp-json-field-ref params key)
    [(Found value)
      (match value
        [(JsonString _) true]
        [_ false])]
    [(Missing) false]))

(define (lsp-params-position-error [params : (& params json.Json)])
  (:cold) : LspJsonText
  (match (lsp-json-field-ref params "position")
    [(Missing) (Ok "Missing position parameter")]
    [(Found position)
      (if (and
        (lsp-json-int-field-usable? position "line")
        (lsp-json-int-field-usable? position "character"))
        Missing
        (Ok "Invalid position parameter"))]))

(define (lsp-params-selector-error
  [method : (& method str)]
  [params : (& params json.Json)])
  (:cold) : LspJsonText
  (let
    [name-key : String "name"]
    (when
      (or (string.eq method "tl/replace") (string.eq method "tl/replaceBody"))
      (match (lsp-json-field-ref params "path")
        [(Found _)
          (return
            (match (lsp-json-path-field params)
              [(Ok _) Missing]
              [(Err message) (Ok message)]))]
        [(Missing) unit]))
    (match (lsp-json-field-ref params (& name-key))
      [(Found name)
        (match name
          [(JsonString text)
            (when (> (string.string-length text) 0) (return Missing))]
          [_ (return (Ok "name must be a string"))])]
      [(Missing) unit])
    (lsp-params-position-error params)))

;; Admission checks types and required selectors, not document contents or
;; lookup success. A well-typed lookup miss keeps its contextual handler error.
(define (lsp-method-params-error
  [method : (& method str)]
  [params : (& params json.Json)])
  (:cold) : LspJsonText
  (let
    [tool : bool (lsp-known-tool-method? method)]
    [position : bool
      (or
        (string.eq method "tl/getType")
        (string.eq method "tl/expandMacro")
        (string.eq method "textDocument/definition")
        (string.eq method "textDocument/hover")
        (string.eq method "textDocument/signatureHelp")
        (string.eq method "textDocument/completion")
        (string.eq method "textDocument/documentHighlight")
        (string.eq method "textDocument/prepareRename")
        (string.eq method "textDocument/rename")
        (string.eq method "textDocument/references"))]
    [document : bool
      (or
        tool
        position
        (string.eq method "textDocument/documentSymbol")
        (string.eq method "textDocument/semanticTokens/full")
        (string.eq method "textDocument/codeAction")
        (string.eq method "textDocument/inlayHint")
        (string.eq method "textDocument/formatting")
        (string.eq method "textDocument/documentLink")
        (string.eq method "textDocument/foldingRange")
        (string.eq method "textDocument/didOpen")
        (string.eq method "textDocument/didChange")
        (string.eq method "textDocument/didClose"))]
    [workspace : bool
      (or
        (string.eq method "workspace/symbol")
        (string.eq method "tl/projectSearch"))]
    (unless (or document workspace) (return Missing))
    (match params
      [(JsonObject _) unit]
      [_ (return (Ok "params must be an object"))])
    (when
      document
      (let
        [direct-uri : bool false]
        (when
          (string.eq method "tl/check")
          (match (lsp-json-field-ref params "uri")
            [(Found _)
              (unless
                (lsp-params-string? params "uri")
                (return (Ok "Invalid uri parameter")))
              (set! direct-uri true)]
            [(Missing) unit]))
        (unless
          direct-uri
          (match (lsp-json-field-ref params "textDocument")
            [(Found text-document)
              (unless
                (lsp-params-string? text-document "uri")
                (return (Ok "Missing or invalid uri in textDocument parameter")))
              (when
                (and
                  (string.eq method "textDocument/didOpen")
                  (not (lsp-params-string? text-document "text")))
                (return
                  (Ok "Missing or invalid text in textDocument parameter")))]
            [(Missing) (return (Ok "Missing uri in textDocument parameter"))]))))
    (when
      position
      (match (lsp-params-position-error params)
        [(Ok message) (return (Ok message))]
        [(Missing) unit]))
    (let
      [required : String
        (cond
          [(string.eq method "workspace/symbol") "query"]
          [(or
              (string.eq method "tl/findPosition")
              (string.eq method "tl/projectSearch"))
            "name"]
          [(string.eq method "textDocument/rename") "newName"]
          [(or
              (string.eq method "tl/replace")
              (string.eq method "tl/appendFunction")
              (string.eq method "tl/insertAfter"))
            "newText"]
          [(string.eq method "tl/replaceBody") "newBody"]
          [(string.eq method "tl/replacePattern") "oldPattern"]
          [(string.eq method "tl/patch") "oldText"]
          [else ""])]
      (when
        (and
          (> (string.string-length required) 0)
          (not (lsp-params-string? params required)))
        (return
          (Ok
            (if (string.eq method "workspace/symbol")
              "workspace/symbol requires a string query"
              (string.concat3-borrowed
                "Missing or invalid "
                required
                " parameter"))))))
    (when
      (string.eq method "tl/replacePattern")
      (unless
        (lsp-params-string? params "newPattern")
        (return (Ok "Missing or invalid newPattern parameter"))))
    (when
      (string.eq method "tl/patch")
      (unless
        (lsp-params-string? params "newText")
        (return (Ok "Missing or invalid newText parameter"))))
    (when
      (string.eq method "tl/move")
      (match (lsp-json-field-ref params "destination")
        [(Found _)
          (unless
            (lsp-params-string? params "destination")
            (return (Ok "destination must be a string")))]
        [(Missing)
          (unless
            (lsp-params-string? params "direction")
            (return (Ok "Missing direction or destination parameter")))]))
    (when
      (string.eq method "tl/batch")
      (match (lsp-json-field-ref params "operations")
        [(Found operations)
          (match operations
            [(JsonArray _) unit]
            [_ (return (Ok "operations must be an array"))])]
        [(Missing) (return (Ok "Missing operations parameter"))]))
    (if (or
      (string.eq method "tl/replace")
      (string.eq method "tl/replaceBody")
      (string.eq method "tl/replacePattern")
      (string.eq method "tl/delete")
      (string.eq method "tl/insertAfter")
      (string.eq method "tl/move")
      (string.eq method "tl/read"))
      (lsp-params-selector-error method params)
      Missing)))

(define (lsp-message-params-error
  [method : (& method str)]
  [message : (& message json.Json)])
  (:cold) : LspJsonText
  (match (lsp-json-field-ref message "params")
    [(Found params) (lsp-method-params-error method params)]
    [(Missing)
      (let
        [absent : json.Json JsonNull]
        (lsp-method-params-error method (& absent)))]))

;; Production state dispatch. All long-lived data crosses the loop through the
;; explicit aggregate; document providers never receive mutable workspace
;; vectors.
(define (lsp-handle-message
  [message : json.Json]
  [state : lvf.LspServerState]
  [stdlib-roots : (& lsp_svec.Vec)]
  [job-state : tc.TcJobState]
  [session : i64])
  (:cold) : LspHandleResult
  (match (lsp-message-envelope (& message))
    [(Invalid)
      (with-scratch
        (unsafe
          ;; unsafe: stdout text lives in the arena of the global lsp-frame-memory-state.owner handle
          (lsp-write-error
            (lsp-invalid-request-id (& message))
            -32600
            "Invalid Request")))
      (return (Continue state))]
    [(Response) (return (Continue state))]
    [(Request) unit])
  (match (lsp-json-string-field message "method")
    [(Missing) (Continue state)]
    [(Ok method)
      ;; Validate before document lookup or mutation dispatch can refresh or
      ;; invalidate persistent caches. Validation temporaries live in scratch.
      (when
        (with-scratch
          (match (lsp-message-params-error (& method) (& message))
            [(Missing) false]
            [(Ok error-message)
              (match (lsp-json-field-ref (& message) "id")
                [(Found id)
                  (unsafe
                    ;; unsafe: stdout text lives in the arena of the global lsp-frame-memory-state.owner handle
                    (lsp-write-error (json.clone-json id) -32602 error-message))]
                [(Missing) unit])
              true]))
        (return (Continue state)))
      (cond
        [(string.eq method "initialize")
          (lsp-handle-initialize-state message state)]
        [(string.eq method "initialized") (Continue state)]
        [(string.eq method "shutdown")
          (match (lsp-json-field-ref (& message) "id")
            [(Found id) (lsp-write-response (json.clone-json id) JsonNull)]
            [(Missing) unit])
          (Continue state)]
        [(string.eq method "exit") (Exit state)]
        [(lsp-document-event-method? (& method))
          (match (lsp-json-field-ref (& message) "params")
            [(Found params)
              (lsp-handle-document-event method params state stdlib-roots)]
            [(Missing) (Continue state)])]
        [(or
            (string.eq method "workspace/didChangeConfiguration")
            (string.eq method "workspace/didChangeWatchedFiles")
            (string.eq method "workspace/didChangeWorkspaceFolders"))
          (lsp-handle-stateful-notification method message state stdlib-roots)]
        [(string.eq method "$/cancelRequest") (Continue state)]
        [(or
            (string.eq method "textDocument/prepareRename")
            (string.eq method "textDocument/rename"))
          (lsp-handle-rename-message method message state stdlib-roots)]
        [(string.eq method "textDocument/references")
          (lsp-handle-references-message message state stdlib-roots)]
        [(string.eq method "textDocument/completion")
          (lsp-handle-completion-message message state)]
        [(or
            (string.eq method "textDocument/documentSymbol")
            (string.eq method "textDocument/semanticTokens/full"))
          (lsp-handle-document-index-message method message state)]
        [(or
            (string.eq method "workspace/symbol")
            (string.eq method "tl/projectSearch"))
          (lsp-handle-workspace-query-message method message state)]
        [else
          (let
            [uri : String (lsp-message-document-uri (& message))]
            [document-result : LspDocumentHandleResult
              (match (lsp-resolve-uri-compiler-config
                (& state.workspace)
                (& uri)
                stdlib-roots)
                [(Err error)
                  (match (lsp-json-field-ref (& message) "id")
                    [(Found id)
                      (lsp-write-error
                        (json.clone-json id)
                        -32602
                        (cdiag.compiler-diagnostic-message (deref error)))]
                    [(Missing) unit])
                  (Continue
                    (owned_view.compiler-owned-shared-view state.documents))]
                [(Ok resolved project lint-source)
                  (let
                    [stdlib-bindings : lsp_svec.Vec
                      (lsp_svec.clone-vec (& resolved.stdlib-bindings))]
                    [cfgs : sym_i64_env.SymI64Env
                      (lsp-resolved-cfgs (& resolved.values))]
                    (lsp-handle-document-message
                      message
                      (owned_view.compiler-owned-shared-view state.documents)
                      stdlib-bindings
                      job-state
                      cfgs
                      (& project)
                      (&
                        (lsp-resolved-lint
                          resolved
                          lint-source
                          (& state.workspace.options)))
                      state.workspace.options.paths.max-errors
                      session))])]
            (if (lsp-tool-method-mutates-document? method)
              (lsp-server-state-copy-document-result state document-result true)
              (match document-result
                [(Continue _) (Continue state)]
                [(Exit _) (Exit state)])))])]))

(define (lsp-known-tool-method? [method : (& method str)])
  (:cold) : bool
  (or
    (string.eq method "tl/listFunctions")
    (string.eq method "tl/findPosition")
    (string.eq method "tl/replace")
    (string.eq method "tl/move")
    (string.eq method "tl/expandMacro")
    (string.eq method "tl/check")
    (string.eq method "tl/getType")
    (string.eq method "tl/appendFunction")
    (string.eq method "tl/replaceBody")
    (string.eq method "tl/replacePattern")
    (string.eq method "tl/patch")
    (string.eq method "tl/delete")
    (string.eq method "tl/insertAfter")
    (string.eq method "tl/batch")
    (string.eq method "tl/read")))

(define (lsp-handle-tool-missing-params!
  [method : String]
  [message : json.Json]
  [id : json.Json])
  (:cold) : unit
  (if (lsp-known-tool-method? method)
    (lsp-write-error id -32602 "Missing params")
    (lsp-maybe-write-method-not-found message)))

(define (lsp-handle-tool-with-params!
  [method : String]
  [message : json.Json]
  [id : json.Json]
  [params : json.Json]
  [docs : lsp_document_vec.Vec]
  [stdlib-roots : lsp_svec.Vec]
  [job-state : tc.TcJobState]
  [cfgs : sym_i64_env.SymI64Env]
  [project : (& compiler_check_core.CompilerCheckSourceProject)]
  [error-limit : i64]
  [session : i64])
  (:cold) : LspDocumentHandleResult
  (cond
    [(string.eq method "tl/listFunctions")
      (lsp-handle-tl-list-functions id params docs)]
    [(string.eq method "tl/findPosition")
      (lsp-handle-tl-find-position id params docs)]
    [(string.eq method "tl/replace")
      (lsp-handle-tl-structural-replace-at id params docs)]
    [(string.eq method "tl/move")
      (lsp-handle-tl-structural-move id params docs)]
    [(string.eq method "tl/expandMacro")
      (lsp-handle-tl-expand-macro id params docs stdlib-roots cfgs session)]
    [(string.eq method "tl/check")
      (lsp-handle-tl-check
        id
        params
        docs
        stdlib-roots
        cfgs
        project
        error-limit
        session)]
    [(string.eq method "tl/getType")
      (lsp-handle-tl-get-type-at
        id
        params
        docs
        stdlib-roots
        job-state
        cfgs
        project
        error-limit
        session)]
    [(string.eq method "tl/appendFunction")
      (lsp-handle-tl-append-function id params docs)]
    [(string.eq method "tl/replaceBody")
      (lsp-handle-tl-replace-body id params docs)]
    [(string.eq method "tl/replacePattern")
      (lsp-handle-tl-replace-pattern-at id params docs)]
    [(string.eq method "tl/patch") (lsp-handle-tl-patch id params docs)]
    [(string.eq method "tl/delete") (lsp-handle-tl-delete-at id params docs)]
    [(string.eq method "tl/insertAfter")
      (lsp-handle-tl-insert-after id params docs)]
    [(string.eq method "tl/batch") (lsp-handle-tl-batch id params docs)]
    [(string.eq method "tl/read") (lsp-handle-tl-read-form-at id params docs)]
    [else
      (lsp-maybe-write-method-not-found message)
      (Continue docs)]))

(define (lsp-handle-tool-message!
  [method : String]
  [message : json.Json]
  [docs : lsp_document_vec.Vec]
  [stdlib-roots : lsp_svec.Vec]
  [job-state : tc.TcJobState]
  [cfgs : sym_i64_env.SymI64Env]
  [project : (& compiler_check_core.CompilerCheckSourceProject)]
  [error-limit : i64]
  [session : i64])
  (:cold) : LspDocumentHandleResult
  (match (json.object-get-value-owned-ref (& message) "id")
    [(JsonFound id)
      (match (json.object-get-value-owned-ref (& message) "params")
        [(JsonFound params)
          (lsp-handle-tool-with-params!
            method
            message
            id
            params
            docs
            stdlib-roots
            job-state
            cfgs
            project
            error-limit
            session)]
        [(JsonMissing)
          (lsp-handle-tool-missing-params! method message id)
          (Continue docs)])]
    [(JsonMissing)
      (when
        (not (lsp-known-tool-method? method))
        (lsp-maybe-write-method-not-found message))
      (Continue docs)]))

(define (lsp-frame-session-cache-enable!)
  (:cold) : unit
  (compiler_load.compiler-load-session-cache-enable!))

(define (lsp-frame-next
  [state : lvf.LspServerState]
  [stdlib-roots : (& lsp_svec.Vec)]
  [job : tc.TcJobState]
  [status : (&mut i64)]) : LspHandleResult
  (let
    [done : bool false]
    [dispatch : bool false]
    [frame : i64 (arena.tl_arena_make)]
    [session (arena.tl_arena_current)]
    [frame-dispatch : bool false]
    [message : json.Json
      (in-arena
        (unsafe
          (arena.from-raw-handle frame))
        (match (lsp-frame-read-message)
          [(Ok payload)
            (match (json.parse (& payload))
              [(OkJson message)
                (set! dispatch true)
                (set!
                  frame-dispatch
                  (match (lsp-json-string-field message "method")
                    [(Ok method)
                      (or
                        (string.eq method "tl/check")
                        (and
                          (compiler_load.compiler-load-session-cache-enabled?)
                          (lsp-document-event-method? (& method))))]
                    [(Missing) false]))
                message]
              [(ErrJson message)
                (lsp-write-parse-error message)
                JsonNull])]
          [(Eof)
            (set! done true)
            JsonNull]
          [(Err message)
            (lsp-write-parse-error message)
            (lsp-frame-stderr-write message)
            (set! (deref status) 1)
            (set! done true)
            JsonNull]))]
    [result : LspHandleResult
      (cond
        [done (Exit state)]
        [dispatch
          (if frame-dispatch
            (in-arena
              (unsafe
                (arena.from-raw-handle frame))
              (lsp-handle-message message state stdlib-roots job session))
            (lsp-handle-message
              (json.clone-json (& message))
              state
              stdlib-roots
              job
              session))]
        [else (Continue state)])]
    (unsafe
      (arena.tl_arena_destroy frame))
    result))

(define (lsp-frame-run-with-config
  [stdlib-roots : (& lsp_svec.Vec)]
  [prefix-cache-stats : bool]
  [error-limit : i64])
  (:cold) : i64
  (let
    [done : bool false]
    [status : i64 0]
    [state : lvf.LspServerState (lsp-server-state-new)]
    [job : tc.TcJobState (tc.tc-job-state-new)]
    (set! state.workspace.options.paths.max-errors error-limit)
    (set! lsp-hierarchical-symbols false)
    (lsp-position-encoding-use-utf16!)
    (lsp-frame-session-cache-enable!)
    (while (not done)
      (match (lsp-frame-next state stdlib-roots job (&mut status))
        [(Continue next-state) (set! state next-state)]
        [(Exit next-state)
          (set! state next-state)
          (set! done true)]))
    (when prefix-cache-stats (tc.tc-prefix-snapshot-cache-print-stats "lsp"))
    (tc.tc-job-state-retire-owned-storage! job)
    (lsp-server-state-destroy! state)
    status))

;; Clear every serial LSP/compiler owner before a transcript arena is retired.
;; Server state is destroyed by lsp-frame-run-with-config; clearing the cache
;; arena here leaves no owner visible to the next run.
(define (lsp-frame-fresh-session-reset!)
  (:cold) : unit
  (lsp-frame-memory-reset!)
  (lsp-position-encoding-use-utf16!)
  (set! lsp-document-cache-arena 0)
  (tc.tc-prefix-snapshot-cache-clear!)
  (compiler_load.compiler-load-session-fresh-reset!)
  (tc.compiler-typecheck-reset-intern-owned-state!)
  (cbi.compiler-builtin-reset!)
  (ctfe.ctfe-builtin-reset!)
  (tc.compiler-typecheck-reset-file-state!)
  (ast.ast-node-pool-active-context-clear!)
  (when
    (> lsp-file-reset-arena 0)
    (unsafe
      (arena.tl_arena_destroy lsp-file-reset-arena))
    (set! lsp-file-reset-arena 0))
  (when
    (> lsp-edit-arena 0)
    (unsafe
      (arena.tl_arena_destroy lsp-edit-arena))
    (set! lsp-edit-arena 0)))

;; Run exact framed bytes through the production parser and request handlers.
;; Input and captured results live in the enclosing arena; all transient
;; parser, document, check, and transport state lives in a destroyable arena.
(define (lsp-frame-run-transcript
  [input : (& input str)]
  [stdlib-roots : lsp_svec.Vec]
  [prefix-cache-stats : bool])
  (:cold) : LspTranscriptResult
  (lsp-frame-run-transcript-ref
    input
    (& stdlib-roots)
    prefix-cache-stats
    sem.compiler-semantic-index-parse-error-limit))

(define (lsp-frame-run-transcript-ref
  [input : (& input str)]
  [stdlib-roots : (& lsp_svec.Vec)]
  [prefix-cache-stats : bool]
  [error-limit : i64])
  (:cold) : LspTranscriptResult
  (let
    [enclosing : i64 (arena.tl_arena_current)]
    [_fresh-before : unit (lsp-frame-fresh-session-reset!)]
    [session : i64 (arena.tl_arena_make)]
    [_install-session : unit
      (unsafe
        (arena.tl_arena_set session))]
    [transport : i64 (arena.tl_arena_make)]
    [_install-transport : unit (lsp-frame-memory-install! input transport)]
    [status : i64
      (lsp-frame-run-with-config stdlib-roots prefix-cache-stats error-limit)]
    [_restore-enclosing : unit
      (unsafe
        (arena.tl_arena_set enclosing))]
    [captured-stdout : String (lsp-frame-memory-copy-stdout)]
    [captured-stderr : String (string.copy (& lsp-frame-memory-state.stderr))]
    [transport-head : i64 (arena.raw-handle lsp-frame-memory-state.owner)]
    [_fresh-after : unit (lsp-frame-fresh-session-reset!)]
    [_destroy-session : unit
      (unsafe
        (arena.tl_arena_destroy session))]
    [_destroy-transport : unit
      (unsafe
        (arena.tl_arena_destroy transport-head))]
    (LspTranscriptResult captured-stdout captured-stderr status)))

(define lsp-transcript-batch-header : String
  "typelisp-lsp-transcript-batch-v1")

(define (lsp-transcript-batch-tab
  [text : (& text str)]
  [start : i64]
  [end : i64])
  (:cold) : i64
  (let
    [i : i64 start]
    (while (and (< i end) (!= (string.string-ref text i) '\t'))
      (+= i 1))
    i))

(define (lsp-transcript-batch-field
  [text : (& text str)]
  [start : i64]
  [end : i64])
  (:cold) : String
  (string.substring text start (- end start)))

(define (lsp-transcript-batch-parse-entry
  [text : (& text str)]
  [start : i64]
  [end : i64]
  [line-number : i64])
  (:cold) : ResultLspTranscriptBatchEntry
  (let
    [tab1 : i64 (lsp-transcript-batch-tab text start end)]
    [tab2 : i64
      (if (< tab1 end)
        (lsp-transcript-batch-tab text (+ tab1 1) end)
        end)]
    [tab3 : i64
      (if (< tab2 end)
        (lsp-transcript-batch-tab text (+ tab2 1) end)
        end)]
    [tab4 : i64
      (if (< tab3 end)
        (lsp-transcript-batch-tab text (+ tab3 1) end)
        end)]
    [extra : i64
      (if (< tab4 end)
        (lsp-transcript-batch-tab text (+ tab4 1) end)
        end)]
    [line-label : String
      (cat.str-cat
        "lsp: invalid transcript batch manifest line "
        (string.int->string line-number))]
    (if (or (= tab1 end) (= tab2 end) (= tab3 end) (= tab4 end) (< extra end))
      (Err (cat.str-cat line-label ": expected five tab-separated fields"))
      (let
        [case-id : String (lsp-transcript-batch-field text start tab1)]
        [input-path : String (lsp-transcript-batch-field text (+ tab1 1) tab2)]
        [stdout-path : String (lsp-transcript-batch-field text (+ tab2 1) tab3)]
        [stderr-path : String (lsp-transcript-batch-field text (+ tab3 1) tab4)]
        [status-path : String (lsp-transcript-batch-field text (+ tab4 1) end)]
        (if (or
          (= (string.string-length case-id) 0)
          (= (string.string-length input-path) 0)
          (= (string.string-length stdout-path) 0)
          (= (string.string-length stderr-path) 0)
          (= (string.string-length status-path) 0))
          (Err (cat.str-cat line-label ": fields must be non-empty"))
          (Ok
            (LspTranscriptBatchEntry
              case-id
              input-path
              stdout-path
              stderr-path
              status-path)))))))

(define (lsp-transcript-batch-id-seen?
  [ids : (& ids lsp_svec.Vec)]
  [case-id : (& case-id str)])
  (:cold) : bool
  (let
    [i : i64 0]
    [seen : bool false]
    (while (and (< i (lsp_svec.len ids)) (not seen))
      (when (string.eq (lsp_svec.get ids i "") case-id) (set! seen true))
      (+= i 1))
    seen))

(define (lsp-transcript-batch-validate [text : (& text str)])
  (:cold) : String
  (let
    [n : i64 (string.string-length text)]
    [first-end : i64 (source_text.line-end text 0)]
    [first : String (lsp-transcript-batch-field text 0 first-end)]
    [cursor : i64 (source_text.next-line-start text first-end)]
    [line-number : i64 2]
    [entries : i64 0]
    [ids : lsp_svec.Vec (lsp_svec.new)]
    [result-paths : lsp_svec.Vec (lsp_svec.new)]
    [error : String ""]
    (when
      (not (string.eq first lsp-transcript-batch-header))
      (set! error "lsp: invalid transcript batch manifest header"))
    (while (and (= (string.string-length error) 0) (< cursor n))
      (let
        [line-end : i64 (source_text.line-end text cursor)]
        [next : i64 (source_text.next-line-start text line-end)]
        (if (= cursor line-end)
          (set!
            error
            (cat.str-cat
              "lsp: invalid transcript batch manifest empty line "
              (string.int->string line-number)))
          (match (lsp-transcript-batch-parse-entry
            text
            cursor
            line-end
            line-number)
            [(Err message) (set! error message)]
            [(Ok entry)
              (let
                [case-id : String entry.case-id]
                [stdout-path : String entry.stdout-path]
                [stderr-path : String entry.stderr-path]
                [status-path : String entry.status-path]
                (cond
                  [(lsp-transcript-batch-id-seen? ids case-id)
                    (set!
                      error
                      (cat.str-cat
                        "lsp: duplicate transcript batch case id: "
                        case-id))]
                  [(or
                      (lsp-transcript-batch-id-seen? result-paths stdout-path)
                      (lsp-transcript-batch-id-seen? result-paths stderr-path)
                      (lsp-transcript-batch-id-seen? result-paths status-path)
                      (string.eq stdout-path stderr-path)
                      (string.eq stdout-path status-path)
                      (string.eq stderr-path status-path))
                    (set!
                      error
                      (cat.str-cat
                        "lsp: duplicate transcript batch result path in case: "
                        case-id))]
                  [(not (io.file-exists? (string.copy (& entry.input-path))))
                    (set!
                      error
                      (cat.str-cat
                        "lsp: transcript batch input does not exist: "
                        entry.input-path))]
                  [else
                    (lsp_svec.push-ref! (&mut ids) case-id)
                    (lsp_svec.push-ref! (&mut result-paths) stdout-path)
                    (lsp_svec.push-ref! (&mut result-paths) stderr-path)
                    (lsp_svec.push-ref! (&mut result-paths) status-path)
                    (+= entries 1)]))]))
        (set! cursor next)
        (+= line-number 1)))
    (if (and (= (string.string-length error) 0) (= entries 0))
      "lsp: transcript batch manifest has no entries"
      error)))

(define (lsp-transcript-batch-run-entries
  [text : (& text str)]
  [stdlib-roots : lsp_svec.Vec]
  [prefix-cache-stats : bool]
  [error-limit : i64])
  (:cold) : i64
  (let
    [n : i64 (string.string-length text)]
    [first-end : i64 (source_text.line-end text 0)]
    [cursor : i64 (source_text.next-line-start text first-end)]
    [line-number : i64 2]
    [status : i64 0]
    (while (and (= status 0) (< cursor n))
      (let
        [line-end : i64 (source_text.line-end text cursor)]
        [next : i64 (source_text.next-line-start text line-end)]
        (match (lsp-transcript-batch-parse-entry
          text
          cursor
          line-end
          line-number)
          [(Err message)
            (io.print-error message)
            (io.print-error "\n")
            (set! status 2)]
          [(Ok entry)
            (let
              [input : String
                (byte_buf.to-string (io.read-file entry.input-path))]
              [result : LspTranscriptResult
                (lsp-frame-run-transcript-ref
                  (& input)
                  stdlib-roots
                  prefix-cache-stats
                  error-limit)]
              (lsp-write-file-text entry.stdout-path result.stdout)
              (lsp-write-file-text entry.stderr-path result.stderr)
              (lsp-write-file-text
                entry.status-path
                (cat.str-cat (string.int->string result.status) "\n"))
              (io.print-format
                "{}"
                (string.concat3-borrowed
                  "lsp-transcript-batch-result\t"
                  entry.case-id
                  "\n")))])
        (set! cursor next)
        (+= line-number 1)))
    status))

(define (lsp-transcript-batch-run
  [manifest-path : String]
  [stdlib-roots : lsp_svec.Vec]
  [prefix-cache-stats : bool]
  [error-limit : i64])
  (:cold) : i64
  (if (not (io.file-exists? (string.copy (& manifest-path))))
    (begin
      (io.print-error
        (cat.str-cat
          "lsp: transcript batch manifest does not exist: "
          manifest-path))
      (io.print-error "\n")
      2)
    (let
      [text : String (byte_buf.to-string (io.read-file manifest-path))]
      [error : String (lsp-transcript-batch-validate text)]
      (if (> (string.string-length error) 0)
        (begin
          (io.print-error error)
          (io.print-error "\n")
          2)
        (lsp-transcript-batch-run-entries
          text
          stdlib-roots
          prefix-cache-stats
          error-limit)))))

(define (lsp-frame-run-from [idx : i64] [count : i64])
  (:cold) : i64
  (let
    [args : cli_option.CliArgs
      (cli_option.cli-args
        "lsp"
        "--stdlib-root <dir> --max-errors <n> --prefix-cache-stats --transcript-batch <manifest>"
        idx
        count)]
    [options : cli_option.CliCompileOptions (cli_option.cli-compile-options)]
    [prefix-cache-stats : bool false]
    [manifest : String ""]
    [has-manifest : bool false]
    (while (cli_option.cli-args-next! (&mut args))
      (cond
        [(cli_option.cli-compile-option! (&mut options) (&mut args)) unit]
        [(string.eq args.name "--prefix-cache-stats")
          (if prefix-cache-stats
            (cli_option.cli-option-duplicate! (&mut args))
            (set! prefix-cache-stats true))]
        [(string.eq args.name "--transcript-batch")
          (if has-manifest
            (cli_option.cli-option-duplicate! (&mut args))
            (begin
              (set! manifest (cli_option.cli-args-value (& args)))
              (set! has-manifest true)))]
        [else
          (cli_option.cli-args-fail-arg! (&mut args) "lsp: unknown argument ")]))
    (unless
      options.has-max-errors
      (set!
        options.paths.max-errors
        sem.compiler-semantic-index-parse-error-limit))
    (cond
      [args.failed
        (io.print-error args.error)
        (io.print-error "\n")
        2]
      [else
        (compiler_load.compiler-command-session-finish
          (compiler_load.compiler-command-session-enter (& options.paths))
          (if has-manifest
            (lsp-transcript-batch-run
              manifest
              options.stdlib-roots
              prefix-cache-stats
              options.paths.max-errors)
            (let
              [status
                (lsp-frame-run-with-config
                  options.stdlib-roots
                  prefix-cache-stats
                  options.paths.max-errors)]
              (lsp-frame-fresh-session-reset!)
              status)))])))

(define (lsp-replace-pattern-words
  [text : String]
  [old : (& old str)]
  [new : (& str)])
  (:cold) : String
  (let
    [n : i64 (string.string-length text)]
    [old-len : i64 (string.string-length old)]
    [result : String ""]
    [i : i64 0]
    (while (<= i (- n old-len))
      (if (and
        (string.eq (string.substring text i old-len) old)
        (or (= i 0) (not (lsp-ident-char? (string.string-ref text (- i 1)))))
        (or
          (>= (+ i old-len) n)
          (not (lsp-ident-char? (string.string-ref text (+ i old-len))))))
        (begin
          (set! result (cat.str-cat result (string.copy new) ""))
          (+= i old-len))
        (begin
          (set! result (cat.str-cat result (string.substring text i 1) ""))
          (+= i 1))))
    (while (< i n)
      (set! result (cat.str-cat result (string.substring text i 1) ""))
      (+= i 1))
    result))

(define (lsp-replace-body-text-with-decls
  [text : String]
  [name : String]
  [new-body : String]
  [decls : lsp_decl_vec.Vec])
  (:cold) : LspEditResult
  (let
    [i : i64 0]
    [n : i64 (lsp_decl_vec.len (& decls))]
    [found : bool false]
    [result : String ""]
    [err : String ""]
    (while (and (< i n) (not found))
      (let
        [entry (lvf.lsp-decl-vec-ref decls i)]
        (if (string.eq entry.name name)
          (begin
            (set! found true)
            (let
              [kind : String entry.kind]
              [n2 : i64 (string.string-length text)]
              (if (or (string.eq kind "function") (string.eq kind "macro"))
                (let
                  [form-start-off : i64
                    (lsp-offset-at-position
                      text
                      (- entry.form-start-line 1)
                      (- entry.form-start-col 1))]
                  [after-kw : i64
                    (source_text.source-text-skip-space
                      text
                      (+ form-start-off 1)
                      n2)]
                  [kw-end : i64 (lsp-scan-ident text after-kw n2)]
                  [after-kw2 : i64
                    (source_text.source-text-skip-space text kw-end n2)]
                  (if (and
                    (< after-kw2 n2)
                    (= (string.string-ref text after-kw2) '('))
                    (let
                      [body-start-off : i64
                        (lsp-find-body-start-offset text form-start-off)]
                      [body-end-off : i64
                        (-
                          (lsp-offset-at-position
                            text
                            (- entry.form-end-line 1)
                            (- entry.form-end-col 1))
                          1)]
                      [body-start-lc : LspLineCol
                        (lsp-line-col-at-offset text body-start-off)]
                      [body-end-lc : LspLineCol
                        (lsp-line-col-at-offset text body-end-off)]
                      (if (not (lsp-text-is-valid-forms new-body))
                        (begin
                          (set!
                            err
                            (string.concat3-borrowed
                              "newBody is not a valid form: "
                              (lsp-validate-forms-error new-body)
                              ""))
                          (set! result ""))
                        (set!
                          result
                          (lsp-edit-at-pos
                            text
                            body-start-lc.line
                            body-start-lc.col
                            body-end-lc.line
                            body-end-lc.col
                            new-body))))
                    (set!
                      err
                      "replaceBody only supported for function/macro definitions with parameter lists")))
                (set! err "replaceBody only supported for define and defmacro"))))
          (+= i 1))))
    (unless found (return (Err "Declaration not found")))
    (unless (string.eq err "") (return (Err err)))
    (when (string.eq result "") (return (Err "replaceBody: unknown error")))
    (Ok result)))

(define (lsp-replace-pattern-text-with-decls
  [text : String]
  [name : String]
  [old-pattern : String]
  [new-pattern : String]
  [decls : lsp_decl_vec.Vec])
  (:cold) : LspEditResult
  (if (string.eq old-pattern "")
    (Err "oldPattern cannot be empty")
    (let
      [i : i64 0]
      [n : i64 (lsp_decl_vec.len (& decls))]
      [found : bool false]
      [result : String ""]
      [err : String ""]
      (while (and (< i n) (not found))
        (let
          [entry (lvf.lsp-decl-vec-ref decls i)]
          (if (string.eq entry.name name)
            (begin
              (set! found true)
              (let
                [kind : String entry.kind]
                [n2 : i64 (string.string-length text)]
                (if (or (string.eq kind "function") (string.eq kind "macro"))
                  (let
                    [form-start-off : i64
                      (lsp-offset-at-position
                        text
                        (- entry.form-start-line 1)
                        (- entry.form-start-col 1))]
                    [after-kw : i64
                      (source_text.source-text-skip-space
                        text
                        (+ form-start-off 1)
                        n2)]
                    [kw-end : i64 (lsp-scan-ident text after-kw n2)]
                    [after-kw2 : i64
                      (source_text.source-text-skip-space text kw-end n2)]
                    (if (and
                      (< after-kw2 n2)
                      (= (string.string-ref text after-kw2) '('))
                      (let
                        [body-start-off : i64
                          (lsp-find-body-start-offset text form-start-off)]
                        [body-end-off : i64
                          (-
                            (lsp-offset-at-position
                              text
                              (- entry.form-end-line 1)
                              (- entry.form-end-col 1))
                            1)]
                        [body-start-lc : LspLineCol
                          (lsp-line-col-at-offset text body-start-off)]
                        [body-end-lc : LspLineCol
                          (lsp-line-col-at-offset text body-end-off)]
                        [body-text : String
                          (string.substring
                            text
                            body-start-off
                            (- body-end-off body-start-off))]
                        [replaced-body : String
                          (lsp-replace-pattern-words
                            body-text
                            old-pattern
                            new-pattern)]
                        (if (not (lsp-text-is-valid-forms replaced-body))
                          (begin
                            (set!
                              err
                              (string.concat3-borrowed
                                "newPattern produces an invalid form in body: "
                                (lsp-validate-forms-error replaced-body)
                                ""))
                            (set! result ""))
                          (set!
                            result
                            (lsp-edit-at-pos
                              text
                              body-start-lc.line
                              body-start-lc.col
                              body-end-lc.line
                              body-end-lc.col
                              replaced-body))))
                      (set!
                        err
                        "replacePattern only supported for function/macro definitions with parameter lists")))
                  (set!
                    err
                    "replacePattern only supported for define and defmacro"))))
            (+= i 1))))
      (unless found (return (Err "Declaration not found")))
      (unless (string.eq err "") (return (Err err)))
      (when
        (string.eq result "")
        (return (Err "replacePattern: unknown error")))
      (Ok result))))

(define (lsp-structural-replace-text-with-decls
  [text : String]
  [name : String]
  [new-text : String]
  [decls : lsp_decl_vec.Vec])
  (:cold) : LspEditResult
  (if (not (lsp-text-is-valid-forms new-text))
    (Err
      (string.concat3-borrowed
        "newText is not valid form(s): "
        (lsp-validate-forms-error new-text)
        ""))
    (let
      [i : i64 0]
      [n : i64 (lsp_decl_vec.len (& decls))]
      [found : bool false]
      [result : String ""]
      (while (and (< i n) (not found))
        (let
          [entry (lvf.lsp-decl-vec-ref decls i)]
          (if (string.eq entry.name name)
            (begin
              (set!
                result
                (lsp-edit-at-pos
                  text
                  entry.form-start-line
                  entry.form-start-col
                  entry.form-end-line
                  entry.form-end-col
                  new-text))
              (set! found true))
            (+= i 1))))
      (if found
        (Ok result)
        (Err "Declaration not found")))))

;; tl/patch - Find and replace text anywhere in the file, then validate
(define (lsp-patch-text [text : String] [old-text : String] [new-text : String])
  (:cold) : LspEditResult
  (let
    [n : i64 (string.string-length text)]
    [old-len : i64 (string.string-length old-text)]
    (if (string.eq old-text "")
      (Err "oldText cannot be empty")
      (let
        [first-byte : char (string.string-ref old-text 0)]
        [i : i64 0]
        [found-at : i64 -1]
        [matches : i64 0]
        [limit : i64 (- n old-len)]
        (while (and (<= i limit) (<= matches 1))
          (let
            [idx : i64 (string.index-of-byte (& text) i (cast first-byte : u8))]
            (if (= idx -1)
              (set! i (+ limit 1))
              (if (<= idx limit)
                (if (string.is-string-prefix-at (& text) (& old-text) idx)
                  (begin
                    (when (= found-at -1) (set! found-at idx))
                    (+= matches 1)
                    (set! i (+ idx 1)))
                  (set! i (+ idx 1)))
                (set! i (+ limit 1))))))
        (if (= matches 0)
          (Err "oldText not found in document")
          (if (> matches 1)
            (Err "oldText occurs more than once in document")
            (let
              [replaced : String (string.replace text old-text new-text)]
              (if (not (lsp-text-is-valid-forms replaced))
                (Err
                  (string.concat3-borrowed
                    "Patch produces invalid form(s): "
                    (lsp-validate-forms-error replaced)
                    ""))
                (Ok replaced)))))))))

;; tl/patch - Handler for find-and-replace patch
(define (lsp-handle-tl-patch
  [id : json.Json]
  [params : json.Json]
  [docs : lsp_document_vec.Vec])
  (:cold) : LspDocumentHandleResult
  (match (lsp-get-document-ref params (&mut docs))
    [(Found path text _)
      (match (lsp-json-string-field params "oldText")
        [(Ok old-text)
          (match (lsp-json-string-field params "newText")
            [(Ok new-text)
              (match (lsp-patch-text text old-text new-text)
                [(Ok replaced)
                  (lsp-write-structural-edit-success id params docs replaced)]
                [(Err message) (lsp-document-request-error id message docs)])]
            [(Missing)
              (lsp-document-request-error id "Missing newText parameter" docs)])]
        [(Missing)
          (lsp-document-request-error id "Missing oldText parameter" docs)])]
    [(Missing) (lsp-document-request-error id "Document not found" docs)]))

;; Position-based editing helpers
;; Find start index of innermost form containing offset. Returns -1 if not found.
;; Uses string.string-ref on literal parens since char literals for parens confuse the parser.
(define (lsp-find-form-at-offset [text : (& str)] [offset : i64])
  (:cold) : i64
  (if (or (< offset 0) (>= offset (string.string-length text)))
    -1
    (let
      [i : i64 offset]
      [depth : i64 0]
      [result : i64 -1]
      (while (and (>= i 0) (= result -1))
        (let
          [c : char (string.string-ref text i)]
          (if (= c (string.string-ref ")" 0))
            (+= depth 1)
            (when
              (= c (string.string-ref "(" 0))
              (if (= depth 0)
                (set! result i)
                (-= depth 1))))
          (-= i 1)))
      result)))

;; Find end index (exclusive) of form starting at start. Returns -1 if unterminated.
(define (lsp-find-form-end-at-offset [text : (& str)] [start : i64])
  (:cold) : i64
  (let
    [n : i64 (string.string-length text)]
    (if (or
      (< start 0)
      (>= start n)
      (!= (string.string-ref text start) (string.string-ref "(" 0)))
      -1
      (let
        [i : i64 (+ start 1)]
        [depth : i64 1]
        [result : i64 -1]
        (while (and (< i n) (= result -1))
          (let
            [c : char (string.string-ref text i)]
            (if (= c (string.string-ref "(" 0))
              (+= depth 1)
              (when
                (= c (string.string-ref ")" 0))
                (-= depth 1)
                (when (= depth 0) (set! result (+ i 1)))))
            (+= i 1)))
        result))))

;; Replace top-level form at position (line, col) with new-text.
;; Any position inside a top-level form selects that entire form.
(define (lsp-replace-form-at-position-with-decls
  [text : String]
  [decls : lsp_decl_vec.Vec]
  [line : i64]
  [col : i64]
  [new-text : String])
  (:cold) : LspEditResult
  (let
    [idx : i64 (lsp-decl-index-at-position text decls line col)]
    (if (= idx -1)
      (Err "No form found at position")
      (let
        [entry (lvf.lsp-decl-vec-ref decls idx)]
        [start : i64 (lsp-offset-from-entry-start text entry)]
        [end : i64 (lsp-offset-from-entry-end text entry)]
        (if (or (< start 0) (<= end start) (> end (string.string-length text)))
          (Err "Declaration range is invalid")
          (Ok (lsp-edit-range-at-offset text start end new-text)))))))

(define (lsp-replace-form-at-position-from-params-with-decls
  [text : String]
  [decls : lsp_decl_vec.Vec]
  [params : (& json.Json)]
  [new-text : String])
  (:cold) : LspEditResult
  (match (json.object-get-value-owned-ref params "position")
    [(JsonFound position)
      (let
        [line : i64 (lsp-json-int-field-default position "line" 0)]
        [col : i64 (lsp-json-int-field-default position "character" 0)]
        (lsp-replace-form-at-position-with-decls text decls line col new-text))]
    [(JsonMissing) (Err "Missing name or position parameter")]))

;; tl/replace - Replace a top-level declaration by name, with position fallback
(define (lsp-handle-tl-structural-replace-at
  [id : json.Json]
  [params : json.Json]
  [docs : lsp_document_vec.Vec])
  (:cold) : LspDocumentHandleResult
  (match (lsp-get-document-decls params (&mut docs))
    [(Found path text _ decls)
      (match (lsp-json-string-field params "newText")
        [(Ok new-text)
          (if (lsp-json-has-field? (& params) "path")
            (match (lsp-json-path-field (& params))
              [(Ok path-items)
                (lsp-write-structural-edit-result
                  id
                  params
                  docs
                  (lsp-replace-form-by-path-with-decls
                    text
                    path-items
                    new-text
                    decls))]
              [(Err message) (lsp-document-request-error id message docs)])
            (match (lsp-json-string-field params "name")
              [(Ok name)
                (if (= (string.string-length name) 0)
                  (lsp-write-structural-edit-result
                    id
                    params
                    docs
                    (lsp-replace-form-at-position-from-params-with-decls
                      text
                      decls
                      params
                      new-text))
                  (lsp-write-structural-edit-result
                    id
                    params
                    docs
                    (lsp-structural-replace-text-with-decls
                      text
                      name
                      new-text
                      decls)))]
              [(Missing)
                (lsp-write-structural-edit-result
                  id
                  params
                  docs
                  (lsp-replace-form-at-position-from-params-with-decls
                    text
                    decls
                    params
                    new-text))]))]
        [(Missing)
          (lsp-document-request-error id "Missing newText parameter" docs)])]
    [(Missing) (lsp-document-request-error id "Document not found" docs)]))

;; Find the start of the outer form enclosing the form at start.
;; outer = 0 means return start itself.
(define (lsp-find-outer-form-start [text : (& str)] [start : i64] [outer : i64])
  (:cold) : i64
  (if (<= outer 0)
    start
    (if (<= start 0)
      -1
      (let
        [prev-start : i64 (lsp-find-form-at-offset text (- start 1))]
        (if (= prev-start -1)
          -1
          (lsp-find-outer-form-start text prev-start (- outer 1)))))))

;; Read the form at a given (line, col), optionally going outer levels up.
(define (lsp-read-form-at-position
  [text : String]
  [line : i64]
  [col : i64]
  [outer : i64])
  (:cold) : String
  (if (or (< line 0) (< col 0))
    ""
    (let
      [offset : i64 (lsp-offset-at-position text line col)]
      (if (>= offset (string.string-length text))
        ""
        (let
          [form-start : i64 (lsp-find-form-at-offset text offset)]
          (if (= form-start -1)
            ""
            (let
              [actual-start : i64
                (lsp-find-outer-form-start text form-start outer)]
              (if (= actual-start -1)
                ""
                (let
                  [form-end : i64
                    (lsp-find-form-end-at-offset text actual-start)]
                  (if (= form-end -1)
                    ""
                    (string.substring
                      text
                      actual-start
                      (- form-end actual-start))))))))))))

(define (lsp-read-form-at-position-from-params
  [text : String]
  [params : json.Json])
  (:cold) : LspStringResult
  (match (json.object-get-value-owned-ref (& params) "position")
    [(JsonFound position)
      (let
        [line : i64 (lsp-json-int-field-default position "line" 0)]
        [col : i64 (lsp-json-int-field-default position "character" 0)]
        [outer : i64 (lsp-json-int-field-default params "outer" 0)]
        [form-text : String (lsp-read-form-at-position text line col outer)]
        (if (= (string.string-length form-text) 0)
          (Err "No form found at position")
          (Ok form-text)))]
    [(JsonMissing) (Err "Missing name or position parameter")]))

(define (lsp-form-text-by-entry
  [text : (& text str)]
  [entry : (& lvf.LspDeclEntry)])
  (:cold) : LspStringResult
  (let
    [start : i64 (lsp-offset-from-entry-start text entry)]
    [end : i64 (lsp-offset-from-entry-end text entry)]
    (if (or (< start 0) (<= end start) (> end (string.string-length text)))
      (Err "Declaration range is invalid")
      (Ok (string.substring text start (- end start))))))

(define (lsp-read-form-by-name-with-decls
  [text : String]
  [name : String]
  [decls : lsp_decl_vec.Vec])
  (:cold) : LspStringResult
  (let
    [idx : i64 (lsp-decl-list-find-name (& decls) name)]
    (if (= idx -1)
      (Err "Declaration not found")
      (lsp-form-text-by-entry text (lvf.lsp-decl-vec-ref decls idx)))))

(define (lsp-json-has-field? [value : (& value json.Json)] [key : String])
  (:cold) : bool
  (match (lsp-json-field-ref value (& key))
    [(Found _) true]
    [(Missing) false]))

(define (lsp-json-list-all-strings? [items : (& items json.JsonSeq)])
  (:cold) : bool
  (let
    [n : i64 (json.list-count-ref items)]
    (for [i (iterator.range 0 n)]
      (match (& (array-ref items.slots i))
        [(JsonString _) unit]
        [_ (return false)]))
    true))

(define (lsp-json-path-field [params : (& params json.Json)])
  (:cold) : LspPathParam
  (match (lsp-json-field-ref params "path")
    [(Found value)
      (match value
        [(JsonArray items)
          (if (= (json.list-count-ref items) 0)
            (Err "path must not be empty")
            (if (lsp-json-list-all-strings? items)
              (Ok (json.clone-json-seq items))
              (Err "path entries must be strings")))]
        [_ (Err "path must be an array")])]
    [(Missing) (Err "Missing path parameter")]))

(define (lsp-json-path-single-name [path : (& json.JsonSeq)])
  (:cold) : String
  (if (= (json.list-count-ref path) 1)
    (match (json.list-get-index-owned path 0)
      [(JsonFound first)
        (match first
          [(JsonString name) name]
          [_ ""])]
      [(JsonMissing) ""])
    ""))

(define (lsp-form-head-name-at [text : (& text str)] [start : i64] [end : i64])
  (:cold) : String
  (let
    [n0 : i64 (string.string-length text)]
    [limit : i64
      (if (> end n0)
        n0
        end)]
    (if (or
      (< start 0)
      (>= start limit)
      (!= (string.string-ref text start) (string.string-ref "(" 0)))
      ""
      (let
        [head-start : i64
          (source_text.source-text-skip-space text (+ start 1) limit)]
        [head-end : i64 0]
        (set! head-end (lsp-scan-ident text head-start limit))
        (if (> head-end head-start)
          (lsp-symbol-base
            (string.substring text head-start (- head-end head-start)))
          "")))))

(define (lsp-offset-position-json [text : (& text str)] [off : i64])
  (:cold) : json.Json
  (let
    [lc : LspLineCol (lsp-line-col-at-offset text off)]
    (lsp-json-obj
      "line"
      (lsp-json-number (- lc.line 1))
      "character"
      (lsp-json-number (- lc.col 1)))))

(define (lsp-offset-range-json [text : (& text str)] [start : i64] [end : i64])
  (:cold) : json.Json
  (lsp-json-obj
    "start"
    (lsp-offset-position-json text start)
    "end"
    (lsp-offset-position-json text end)))

(define (lsp-find-nested-form-by-head
  [text : (& text str)]
  [start : i64]
  [end : i64]
  [needle : (& needle str)])
  (:cold) : i64
  (let
    [n : i64 (string.string-length text)]
    [limit : i64
      (if (> end n)
        n
        end)]
    [i : i64 (+ start 1)]
    [found : i64 -1]
    (while (and (< i limit) (= found -1))
      (let
        [c : char (string.string-ref text i)]
        (cond
          [(= c ';') (set! i (source_text.source-text-skip-line text i limit))]
          [(= c '\'')
            (set! i (source_text.source-text-skip-char-literal text i limit))]
          [(= c '"')
            (set! i (source_text.source-text-skip-string text i limit))]
          [(= c '(')
            (let
              [head : String
                (lsp-form-head-name-at
                  text
                  i
                  (lsp-skip-paren-group text i limit))]
              (if (string.eq head needle)
                (set! found i)
                (+= i 1)))]
          [else (+= i 1)])))
    found))

(define (lsp-lookup-form-path-tail
  [text : (& text str)]
  [path : json.JsonSeq]
  [start : i64]
  [end : i64])
  (:cold) : LspPathLookup
  (match (json.list-get-index-owned (& path) 0)
    [(JsonMissing) (Found start end (lsp-form-head-name-at text start end))]
    [(JsonFound first)
      (match first
        [(JsonString name)
          (let
            [child-start : i64
              (lsp-find-nested-form-by-head text start end name)]
            (if (= child-start -1)
              (Err (string.concat3-borrowed "Path segment not found: " name ""))
              (let
                [child-end : i64 (lsp-skip-paren-group text child-start end)]
                (if (<= child-end child-start)
                  (Err "Path target range is invalid")
                  (lsp-lookup-form-path-tail
                    text
                    (json.list-rest path)
                    child-start
                    child-end)))))]
        [_ (Err "path entries must be strings")])]))

(define (lsp-lookup-form-path
  [text : (& text str)]
  [decls : lsp_decl_vec.Vec]
  [path : json.JsonSeq])
  (:cold) : LspPathLookup
  (match (json.list-get-index-owned (& path) 0)
    [(JsonMissing) (Err "path must not be empty")]
    [(JsonFound first)
      (match first
        [(JsonString name)
          (let
            [idx : i64 (lsp-decl-list-find-name (& decls) name)]
            (if (= idx -1)
              (Err "Declaration not found")
              (let
                [entry (lvf.lsp-decl-vec-ref decls idx)]
                [start : i64 (lsp-offset-from-entry-start text entry)]
                [end : i64 (lsp-offset-from-entry-end text entry)]
                (if (or
                  (< start 0)
                  (<= end start)
                  (> end (string.string-length text)))
                  (Err "Declaration range is invalid")
                  (if (<= (json.list-count-ref (& path)) 1)
                    (Found start end name)
                    (lsp-lookup-form-path-tail
                      text
                      (json.list-rest path)
                      start
                      end))))))]
        [_ (Err "path entries must be strings")])]))

(define (lsp-replace-form-by-path-with-decls
  [text : String]
  [path : json.JsonSeq]
  [new-text : String]
  [decls : lsp_decl_vec.Vec])
  (:cold) : LspEditResult
  (if (not (lsp-text-is-valid-forms new-text))
    (Err
      (string.concat3-borrowed
        "newText is not valid form(s): "
        (lsp-validate-forms-error new-text)
        ""))
    (match (lsp-lookup-form-path text decls path)
      [(Found start end _)
        (Ok (lsp-edit-range-at-offset text start end new-text))]
      [(Err message) (Err message)])))

(define (lsp-generic-form-body-start
  [text : (& text str)]
  [start : i64]
  [end : i64])
  (:cold) : i64
  (let
    [head-start : i64 (source_text.source-text-skip-space text (+ start 1) end)]
    [head-end : i64 (lsp-scan-ident text head-start end)]
    (source_text.source-text-skip-space text head-end end)))

(define (lsp-replace-body-by-path-with-decls
  [text : String]
  [path : json.JsonSeq]
  [new-body : String]
  [decls : lsp_decl_vec.Vec])
  (:cold) : LspEditResult
  (let
    [single-name : String (lsp-json-path-single-name path)]
    (if (> (string.string-length single-name) 0)
      (lsp-replace-body-text-with-decls text single-name new-body decls)
      (if (not (lsp-text-is-valid-forms new-body))
        (Err
          (string.concat3-borrowed
            "newBody is not a valid form: "
            (lsp-validate-forms-error new-body)
            ""))
        (match (lsp-lookup-form-path text decls path)
          [(Found start end _)
            (let
              [body-start : i64 (lsp-generic-form-body-start text start end)]
              [body-end : i64 (- end 1)]
              (if (or (< body-start 0) (< body-end body-start))
                (Err "Path target range is invalid")
                (Ok
                  (lsp-edit-range-at-offset text body-start body-end new-body))))]
          [(Err message) (Err message)])))))

(define (lsp-delete-form-at-position-with-decls
  [text : String]
  [decls : lsp_decl_vec.Vec]
  [line : i64]
  [col : i64])
  (:cold) : LspEditResult
  (let
    [idx : i64 (lsp-decl-index-at-position text decls line col)]
    (if (= idx -1)
      (Err "No form found at position")
      (let
        [entry (lvf.lsp-decl-vec-ref decls idx)]
        [start : i64 (lsp-offset-from-entry-start text entry)]
        [end : i64 (lsp-offset-from-entry-end text entry)]
        (if (or (< start 0) (<= end start) (> end (string.string-length text)))
          (Err "Declaration range is invalid")
          (Ok (lsp-edit-range-at-offset text start end "")))))))

(define (lsp-delete-form-at-position-from-params-with-decls
  [text : String]
  [decls : lsp_decl_vec.Vec]
  [params : (& json.Json)])
  (:cold) : LspEditResult
  (match (json.object-get-value-owned-ref params "position")
    [(JsonFound position)
      (let
        [line : i64 (lsp-json-int-field-default position "line" 0)]
        [col : i64 (lsp-json-int-field-default position "character" 0)]
        (lsp-delete-form-at-position-with-decls text decls line col))]
    [(JsonMissing) (Err "Missing name or position parameter")]))

(define (lsp-delete-form-by-name-with-decls
  [text : String]
  [name : String]
  [decls : lsp_decl_vec.Vec])
  (:cold) : LspEditResult
  (let
    [idx : i64 (lsp-decl-list-find-name (& decls) name)]
    (if (= idx -1)
      (Err "Declaration not found")
      (let
        [entry (lvf.lsp-decl-vec-ref decls idx)]
        [start : i64 (lsp-offset-from-entry-start text entry)]
        [end : i64 (lsp-offset-from-entry-end text entry)]
        (if (or (< start 0) (<= end start) (> end (string.string-length text)))
          (Err "Declaration range is invalid")
          (Ok (lsp-edit-range-at-offset text start end "")))))))

(define (lsp-insert-after-entry
  [text : (& text str)]
  [entry : (& lvf.LspDeclEntry)]
  [new-text : String])
  (:cold) : LspEditResult
  (let
    [form-end : i64 (lsp-offset-from-entry-end text entry)]
    (if (or (< form-end 0) (> form-end (string.string-length text)))
      (Err "Declaration range is invalid")
      (let
        [before : String (string.substring text 0 form-end)]
        [after : String
          (string.substring
            text
            form-end
            (- (string.string-length text) form-end))]
        (Ok (cat.str-cat before "\n" new-text after))))))

(define (lsp-insert-after-position-with-decls
  [text : (& text str)]
  [decls : lsp_decl_vec.Vec]
  [line : i64]
  [col : i64]
  [new-text : String])
  (:cold) : LspEditResult
  (let
    [idx : i64 (lsp-decl-index-at-position text decls line col)]
    (if (= idx -1)
      (Err "No form found at position")
      (lsp-insert-after-entry text (lvf.lsp-decl-vec-ref decls idx) new-text))))

(define (lsp-insert-after-position-from-params-with-decls
  [text : String]
  [decls : lsp_decl_vec.Vec]
  [params : (& json.Json)]
  [new-text : String])
  (:cold) : LspEditResult
  (match (json.object-get-value-owned-ref params "position")
    [(JsonFound position)
      (let
        [line : i64 (lsp-json-int-field-default position "line" 0)]
        [col : i64 (lsp-json-int-field-default position "character" 0)]
        (lsp-insert-after-position-with-decls text decls line col new-text))]
    [(JsonMissing) (Err "Missing name or position parameter")]))

(define (lsp-insert-after-text-with-decls
  [text : String]
  [params : (& json.Json)]
  [new-text : String]
  [decls : lsp_decl_vec.Vec])
  (:cold) : LspEditResult
  (if (not (lsp-text-is-valid-forms new-text))
    (Err
      (string.concat3-borrowed
        "newText is not valid form(s): "
        (lsp-validate-forms-error new-text)
        ""))
    (match (lsp-json-string-field params "name")
      [(Ok name)
        (if (= (string.string-length name) 0)
          (lsp-insert-after-position-from-params-with-decls
            text
            decls
            params
            new-text)
          (let
            [idx : i64 (lsp-decl-list-find-name (& decls) name)]
            (if (= idx -1)
              (Err "Declaration not found")
              (lsp-insert-after-entry
                text
                (lvf.lsp-decl-vec-ref decls idx)
                new-text))))]
      [(Missing)
        (lsp-insert-after-position-from-params-with-decls
          text
          decls
          params
          new-text)])))

;; tl/delete - Delete the form by name, with position fallback
(define (lsp-handle-tl-delete-at
  [id : json.Json]
  [params : json.Json]
  [docs : lsp_document_vec.Vec])
  (:cold) : LspDocumentHandleResult
  (match (lsp-get-document-decls params (&mut docs))
    [(Found path text _ decls)
      (match (lsp-json-string-field params "name")
        [(Ok name)
          (if (= (string.string-length name) 0)
            (lsp-write-structural-edit-result
              id
              params
              docs
              (lsp-delete-form-at-position-from-params-with-decls
                text
                decls
                params))
            (lsp-write-structural-edit-result
              id
              params
              docs
              (lsp-delete-form-by-name-with-decls text name decls)))]
        [(Missing)
          (lsp-write-structural-edit-result
            id
            params
            docs
            (lsp-delete-form-at-position-from-params-with-decls
              text
              decls
              params))])]
    [(Missing) (lsp-document-request-error id "Document not found" docs)]))

;; tl/insertAfter - Insert a new form after the form at a given position
(define (lsp-handle-tl-insert-after
  [id : json.Json]
  [params : json.Json]
  [docs : lsp_document_vec.Vec])
  (:cold) : LspDocumentHandleResult
  (match (lsp-get-document-decls params (&mut docs))
    [(Found path text _ decls)
      (match (lsp-json-string-field params "newText")
        [(Ok new-text)
          (lsp-write-structural-edit-result
            id
            params
            docs
            (lsp-insert-after-text-with-decls text params new-text decls))]
        [(Missing)
          (lsp-document-request-error id "Missing newText parameter" docs)])]
    [(Missing) (lsp-document-request-error id "Document not found" docs)]))

;; tl/replaceBody - Replace body of a function by name, with position fallback
(define (lsp-handle-tl-replace-body
  [id : json.Json]
  [params : json.Json]
  [docs : lsp_document_vec.Vec])
  (:cold) : LspDocumentHandleResult
  (match (lsp-get-document-decls params (&mut docs))
    [(Found path text _ decls)
      (match (lsp-json-string-field params "newBody")
        [(Ok new-body)
          (if (not (lsp-text-is-valid-forms new-body))
            (lsp-write-replace-body-validation-error id docs new-body)
            (if (lsp-json-has-field? (& params) "path")
              (match (lsp-json-path-field (& params))
                [(Ok path-items)
                  (lsp-write-structural-edit-result
                    id
                    params
                    docs
                    (lsp-replace-body-by-path-with-decls
                      text
                      path-items
                      new-body
                      decls))]
                [(Err message) (lsp-document-request-error id message docs)])
              (let
                [name : String
                  (lsp-structural-move-name-with-decls params text decls)]
                (if (= (string.string-length name) 0)
                  (lsp-write-missing-structural-name-error id params docs)
                  (lsp-write-structural-edit-result
                    id
                    params
                    docs
                    (lsp-replace-body-text-with-decls text name new-body decls))))))]
        [(Missing)
          (lsp-document-request-error id "Missing newBody parameter" docs)])]
    [(Missing) (lsp-document-request-error id "Document not found" docs)]))

;; tl/replacePattern - Replace a pattern in a function by name, with position fallback
(define (lsp-handle-tl-replace-pattern-at
  [id : json.Json]
  [params : json.Json]
  [docs : lsp_document_vec.Vec])
  (:cold) : LspDocumentHandleResult
  (match (lsp-get-document-decls params (&mut docs))
    [(Found path text _ decls)
      (match (lsp-json-string-field params "oldPattern")
        [(Ok old-pattern)
          (match (lsp-json-string-field params "newPattern")
            [(Ok new-pattern)
              (let
                [name : String
                  (lsp-structural-move-name-with-decls params text decls)]
                (if (= (string.string-length name) 0)
                  (lsp-write-missing-structural-name-error id params docs)
                  (lsp-write-structural-edit-result
                    id
                    params
                    docs
                    (lsp-replace-pattern-text-with-decls
                      text
                      name
                      old-pattern
                      new-pattern
                      decls))))]
            [(Missing)
              (lsp-document-request-error
                id
                "Missing newPattern parameter"
                docs)])]
        [(Missing)
          (lsp-document-request-error id "Missing oldPattern parameter" docs)])]
    [(Missing) (lsp-document-request-error id "Document not found" docs)]))

;; tl/read - Read a top-level declaration by name, with position fallback
(define (lsp-handle-tl-read-form-at
  [id : json.Json]
  [params : json.Json]
  [docs : lsp_document_vec.Vec])
  (:cold) : LspDocumentHandleResult
  (match (lsp-get-document-decls params (&mut docs))
    [(Found path text _ decls)
      (match (lsp-json-string-field params "name")
        [(Ok name)
          (if (= (string.string-length name) 0)
            (lsp-write-read-form-result
              id
              (json.clone-json (& params))
              (lsp-read-form-at-position-from-params text params)
              docs)
            (lsp-write-read-form-result
              id
              params
              (lsp-read-form-by-name-with-decls text name decls)
              docs))]
        [(Missing)
          (lsp-write-read-form-result
            id
            (json.clone-json (& params))
            (lsp-read-form-at-position-from-params text params)
            docs)])]
    [(Missing) (lsp-document-request-error id "Document not found" docs)]))

(define (lsp-structural-move-after-destination-text
  [text : String]
  [decls : (& decls lsp_decl_vec.Vec)]
  [name : (& str)]
  [destination : (& str)])
  (:cold) : LspEditResult
  (let
    [found-idx : i64 (lsp-decl-list-find-name decls name)]
    [dest-idx : i64 (lsp-decl-list-find-name decls destination)]
    (cond
      [(= found-idx -1) (Err "Declaration not found")]
      [(= dest-idx -1) (Err "Destination declaration not found")]
      [(= found-idx dest-idx) (Err "Cannot move declaration to itself")]
      [else
        (let
          [found-entry (lvf.lsp-decl-vec-ref decls found-idx)]
          [dest-entry (lvf.lsp-decl-vec-ref decls dest-idx)]
          (Ok (lsp-move-form-after text found-entry dest-entry)))])))

(define (lsp-structural-move-direction-text
  [text : (& text str)]
  [decls : (& decls lsp_decl_vec.Vec)]
  [name : (& str)]
  [direction : String])
  (:cold) : LspEditResult
  (let
    [found-idx : i64 (lsp-decl-list-find-name decls name)]
    [n : i64 (lsp_decl_vec.len decls)]
    [target-idx : i64
      (if (string.eq direction "up")
        (- found-idx 1)
        (if (string.eq direction "down")
          (+ found-idx 1)
          -1))]
    (cond
      [(= found-idx -1) (Err "Declaration not found")]
      [(or (< target-idx 0) (>= target-idx n) (= target-idx -1))
        (Err "Invalid direction or cannot move further")]
      [else
        (let
          [found-first : bool (< found-idx target-idx)]
          [first-entry
            (lvf.lsp-decl-vec-ref
              decls
              (if found-first
                found-idx
                target-idx))]
          [second-entry
            (lvf.lsp-decl-vec-ref
              decls
              (if found-first
                target-idx
                found-idx))]
          [first-start : i64 (lsp-offset-from-entry-start text first-entry)]
          [first-end : i64 (lsp-offset-from-entry-end text first-entry)]
          [second-start : i64 (lsp-offset-from-entry-start text second-entry)]
          [second-end : i64 (lsp-offset-from-entry-end text second-entry)]
          [text-before : String (string.substring text 0 first-start)]
          [second-text : String
            (string.substring text second-start (- second-end second-start))]
          [middle : String
            (string.substring text first-end (- second-start first-end))]
          [first-text : String
            (string.substring text first-start (- first-end first-start))]
          [text-after : String
            (string.substring
              text
              second-end
              (- (string.string-length text) second-end))]
          (Ok
            (cat.str-cat text-before second-text middle first-text text-after)))])))

(define (lsp-structural-move-text-with-decls
  [text : String]
  [params : (& json.Json)]
  [decls : lsp_decl_vec.Vec])
  (:cold) : LspEditResult
  (let
    [name : String (lsp-structural-move-name-with-decls params text decls)]
    (if (= (string.string-length name) 0)
      (Err "Missing name or position parameter")
      (match (lsp-json-string-field params "destination")
        [(Ok destination)
          (lsp-structural-move-after-destination-text
            text
            decls
            name
            destination)]
        [(Missing)
          (match (lsp-json-string-field params "direction")
            [(Ok direction)
              (lsp-structural-move-direction-text text decls name direction)]
            [(Missing) (Err "Missing direction or destination parameter")])]))))

(define (lsp-batch-apply-edit
  [method : String]
  [params : (& json.Json)]
  [text : String])
  (:cold) : LspEditResult
  (let
    [text-copy : String (string.copy (& text))]
    [decls : lsp_decl_vec.Vec (lsp-scan-decls text-copy)]
    (cond
      [(string.eq method "tl/replace")
        (match (lsp-json-string-field params "newText")
          [(Ok new-text)
            (if (lsp-json-has-field? params "path")
              (let
                [path-items (try (lsp-json-path-field params))]
                (lsp-replace-form-by-path-with-decls
                  text
                  path-items
                  new-text
                  decls))
              (match (lsp-json-string-field params "name")
                [(Ok name)
                  (if (= (string.string-length name) 0)
                    (lsp-replace-form-at-position-from-params-with-decls
                      text
                      decls
                      params
                      new-text)
                    (lsp-structural-replace-text-with-decls
                      text
                      name
                      new-text
                      decls))]
                [(Missing)
                  (lsp-replace-form-at-position-from-params-with-decls
                    text
                    decls
                    params
                    new-text)]))]
          [(Missing) (Err "Missing newText parameter")])]
      [(string.eq method "tl/delete")
        (match (lsp-json-string-field params "name")
          [(Ok name)
            (if (= (string.string-length name) 0)
              (lsp-delete-form-at-position-from-params-with-decls
                text
                decls
                params)
              (lsp-delete-form-by-name-with-decls text name decls))]
          [(Missing)
            (lsp-delete-form-at-position-from-params-with-decls
              text
              decls
              params)])]
      [(string.eq method "tl/insertAfter")
        (match (lsp-json-string-field params "newText")
          [(Ok new-text)
            (lsp-insert-after-text-with-decls text params new-text decls)]
          [(Missing) (Err "Missing newText parameter")])]
      [(string.eq method "tl/move")
        (lsp-structural-move-text-with-decls text params decls)]
      [(string.eq method "tl/replaceBody")
        (match (lsp-json-string-field params "newBody")
          [(Ok new-body)
            (if (lsp-json-has-field? params "path")
              (let
                [path-items (try (lsp-json-path-field params))]
                (lsp-replace-body-by-path-with-decls
                  text
                  path-items
                  new-body
                  decls))
              (let
                [name : String
                  (lsp-structural-move-name-with-decls params text decls)]
                (if (= (string.string-length name) 0)
                  (Err "Missing name or position parameter")
                  (lsp-replace-body-text-with-decls text name new-body decls))))]
          [(Missing) (Err "Missing newBody parameter")])]
      [(string.eq method "tl/replacePattern")
        (match (lsp-json-string-field params "oldPattern")
          [(Ok old-pattern)
            (match (lsp-json-string-field params "newPattern")
              [(Ok new-pattern)
                (let
                  [name : String
                    (lsp-structural-move-name-with-decls params text decls)]
                  (if (= (string.string-length name) 0)
                    (Err "Missing name or position parameter")
                    (lsp-replace-pattern-text-with-decls
                      text
                      name
                      old-pattern
                      new-pattern
                      decls)))]
              [(Missing) (Err "Missing newPattern parameter")])]
          [(Missing) (Err "Missing oldPattern parameter")])]
      [else
        (Err
          (string.concat3-borrowed "Unsupported batch operation: " method ""))])))

(define (lsp-batch-operation-result [index : i64])
  (:cold) : json.Json
  (lsp-json-obj "index" (lsp-json-number index) "success" (JsonBool true)))

(define (lsp-batch-position-error?
  [operation : (& json.Json)]
  [message : (& message str)])
  (:cold) : bool
  (if (lsp-json-has-field? operation "position")
    (or
      (string.eq message "No form found at position")
      (string.eq message "Missing name or position parameter"))
    false))

(define (lsp-batch-position-message
  [operation : (& json.Json)]
  [message : String])
  (:cold) : String
  (if (lsp-batch-position-error? operation message)
    (match (json.object-get-value-owned-ref operation "position")
      [(JsonFound position)
        (let
          [line : i64 (lsp-json-int-field-default position "line" 0)]
          [col : i64 (lsp-json-int-field-default position "character" 0)]
          [base : String
            (if (string.eq message "No form found at position")
              "No form found at position"
              "Could not extract function name at position")]
          (lsp-position-error-message base line col))]
      [(JsonMissing) message])
    message))

(define (lsp-batch-position-context
  [operation : json.Json]
  [text : String]
  [message : String])
  (:cold) : json.Json
  (if (lsp-batch-position-error? operation message)
    (match (json.object-get operation "position")
      [(JsonFound position)
        (let
          [line : i64 (lsp-json-int-field-default position "line" 0)]
          [col : i64 (lsp-json-int-field-default position "character" 0)]
          (lsp-position-context-json text line col))]
      [(JsonMissing) JsonNull])
    JsonNull))

(define (lsp-batch-contextual-error-message
  [operation : (& json.Json)]
  [text : (& str)]
  [message : String])
  (:cold) : String
  (cond
    [(and
        (string.eq
          (lsp-json-string-field-default operation "method" "")
          "tl/replaceBody")
        (source_text.starts-with? message "newBody is not a valid form: "))
      (match (lsp-json-string-field operation "newBody")
        [(Ok new-body) (lsp-replace-body-validation-message new-body)]
        [(Missing) message])]
    [(lsp-batch-position-error? operation message)
      (lsp-batch-position-message operation message)]
    [(string.eq message "Declaration not found")
      (lsp-declaration-not-found-message
        (lsp-structural-move-name operation text))]
    [(string.eq message "Destination declaration not found")
      (match (lsp-json-string-field operation "destination")
        [(Ok destination)
          (string.concat3-borrowed
            "Destination declaration '"
            destination
            "' not found")]
        [(Missing) message])]
    [else message]))

(define (lsp-batch-contextual-error-context
  [operation : json.Json]
  [text : String]
  [message : String])
  (:cold) : json.Json
  (if (and
    (string.eq
      (lsp-json-string-field-default (& operation) "method" "")
      "tl/replaceBody")
    (source_text.starts-with? message "newBody is not a valid form: "))
    (match (lsp-json-string-field operation "newBody")
      [(Ok new-body) (lsp-replace-body-validation-data new-body)]
      [(Missing) (lsp-batch-position-context operation text message)])
    (lsp-batch-position-context operation text message)))

(define (lsp-batch-apply-operation
  [operation : json.Json]
  [index : i64]
  [text : String])
  (:cold) : LspBatchOpResult
  (match (lsp-json-string-field operation "method")
    [(Ok method)
      (match (lsp-batch-apply-edit method operation (string.copy (& text)))
        [(Ok next-text)
          (match (lsp-validate-edited-document next-text)
            [(Ok _) (Ok next-text (lsp-batch-operation-result index))]
            [(Err message) (Err message JsonNull)])]
        [(Err message)
          (Err
            (lsp-batch-contextual-error-message
              operation
              text
              (string.copy (& message)))
            (lsp-batch-contextual-error-context operation text message))])]
    [(Missing) (Err "Missing method parameter" JsonNull)]))

(define (lsp-batch-run-operations
  [ops : json.JsonSeq]
  [index : i64]
  [text : String])
  (:cold) : LspBatchRunResult
  (match (json.list-get-index-owned (& ops) 0)
    [(JsonMissing) (Ok text (json.list-empty))]
    [(JsonFound first)
      (match (lsp-batch-apply-operation first index (string.copy (& text)))
        [(Ok next-text result-json)
          (match (lsp-batch-run-operations
            (json.list-rest ops)
            (+ index 1)
            next-text)
            [(Ok final-text tail-results)
              (Ok final-text (lsp-json-list-cons result-json tail-results))]
            [(Err message failed-index partial-text context)
              (Err message failed-index partial-text context)])]
        [(Err message context) (Err message index text context)])]))

(define (lsp-batch-success-json [text : String] [results : json.JsonSeq])
  (:cold) : json.Json
  (lsp-json-obj
    "success"
    (JsonBool true)
    "text"
    (JsonString (string.copy (& text)))
    "results"
    (lsp-json-array results)
    "positionMap"
    (lsp-position-map-for-text text)))

(define (lsp-batch-failure-json
  [message : String]
  [failed-index : i64]
  [partial-text : String]
  [context : json.Json])
  (:cold) : json.Json
  (match (json.clone-json (& context))
    [(JsonNull)
      (lsp-json-obj
        "success"
        (JsonBool false)
        "error"
        (JsonString message)
        "failedIndex"
        (lsp-json-number failed-index)
        "partialText"
        (JsonString partial-text))]
    [_
      (lsp-json-obj
        "success"
        (JsonBool false)
        "error"
        (JsonString message)
        "failedIndex"
        (lsp-json-number failed-index)
        "partialText"
        (JsonString partial-text)
        "context"
        context)]))

(define (lsp-batch-save-success-or-failure
  [id : json.Json]
  [docs : lsp_document_vec.Vec]
  [uri : String]
  [path : String]
  [diagnostic-uris : lvf.LspDiagnosticUris]
  [edited-text : String]
  [formatted : String]
  [results : json.JsonSeq])
  (:cold) : LspDocumentHandleResult
  (match (lsp-validate-edited-document formatted)
    [(Ok _)
      (match (lsp-tl-save-doc! (&mut docs) uri path diagnostic-uris formatted)
        [(Ok _)
          (lsp-write-response id (lsp-batch-success-json formatted results))
          (Continue docs)]
        [(Err message) (lsp-document-request-error id message docs)])]
    [(Err message)
      (lsp-write-response
        id
        (lsp-batch-failure-json message -1 edited-text JsonNull))
      (Continue docs)]))

(define (lsp-handle-tl-batch
  [id : json.Json]
  [params : json.Json]
  [docs : lsp_document_vec.Vec])
  (:cold) : LspDocumentHandleResult
  (match (lsp-tl-request-uri params)
    [(Ok uri)
      (match (lsp-documents-lookup-resynced (&mut docs) uri)
        [(Found path text diagnostic-uris)
          (match (json.object-get params "operations")
            [(JsonFound operations)
              (match operations
                [(JsonArray items)
                  (match (lsp-batch-run-operations (deref items) 0 text)
                    [(Ok edited-text results)
                      (let
                        [formatted : String
                          (lsp-format-edit-text (string.copy (& edited-text)))]
                        (lsp-batch-save-success-or-failure
                          id
                          docs
                          uri
                          path
                          diagnostic-uris
                          edited-text
                          formatted
                          results))]
                    [(Err message failed-index partial-text context)
                      (lsp-write-response
                        id
                        (lsp-batch-failure-json
                          message
                          failed-index
                          partial-text
                          context))
                      (Continue docs)])]
                [_
                  (lsp-document-request-error
                    id
                    "operations must be an array"
                    docs)])]
            [(JsonMissing)
              (lsp-document-request-error
                id
                "Missing operations parameter"
                docs)])]
        [(Missing) (lsp-document-request-error id "Document not found" docs)])]
    [(Missing)
      (lsp-document-request-error
        id
        "Missing uri in textDocument parameter"
        docs)]))