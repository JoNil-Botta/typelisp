;; Compare recognition evidence, reviewed classifications, and the previous
;; revision of the policy. Empty evidence or an unknown value fails closed.
(import stdlib.byte_buf)
(import stdlib.env)
(import stdlib.io)
(import stdlib.iterator)
(import stdlib.sort)
(import stdlib.string)
(import stdlib.vector)
(import (vector.vector String) as strings)
(import stdlib.str_cat_runtime as cat)

(define policy-header : String
  "id\tsites\tunsafe_call\tprivate_fallback\tclass\tsafety\tordinary_source\tspec\tdiagnostic\trisk\tobligation\tissue\tdecision\tcategory\tavailability\towner")

(define (fail [id : (& str)] [reason : (& str)]) : never
  (io.panic
    (cat.str-cat
      "public-language-surface: "
      (string.copy id)
      ": "
      (string.copy reason))))

(define (rows [path : String]) : strings.Vec
  (let
    [text : String (byte_buf.to-string (io.read-file path))]
    [lines (env.path-split-with-separator-vec (& text) "\n")]
    [out : strings.Vec (strings.new)]
    (for [i (iterator.range 0 (strings.len (& lines)))]
      (let
        [line : String (strings.get (& lines) i "")]
        [n : i64 (string.string-length line)]
        (when
          (> n 0)
          (strings.push-ref!
            (&mut out)
            (if (= (string.string-ref line (- n 1)) '\r')
              (string.substring line 0 (- n 1))
              line)))))
    out))

(define (field [cells : (& strings.Vec)] [i : i64]) : String
  (strings.get cells i ""))

(define (one-of? [value : (& str)] [options : (& str)]) : bool
  (and
    (> (string.string-length value) 0)
    (not (string.contains-char value '|'))
    (string.contains options (cat.str-cat "|" (string.copy value) "|"))))

(define (issue-number? [issue : (& str)]) : bool
  (unless
    (and (> (string.string-length issue) 1) (= (string.string-ref issue 0) '#'))
    (return false))
  (for [i (iterator.range 1 (string.string-length issue))]
    (let
      [c : i64 (cast (string.string-ref issue i) : i64)]
      (unless (and (>= c 48) (<= c 57)) (return false))))
  true)

(define (inventory-issue? [issue : (& str)]) : bool
  (match (string.parse-i64
    (& (string.substring issue 1 (- (string.string-length issue) 1))))
    [(string.ResultParseI64.OkParseI64 value) (= value 7069)]
    [(string.ResultParseI64.ErrParseI64 _) false]))

;; Ordinary-source exposure only grows along this order. An unassessed row has
;; no reviewed exposure, so any assessment above unavailable is new.
(define (exposure [source : (& str)]) : i64
  (cond
    [(string.eq source "reachable") 2]
    [(string.eq source "conditional") 1]
    [else 0]))

(define (repository-file? [path : (& str)]) : bool
  (and
    (> (string.string-length path) 0)
    (not (string.is-string-prefix-at path "/" 0))
    (not (string.contains path ".."))
    (not (string.contains-char path '\\'))
    (not (string.contains-char path ':'))
    (io.file-exists? (string.copy path))))

(define (coverage? [path : (& str)] [id : (& str)] [docs? : bool]) : bool
  (and
    (repository-file? path)
    (if docs?
      (or
        (string.eq path "SPEC.md")
        (string.is-string-prefix-at path "docs/" 0))
      (or
        (string.is-string-prefix-at path "tests/" 0)
        (string.is-string-prefix-at path "src/tests/" 0)
        (and
          (string.is-string-prefix-at path "src/" 0)
          (string.contains path "_tests.tl"))))
    (string.contains
      (byte_buf.to-string (io.read-file (string.copy path)))
      (string.substring id 8 (- (string.string-length id) 8)))))

(define (decision! [id : (& str)] [path : (& str)]) : unit
  (unless
    (repository-file? path)
    (fail id "supply a reviewed language decision file"))
  (let
    [lines (rows (string.copy path))]
    [labels
      (array
        "id"
        "rationale"
        "diagnostic"
        "parser"
        "typechecker"
        "formatter"
        "docs"
        "lsp")]
    (unless
      (= (strings.len (& lines)) (array-length labels))
      (fail id "incomplete language decision"))
    (for [i (iterator.range 0 (array-length labels))]
      (let
        [fields
          (env.path-split-with-separator-vec (& (field (& lines) i)) "\t")]
        [value : String (field (& fields) 1)]
        (unless
          (and
            (= (strings.len (& fields)) 2)
            (string.eq (field (& fields) 0) (array-ref labels i)))
          (fail
            id
            (string.append "missing decision field " (array-ref labels i))))
        (cond
          [(= i 0)
            (unless
              (string.eq value id)
              (fail id "decision names a different identity"))]
          [(= i 1)
            (when
              (or (string.eq value "") (string.eq value "-"))
              (fail
                id
                "explain why library, macro and comptime alternatives are insufficient"))]
          [else
            (unless
              (coverage? (& value) id (string.eq (array-ref labels i) "docs"))
              (fail
                id
                (string.append "missing evidence for " (array-ref labels i))))])))))

(define (foreach-admission [id : (& str)] [availability : String]) : String
  (cond
    [(string.eq availability "unshadowed-call,foreach:reachable") "reachable"]
    [(string.eq availability "unshadowed-call,foreach:unavailable")
      "unavailable"]
    [else
      (fail
        id
        "expected unshadowed-call and exactly one canonical foreach admission")]))

(define (added-language-role? [sites : (& str)] [previous : String]) : bool
  (let
    [roles (env.path-split-with-separator-vec sites ",")]
    [old : String (cat.str-cat "," previous ",")]
    (for [i (iterator.range 0 (strings.len (& roles)))]
      (let
        [role : String (field (& roles) i)]
        (when
          (and
            (or
              (string.is-string-prefix-at (& role) "parser/" 0)
              (string.is-string-prefix-at (& role) "builtin/" 0)
              (string.is-string-prefix-at (& role) "typechecker/" 0))
            (not (string.contains old (cat.str-cat "," role ","))))
          (return true))))
    false))

(define (validate!
  [cells : (& strings.Vec)]
  [previous : (& strings.Vec)]
  [spec-text : (& str)]
  [initial? : bool]) : unit
  (let
    [id : String (field cells 0)]
    [sites : String (field cells 1)]
    [class : String (field cells 4)]
    [safety : String (field cells 5)]
    [source : String (field cells 6)]
    [spec : String (field cells 7)]
    [issue : String (field cells 11)]
    [decision : String (field cells 12)]
    [previous-class : String (field previous 4)]
    [previous-sites : String (field previous 1)]
    (unless
      (and
        (> (string.string-length (field cells 13)) 0)
        (> (string.string-length (field cells 14)) 0)
        (repository-file? (& (field cells 15))))
      (fail (& id) "supply syntax category, availability and defining owner"))
    (unless
      (= (strings.len cells) 16)
      (fail (& id) "expected 16 policy columns"))
    (unless
      (one-of? (& class) "|public|stdlib|compiler-private|transitional|")
      (fail (& id) "review the identity class"))
    (unless
      (one-of? (& safety) "|unsafe|conditional|safe|unassessed|")
      (fail (& id) "review safety"))
    (unless
      (one-of? (& source) "|reachable|conditional|unavailable|unassessed|")
      (fail (& id) "review ordinary source reachability"))
    (unless
      (if (string.is-string-prefix-at (& spec) "SPEC.md#" 0)
        (let
          [section : String
            (string.substring spec 8 (- (string.string-length spec) 8))]
          (or
            (string.contains
              spec-text
              (cat.str-cat "# " (string.copy (& section)) " "))
            (string.contains spec-text (cat.str-cat "# " section ". "))))
        (repository-file? (& spec)))
      (fail (& id) "missing normative or defining document"))
    (when
      (and
        (or
          (string.eq (field cells 2) "unsafe-call")
          (string.contains sites "typechecker/unsafe-context/"))
        (not (string.eq safety "unsafe")))
      (fail (& id) "compiler requires unsafe"))
    (when
      (and
        (string.contains sites "/unsafe")
        (not (one-of? (& safety) "|unsafe|conditional|")))
      (fail (& id) "unsafe declaration needs a caller obligation"))
    (when
      (one-of? (& safety) "|unsafe|conditional|")
      (for [i (iterator.range 8 11)]
        (let
          [value : String (field cells i)]
          (when
            (or (string.eq value "") (string.eq value "-"))
            (fail (& id) "supply diagnostic family, risk and caller obligation")))))
    (when
      (string.eq (field cells 3) "private-fallback")
      (let
        [current : String (foreach-admission (& id) (field cells 14))]
        [prior : String
          (if (string.eq (field previous 3) "private-fallback")
            (foreach-admission (& id) (field previous 14))
            "unavailable")]
        (when
          (and
            (not initial?)
            (string.eq current "reachable")
            (not (string.eq prior "reachable")))
          (fail (& id) "foreach newly resolves a private fallback"))
        (io.println
          "{}\t{}\t{}"
          (string.copy (& id))
          (string.copy (& source))
          current))
      (unless
        (string.eq class "compiler-private")
        (fail (& id) "private fallback reclassified"))
      (unless
        (one-of? (& source) "|reachable|unavailable|")
        (fail (& id) "private fallback needs an admission probe"))
      (when
        (and
          (not initial?)
          (string.eq source "reachable")
          (not
            (and
              (string.eq (field previous 3) "private-fallback")
              (string.eq (field previous 6) "reachable"))))
        (fail (& id) "ordinary source newly resolves a private fallback")))
    ;; The same exposure ratchet for every other compiler-private identity.
    ;; Probes verify the private fallbacks; other rows carry the reviewed value.
    (when
      (and
        (not initial?)
        (string.eq class "compiler-private")
        (not (string.eq (field cells 3) "private-fallback"))
        (>
          (exposure (& source))
          (cond
            [(string.eq previous-class "compiler-private")
              (exposure (& (field previous 6)))]
            ;; A newly inventoried row records existing exposure only with
            ;; an issue that owns closing it.
            [(and
                (= (strings.len previous) 0)
                (issue-number? (& issue))
                (not (inventory-issue? (& issue))))
              (exposure (& source))]
            [else 0])))
      (fail
        (& id)
        (cat.str-cat
          "ordinary source exposure grows for a compiler-private identity at "
          sites)))
    ;; Leaving compiler-private is a language decision, never a relabel.
    (when
      (and
        (not initial?)
        (string.eq previous-class "compiler-private")
        (not (one-of? (& class) "|compiler-private|public|")))
      (fail (& id) "compiler-private identity reclassified"))
    ;; New rows are assessed when they land, and assessments do not regress.
    (unless
      initial?
      (let
        [columns : (Array i64 3) (array 5 6 14)]
        (for [k (iterator.range 0 3)]
          (let
            [i : i64 (array-ref columns k)]
            (when
              (and
                (string.eq (field cells i) "unassessed")
                (or
                  (= (strings.len previous) 0)
                  (not (string.eq (field previous i) "unassessed"))))
              (fail (& id) "assess safety, ordinary source and availability"))))))
    (when
      (and (string.eq class "compiler-private") (string.contains sites "lsp/"))
      (fail (& id) "private identity offered by language completion or hover"))
    (when
      (string.eq class "transitional")
      (unless
        (issue-number? (& issue))
        (fail (& id) "transition needs a removal issue"))
      (unless
        (or initial? (string.eq previous-class "transitional"))
        (fail (& id) "transitional budget cannot grow"))
      (when
        (inventory-issue? (& issue))
        (fail
          (& id)
          "transition needs its own removal issue, not the #7069 inventory")))
    (if (string.eq decision "-")
      (when
        (and
          (not initial?)
          (string.eq class "public")
          (or
            (not (string.eq previous-class "public"))
            (not (string.eq (field previous 12) "-"))
            (added-language-role? (& sites) previous-sites)))
        (fail
          (& id)
          "new public identity needs a language decision and coverage evidence"))
      (decision! (& id) (& decision)))))

(define (main) : i64
  (unless (= (io.arg-count) 4) (fail "usage" "check DERIVED POLICY BASE"))
  (let
    [facts (rows (io.arg 1))]
    [policy (rows (io.arg 2))]
    [base (rows (io.arg 3))]
    [spec-text : String (byte_buf.to-string (io.read-file "SPEC.md"))]
    [initial? : bool (= (strings.len (& base)) 0)]
    [b : i64 1]
    (unless
      (and
        (string.eq (field (& policy) 0) policy-header)
        (or initial? (string.eq (field (& base) 0) policy-header)))
      (fail "schema" "invalid policy header"))
    (for [i (iterator.range 0 (strings.len (& facts)))]
      (let
        [raw : String (field (& facts) i)]
        [expected (env.path-split-with-separator-vec (& raw) "\t")]
        [cells
          (env.path-split-with-separator-vec
            (& (field (& policy) (+ i 1)))
            "\t")]
        [id : String (field (& expected) 0)]
        [previous : strings.Vec (strings.new)]
        (unless
          (= (strings.len (& expected)) 4)
          (fail (& id) "invalid compiler record"))
        (for [j (iterator.range 0 4)]
          (unless
            (string.eq (field (& cells) j) (field (& expected) j))
            (fail
              (& id)
              (cat.str-cat
                "review policy drift at "
                (field (& expected) 1)
                ", found "
                (field (& cells) 0)))))
        (while (< b (strings.len (& base)))
          (let
            [old
              (env.path-split-with-separator-vec (& (field (& base) b)) "\t")]
            [old-id : String (field (& old) 0)]
            (when (sort.string-less-borrowed? (& id) (& old-id)) (break))
            (+= b 1)
            (when (string.eq id old-id) (set! previous old) (break))))
        (validate! (& cells) (& previous) (& spec-text) initial?)))
    (unless
      (= (strings.len (& policy)) (+ 1 (strings.len (& facts))))
      (fail
        (field (& policy) (+ 1 (strings.len (& facts))))
        "stale policy record")))
  0)