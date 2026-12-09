;; package_lock_core.tl - Deterministic typelisp.lock parser/emitter/transaction.
;;
;; This module models the lockfile data needed after remote package pins are
;; resolved. It parses and emits `typelisp.lock` S-expressions and owns the
;; shared atomic, conflict-aware filesystem commit boundary. Build-time
;; fetch/replay behavior remains owned by the package build pipeline.
(import stdlib.iterator)
(import cli_event_core as events)
(import compiler_owned_view as owned_view)
(import stdlib.byte_buf)
(import stdlib.crypto_sha256 as sha256)
(import package_lock_controls_core as lock_controls)
(import stdlib.fs)
(import stdlib.str_cat_runtime as str_cat)
(import stdlib.io)
(import stdlib.string)
(import stdlib.time)
(import stdlib.vector)
(import compiler_intern as ci)
(import read as reader)
(import package_cache_core)
(import package_dep_core)

(defstruct PackageLockEntry
  (alias String)
  (url String)
  (pin-kind package_cache_core.PackageCachePinKind)
  (pin-value String)
  (activation package_dep_core.PackageDepActivation)
  (commit String))

(import (vector.vector PackageLockEntry core) as package_lock_entry_vec)

(defstruct PackageLockFile
  (version String)
  (entries package_lock_entry_vec.Vec))

(defstruct PackageLockPin
  (kind package_cache_core.PackageCachePinKind)
  (value String))

(define (package-lock-symbol-text [name-id : ci.InternSyntaxId])
  (:cold) : String
  (reader.symbol-text-for-syntax-id name-id))

(defenum PackageLockMaybeEntry
  (No)
  (Some PackageLockEntry))

(defenum ResultPackageLockString
  (:must-use)
  (Ok String)
  (Err String))

(defenum ResultPackageLockPinKind
  (:must-use)
  (Ok package_cache_core.PackageCachePinKind)
  (Err String))

(defenum ResultPackageLockPin
  (:must-use)
  (Ok PackageLockPin)
  (Err String))

(defenum ResultPackageLockEntry
  (:must-use)
  (Ok PackageLockEntry)
  (Err String))

(defenum ResultPackageLockEntryList
  (:must-use)
  (Ok package_lock_entry_vec.Vec)
  (Err String))

(defenum ResultPackageLockFile
  (:must-use)
  (Ok PackageLockFile)
  (Err String))

(defstruct PackageLockSnapshot
  (path String)
  (source String)
  (existed bool))

(defenum ResultPackageLockSnapshot
  (:must-use)
  (Ok PackageLockSnapshot)
  (Err String))

(defenum PackageLockCommitOutcome
  (Unchanged String)
  (Reused String)
  (Replaced String))

(defenum ResultPackageLockCommit
  (:must-use)
  (Ok PackageLockCommitOutcome)
  (Err String))

(define package-lock-version : String
  "v2")

(define (package-lock-version-shared-view)
  (:cold) : String
  (unsafe
    (ptr-read (ptr-addr-of package-lock-version))))

(define (package-lock-char-code-at [text : (& text str)] [idx : i64])
  (:cold) : i64
  (cast (string.string-ref text idx) : i64))

(define (package-lock-string-less?
  [left : (& left str)]
  [right : (& right str)])
  (:cold) : bool
  (let
    [left-len : i64 (string.string-length left)]
    [right-len : i64 (string.string-length right)]
    [limit : i64
      (if (< left-len right-len)
        left-len
        right-len)]
    [idx : i64 0]
    [done : bool false]
    [less : bool false]
    (while (and (not done) (< idx limit))
      (let
        [lc : i64 (package-lock-char-code-at left idx)]
        [rc : i64 (package-lock-char-code-at right idx)]
        (if (= lc rc)
          (+= idx 1)
          (begin
            (set! less (< lc rc))
            (set! done true)))))
    (if done
      less
      (< left-len right-len))))

(define (package-lock-alias-char? [c : char])
  (:cold) : bool
  (let
    [code : i64 (cast c : i64)]
    (or
      (and (>= code 48) (<= code 57))
      (and (>= code 65) (<= code 90))
      (and (>= code 97) (<= code 122))
      (= code 45)
      (= code 95))))

(define (package-lock-alias-token-valid? [value : (& value str)])
  (:cold) : bool
  (let
    [n : i64 (string.string-length value)]
    [i : i64 0]
    [ok : bool (> n 0)]
    (while ok
      (if (< i n)
        (if (package-lock-alias-char? (string.string-ref value i))
          (+= i 1)
          (set! ok false))
        (set! ok false)))
    (= i n)))

(define (package-lock-entry-list-fallback)
  (:cold) : PackageLockEntry
  (PackageLockEntry
    ""
    ""
    (Rev)
    ""
    (package_dep_core.package-dep-activation-default)
    ""))

(define (package-lock-pin-kind-copy
  [kind : (& kind package_cache_core.PackageCachePinKind)])
  (:cold) : package_cache_core.PackageCachePinKind
  (match kind
    [(package_cache_core.Rev) (package_cache_core.Rev)]
    [(package_cache_core.Tag) (package_cache_core.Tag)]
    [(package_cache_core.Branch) (package_cache_core.Branch)]))

(define (package-lock-entry-copy [entry : (& entry PackageLockEntry)])
  (:cold) : PackageLockEntry
  (PackageLockEntry
    (string.copy (& entry.alias))
    (string.copy (& entry.url))
    (package-lock-pin-kind-copy (& entry.pin-kind))
    (string.copy (& entry.pin-value))
    (package_dep_core.clone-package-dep-activation (& entry.activation))
    (string.copy (& entry.commit))))

(define (package-lock-entry-list-lookup-from
  [entries : (& entries package_lock_entry_vec.Vec)]
  [alias : (& alias str)])
  (:cold) : PackageLockMaybeEntry
  (let
    [view : (& entries (Slice PackageLockEntry))
      (package_lock_entry_vec.view entries)]
    (for [index (iterator.range 0 (array-length view))]
      (let
        [entry : (& entries PackageLockEntry) (& (array-ref view index))]
        (when
          (string.eq (& entry.alias) alias)
          (return (Some (package-lock-entry-copy entry)))))))
  (No))

(define (package-lock-entry-list-lookup
  [entries : (& entries package_lock_entry_vec.Vec)]
  [alias : (& alias str)])
  (:cold) : PackageLockMaybeEntry
  (package-lock-entry-list-lookup-from entries alias))

(define (package-lock-entry-list-insert-position
  [entries : (& entries package_lock_entry_vec.Vec)]
  [alias : (& alias str)]
  [index : i64])
  (:cold) : i64
  (if (>= index (package_lock_entry_vec.len entries))
    index
    (let
      [view : (& entries (Slice PackageLockEntry))
        (package_lock_entry_vec.view entries)]
      [head : (& entries PackageLockEntry) (& (array-ref view index))]
      (if (string.eq (& head.alias) alias)
        -1
        (if (package-lock-string-less? alias (& head.alias))
          index
          (package-lock-entry-list-insert-position entries alias (+ index 1)))))))

(define (package-lock-entry-list-insert-at!
  [entries : (&mut entries package_lock_entry_vec.Vec)]
  [entry : (& PackageLockEntry)]
  [index : i64])
  (:cold) : unit
  (package_lock_entry_vec.push-ref! entries (package-lock-entry-list-fallback))
  (let
    [write : i64 (- (package_lock_entry_vec.len entries) 1)]
    (while (> write index)
      (let
        [previous : PackageLockEntry
          (package-lock-entry-copy (& (array-ref entries.slots (- write 1))))]
        (package_lock_entry_vec.set-ref! entries write previous)
        (-= write 1)))
    (package_lock_entry_vec.set-ref!
      entries
      index
      (package-lock-entry-copy entry))))

(define (package-lock-entry-list-insert
  [entries : package_lock_entry_vec.Vec]
  [entry : PackageLockEntry])
  (:cold) : ResultPackageLockEntryList
  (let
    [next : package_lock_entry_vec.Vec entries]
    [index : i64
      (package-lock-entry-list-insert-position (& next) entry.alias 0)]
    (if (< index 0)
      (Err
        (str_cat.str-cat
          "package-lock: duplicate dependency alias `"
          entry.alias
          "`"))
      (begin
        (package-lock-entry-list-insert-at! (&mut next) (& entry) index)
        (Ok next)))))

(define (package-lock-field-string-value
  [ftail : (& program (Slice reader.SpannedSexpr))]
  [fname : String])
  (:cold) : ResultPackageLockString
  (match ftail
    [(slice (Str val-id _)) (Ok (ci.intern-id-str val-id))]
    [(slice (Str _ _) & _)
      (Err
        (str_cat.str-cat
          "package-lock: field `"
          fname
          "` takes a single string value"))]
    [_
      (Err
        (str_cat.str-cat
          "package-lock: field `"
          fname
          "` must have a string value"))]))

(define (package-lock-parse-pin-kind [value : String])
  (:cold) : ResultPackageLockPinKind
  (cond
    [(string.eq value "rev") (Ok (Rev))]
    [(string.eq value "tag") (Ok (Tag))]
    [(string.eq value "branch") (Ok (Branch))]
    [else (Err "package-lock: pin kind must be `rev`, `tag`, or `branch`")]))

(define (package-lock-pin-shape-error)
  (:cold) : ResultPackageLockPin
  (Err "package-lock: pin must be `(rev|tag|branch \"value\")`"))

(define (package-lock-pin-form [form : reader.SpannedSexpr])
  (:cold) : ResultPackageLockPin
  (match (reader.sexpr-view form)
    [(List (slice (Sym kind-name _) (Str pin-value-id _)))
      (let
        [pin-value : String (ci.intern-id-str pin-value-id)]
        (if (string.eq pin-value "")
          (Err "package-lock: pin value must not be empty")
          (let
            [pin-kind
              (try
                (package-lock-parse-pin-kind
                  (package-lock-symbol-text kind-name)))]
            (Ok (PackageLockPin pin-kind pin-value)))))]
    [_ (package-lock-pin-shape-error)]))

(define (package-lock-field-pin-value
  [ftail : (& program (Slice reader.SpannedSexpr))])
  (:cold) : ResultPackageLockPin
  (match ftail
    [(slice pin-form) (package-lock-pin-form pin-form)]
    [_ (Err "package-lock: field `pin` takes one value")]))

;; Fields read so far from one `(dependency ...)` row. Empty strings mark
;; absent fields only where the value itself may not be empty.
(defstruct PackageLockEntryDraft
  (alias String)
  (has-alias bool)
  (url String)
  (has-url bool)
  (pin PackageLockPin)
  (has-pin bool)
  (context String)
  (targets String)
  (commit String)
  (has-commit bool))

(define (package-lock-entry-draft-empty)
  (:cold) : PackageLockEntryDraft
  (PackageLockEntryDraft
    ""
    false
    ""
    false
    (PackageLockPin (Rev) "")
    false
    ""
    ""
    ""
    false))

(define (package-lock-field-symbol-value
  [ftail : (& program (Slice reader.SpannedSexpr))]
  [fname : (& str)])
  (:cold) : ResultPackageLockString
  (match ftail
    [(slice (Sym value-id _)) (Ok (package-lock-symbol-text value-id))]
    [_
      (Err
        (str_cat.str-cat
          "package-lock: field `"
          (string.copy fname)
          "` takes a single symbol value"))]))

(define (package-lock-entry-finish [draft : PackageLockEntryDraft])
  (:cold) : ResultPackageLockEntry
  (cond
    [(not draft.has-alias)
      (Err "package-lock: dependency missing required field `alias`")]
    [(not draft.has-url)
      (Err "package-lock: dependency missing required field `url`")]
    [(not draft.has-pin)
      (Err "package-lock: dependency missing required field `pin`")]
    [(string.eq (& draft.context) "")
      (Err "package-lock: dependency missing required field `context`")]
    [(string.eq (& draft.targets) "")
      (Err "package-lock: dependency missing required field `targets`")]
    [(not draft.has-commit)
      (Err "package-lock: dependency missing required field `commit`")]
    [(string.eq (& draft.alias) "")
      (Err "package-lock: dependency alias must not be empty")]
    [(not (package-lock-alias-token-valid? (& draft.alias)))
      (Err
        "package-lock: dependency alias may only contain ASCII letters, digits, '-' and '_'")]
    [(string.eq (& draft.url) "")
      (Err "package-lock: dependency url must not be empty")]
    [(not (package_cache_core.package-cache-canonical-commit? (& draft.commit)))
      (Err
        (str_cat.str-cat
          "package-lock: dependency `"
          draft.alias
          "` commit must be a full lowercase hexadecimal object ID (40 or 64 digits)"))]
    [else
      (match (package_dep_core.package-dep-activation-from-names
        (& draft.context)
        (& draft.targets))
        [(Err message) (Err (str_cat.str-cat "package-lock: " message))]
        [(Ok activation)
          (Ok
            (PackageLockEntry
              draft.alias
              draft.url
              draft.pin.kind
              draft.pin.value
              activation
              draft.commit))])]))

(define (package-lock-duplicate-field [fname : (& str)])
  (:cold) : ResultPackageLockEntry
  (Err
    (str_cat.str-cat
      "package-lock: duplicate dependency field `"
      (string.copy fname)
      "`")))

(define (package-lock-entry-fields
  [fields : (& program (Slice reader.SpannedSexpr))]
  [draft : PackageLockEntryDraft])
  (:cold) : ResultPackageLockEntry
  (match fields
    [(slice) (package-lock-entry-finish draft)]
    [(slice field & rest)
      (match (reader.sexpr-view field)
        [(List (slice (Sym fname-id _) & ftail))
          (let
            [fname : String (package-lock-symbol-text fname-id)]
            [next : PackageLockEntryDraft draft]
            (cond
              [(string.eq (& fname) "alias")
                (when
                  next.has-alias
                  (return (package-lock-duplicate-field (& fname))))
                (set!
                  next.alias
                  (try
                    (package-lock-field-string-value
                      ftail
                      (string.copy (& fname)))))
                (set! next.has-alias true)]
              [(string.eq (& fname) "url")
                (when
                  next.has-url
                  (return (package-lock-duplicate-field (& fname))))
                (set!
                  next.url
                  (try
                    (package-lock-field-string-value
                      ftail
                      (string.copy (& fname)))))
                (set! next.has-url true)]
              [(string.eq (& fname) "pin")
                (when
                  next.has-pin
                  (return (package-lock-duplicate-field (& fname))))
                (set! next.pin (try (package-lock-field-pin-value ftail)))
                (set! next.has-pin true)]
              [(string.eq (& fname) "context")
                (unless
                  (string.eq (& next.context) "")
                  (return (package-lock-duplicate-field (& fname))))
                (set!
                  next.context
                  (try (package-lock-field-symbol-value ftail (& fname))))]
              [(string.eq (& fname) "targets")
                (unless
                  (string.eq (& next.targets) "")
                  (return (package-lock-duplicate-field (& fname))))
                (set!
                  next.targets
                  (try (package-lock-field-symbol-value ftail (& fname))))]
              [(string.eq (& fname) "commit")
                (when
                  next.has-commit
                  (return (package-lock-duplicate-field (& fname))))
                (set!
                  next.commit
                  (try
                    (package-lock-field-string-value
                      ftail
                      (string.copy (& fname)))))
                (set! next.has-commit true)]
              [else
                (return
                  (Err
                    (str_cat.str-cat
                      "package-lock: unknown dependency field `"
                      fname
                      "`")))])
            (package-lock-entry-fields rest next))]
        [(List (slice _ & _))
          (Err "package-lock: dependency fields must start with a field name")]
        [_ (Err "package-lock: dependency fields must be lists")])]))

(define (package-lock-entry-from-form [form : reader.SpannedSexpr])
  (:cold) : ResultPackageLockEntry
  (match (reader.sexpr-view form)
    [(List items) (package-lock-entry-from-form-items items)]
    [_ (Err "package-lock: dependency entries must be lists")]))

(define (package-lock-entry-from-form-items
  [form : (& program (Slice reader.SpannedSexpr))])
  (:cold) : ResultPackageLockEntry
  (match form
    [(slice head & rest)
      (match (reader.sexpr-view head)
        [(Sym name)
          (if (string.eq (package-lock-symbol-text name) "dependency")
            (package-lock-entry-fields rest (package-lock-entry-draft-empty))
            (Err
              "package-lock: dependency entries must start with `dependency`"))]
        [_
          (Err "package-lock: dependency entries must start with `dependency`")])]
    [_ (Err "package-lock: dependency entries must be lists")]))

(define (package-lock-dependencies-entries
  [entries : (& program (Slice reader.SpannedSexpr))]
  [acc : package_lock_entry_vec.Vec])
  (:cold) : ResultPackageLockEntryList
  (match entries
    [(slice) (Ok acc)]
    [(slice entry & rest)
      (let
        [parsed (try (package-lock-entry-from-form entry))]
        [next (try (package-lock-entry-list-insert acc parsed))]
        (package-lock-dependencies-entries rest next))]))

(define (package-lock-fields
  [fields : (& program (Slice reader.SpannedSexpr))]
  [version : String]
  [has-version : bool]
  [entries : package_lock_entry_vec.Vec]
  [has-deps : bool])
  (:cold) : ResultPackageLockFile
  (match fields
    [(slice)
      (cond
        [(not has-version)
          (Err "package-lock: missing required field `version`")]
        [(not (string.eq version package-lock-version))
          (Err
            (str_cat.str-cat
              "package-lock: unsupported version `"
              version
              "`; run with --update-lock to regenerate typelisp.lock"))]
        [(not has-deps)
          (Err "package-lock: missing required field `dependencies`")]
        [else (Ok (PackageLockFile version entries))])]
    [(slice field & rest)
      (match (reader.sexpr-view field)
        [(List (slice (Sym fname _) & ftail))
          (if (string.eq (package-lock-symbol-text fname) "version")
            (if has-version
              (Err "package-lock: duplicate field `version`")
              (let
                [value
                  (try
                    (package-lock-field-string-value
                      ftail
                      (package-lock-symbol-text fname)))]
                (package-lock-fields rest value true entries has-deps)))
            (if (string.eq (package-lock-symbol-text fname) "dependencies")
              (if has-deps
                (Err "package-lock: duplicate field `dependencies`")
                (let
                  [parsed
                    (try
                      (package-lock-dependencies-entries
                        ftail
                        (package_lock_entry_vec.new)))]
                  (package-lock-fields rest version has-version parsed true)))
              (Err
                (str_cat.str-cat
                  "package-lock: unknown field `"
                  (package-lock-symbol-text fname)
                  "`"))))]
        [(List (slice _ & _))
          (Err "package-lock: fields must start with a field name")]
        [_ (Err "package-lock: fields must be lists")])]))

(define (package-lock-from-form [form : reader.SpannedSexpr])
  (:cold) : ResultPackageLockFile
  (match (reader.sexpr-view form)
    [(List items) (package-lock-from-form-items items)]
    [_ (Err "package-lock: lockfile must be a `(typelisp-lock ...)` form")]))

(define (package-lock-from-form-items
  [form : (& program (Slice reader.SpannedSexpr))])
  (:cold) : ResultPackageLockFile
  (match form
    [(slice head & rest)
      (match (reader.sexpr-view head)
        [(Sym name)
          (if (string.eq (package-lock-symbol-text name) "typelisp-lock")
            (package-lock-fields
              rest
              ""
              false
              (package_lock_entry_vec.new)
              false)
            (Err
              (str_cat.str-cat
                "expected `typelisp-lock` form, got `"
                (package-lock-symbol-text name)
                "`")))]
        [_ (Err "package-lock: lockfile must start with `typelisp-lock`")])]
    [_ (Err "package-lock: lockfile must be a `(typelisp-lock ...)` form")]))

(define (package-lock-parse [source : (& str)])
  (:cold) : ResultPackageLockFile
  (let
    [mark : i64 (reader.sp-node-pool-len)]
    [result : ResultPackageLockFile
      (match (reader.data-result source)
        [(Err message) (Err (str_cat.str-cat "package-lock: " message))]
        [(Ok form) (package-lock-from-form form)])]
    (reader.sp-node-pool-truncate! mark)
    result))

;: The commit a `git ls-remote` listing reports for exactly `ref`. Patterns
;: match ref-name tails, so only exact names count. The peeled `<ref>^{}`
;: line of an annotated tag wins over the tag object's own line.
(define (package-lock-ls-remote-commit [output : (& str)] [ref : (& str)])
  (:cold) : ResultPackageLockString
  (let
    [peeled : String (str_cat.str-cat (string.copy ref) "^{}")]
    [direct : String ""]
    [found : String ""]
    [n : i64 (string.string-length output)]
    [start : i64 0]
    (while (< start n)
      (let
        [newline : i64 (string.index-of-byte output start (cast '\n' : u8))]
        [end : i64
          (if (< newline 0)
            n
            newline)]
        [line : String (string.substring output start (- end start))]
        [tab : i64 (string.index-of-byte (& line) 0 (cast '\t' : u8))]
        (when
          (> tab 0)
          (let
            [name : String
              (string.trim-right
                (&
                  (string.substring
                    (& line)
                    (+ tab 1)
                    (- (string.string-length (& line)) (+ tab 1)))))]
            [oid : String (string.substring (& line) 0 tab)]
            (cond
              [(string.eq (& name) (& peeled)) (set! found oid)]
              [(string.eq (& name) ref) (set! direct oid)]
              [else unit])))
        (set! start (+ end 1))))
    (when (string.eq (& found) "") (set! found direct))
    (cond
      [(string.eq (& found) "")
        (Err
          (str_cat.str-cat "git ls-remote reported no `" (string.copy ref) "`"))]
      [(not (package_cache_core.package-cache-canonical-commit? (& found)))
        (Err
          (str_cat.str-cat
            "git ls-remote reported non-canonical commit for `"
            (string.copy ref)
            "`; expected a full lowercase hexadecimal object ID (40 or 64 digits)"))]
      [else (Ok found)])))

(define (package-lock-quote-text)
  (:cold) : String
  "\"")

(define (package-lock-backslash-text)
  (:cold) : String
  "\\")

(define (package-lock-escape-string [text : (& text str)])
  (:cold) : String
  (let
    [n : i64 (string.string-length text)]
    [out : String ""]
    [slash : String (package-lock-backslash-text)]
    [quote : String (package-lock-quote-text)]
    (for [i (iterator.range 0 n)]
      (let
        [code : i64 (package-lock-char-code-at text i)]
        (cond
          [(= code 34)
            (set!
              out
              (str_cat.str-cat
                out
                (owned_view.compiler-owned-shared-view slash)
                (owned_view.compiler-owned-shared-view quote)
                ""))]
          [(= code 92)
            (set!
              out
              (str_cat.str-cat
                out
                (owned_view.compiler-owned-shared-view slash)
                (owned_view.compiler-owned-shared-view slash)
                ""))]
          [(= code 10)
            (set!
              out
              (str_cat.str-cat
                out
                (owned_view.compiler-owned-shared-view slash)
                "n"
                ""))]
          [(= code 9)
            (set!
              out
              (str_cat.str-cat
                out
                (owned_view.compiler-owned-shared-view slash)
                "t"
                ""))]
          [(= code 13)
            (set!
              out
              (str_cat.str-cat
                out
                (owned_view.compiler-owned-shared-view slash)
                "r"
                ""))]
          [else (set! out (str_cat.str-cat out (string.substring text i 1) ""))])))
    out))

(define (package-lock-quote-string [text : (& str)])
  (:cold) : String
  (str_cat.str-cat
    (package-lock-quote-text)
    (package-lock-escape-string text)
    (package-lock-quote-text)))

(define (package-lock-emit-string-field [field : String] [value : (& str)])
  (:cold) : String
  (str_cat.str-cat "      (" field " " (package-lock-quote-string value) ")\n"))

(define (package-lock-emit-final-string-field
  [field : String]
  [value : (& str)])
  (:cold) : String
  (str_cat.str-cat "      (" field " " (package-lock-quote-string value) "))\n"))

(define (package-lock-emit-symbol-field [field : String] [value : String])
  (:cold) : String
  (str_cat.str-cat "      (" field " " value ")\n"))

(define (package-lock-emit-pin-field [kind-name : String] [value : (& str)])
  (:cold) : String
  (str_cat.str-cat
    "      (pin ("
    kind-name
    " "
    (package-lock-quote-string value)
    "))\n"))

(define (package-lock-emit-entry [entry : (& entry PackageLockEntry)])
  (:cold) : String
  (let
    [kind-name : String
      (package_cache_core.package-cache-pin-kind-name
        (package-lock-pin-kind-copy (& entry.pin-kind)))]
    (str_cat.str-cat
      "    (dependency\n"
      (package-lock-emit-string-field "alias" (& entry.alias))
      (package-lock-emit-string-field "url" (& entry.url))
      (package-lock-emit-pin-field kind-name (& entry.pin-value))
      (package-lock-emit-symbol-field
        "context"
        (package_dep_core.package-dep-context-name
          (if entry.activation.test-only
            (package_dep_core.PackageDepContext.TestContext)
            (package_dep_core.PackageDepContext.NormalContext))))
      (package-lock-emit-symbol-field
        "targets"
        (package_dep_core.package-dep-targets-name (& entry.activation.targets)))
      (package-lock-emit-final-string-field "commit" (& entry.commit)))))

(define (package-lock-emit-entries-from
  [entries : (& entries package_lock_entry_vec.Vec)]
  [index : i64])
  (:cold) : String
  (if (>= index (package_lock_entry_vec.len entries))
    ""
    (let
      [view : (& entries (Slice PackageLockEntry))
        (package_lock_entry_vec.view entries)]
      (str_cat.str-cat
        (package-lock-emit-entry (& (array-ref view index)))
        (package-lock-emit-entries-from entries (+ index 1))))))

(define (package-lock-emit-entries [entries : (& package_lock_entry_vec.Vec)])
  (:cold) : String
  (package-lock-emit-entries-from entries 0))

(define (package-lock-emit [lock : (& PackageLockFile)])
  (:cold) : String
  (str_cat.str-cat
    "(typelisp-lock\n"
    "  (version \"v2\")\n"
    "  (dependencies\n"
    (package-lock-emit-entries (& lock.entries))
    "  ))\n"))

(define (package-lock-transaction-error
  [phase : String]
  [path : String]
  [detail : String])
  (:cold) : String
  (str_cat.str-cat
    "package-lock transaction "
    phase
    " failed for '"
    path
    "': "
    detail))

(define (package-edit-clone-lock [input : (& ResultPackageLockSnapshot)]) : ResultPackageLockSnapshot
  (match input
    [(Err message) (Err (string.copy message))]
    [(Ok file)
      (Ok
        (PackageLockSnapshot
          (string.copy (& file.path))
          (string.copy (& file.source))
          file.existed))]))

(define (package-edit-read-file [path : String])
  (:cold) : ResultPackageLockSnapshot
  (match (io.try-file-exists? (& path))
    [(ErrIoBool error)
      (Err
        (package-lock-transaction-error "read" path (io.error-message error)))]
    [(OkIoBool exists)
      (if exists
        (match (io.try-read-file (& path))
          [(ErrIoBytes error)
            (Err
              (package-lock-transaction-error
                "read"
                path
                (io.error-message error)))]
          [(OkIoBytes contents)
            (Ok (PackageLockSnapshot path (byte_buf.to-string contents) true))])
        (Ok (PackageLockSnapshot path "" false)))]))

(define (package-lock-snapshot-identity-eq?
  [left : (& left PackageLockSnapshot)]
  [right : (& right PackageLockSnapshot)])
  (:cold) : bool
  (and
    (= left.existed right.existed)
    (if left.existed
      (string.eq left.source right.source)
      true)))

(define (package-lock-io-retryable-replace? [error : (& io.IoError)])
  (:cold) : bool
  (match error
    [(IoSystemCode code _) (or (= code 32) (= code 33))]
    [_ false]))

;; A release file deleted while another handle still holds it is
;; delete-pending; Windows probes it as access denied (5).
(cfg
  windows
  (define (package-lock-release-delete-pending? [error : (& io.IoError)])
    (:cold) : bool
    (match error
      [(IoSystemCode code _) (= code 5)]
      [_ false])))

(cfg
  (not windows)
  (define (package-lock-release-delete-pending? [_error : (& io.IoError)])
    (:cold) : bool
    false))

(define (package-lock-transaction-wait-release [path : (& str)])
  (:cold) : ResultPackageLockString
  (let
    [attempt : i64 0]
    [done : bool false]
    [error-message : String ""]
    (while (and (not done) (< attempt 6000))
      (match (io.try-file-exists? path)
        [(ErrIoBool error)
          (when
            (not (package-lock-release-delete-pending? (& error)))
            (set! error-message (io.error-message error)))
          (set! done true)]
        [(OkIoBool exists)
          (if exists
            (match (time.sleep-ms 10)
              [(ErrTimeUnit error)
                (set! error-message (time.error-message error))
                (set! done true)]
              [(OkTimeUnit) (+= attempt 1)])
            (set! done true))]))
    (if (> (string.string-length error-message) 0)
      (Err error-message)
      (if (>= attempt 6000)
        (Err "package-lock transaction test pause timed out")
        (Ok "")))))

(define (package-lock-transaction-maybe-pause
  [controls : (& lock_controls.PackageLockTestControls)]
  [phase : String])
  (:cold) : ResultPackageLockString
  (if (string.eq (& controls.pause) phase)
    (begin
      (when
        (string.eq phase "after-sharing-failure")
        (events.write-report "observed sharing failure\n"))
      (match (& controls.release-file)
        [(EnvNoString)
          (match (time.sleep-ms 2000)
            [(ErrTimeUnit error) (Err (time.error-message error))]
            [(OkTimeUnit) (Ok "")])]
        [(EnvSomeString path)
          (match (io.try-write-file
            (& (str_cat.str-cat-scoped path ".ready"))
            (byte_buf.str-as-bytes "ready"))
            [(ErrIoUnit error) (return (Err (io.error-message error)))]
            [(OkIoUnit) unit])
          (package-lock-transaction-wait-release path)]))
    (Ok "")))

;; Source discovery recognizes the historical unique stage spelling as well
;; as the private package-edit directory.
(define (package-lock-file-name)
  (:cold) : String
  "typelisp.lock")

(define (package-lock-stage-infix)
  (:cold) : String
  ".stage.")

(define (package-lock-decimal-digit? [c : char])
  (:cold) : bool
  (and (>= c '0') (<= c '9')))

;; True exactly when `name` is spelled like a stage sibling of the package
;; lock file as `package-lock-stage-path` builds it: the lock file name, the
;; stage infix, then three nonempty dot-separated decimal runs and nothing
;; else. Package source discovery never treats such a name as package content.
(define (package-lock-stage-name? [name : (& name str)])
  (:cold) : bool
  (let
    [prefix : String
      (str_cat.str-cat (package-lock-file-name) (package-lock-stage-infix))]
    [len : i64 (string.string-length name)]
    [index : i64 (string.string-length (& prefix))]
    [runs : i64 0]
    [ok : bool (string.is-string-prefix-at name (& prefix) 0)]
    (while (and ok (< runs 3))
      (let
        [start : i64 index]
        (while (and
          (< index len)
          (package-lock-decimal-digit? (string.string-ref name index)))
          (+= index 1))
        (+= runs 1)
        (cond
          [(= index start) (set! ok false)]
          [(= runs 3) unit]
          [(and (< index len) (= (string.string-ref name index) '.'))
            (+= index 1)]
          [else (set! ok false)])))
    (and ok (= index len))))

(define (package-lock-stage-path
  [destination : String]
  [sequence : i64]
  [attempt : i64])
  (:cold) : String
  (str_cat.str-cat
    destination
    (package-lock-stage-infix)
    (string.int->string (fs.process-id))
    "."
    (string.int->string sequence)
    "."
    (string.int->string attempt)))

(define (package-lock-remove-stage [path : String])
  (:cold) : ResultPackageLockString
  (match (fs.try-remove-file-if-exists (& path))
    [(OkIoUnit) (Ok "")]
    [(ErrIoUnit error)
      (Err
        (package-lock-transaction-error "cleanup" path (io.error-message error)))]))

(define (package-lock-stage-failed
  [path : String]
  [phase : String]
  [detail : String])
  (:cold) : ResultPackageLockString
  ;; First error wins: the stage write already failed, and a failed removal
  ;; only leaves an unreferenced stage file, so it must not replace that error.
  (let
    [_cleanup (package-lock-remove-stage (string.copy path))]
    (Err (package-lock-transaction-error phase path detail))))

(define (package-lock-stage-write-opened
  [controls : (& lock_controls.PackageLockTestControls)]
  [path : String]
  [source : (& str)]
  [handle : io.FileHandle])
  (:cold) : ResultPackageLockString
  (if (string.eq (& controls.fault) "during-stage")
    (begin
      (io.file-close handle)
      (package-lock-stage-failed path "during-stage" "injected test failure"))
    (match (io.file-write (& handle) (byte_buf.str-as-bytes source))
      [(ErrIoUnit error)
        (io.file-close handle)
        (package-lock-stage-failed path "stage-write" (io.error-message error))]
      [(OkIoUnit)
        (match (io.file-flush (& handle))
          [(ErrIoUnit error)
            (io.file-close handle)
            (package-lock-stage-failed
              path
              "stage-flush"
              (io.error-message error))]
          [(OkIoUnit)
            (match (io.file-close handle)
              [(ErrIoUnit error)
                (package-lock-stage-failed
                  path
                  "stage-close"
                  (io.error-message error))]
              [(OkIoUnit) (Ok path)])])])))

(define (package-lock-transaction-ensure-dir [path : String])
  (:cold) : ResultPackageLockString
  (match (fs.try-mkdir-if-missing (& path))
    [(OkIoUnit)
      (if (=
        (fs.file-kind-status-no-follow (& path))
        fs.fs-file-kind-directory-code)
        (Ok path)
        (Err
          (package-lock-transaction-error
            "coordination-directory"
            path
            "expected a directory")))]
    [(ErrIoUnit error)
      (Err
        (package-lock-transaction-error
          "coordination-directory"
          path
          (io.error-message error)))]))

(define (package-lock-transaction-lock-path [destination : (& str)])
  (:cold) : ResultPackageLockString
  (let
    [parent : String (fs.dirname destination)]
    [guard : String (package-edit-guard-name (& parent))]
    [locks : String (fs.dirname (& guard))]
    [typelisp : String (fs.dirname (& locks))]
    [target : String (fs.dirname (& typelisp))]
    [_ (try (package-lock-transaction-ensure-dir target))]
    [_ (try (package-lock-transaction-ensure-dir typelisp))]
    [_ (try (package-lock-transaction-ensure-dir locks))]
    (Ok guard)))

(define (package-lock-atomic-replace-attempt
  [controls : (& lock_controls.PackageLockTestControls)]
  [stage : (& str)]
  [destination : String]
  [attempt : i64]
  [expected : (& PackageEditSnapshot)])
  (:cold) : ResultPackageLockString
  (try (package-edit-verify-generation expected))
  (match (fs.try-atomic-replace stage (& destination))
    [(OkIoUnit) (Ok destination)]
    [(ErrIoUnit error)
      (if (and (< attempt 100) (package-lock-io-retryable-replace? (& error)))
        (let
          [_
            (try
              (if (= attempt 0)
                (package-lock-transaction-maybe-pause
                  controls
                  "after-sharing-failure")
                (ResultPackageLockString.Ok "")))]
          (match (time.sleep-ms 10)
            [(ErrTimeUnit sleep-error) (Err (time.error-message sleep-error))]
            [(OkTimeUnit)
              (package-lock-atomic-replace-attempt
                controls
                stage
                destination
                (+ attempt 1)
                expected)]))
        (Err (io.error-message error)))]))

;; A journal has no path fields. The four images and the temporary replacement
;; are reserved regular files inside the claimed package-root directory. Only its holder
;; may create or remove them. The journal authenticates presence and contents
;; of all four images. Until its publication every destination is untouched.
(defstruct PackageEditSnapshot
  (manifest PackageLockSnapshot)
  (lock PackageLockSnapshot))

(defenum ResultPackageEditSnapshot
  (:must-use)
  (Ok PackageEditSnapshot)
  (Err String))

(define (package-edit-read-pair [manifest : String] [lock : String])
  (:cold) : ResultPackageEditSnapshot
  (let
    [m (try (package-edit-read-file manifest))]
    [l (try (package-edit-read-file lock))]
    (Ok (PackageEditSnapshot m l))))

(define (package-edit-member [guard : (& str)] [suffix : (& str)])
  (:cold) : String
  (str_cat.str-cat-scoped guard suffix))

(define (package-edit-regular-or-absent [path : (& str)])
  (:cold) : ResultPackageLockString
  (match (fs.try-file-kind-no-follow path)
    [(OkFsFileKind kind)
      (if (fs.file-kind-regular? kind)
        (Ok "")
        (Err
          (package-lock-transaction-error
            "recovery"
            (string.copy path)
            "expected a regular file")))]
    [(ErrFsFileKind error)
      (match (& error)
        [(IoNotFound _) (Ok "")]
        [_ (Err (io.error-message error))])]))

(define (package-edit-area-name)
  (:cold) : String
  ".typelisp-package-edit")

(define (package-edit-area [root : (& str)])
  (:cold) : String
  (fs.path-join root (& (package-edit-area-name))))

(define (package-edit-claim [guard : (& str)])
  (:cold) : String
  (package-edit-member guard ".claimed"))

(define (package-edit-owner [area : (& str)]) : String
  (fs.path-join area "owned.v1"))

(define (package-edit-owned? [root : (& str)]) : io.ResultIoBool
  (let
    [area : String (package-edit-area root)]
    (match (fs.try-file-kind-no-follow (& area))
      [(OkFsFileKind kind)
        (if (fs.file-kind-directory? kind)
          (match (fs.try-file-kind-no-follow (& (package-edit-owner (& area))))
            [(OkFsFileKind marker) (OkIoBool (fs.file-kind-directory? marker))]
            [(ErrFsFileKind error)
              (if (match (& error)
                [(IoNotFound _) true]
                [_ false])
                (OkIoBool false)
                (ErrIoBool error))])
          (OkIoBool false))]
      [(ErrFsFileKind error)
        (if (match (& error)
          [(IoNotFound _) true]
          [_ false])
          (OkIoBool false)
          (ErrIoBool error))])))

(define (package-edit-claimed? [guard : (& str)])
  (:cold) : io.ResultIoBool
  (match (fs.try-file-kind-no-follow (& (package-edit-claim guard)))
    [(OkFsFileKind kind)
      (if (fs.file-kind-directory? kind)
        (OkIoBool true)
        (ErrIoBool (IoInvalidPath (package-edit-claim guard))))]
    [(ErrFsFileKind error)
      (match (& error)
        [(IoNotFound _) (OkIoBool false)]
        [_ (ErrIoBool error)])]))

(define (package-edit-mkdir [path : String])
  (:cold) : ResultPackageLockString
  (match (fs.try-mkdir (& path))
    [(OkIoUnit) (Ok path)]
    [(ErrIoUnit error) (Err (io.error-message error))]))

(define (package-edit-rmdir [path : String])
  (:cold) : ResultPackageLockString
  (match (fs.try-remove-dir-if-exists (& path))
    [(OkIoUnit) (Ok "")]
    [(ErrIoUnit error) (Err (io.error-message error))]))

;; Reserve the area before creating it. If another tool already owns this
;; name, leave every entry alone. Interruption after mkdir(claim) and before
;; mkdir(area) is a recoverable, empty transaction.
(define (package-edit-begin
  [controls : (& lock_controls.PackageLockTestControls)]
  [guard : (& str)]
  [area : (& str)])
  (:cold) : ResultPackageLockString
  (match (fs.try-file-kind-no-follow area)
    [(OkFsFileKind _)
      (return
        (Err
          (package-lock-transaction-error
            "stage-create"
            (string.copy area)
            "edit area already exists")))]
    [(ErrFsFileKind error)
      (unless
        (match (& error)
          [(IoNotFound _) true]
          [_ false])
        (return (Err (io.error-message error))))])
  (try (package-edit-mkdir (package-edit-claim guard)))
  (try (package-edit-checkpoint controls "after-claim" guard))
  (match (package-edit-mkdir (string.copy area))
    [(Ok path) (package-edit-mkdir (package-edit-owner (& path)))]
    [(Err message)
      (try (package-edit-rmdir (package-edit-claim guard)))
      (Err message)]))

(define (package-edit-write
  [controls : (& lock_controls.PackageLockTestControls)]
  [path : String]
  [bytes : (& str)])
  (:cold) : ResultPackageLockString
  (match (io.file-open (& path) (OpenWriteCreateNew))
    [(ErrIoFile error)
      (Err
        (package-lock-transaction-error
          "stage-create"
          path
          (io.error-message error)))]
    [(OkIoFile handle)
      (let
        [stage
          (try (package-lock-stage-write-opened controls path bytes handle))]
        [check (try (package-edit-read-file (string.copy (& stage))))]
        (if (and check.existed (string.eq (& check.source) bytes))
          (Ok stage)
          (Err
            (package-lock-transaction-error
              "stage-validate"
              stage
              "staged bytes differ"))))]))

(define (package-edit-checkpoint
  [controls : (& lock_controls.PackageLockTestControls)]
  [phase : String]
  [path : (& str)])
  (:cold) : ResultPackageLockString
  (if (string.eq (& controls.fault) phase)
    (Err
      (package-lock-transaction-error
        phase
        (string.copy path)
        "injected test failure"))
    (package-lock-transaction-maybe-pause controls phase)))

(define (package-edit-image [file : (& PackageLockSnapshot)])
  (:cold) : String
  (if file.existed
    (str_cat.str-cat "+" (string.copy (& file.source)))
    "-"))

(define (package-edit-image-path [area : (& str)] [i : i64])
  (:cold) : String
  (fs.path-join area (& (str_cat.str-cat "image." (string.int->string i)))))

(define (package-edit-digest [image : (& str)])
  (:cold) : ResultPackageLockString
  (match (sha256.digest (byte_buf.str-as-bytes image))
    [(Sha256FinalizeOk digest) (Ok (sha256.to-hex (& digest)))]
    [(Sha256FinalizeErr _) (Err "package edit image digest failed")]))

(define (package-edit-journal-header)
  (:cold) : String
  "typelisp-package-edit-v1\n")

(define (package-edit-journal [images : (& (Array String 4))])
  (:cold) : ResultPackageLockString
  (let
    [record : String (package-edit-journal-header)]
    (for [i (iterator.range 0 4)]
      (let
        [digest (try (package-edit-digest (& (array-ref images i))))]
        (set! record (str_cat.str-cat record digest "\n"))))
    (Ok record)))

(define (package-edit-clean-scratch [area : (& str)])
  (:cold) : ResultPackageLockString
  (for [i (iterator.range 0 4)]
    (try (package-lock-remove-stage (package-edit-image-path area i))))
  (package-lock-remove-stage (fs.path-join area "replace")))

(define (package-edit-replace
  [controls : (& lock_controls.PackageLockTestControls)]
  [stage : String]
  [path : String]
  [expected : (& PackageEditSnapshot)])
  (:cold) : ResultPackageLockString
  (match (package-lock-atomic-replace-attempt
    controls
    (& stage)
    (string.copy (& path))
    0
    expected)
    [(Ok dest) (Ok dest)]
    [(Err message)
      (Err (package-lock-transaction-error "replace" path message))]))

(define (package-edit-apply-image
  [controls : (& lock_controls.PackageLockTestControls)]
  [area : (& str)]
  [path : String]
  [image : (& str)]
  [expected : (& PackageEditSnapshot)]
  [phase : String])
  (:cold) : ResultPackageLockString
  (if (string.eq image "-")
    (let
      [_ (try (package-edit-checkpoint controls phase (& path)))]
      [_ (try (package-edit-verify-generation expected))]
      (package-lock-remove-stage path))
    (let
      [stage
        (try
          (package-edit-write
            controls
            (fs.path-join area "replace")
            (string.substring-view image 1 (- (string.string-length image) 1))))]
      (try (package-edit-checkpoint controls phase (& path)))
      (package-edit-replace controls stage path expected))))

(define (package-edit-conflict [path : (& str)])
  (:cold) : String
  (str_cat.str-cat-scoped
    "package-lock transaction conflict for '"
    path
    "': manifest or lock changed since resolution; rerun against the current lock"))

(define (package-edit-roll-forward
  [controls : (& lock_controls.PackageLockTestControls)]
  [area : (& str)]
  [manifest : (& str)]
  [lock-path : (& str)]
  [images : (& (Array String 4))])
  (:cold) : ResultPackageLockString
  ;; Before either replacement, classify BOTH destinations. A crash after
  ;; either rename is represented by that member already matching its winner.
  (try (package-edit-regular-or-absent manifest))
  (try (package-edit-regular-or-absent lock-path))
  (for [step (iterator.range 0 3)]
    (let
      [current
        (try
          (package-edit-read-pair
            (string.copy manifest)
            (string.copy lock-path)))]
      [m : String (package-edit-image (& current.manifest))]
      [l : String (package-edit-image (& current.lock))]
      [new-m : bool (string.eq (& m) (& (array-ref images 2)))]
      [new-l : bool (string.eq (& l) (& (array-ref images 3)))]
      (unless
        (and
          (or new-m (and (= step 0) (string.eq (& m) (& (array-ref images 0)))))
          (or new-l (and (< step 2) (string.eq (& l) (& (array-ref images 1))))))
        (return (Err (package-edit-conflict manifest))))
      (cond
        [(= step 0)
          (unless
            new-m
            (begin
              (try
                (package-edit-apply-image
                  controls
                  area
                  (string.copy manifest)
                  (& (array-ref images 2))
                  (& current)
                  "before-manifest-replace"))
              unit))
          (try (package-edit-checkpoint controls "after-manifest" manifest))]
        [(= step 1)
          (unless
            new-l
            (begin
              (try
                (package-edit-apply-image
                  controls
                  area
                  (string.copy lock-path)
                  (& (array-ref images 3))
                  (& current)
                  "before-lock-replace"))
              unit))
          (try (package-edit-checkpoint controls "after-lock" lock-path))]
        [else ""])))
  (try (package-lock-remove-stage (fs.path-join area "journal")))
  (try (package-edit-checkpoint controls "after-journal-removal" manifest))
  (package-edit-clean-scratch area))

(define (package-edit-recover-area [area : (& str)] [root : (& str)])
  (:cold) : ResultPackageLockString
  (let
    [journal : String (fs.path-join area "journal")]
    [_ (try (package-edit-regular-or-absent (& journal)))]
    [marker-size : i64
      (+ (string.string-length (package-edit-journal-header)) (* 4 65))]
    (match (fs.try-file-metadata (& journal))
      [(ErrFsMetadata error)
        (match (& error)
          [(IoNotFound _) (return (package-edit-clean-scratch area))]
          [_ (return (Err (io.error-message error)))])]
      [(OkFsMetadata meta)
        (unless
          (= meta.size marker-size)
          (return (Err "package edit recovery: malformed journal size")))])
    (let
      [marker (try (package-edit-read-file journal))]
      [images : (Array String 4) (array "" "" "" "")]
      (for [i (iterator.range 0 4)]
        (let
          [path : String (package-edit-image-path area i)]
          [_ (try (package-edit-regular-or-absent (& path)))]
          [image (try (package-edit-read-file path))]
          (unless
            (and
              image.existed
              (or
                (string.is-string-prefix-at (& image.source) "+" 0)
                (and (or (= i 1) (= i 3)) (string.eq (& image.source) "-"))))
            (return (Err "package edit recovery: invalid journal image")))
          (set! (array-ref images i) image.source)))
      (let
        [expected (try (package-edit-journal (& images)))]
        (unless
          (string.eq (& marker.source) (& expected))
          (return
            (Err "package edit recovery: malformed journal or damaged image"))))
      (try (package-lock-remove-stage (fs.path-join area "replace")))
      (package-edit-roll-forward
        (& (lock_controls.empty))
        area
        (& (fs.path-join root "typelisp.pkg"))
        (& (fs.path-join root (& (package-lock-file-name))))
        (& images)))))

(define (package-edit-recover
  [guard : (& str)]
  [root : (& str)]
  [finish-published : bool])
  (:cold) : ResultPackageLockString
  (match (package-edit-claimed? guard)
    [(ErrIoBool error) (Err (io.error-message error))]
    [(OkIoBool claimed)
      (unless
        claimed
        (match (package-edit-owned? root)
          [(ErrIoBool error) (return (Err (io.error-message error)))]
          [(OkIoBool owned) (unless owned (return (Ok "")))]))
      (let
        [area : String (package-edit-area root)]
        (match (fs.try-file-kind-no-follow (& area))
          [(OkFsFileKind kind)
            (unless
              (fs.file-kind-directory? kind)
              (return
                (Err "package edit recovery: expected private stage directory")))
            (unless
              finish-published
              (let
                [journal : String (fs.path-join (& area) "journal")]
                (try (package-edit-regular-or-absent (& journal)))
                (match (io.try-file-exists? (& journal))
                  [(ErrIoBool error) (return (Err (io.error-message error)))]
                  [(OkIoBool exists) (when exists (return (Ok "")))])))
            (try (package-edit-recover-area (& area) root))
            (try (package-edit-rmdir (package-edit-owner (& area))))
            (try (package-edit-rmdir area))]
          [(ErrFsFileKind error)
            (unless
              (match (& error)
                [(IoNotFound _) true]
                [_ false])
              (return (Err (io.error-message error))))
            ""])
        (package-edit-rmdir (package-edit-claim guard)))]))

(defenum ResultPackageEditGuard
  (:must-use)
  (Ok fs.FsFileLock)
  (Err String))

(define (package-edit-acquire [guard : (& str)])
  (:cold) : ResultPackageEditGuard
  (try (package-edit-regular-or-absent guard))
  (match (fs.file-lock-acquire guard)
    [(OkFsFileLock lock) (Ok lock)]
    [(ErrFsFileLock error)
      (Err
        (package-lock-transaction-error
          "coordination-lock"
          (string.copy guard)
          (io.error-message error)))]))

(define (package-edit-release [lock : fs.FsFileLock])
  (:cold) : ResultPackageLockString
  (match (fs.file-lock-release lock)
    [(OkIoUnit) (Ok "")]
    [(ErrIoUnit error) (Err (io.error-message error))]))

(define (package-edit-enrolled? [root : (& str)] [guard : (& str)]) : io.ResultIoBool
  (if (try (io.try-file-exists? guard))
    (OkIoBool true)
    (package-edit-owned? root)))

(define (package-edit-capture [manifest : String] [lock-path : String])
  (:cold) : ResultPackageEditSnapshot
  (let
    [root : String (fs.dirname (& lock-path))]
    [candidate : String (package-edit-guard-name (& root))]
    (unless
      (match (package-edit-enrolled? (& root) (& candidate))
        [(OkIoBool present) present]
        [(ErrIoBool error) (return (Err (io.error-message error)))])
      (let
        [first : ResultPackageEditSnapshot
          (package-edit-read-pair
            (string.copy (& manifest))
            (string.copy (& lock-path)))]
        (unless
          (match (package-edit-enrolled? (& root) (& candidate))
            [(OkIoBool present) present]
            [(ErrIoBool error) (return (Err (io.error-message error)))])
          (return first))))
    (let
      [guard (try (package-lock-transaction-lock-path (& lock-path)))]
      [lock (try (package-edit-acquire (& guard)))]
      [result : ResultPackageEditSnapshot
        (match (package-edit-recover (& guard) (& root) true)
          [(Err message) (Err message)]
          [(Ok _) (package-edit-read-pair manifest lock-path)])]
      [_ (try (package-edit-release lock))]
      result)))

(define (package-edit-check-idle [root : (& str)])
  (:cold) : ResultPackageLockString
  (match (package-edit-owned? root)
    [(ErrIoBool error) (Err (io.error-message error))]
    [(OkIoBool owned)
      (if owned
        (Err "package edit in progress")
        (Ok ""))]))

;; The owner spans all destination changes, including interrupted publication.
;; A complete edit between probes is safe because lock replacement is atomic.
(define (package-lock-observe [path : String])
  (:cold) : ResultPackageLockSnapshot
  (let
    [root : String (fs.dirname (& path))]
    [_ (try (package-edit-check-idle (& root)))]
    [snapshot (package-edit-read-file path)]
    [_ (try (package-edit-check-idle (& root)))]
    snapshot))

(define (package-lock-transaction-read [path : String])
  (:cold) : ResultPackageEditSnapshot
  (package-edit-capture
    (fs.path-join (& (fs.dirname (& path))) "typelisp.pkg")
    path))

(define (package-edit-publish
  [controls : (& lock_controls.PackageLockTestControls)]
  [area : (& str)]
  [old : (& PackageEditSnapshot)]
  [desired : (& PackageEditSnapshot)])
  (:cold) : ResultPackageLockString
  (try (package-edit-regular-or-absent (& old.manifest.path)))
  (try (package-edit-regular-or-absent (& old.lock.path)))
  (let
    [images : (Array String 4)
      (array
        (package-edit-image (& old.manifest))
        (package-edit-image (& old.lock))
        (package-edit-image (& desired.manifest))
        (package-edit-image (& desired.lock)))]
    [journal (try (package-edit-journal (& images)))]
    (for [i (iterator.range 0 4)]
      (try
        (package-edit-write
          controls
          (package-edit-image-path area i)
          (& (array-ref images i))))
      (try
        (package-edit-checkpoint
          controls
          (str_cat.str-cat "after-image-" (string.int->string i))
          area)))
    (let
      [stage
        (try
          (package-edit-write
            controls
            (fs.path-join area "replace")
            (& journal)))]
      (try (package-edit-checkpoint controls "before-journal" area))
      (try
        (package-edit-replace controls stage (fs.path-join area "journal") old)))
    (try (package-edit-checkpoint controls "after-journal" area))
    (package-edit-roll-forward
      controls
      area
      (& old.manifest.path)
      (& old.lock.path)
      (& images))))

(define (package-edit-same?
  [a : (& PackageEditSnapshot)]
  [b : (& PackageEditSnapshot)])
  (:cold) : bool
  (and
    (package-lock-snapshot-identity-eq? (& a.manifest) (& b.manifest))
    (package-lock-snapshot-identity-eq? (& a.lock) (& b.lock))))

(define (package-edit-verify-generation [expected : (& PackageEditSnapshot)])
  (:cold) : ResultPackageLockString
  (let
    [now
      (try
        (package-edit-read-pair
          (string.copy (& expected.manifest.path))
          (string.copy (& expected.lock.path))))]
    (if (package-edit-same? expected (& now))
      (Ok "")
      (Err (package-edit-conflict (& expected.lock.path))))))

(defenum PackageEditLockValidator
  (CanonicalLock)
  (CallerLock (-> String String ResultPackageLockString)))

(define (package-edit-validate-stage
  [validator : (& PackageEditLockValidator)]
  [file : PackageLockSnapshot])
  (:cold) : ResultPackageLockString
  (match validator
    [(CanonicalLock) (package-lock-validate-source file.path file.source)]
    [(CallerLock validate) (validate file.path file.source)]))

(define (package-edit-under-lock
  [controls : (& lock_controls.PackageLockTestControls)]
  [guard : (& str)]
  [area : (& str)]
  [old : (& PackageEditSnapshot)]
  [desired : (& PackageEditSnapshot)]
  [validate-lock : (& PackageEditLockValidator)])
  (:cold) : ResultPackageLockCommit
  (try (package-edit-recover guard (& (fs.dirname (& old.lock.path))) true))
  (let
    [current
      (try
        (package-edit-read-pair
          (string.copy (& old.manifest.path))
          (string.copy (& old.lock.path))))]
    (when
      (package-edit-same? (& current) desired)
      (return
        (if (package-edit-same? old desired)
          (Ok (Unchanged (string.copy (& old.lock.path))))
          (Ok (Reused (string.copy (& old.lock.path)))))))
    (unless
      (package-edit-same? old (& current))
      (return (Err (package-edit-conflict (& old.lock.path)))))
    (try (package-edit-checkpoint controls "before-stage" area))
    (try (package-edit-begin controls guard area))
    (try (package-edit-checkpoint controls "after-area" area))
    (if (package-lock-snapshot-identity-eq?
      (& old.manifest)
      (& desired.manifest))
      ;; Only one atomic rename is needed. Preserve the lock parser's staged
      ;; reparse and the previous writer's error and retry behavior.
      (if desired.lock.existed
        (let
          [stage
            (try
              (package-edit-write
                controls
                (fs.path-join area "replace")
                (& desired.lock.source)))]
          [staged (try (package-edit-read-file (string.copy (& stage))))]
          [_ (try (package-edit-validate-stage validate-lock staged))]
          [_ (try (package-edit-checkpoint controls "after-stage" area))]
          [_ (try (package-edit-checkpoint controls "before-replace" area))]
          (try
            (package-edit-replace
              controls
              stage
              (string.copy (& old.lock.path))
              old)))
        (let
          [_ (try (package-edit-verify-generation old))]
          (try (package-lock-remove-stage (string.copy (& old.lock.path))))))
      (try (package-edit-publish controls area old desired)))
    (Ok (Replaced (string.copy (& old.lock.path))))))

(define (package-lock-event!
  [path : (& str)]
  [alias : (& str)]
  [outcome : (& str)]) : unit
  (when
    (events.enabled?)
    (with-scratch
      (let
        [out : events.EventRecord (events.begin-record "package-lock")]
        (events.string-field (&mut out) "path" path)
        (events.nullable-string-field (&mut out) "dependency" alias)
        (events.string-field (&mut out) "outcome" outcome)
        (events.finish-record! out)))))

(define (package-edit-commit-validated
  [controls : (& lock_controls.PackageLockTestControls)]
  [old : (& PackageEditSnapshot)]
  [desired : (& PackageEditSnapshot)]
  [validate-lock : (& PackageEditLockValidator)])
  (:cold) : ResultPackageLockCommit
  (let
    [guard (try (package-lock-transaction-lock-path (& old.lock.path)))]
    [_ (try (package-lock-transaction-maybe-pause controls "before-lock"))]
    [lock (try (package-edit-acquire (& guard)))]
    [root : String (fs.dirname (& old.lock.path))]
    [area : String (package-edit-area (& root))]
    [result : ResultPackageLockCommit
      (package-edit-under-lock
        controls
        (& guard)
        (& area)
        old
        desired
        validate-lock)]
    ;; Report the lock writer's decision while it still owns the guard.
    ;; Cleanup or release can subsequently fail after successful publication.
    [_
      (match validate-lock
        [(CanonicalLock)
          (match (& result)
            [(Ok outcome)
              (match outcome
                [(Unchanged path) (package-lock-event! path "" "unchanged")]
                [(Reused path) (package-lock-event! path "" "reused")]
                [(Replaced path) (package-lock-event! path "" "published")])]
            [(Err _) unit])]
        [(CallerLock _) unit])]
    [cleanup
      : ResultPackageLockString
      ;; A published journal belongs to recovery, including on error.
      (package-edit-recover (& guard) (& root) false)]
    [done : ResultPackageLockString
      (package-edit-checkpoint controls "after-cleanup" (& area))]
    [release : ResultPackageLockString (package-edit-release lock)]
    [_ (try done)]
    [_ (try cleanup)]
    [_ (try release)]
    result))

(define (package-lock-validate-source [_path : String] [source : String])
  (:cold) : ResultPackageLockString
  (match (package-lock-parse (& source))
    [(Err message) (Err message)]
    [(Ok _) (Ok "")]))

(define (package-lock-transaction-commit
  [controls : (& lock_controls.PackageLockTestControls)]
  [snapshot : PackageEditSnapshot]
  [source : String])
  (:cold) : ResultPackageLockCommit
  (match (package-lock-validate-source
    (string.copy (& snapshot.lock.path))
    (string.copy (& source)))
    [(Err message)
      (Err
        (package-lock-transaction-error "validate" snapshot.lock.path message))]
    [(Ok _)
      (let
        [desired : PackageEditSnapshot
          (PackageEditSnapshot
            (PackageLockSnapshot
              (string.copy (& snapshot.manifest.path))
              (string.copy (& snapshot.manifest.source))
              snapshot.manifest.existed)
            (PackageLockSnapshot
              (string.copy (& snapshot.lock.path))
              source
              true))]
        (package-edit-commit-validated
          controls
          (& snapshot)
          (& desired)
          (& (PackageEditLockValidator.CanonicalLock))))]))

;; Mutation clients validate the manifest in its compiler context. The lock
;; parser stays canonical. Only the fixed package documents may be journaled.
(define (package-edit-commit
  [controls : (& lock_controls.PackageLockTestControls)]
  [old : (& PackageEditSnapshot)]
  [manifest : String]
  [lock-source : String]
  [has-lock : bool]
  [validate-manifest : (-> String String ResultPackageLockString)]
  [validate-lock : (-> String String ResultPackageLockString)])
  (:cold) : ResultPackageLockCommit
  (let
    [root : String (fs.dirname (& old.lock.path))]
    (unless
      (and
        old.manifest.existed
        (string.eq (fs.basename (& old.manifest.path)) "typelisp.pkg")
        (string.eq (fs.dirname (& old.manifest.path)) (& root))
        (string.eq (fs.basename (& old.lock.path)) (package-lock-file-name)))
      (return
        (Err "package edit requires the package manifest and its sibling lock")))
    (try
      (validate-manifest
        (string.copy (& old.manifest.path))
        (string.copy (& manifest))))
    (when
      has-lock
      (begin
        (try
          (validate-lock
            (string.copy (& old.lock.path))
            (string.copy (& lock-source))))
        unit))
    (let
      [desired : PackageEditSnapshot
        (PackageEditSnapshot
          (PackageLockSnapshot
            (string.copy (& old.manifest.path))
            manifest
            true)
          (PackageLockSnapshot
            (string.copy (& old.lock.path))
            lock-source
            has-lock))]
      (package-edit-commit-validated
        controls
        old
        (& desired)
        (& (CallerLock validate-lock))))))

(define (package-edit-guard-name [root : (& str)])
  (:cold) : String
  (fs.path-join root "target/typelisp/locks/package-lock.writer-lock"))

;; A pristine read-only package has no coordination artifacts. Check AFTER
;; reading: the guard exists before a writer can change either document.
;; The private owner marker survives removal of derived outputs. Discard that
;; read and capture again under the writer's guard.
(define (package-edit-admit-files
  [path : (& str)]
  [read-text : (-> (& str) io.ResultIoString)]
  [lock-input : (&mut ResultPackageLockSnapshot)]) : io.ResultIoString
  (let
    [source (try (read-text path))]
    (set!
      (deref lock-input)
      (package-edit-read-file
        (fs.path-join (& (fs.dirname path)) (& (package-lock-file-name)))))
    (OkIoString source)))

(define (package-edit-manifest-text
  [path : (& str)]
  [read-text : (-> (& str) io.ResultIoString)]
  [lock-input : (&mut ResultPackageLockSnapshot)])
  (:cold) : io.ResultIoString
  (let
    [root : String (fs.dirname path)]
    [candidate : String (package-edit-guard-name (& root))]
    (unless
      (try (package-edit-enrolled? (& root) (& candidate)))
      (let
        [first : io.ResultIoString
          (package-edit-admit-files path read-text lock-input)]
        (unless
          (try (package-edit-enrolled? (& root) (& candidate)))
          (return first))))
    (let
      [guard : String
        (match (package-lock-transaction-lock-path path)
          [(Err message) (return (ErrIoString (IoUnknown message)))]
          [(Ok name) name])]
      [lock : fs.FsFileLock
        (match (package-edit-acquire (& guard))
          [(Err message) (return (ErrIoString (IoUnknown message)))]
          [(Ok held) held])]
      [result : io.ResultIoString
        (match (package-edit-recover (& guard) (& root) true)
          [(Err message) (ErrIoString (IoUnknown message))]
          [(Ok _) (package-edit-admit-files path read-text lock-input)])]
      (match (package-edit-release lock)
        [(Err message) (ErrIoString (IoUnknown message))]
        [(Ok _) result]))))

(define (package-lock-entry-matches?
  [entry : PackageLockEntry]
  [alias : String]
  [url : String]
  [kind : package_cache_core.PackageCachePinKind]
  [pin-value : String]
  [commit : String])
  (:cold) : bool
  (and
    (string.eq entry.alias alias)
    (string.eq entry.url url)
    (package_cache_core.package-cache-pin-kind-eq? entry.pin-kind kind)
    (string.eq entry.pin-value pin-value)
    (string.eq entry.commit commit)))

(define (package-lock-list-has-entry?
  [entries : (& entries package_lock_entry_vec.Vec)]
  [alias : String]
  [url : String]
  [kind : package_cache_core.PackageCachePinKind]
  [pin-value : String]
  [commit : String])
  (:cold) : bool
  (match (package-lock-entry-list-lookup entries alias)
    [(No) false]
    [(Some entry)
      (package-lock-entry-matches? entry alias url kind pin-value commit)]))