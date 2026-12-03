;; lsp_vector_families.tl - vector-backed LSP state collections.
(import stdlib.iterator)
(import stdlib.string)
(import stdlib.vector)
(import compiler_semantic_index)
(import cli_option_core)

(defstruct LspDeclEntry
  (kind String)
  (name String)
  (name-line i64)
  (name-col i64)
  (name-len i64)
  (form-start-line i64)
  (form-start-col i64)
  (form-end-line i64)
  (form-end-col i64)
  (symbol-kind i64)
  (restricted-constructor? bool))

(import (vector.vector LspDeclEntry core) as lsp_decl_vec)

(define (lsp-decl-vec-get
  [decls : (& decls lsp_decl_vec.Vec)]
  [index : i64]
  [fallback : LspDeclEntry])
  (:cold) : LspDeclEntry
  (if (and (>= index 0) (< index (lsp_decl_vec.len decls)))
    (let
      [view : (& decls (Slice LspDeclEntry)) (lsp_decl_vec.view decls)]
      [entry : (& decls LspDeclEntry) (& (array-ref view index))]
      (LspDeclEntry
        (string.copy (& entry.kind))
        (string.copy (& entry.name))
        entry.name-line
        entry.name-col
        entry.name-len
        entry.form-start-line
        entry.form-start-col
        entry.form-end-line
        entry.form-end-col
        entry.symbol-kind
        entry.restricted-constructor?))
    fallback))

(defenum LspCheckCache
  (LspCheckCacheInvalid)
  (LspCheckCacheOk)
  (LspCheckCacheErr String))

;; Ordered URI set used by diagnostic publication. `len` is a persistent
;; snapshot boundary: later appends may share spare slots, while growth copies
;; into a larger buffer and leaves older snapshots intact.
(defstruct LspDiagnosticUris
  (slots (__tl_dyn-array String))
  (len i64))

(defstruct LspSemanticSnapshot
  (index compiler_semantic_index.CompilerSemanticSourceIndex)
  (version i64)
  (source-path String)
  (source-text String)
  (present bool))

(defstruct LspDocument
  (uri String)
  (path String)
  (text String)
  ;; LSP's client-owned document version. A negative value means that the
  ;; source did not arrive from a versioned open/change notification and must
  ;; not be the target of a versioned WorkspaceEdit.
  (version i64)
  (diagnostic-uris LspDiagnosticUris)
  (decls lsp_decl_vec.Vec)
  (decls-valid bool)
  (outline String)
  (check-cache LspCheckCache)
  (semantic LspSemanticSnapshot))

(import (vector.vector LspDocument core) as lsp_document_vec)

;; Normalized client workspace identity. `uri` is the canonical file URI
;; derived from the normalized absolute `path`; client order is preserved.
(defstruct LspWorkspaceRoot
  (uri String)
  (path String))

;; One current source snapshot. Disk text is intentionally not retained:
;; providers query immutable declaration summaries, while open buffers keep
;; their authoritative text in `LspDocument`.
(defstruct LspWorkspaceSource
  (root-uri String)
  (root-path String)
  (uri String)
  (path String)
  (module String)
  (explicit-module bool)
  (overlay bool)
  (decls lsp_decl_vec.Vec))

;; Hand-grown dense collections avoid two generated vector-family
;; instantiations in the self-host compiler. The state snapshot owns their
;; backing arrays and replaces the whole arena on mutations.
(defstruct LspWorkspaceRoots
  (slots (__tl_dyn-array LspWorkspaceRoot))
  (len i64))

(defstruct LspWorkspaceSources
  (slots (__tl_dyn-array LspWorkspaceSource))
  (len i64))

(defstruct LspWorkspaceIndex
  (roots LspWorkspaceRoots)
  (sources LspWorkspaceSources)
  (options cli_option_core.CliCompileOptions))

;; One independently owned compiler snapshot for an unopened workspace entry.
;; The row itself lives in the server-state arena, while `index` owns a separate
;; arena that is moved across state snapshots and released on invalidation.
;; An ordinary empty index is a fingerprinted current negative result, avoiding
;; repeated checks of the same invalid source on warm queries.
(defstruct LspWorkspaceSemanticCacheEntry
  (uri String)
  (path String)
  (source-fingerprint i64)
  (source-len i64)
  ;; `owner-arena > 0` is a retained current index; the ordinary empty index
  ;; represents a fingerprinted current negative result.
  (index compiler_semantic_index.CompilerSemanticSourceIndex))

;; Cache size is bounded by the current unopened `sources` rows: there is at
;; most one entry per URI, including negative entries. `context-key` exactly
;; frames every workspace root, stdlib root, target, and user cfg input that can
;; affect a check; a context change releases the whole cache before reuse.
(defstruct LspWorkspaceSemanticCache
  (context-key String)
  (slots (__tl_dyn-array LspWorkspaceSemanticCacheEntry))
  (len i64)
  (source-checks i64))

;; Provider-neutral immutable occurrence fact. The query supplies the canonical
;; identity shared by every result; copied location, role, and edit-policy data
;; remain valid after invalidation without retaining snapshot-local references.
(defstruct LspWorkspaceSemanticFact
  (uri String)
  (open bool)
  (version i64)
  (role compiler_semantic_index.CompilerSemanticRecordRole)
  ;; The semantic display name and kind let refactoring consumers recover the
  ;; exact source spelling of aliases and qualified final components without
  ;; retaining a compiler-session record.
  (display-name String)
  (kind compiler_semantic_index.CompilerSemanticSymbolKind)
  (span compiler_semantic_index.CompilerSemanticSpan)
  (editable bool))

;; Immutable flattened declaration returned by the workspace query boundary.
;; Callers receive a value row, never either mutable index collection.
(defstruct LspWorkspaceDeclRow
  (root-uri String)
  (root-path String)
  (uri String)
  (path String)
  (module String)
  (explicit-module bool)
  (overlay bool)
  (decl LspDeclEntry))

(defenum LspWorkspaceDeclLookup
  (Found LspWorkspaceDeclRow)
  (Missing))

(defenum LspWorkspaceRootLookup
  (Found LspWorkspaceRoot)
  (Missing))

;; Every long-lived LSP collection is owned by `owner-arena`. Mutating
;; protocol events create a fresh snapshot, swap this aggregate, and destroy
;; the previous arena so retained memory depends on live state, not history.
(defstruct LspServerState
  (owner-arena i64)
  (documents lsp_document_vec.Vec)
  (workspace LspWorkspaceIndex)
  (semantic-cache LspWorkspaceSemanticCache))

;; One candidate `textDocument/foldingRange` result. Positions stay 1-based
;; internally like every other LSP scanner here; `kind` is 0 for an unlabelled
;; region and 1 for a comment block. `parent` links an open form to the form
;; that encloses it while the scan is inside it, so the scanner needs no
;; separate delimiter stack. `emit` stays false until the range is known to be
;; multiline, which also drops never-closed forms in malformed buffers.
(defstruct LspFoldRange
  (start-line i64)
  (start-char i64)
  (end-line i64)
  (end-char i64)
  (kind i64)
  (parent i64)
  (emit bool))

;; Deliberately a hand-grown `(__tl_dyn-array LspFoldRange)` rather than a
;; generated `(vector.vector LspFoldRange core)`: every family instantiation
;; adds its own self-compile cost (#5646). This is the same
;; growth shape `TlciNativeMacroCaptures` uses in the tlci producer. Revert to
;; the generated vector once #5646 makes instantiation cheap.
(defstruct LspFoldRanges
  (slots (__tl_dyn-array LspFoldRange))
  (len i64))

;; One open delimiter in the signature-help lexical scan. `kind` is 0 for a
;; parenthesized form and 1 for a bracket group. Parenthesized frames progress
;; from an unknown head (`head-state` 0), to an ordinary token head (1), or a
;; non-call head (2). The datum fields track exactly one direct argument while
;; prefixes and nested groups are still incomplete. Completion context shares
;; this stack: `literal` suppresses code candidates inside quoted data,
;; `type-context` marks a nested type datum, and `expect-type` marks the next
;; direct datum after `:`.
(defstruct LspCallFrame
  (kind i64)
  (form-start i64)
  (head-start i64)
  (head-end i64)
  (head-state i64)
  (argument-index i64)
  (datum-active bool)
  (datum-complete bool)
  (literal bool)
  (type-context bool)
  (expect-type bool))

;; Kept hand-grown for the same code-size reason as `LspFoldRanges`. Popped
;; slots are reused, so storage is proportional to maximum source nesting.
(defstruct LspCallFrames
  (slots (__tl_dyn-array LspCallFrame))
  (len i64))

(define (lsp-call-frames-new)
  (:cold) : LspCallFrames
  (LspCallFrames (__tl_make-array LspCallFrame 0) 0))

(define (lsp-call-frames-len [frames : (& frames LspCallFrames)])
  (:cold) : i64
  frames.len)

(define (lsp-call-frames-get
  [frames : (& frames LspCallFrames)]
  [index : i64]
  [fallback : LspCallFrame])
  (:cold) : LspCallFrame
  (if (and (>= index 0) (< index frames.len))
    (array-ref frames.slots index)
    fallback))

(define (lsp-call-frames-set!
  [frames : (&mut frames LspCallFrames)]
  [index : i64]
  [value : LspCallFrame])
  (:cold) : unit
  (if (and (>= index 0) (< index frames.len))
    (set! (array-ref frames.slots index) value)
    unit))

(define (lsp-call-frames-copy-range!
  [dst : (&mut dst (__tl_dyn-array LspCallFrame))]
  [src : (& src (__tl_dyn-array LspCallFrame))]
  [count : i64])
  (:cold) : unit
  (for [i (iterator.range 0 count)]
    (set! (array-ref dst i) (array-ref src i))))

(define (lsp-call-frames-grow! [frames : (&mut frames LspCallFrames)])
  (:cold) : unit
  (let
    [old-cap : i64 (array-length frames.slots)]
    [new-cap : i64
      (if (< old-cap 4)
        4
        (* old-cap 2))]
    [bigger : (__tl_dyn-array LspCallFrame)
      (__tl_make-array LspCallFrame new-cap)]
    (lsp-call-frames-copy-range! (&mut bigger) (& frames.slots) frames.len)
    (set! frames.slots bigger)))

(define (lsp-call-frames-push!
  [frames : (&mut frames LspCallFrames)]
  [value : LspCallFrame])
  (:cold) : unit
  (if (>= frames.len (array-length frames.slots))
    (lsp-call-frames-grow! frames)
    unit)
  (set! (array-ref frames.slots frames.len) value)
  (+= frames.len 1))

(define (lsp-call-frames-pop! [frames : (&mut frames LspCallFrames)])
  (:cold) : unit
  (if (> frames.len 0)
    (-= frames.len 1)
    unit))

(define (lsp-call-frames-clear! [frames : (&mut frames LspCallFrames)])
  (:cold) : unit
  (set! frames.len 0))

(define (lsp-fold-ranges-new)
  (:cold) : LspFoldRanges
  (LspFoldRanges (__tl_make-array LspFoldRange 0) 0))

(define (lsp-fold-ranges-len [folds : (& folds LspFoldRanges)])
  (:cold) : i64
  folds.len)

(define (lsp-fold-ranges-get
  [folds : (& folds LspFoldRanges)]
  [index : i64]
  [fallback : LspFoldRange])
  (:cold) : LspFoldRange
  (if (and (>= index 0) (< index folds.len))
    (array-ref folds.slots index)
    fallback))

(define (lsp-fold-ranges-set!
  [folds : (&mut folds LspFoldRanges)]
  [index : i64]
  [value : LspFoldRange])
  (:cold) : unit
  (if (and (>= index 0) (< index folds.len))
    (set! (array-ref folds.slots index) value)
    unit))

(define (lsp-fold-ranges-copy-range!
  [dst : (&mut dst (__tl_dyn-array LspFoldRange))]
  [src : (& src (__tl_dyn-array LspFoldRange))]
  [index : i64]
  [count : i64])
  (:cold) : unit
  (unless
    (>= index count)
    (set! (array-ref dst index) (array-ref src index))
    (lsp-fold-ranges-copy-range! dst src (+ index 1) count)))

(define (lsp-fold-ranges-grow! [folds : (&mut folds LspFoldRanges)])
  (:cold) : unit
  (let
    [old-cap : i64 (array-length folds.slots)]
    [new-cap : i64
      (if (< old-cap 4)
        4
        (* old-cap 2))]
    [bigger : (__tl_dyn-array LspFoldRange)
      (__tl_make-array LspFoldRange new-cap)]
    (lsp-fold-ranges-copy-range! (&mut bigger) (& folds.slots) 0 folds.len)
    (set! folds.slots bigger)))

(define (lsp-fold-ranges-push!
  [folds : (&mut folds LspFoldRanges)]
  [value : LspFoldRange])
  (:cold) : unit
  (if (>= folds.len (array-length folds.slots))
    (lsp-fold-ranges-grow! folds)
    unit)
  (set! (array-ref folds.slots folds.len) value)
  (+= folds.len 1))

(define (lsp-documents-drop-last! [docs : (&mut docs lsp_document_vec.Vec)])
  (:cold) : unit
  (if (> docs.len 0)
    (-= docs.len 1)
    unit))