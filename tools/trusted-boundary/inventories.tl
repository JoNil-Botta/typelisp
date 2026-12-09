;; Project producer records into the audit. Proof checking and graph traversal
;; belong to the producing gates. An absent producer is a reportable gap.
(import stdlib.byte_buf)
(import stdlib.env)
(import stdlib.fs)
(import stdlib.hashmap)
(import stdlib.io)
(import stdlib.iterator)
(import stdlib.sort)
(import stdlib.string)
(import stdlib.str_cat_runtime as cat)
(import stdlib.text_buf)
(import stdlib.vector)
(import (vector.vector String) as strings)
(import (sort.vec String) as strings-sort)
(import (hashmap.hashmap String i64) as ids)
(import (hashmap.hashmap String String) as labels)

;; The counts are the totals behind the status. They are reported beside the
;; audit, not committed in it.
(defstruct Projection
  (status String)
  (body String)
  (counts String))

(define policy-path : String
  "tools/public-language-surface/policy.tsv")
(define ledger-path : String
  "tools/stdlib-safety-audit/ledger.tsv")
(define ledger-shards-path : String
  "tools/stdlib-safety-audit/ledger.d")

(define (invalid [path : (& str)] [id : (& str)] [why : (& str)]) : never
  (io.panic
    (cat.str-cat
      (string.copy path)
      ": "
      (string.copy id)
      ": "
      (string.copy why))))

(define (optional-lines [path : (& str)]) : strings.Vec
  (match (io.try-read-file path)
    [(ErrIoBytes (IoNotFound _)) (strings.new)]
    [(ErrIoBytes error) (invalid path "read" (io.error-message error))]
    [(OkIoBytes bytes)
      (let
        [source : String (byte_buf.to-string bytes)]
        [lines (env.path-split-with-separator-vec (& source) "\n")]
        [out (strings.new)]
        (for [i (iterator.range 0 (strings.len (& lines)))]
          (let
            [line (strings.get (& lines) i "")]
            [n (string.string-length (& line))]
            (when
              (> n 0)
              (strings.push-ref!
                (&mut out)
                (if (= (string.char-at (& line) (- n 1)) '\r')
                  (string.slice (& line) 0 (- n 1))
                  line)))))
        (when (= (strings.len (& out)) 0) (invalid path "schema" "empty input"))
        out)]))

(define (col [fields : (& strings.Vec)] [i : i64]) : String
  (strings.get fields i ""))

(define (unique!
  [index : (&mut ids.Map)]
  [id : String]
  [path : (& str)]
  [value : i64]) : unit
  (when
    (ids.contains? index (string.copy (& id)))
    (invalid path (& id) "duplicate identity"))
  (ids.insert-ref! index id value))

(define (policy-column [columns : (& ids.Map)] [name : String]) : i64
  (let
    [i (ids.lookup-value-or (ids.get-borrowed columns (& name)) -1)]
    (when (< i 0) (invalid policy-path (& name) "missing policy column"))
    i))

(define (classification? [value : (& str)] [values : (& str)]) : bool
  (and
    (> (string.string-length value) 0)
    (not (string.contains-char value '|'))
    (string.contains values (cat.str-cat "|" (string.copy value) "|"))))

(define (profile-id? [id : (& str)]) : bool
  (let
    [first-digit : i64
      (cond
        [(string.is-string-prefix-at id "linux-" 0) 6]
        [(string.is-string-prefix-at id "windows-" 0) 8]
        [else (return false)])]
    [length (string.string-length id)]
    (when (<= length first-digit) (return false))
    (for [i (iterator.range first-digit length)]
      (let
        [digit (string.char-at id i)]
        (when (or (< digit '0') (> digit '9')) (return false))))
    true))

;; A fixed-width prefix orders shard rows by the index line of their header.
(define (section-key [line : i64]) : String
  (let
    [key (string.int->string line)]
    (while (< (string.string-length (& key)) 10)
      (set! key (cat.str-cat "0" key)))
    (cat.str-cat key "\t")))

;; Key one source shard's rows by the section header each follows. Every
;; header must name a section of the index.
(define (collect-ledger-shard!
  [path : (& str)]
  [headers : (& ids.Map)]
  [rows : (&mut strings.Vec)]) : unit
  (let
    [shard (optional-lines path)]
    [seen (ids.new)]
    [key ""]
    (for [j (iterator.range 0 (strings.len (& shard)))]
      (let
        [record (col (& shard) j)]
        [separator (string.index-of-byte (& record) 0 (cast '\t' : u8))]
        [kind
          (if (> separator 0)
            (string.slice (& record) 0 separator)
            "")]
        (if (classification? (& kind) "|shared|profile|")
          (let
            [line
              (ids.lookup-value-or (ids.get-borrowed headers (& record)) -1)]
            (when
              (< line 0)
              (invalid path (& record) "missing or mismatched graph shard"))
            (unique! (&mut seen) (string.copy (& record)) path j)
            (set! key (section-key line)))
          (begin
            (unless
              (and
                (> (string.string-length (& key)) 0)
                (classification?
                  (& kind)
                  "|decl|call|extern-link|operation|reaches-operation|scc|unsafe-declaration-path|unresolved-call|blocked-call-closure|"))
              (invalid path (& record) "invalid graph shard record"))
            (strings.push-ref! rows (cat.str-cat (string.copy (& key)) record))))))))

;; Collect the source shards under DIR. Host directory order is not stable;
;; the caller sorts the keyed rows.
(define (collect-ledger-shards!
  [dir : (& str)]
  [headers : (& ids.Map)]
  [rows : (&mut strings.Vec)]) : unit
  (match (fs.try-read-dir dir)
    [(fs.OkIoStringVector entries)
      (for [i (iterator.range 0 (fs.string-vector-len (& entries)))]
        (let
          [path
            (cat.str-cat
              (string.copy dir)
              "/"
              (fs.string-vector-get (& entries) i ""))]
          (match (fs.try-file-kind-no-follow (& path))
            [(fs.OkFsFileKind kind)
              (if (fs.file-kind-directory? kind)
                (collect-ledger-shards! (& path) headers rows)
                (collect-ledger-shard! (& path) headers rows))]
            [(fs.ErrFsFileKind error)
              (invalid (& path) "read" (io.error-message error))])))]
    [(fs.ErrIoStringVector error) (invalid dir "read" (io.error-message error))]))

;; Rebuild the ledger stream: each index section header is followed by the
;; sorted rows that the source shards under ledger.d/ file under it.
(define (ledger-lines) : strings.Vec
  (let
    [index (optional-lines ledger-path)]
    [headers (ids.new)]
    [rows (strings.new)]
    [lines (strings.new)]
    (for [i (iterator.range 0 (strings.len (& index)))]
      (let
        [line (col (& index) i)]
        [fields (env.path-split-with-separator-vec (& line) "\t")]
        [kind (col (& fields) 0)]
        [id (col (& fields) 1)]
        (unless
          (or
            (= i 0)
            (classification?
              (& kind)
              "|scope|configuration|shared|profile|proofs|coverage|evidence|proof|"))
          (invalid ledger-path (& kind) "unexpected ledger index record"))
        (when
          (classification? (& kind) "|shared|profile|")
          (unless
            (if (string.eq (& kind) "shared")
              (classification? (& id) "|linux|windows|")
              (profile-id? (& id)))
            (invalid ledger-path (& id) "invalid graph shard identity"))
          (ids.insert-ref! (&mut headers) line i))))
    (when
      (> (strings.len (& index)) 0)
      (collect-ledger-shards! ledger-shards-path (& headers) (&mut rows))
      (strings-sort.sort! (&mut rows) sort.string-less?))
    (let
      [next : i64 0]
      (for [i (iterator.range 0 (strings.len (& index)))]
        (let
          [line (col (& index) i)]
          (strings.push-ref! (&mut lines) (string.copy (& line)))
          (when
            (=
              (ids.lookup-value-or (ids.get-borrowed (& headers) (& line)) -1)
              i)
            (let
              [key (section-key i)]
              [width (string.string-length (& key))]
              [more true]
              (while more
                (let
                  [row (col (& rows) next)]
                  (if (string.is-string-prefix-at (& row) (& key) 0)
                    (begin
                      (strings.push-ref!
                        (&mut lines)
                        (string.slice
                          (& row)
                          width
                          (- (string.string-length (& row)) width)))
                      (+= next 1))
                    (set! more false))))))))
      (unless
        (= next (strings.len (& rows)))
        (invalid
          ledger-shards-path
          "rows"
          "graph shard row outside its section")))
    lines))

(define (policy-report [known : (&mut ids.Map)]) : String
  (let
    [lines (optional-lines policy-path)]
    (when
      (= (strings.len (& lines)) 0)
      (return
        "Missing input: `tools/public-language-surface/policy.tsv` (#7069). No source-operation census or disposition is available."))
    (let
      [header (env.path-split-with-separator-vec (col (& lines) 0) "\t")]
      [columns (ids.new)]
      [out (text_buf.empty)]
      [unassessed : i64 0]
      [private-reachable : i64 0]
      (for [i (iterator.range 0 (strings.len (& header)))]
        (unique! (&mut columns) (col (& header) i) policy-path i))
      (let
        [id-col (policy-column (& columns) "id")]
        [sites-col (policy-column (& columns) "sites")]
        [class-col (policy-column (& columns) "class")]
        [safety-col (policy-column (& columns) "safety")]
        [ordinary-col (policy-column (& columns) "ordinary_source")]
        [fallback-col (policy-column (& columns) "private_fallback")]
        [applicability-col (policy-column (& columns) "availability")]
        [owner-col (policy-column (& columns) "owner")]
        [obligation-col (policy-column (& columns) "obligation")]
        [risk-col (policy-column (& columns) "risk")]
        (when
          (= (strings.len (& lines)) 1)
          (invalid policy-path "schema" "no policy rows"))
        (text_buf.append!
          out
          "| Surface ID | Class | Safety | Ordinary source | Evidenced route or target | Risk and obligation | Defining sites |\n|---|---|---|---|---|---|---|\n")
        (for [i (iterator.range 1 (strings.len (& lines)))]
          (let
            [fields (env.path-split-with-separator-vec (col (& lines) i) "\t")]
            [id (col (& fields) id-col)]
            [safety (col (& fields) safety-col)]
            [ordinary (col (& fields) ordinary-col)]
            [route (col (& fields) applicability-col)]
            [owner (col (& fields) owner-col)]
            [fallback
              (string.eq (col (& fields) fallback-col) "private-fallback")]
            (unless
              (and
                (= (strings.len (& fields)) (strings.len (& header)))
                (string.is-string-prefix-at (& id) "surface:" 0))
              (invalid policy-path (& id) "malformed policy row"))
            (unless
              (and
                (classification?
                  (& safety)
                  "|unsafe|conditional|safe|unassessed|")
                (classification?
                  (& ordinary)
                  "|reachable|conditional|unavailable|unassessed|"))
              (invalid
                policy-path
                (& id)
                "unknown safety or reachability classification"))
            (unique! known (string.copy (& id)) policy-path i)
            (when
              (or
                (string.eq (& route) "")
                (string.eq (& route) "-")
                (not (io.file-exists? (string.copy (& owner)))))
              (invalid policy-path (& id) "missing route or defining source"))
            (when (string.eq (& safety) "unassessed") (+= unassessed 1))
            (when
              (and fallback (string.eq (& ordinary) "reachable"))
              (+= private-reachable 1))
            (when
              (or fallback (not (string.eq (& safety) "unassessed")))
              (text_buf.append!
                out
                (cat.str-cat
                  "| `"
                  id
                  "` | "
                  (col (& fields) class-col)
                  " | "
                  safety
                  " | "
                  ordinary
                  " | "
                  route
                  " | "
                  (col (& fields) risk-col)
                  " / "
                  (col (& fields) obligation-col)
                  " | ["
                  (col (& fields) sites-col)
                  "](../"
                  owner
                  ")"
                  " |\n"))))))
      (cat.str-cat
        "Identities in the [checked policy](../tools/public-language-surface/policy.tsv): "
        (string.int->string (- (strings.len (& lines)) 1))
        ". "
        (string.int->string unassessed)
        " have unassessed safety. "
        (string.int->string private-reachable)
        " compiler-private fallback names are reachable from ordinary source. "
        "The table includes classified safety rows and private fallbacks. For every other ID, the policy supplies its compiler spelling, defining sites and ordinary-source classification.\n\n"
        (text_buf.render out)))))

(define (check-witness!
  [value : String]
  [configs : (& ids.Map)]
  [owner : (& str)]) : unit
  (when (string.eq (& value) "-") (return unit))
  (let
    [parts (env.path-split-with-separator-vec (& value) "|")]
    [kind (col (& parts) 0)]
    [path (col (& parts) 1)]
    [selector (col (& parts) 2)]
    [variant (col (& parts) 3)]
    (unless
      (and
        (> (string.string-length (& selector)) 0)
        (io.file-exists? (string.copy (& path)))
        (if (string.eq (& kind) "inline")
          (and
            (= (strings.len (& parts)) 4)
            (ids.contains? configs (string.copy (& variant))))
          (and
            (= (strings.len (& parts)) 3)
            (classification? (& kind) "|fixture|gate|"))))
      (invalid ledger-path owner (cat.str-cat "unbound witness " value)))))

(define (record-declaration!
  [owners : (&mut labels.Map)]
  [section : (& str)]
  [id : String]) : unit
  (when
    (string.eq section "")
    (invalid
      ledger-path
      (& id)
      "invalid shared section reference or missing profile for declaration"))
  (let
    [prior (labels.lookup-value-or (labels.get-borrowed owners (& id)) "")]
    (labels.insert-ref!
      owners
      id
      (if (string.eq (& prior) "")
        (string.copy section)
        (cat.str-cat prior ", " (string.copy section))))))

;; State whether a class of open records is empty. Totals are left out of the
;; committed audit: every independent ledger change would rewrite them.
(define (open-records [count : i64] [some : (& str)] [none : (& str)]) : String
  (if (> count 0)
    (string.copy some)
    (string.copy none)))

(define (open-dispositions [unreviewed : i64] [blocked : i64] [submitted : i64]) : String
  (cat.str-cat
    (open-records
      unreviewed
      "Unreviewed owners remain."
      "No owner is unreviewed.")
    " "
    (open-records blocked "Blocked proofs remain." "No proof is blocked.")
    " "
    (open-records
      submitted
      "Submitted proofs await substantive review."
      "No submitted proof awaits substantive review.")))

(define (ledger-report [known : (& ids.Map)]) : Projection
  (let
    [lines (ledger-lines)]
    (when
      (= (strings.len (& lines)) 0)
      (return
        (Projection
          (if (= (ids.len known) 0)
            "The surface policy and proof ledger are absent."
            "The surface policy is available. The proof ledger is absent.")
          "Missing input: `tools/stdlib-safety-audit/ledger.tsv` (#7463). No wrapper disposition or owner-bound family evidence is available."
          "")))
    (unless
      (string.eq (col (& lines) 0) "schema\tstdlib-proof-ledger-v2")
      (invalid ledger-path "schema" "unsupported proof ledger"))
    (let
      [declarations (labels.new)]
      [section : String ""]
      [configured (ids.new)]
      [observed (ids.new)]
      [sites (ids.new)]
      [affected (ids.new)]
      [closures (ids.new)]
      [dispositions (ids.new)]
      [configs (ids.new)]
      [profiles (ids.new)]
      [config-names (strings.new)]
      [shared-sections (ids.new)]
      [used-shared (ids.new)]
      [missing (ids.new)]
      [missing-names (text_buf.empty)]
      [platforms (text_buf.empty)]
      [proofs (text_buf.empty)]
      [groups (ids.new)]
      [group-rows (text_buf.empty)]
      [unreviewed : i64 0]
      [blocked : i64 0]
      [submitted : i64 0]
      [scope : String ""]
      [partial : bool false]
      (for [i (iterator.range 1 (strings.len (& lines)))]
        (let
          [fields (env.path-split-with-separator-vec (col (& lines) i) "\t")]
          [n (strings.len (& fields))]
          [kind (col (& fields) 0)]
          [id (col (& fields) 1)]
          (cond
            [(string.eq (& kind) "scope")
              (unless
                (and
                  (= n 3)
                  (string.eq (& scope) "")
                  (string.eq (& id) "checked-import-closure"))
                (invalid ledger-path (& id) "unsupported scope"))
              (set! scope (col (& fields) 2))
              (unless
                (io.file-exists? (string.copy (& scope)))
                (invalid ledger-path (& scope) "missing root source"))]
            [(string.eq (& kind) "configuration")
              (unless
                (and
                  (= n 5)
                  (classification? (col (& fields) 2) "|linux|windows|"))
                (invalid ledger-path (& id) "missing target applicability"))
              (strings.push-ref! (&mut config-names) (string.copy (& id)))
              (ids.insert-ref! (&mut configured) (col (& fields) 4) i)
              (unique! (&mut configs) id ledger-path i)]
            [(string.eq (& kind) "shared")
              (unless
                (and (= n 2) (classification? (& id) "|linux|windows|"))
                (invalid ledger-path (& id) "invalid shared section"))
              (set! section (cat.str-cat "shared " (string.copy (& id))))
              (unique! (&mut shared-sections) id ledger-path i)]
            [(string.eq (& kind) "profile")
              (let
                [shared (col (& fields) 2)]
                (unless
                  (and
                    (= n 3)
                    (ids.contains? (& shared-sections) (string.copy (& shared)))
                    (string.is-string-prefix-at
                      (& id)
                      (cat.str-cat (string.copy (& shared)) "-")
                      0))
                  (invalid
                    ledger-path
                    (& id)
                    "invalid shared section reference"))
                (ids.insert-ref! (&mut used-shared) shared i))
              (unless
                (ids.contains? (& configured) (string.copy (& id)))
                (invalid ledger-path (& id) "profile has no configuration"))
              (set! section (string.copy (& id)))
              (unique! (&mut profiles) id ledger-path i)]
            [(string.eq (& kind) "decl")
              (record-declaration! (&mut declarations) (& section) id)]
            [(string.eq (& kind) "unresolved-call")
              (unless
                (= n 3)
                (invalid ledger-path (& id) "invalid unresolved call"))
              (ids.insert-ref! (&mut sites) (col (& lines) i) i)
              (ids.insert-ref! (&mut affected) id i)]
            [(string.eq (& kind) "blocked-call-closure")
              (unless
                (= n 3)
                (invalid ledger-path (& id) "invalid blocked closure"))
              (ids.insert-ref! (&mut closures) id i)]
            [(string.eq (& kind) "operation")
              (let
                [op (col (& fields) 2)]
                (ids.insert-ref! (&mut observed) (string.copy (& op)) i)
                (when
                  (and
                    (not (ids.contains? known (string.copy (& op))))
                    (not (ids.contains? (& missing) (string.copy (& op)))))
                  (ids.insert-ref! (&mut missing) (string.copy (& op)) i)
                  (text_buf.append! missing-names (cat.str-cat " `" op "`"))))]
            [(string.eq (& kind) "proofs")
              (unless
                (and (not partial) (string.eq (& id) "partial"))
                (invalid ledger-path (& id) "unsupported proof scope"))
              (set! partial true)]
            [(or (string.eq (& kind) "proof") (string.eq (& kind) "coverage"))
              (unless
                (labels.contains? (& declarations) (string.copy (& id)))
                (invalid ledger-path (& id) "unbound disposition"))
              (unique! (&mut dispositions) (string.copy (& id)) ledger-path i)
              (if (string.eq (& kind) "coverage")
                (begin
                  (unless
                    (and (= n 3) (string.eq (col (& fields) 2) "unreviewed"))
                    (invalid ledger-path (& id) "unsupported coverage"))
                  (+= unreviewed 1))
                (let
                  [status (col (& fields) 3)]
                  [blocked? (string.eq (& status) "blocked")]
                  [graphs
                    (labels.lookup-value-or
                      (labels.get-borrowed (& declarations) (& id))
                      "")]
                  [group
                    (ids.lookup-value-or
                      (ids.get-borrowed (& groups) (& graphs))
                      0)]
                  (unless
                    (= n 8)
                    (invalid ledger-path (& id) "invalid proof width"))
                  (cond
                    [blocked? (+= blocked 1)]
                    [(string.eq (& status) "submitted") (+= submitted 1)]
                    [else
                      (invalid ledger-path (& id) "unsupported disposition")])
                  (when
                    (= group 0)
                    (set! group (+ (ids.len (& groups)) 1))
                    (ids.insert-ref!
                      (&mut groups)
                      (string.copy (& graphs))
                      group)
                    (text_buf.append!
                      group-rows
                      (cat.str-cat
                        "| G"
                        (string.int->string group)
                        " | "
                        graphs
                        " |\n")))
                  (text_buf.append!
                    proofs
                    (cat.str-cat
                      "\n- `"
                      (string.copy (& id))
                      "` ("
                      (col (& fields) 2)
                      ", "
                      status
                      "). Applicability: G"
                      (string.int->string group)
                      "."
                      (if blocked?
                        (cat.str-cat " Issue: " (col (& fields) 7) ".")
                        "")
                      "\n"))))]
            [(string.eq (& kind) "evidence")
              (unless
                (and
                  (= n 5)
                  (labels.contains? (& declarations) (string.copy (& id))))
                (invalid ledger-path (& id) "unbound evidence"))
              (check-witness! (col (& fields) 3) (& configs) (& id))
              (check-witness! (col (& fields) 4) (& configs) (& id))]
            [else unit])))
      (for [i (iterator.range 0 (strings.len (& config-names)))]
        (let
          [config (col (& config-names) i)]
          [row
            (ids.lookup-value-or (ids.get-borrowed (& configs) (& config)) -1)]
          [fields (env.path-split-with-separator-vec (col (& lines) row) "\t")]
          [profile (col (& fields) 4)]
          [profile-row
            (ids.lookup-value-or (ids.get-borrowed (& profiles) (& profile)) -1)]
          (when
            (< profile-row 0)
            (invalid
              ledger-path
              (& profile)
              "configuration references missing profile"))
          (let
            [profile-fields
              (env.path-split-with-separator-vec
                (col (& lines) profile-row)
                "\t")]
            (text_buf.append!
              platforms
              (cat.str-cat
                "| "
                config
                " | "
                (col (& fields) 2)
                " | "
                (col (& fields) 3)
                " | "
                profile
                " | shared "
                (col (& profile-fields) 2)
                " |\n")))))
      (unless
        (= (ids.len (& used-shared)) (ids.len (& shared-sections)))
        (invalid ledger-path "shared" "shared section has no profile"))
      (unless
        (and
          partial
          (> (ids.len (& configs)) 0)
          (> (string.string-length (& scope)) 0)
          (> (labels.len (& declarations)) 0)
          (= (labels.len (& declarations)) (ids.len (& dispositions))))
        (invalid
          ledger-path
          "coverage"
          "missing scope, configurations, declarations or dispositions"))
      (Projection
        (cat.str-cat
          (cond
            [(= (ids.len known) 0)
              "The proof ledger is available. The surface policy is absent."]
            [(= (ids.len (& observed)) 0)
              "The ledger records no direct operations to join."]
            [else
              (cat.str-cat
                (string.int->string
                  (- (ids.len (& observed)) (ids.len (& missing))))
                " of "
                (string.int->string (ids.len (& observed)))
                " distinct observed operations match the surface policy.")])
          " "
          (open-dispositions unreviewed blocked submitted)
          " Other production roots remain unassessed.")
        (cat.str-cat
          "The [ledger](../tools/stdlib-safety-audit/ledger.tsv) covers the import closure of [its roots](../"
          scope
          "). Other production roots remain unassessed. Its `decl` and `coverage` records identify individual owners, including generated specializations.\n\n"
          (if (= unreviewed 0)
            "Every owner in this import closure has an explicit disposition. "
            "Disposition coverage in this import closure is incomplete. ")
          (open-dispositions unreviewed blocked submitted)
          " The ledger's `coverage` records name each unreviewed owner, and each blocked or submitted proof is listed below. Submission records an obligation and witnesses. Substantive review and execution remain release requirements.\n\n"
          (open-records
            (ids.len (& sites))
            "Unresolved call sites remain."
            "No call site is unresolved.")
          " "
          (open-records
            (ids.len (& affected))
            "Some owners have unresolved sites."
            "No owner has an unresolved site.")
          " "
          (open-records
            (ids.len (& closures))
            "Some owners have blocked call closures."
            "No owner has a blocked call closure.")
          " The ledger's `unresolved-call` and `blocked-call-closure` records list them. An unresolved site key is a per-owner ordinal (`unknown#N`) or names a candidate declaration.\n\n"
          (if (= (ids.len known) 0)
            "Operation IDs cannot be joined until the surface policy is available."
            (cat.str-cat
              "Distinct observed operations without a matching surface ID: "
              (string.int->string (ids.len (& missing)))
              "."
              (text_buf.render missing-names)))
          "\n\nThe ledger's `proof` and `evidence` records carry the contracts, risk classes and witness selectors for each owner. A proof group covers every configuration with a listed graph profile or shared section.\n\n| Configuration | Host | Configuration flags | Graph profile | Shared section |\n|---|---|---|---|---|\n"
          (text_buf.render platforms)
          (if (= (ids.len (& groups)) 0)
            ""
            (cat.str-cat
              "\n| Proof group | Graph profiles or shared sections |\n|---|---|\n"
              (text_buf.render group-rows)))
          (text_buf.render proofs))
        (cat.str-cat
          "unreviewed-owners\t"
          (string.int->string unreviewed)
          "\nblocked-proofs\t"
          (string.int->string blocked)
          "\nsubmitted-proofs\t"
          (string.int->string submitted)
          "\nunresolved-call-sites\t"
          (string.int->string (ids.len (& sites)))
          "\nowners-with-unresolved-sites\t"
          (string.int->string (ids.len (& affected)))
          "\nowners-with-blocked-call-closures\t"
          (string.int->string (ids.len (& closures)))
          "\n")))))

(define (render) : Projection
  (let
    [known (ids.new)]
    [surface (policy-report (&mut known))]
    [ledger (ledger-report (& known))]
    (Projection
      ledger.status
      (cat.str-cat
        "### Source operations\n\n"
        surface
        "\n\n### Safe wrappers and unsafe declarations\n\n"
        ledger.body)
      ledger.counts)))