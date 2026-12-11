;; Decision ledger for static links. Resolver, archive search, and section
;; selection report each decision here as it commits. Every decision bumps its
;; code's counter, so a plain link still knows how many of each it made. A
;; record (and its name copy) is stored only while explaining; a plain link
;; records nothing per decision. Inputs are section ranges, kept in both modes
;; so a failure can name the input that caused it.
(import stdlib.vector)
(import stdlib.string)
(import stdlib.fs)
(import stdlib.iterator)
(import stdlib.str_cat_runtime as cat)
(import stdlib.byte_buf_core as buf)
(import (vector.vector Record core) as records)
(import (vector.vector Input core) as inputs)
(import (vector.vector String core) as strings)

;; Archive member decisions. `a` is the archive file and `b` the member.
(define member-loaded : i64
  0)
(define member-already-loaded : i64
  1)
(define member-satisfied : i64
  2)
(define member-not-defined : i64
  3)

;; Symbol decisions. `a` and `b` are sections: the winner (or the referencing
;; section) and the loser, or -1.
(define symbol-overrides : i64
  4)
(define symbol-kept : i64
  5)
(define symbol-common-merged : i64
  6)
(define symbol-duplicate : i64
  7)
(define symbol-comdat-loser : i64
  8)
(define symbol-group-loser : i64
  9)
(define symbol-builtin : i64
  10)
(define symbol-unresolved : i64
  11)

;; A link limit stopped the link. The name is the limit's message.
(define link-limit : i64
  12)
(define code-count : i64
  13)

(define (member-code? [code : i64]) : bool
  (< code symbol-overrides))

(define (symbol-code? [code : i64]) : bool
  (and (>= code symbol-overrides) (< code link-limit)))

;; The stable machine name of a decision code; counters and traces use it.
(define (code-name [code : i64]) : String
  (cond
    [(= code member-loaded) "archive/loaded"]
    [(= code member-already-loaded) "archive/already-loaded"]
    [(= code member-satisfied) "archive/already-satisfied"]
    [(= code member-not-defined) "archive/not-defined"]
    [(= code symbol-overrides) "symbol/overrides"]
    [(= code symbol-kept) "symbol/kept"]
    [(= code symbol-common-merged) "symbol/common-merged"]
    [(= code symbol-duplicate) "symbol/duplicate"]
    [(= code symbol-comdat-loser) "symbol/comdat-loser"]
    [(= code symbol-group-loser) "symbol/group-loser"]
    [(= code symbol-builtin) "symbol/builtin"]
    [(= code symbol-unresolved) "symbol/unresolved"]
    [else "limit/capacity"]))

(defstruct Record
  (code i64)
  (name i64)
  (a i64)
  (b i64))

;; Sections [first, past) came from one input; `past` is -1 while it is open.
;; `file` -1 is the primary object; `member` is the archive member ordinal and
;; `label` its name in `files`, or -1 when the archive gives none.
(defstruct Input
  (first i64)
  (past i64)
  (file i64)
  (member i64)
  (label i64))

(defstruct Ledger
  (enabled bool)
  (records records.Vec)
  (names strings.Vec)
  (files strings.Vec)
  (inputs inputs.Vec)
  ;; Decisions made per code, in both modes; `code-count` slots.
  (counts (Array i64 13)))

(define (new) : Ledger
  (Ledger
    false
    (records.new)
    (strings.new)
    (strings.new)
    (inputs.new)
    (make-array i64 13)))

(define (count [l : (& Ledger)] [code : i64]) : i64
  (array-ref l.counts code))

;; Sum of the counters for codes [first, past).
(define (count-range [l : (& Ledger)] [first : i64] [past : i64]) : i64
  (let
    [total : i64 0]
    (for [code (iterator.range first past)]
      (+= total (array-ref l.counts code)))
    total))

;; Count a decision without recording it.
(define (count! [l : (&mut Ledger)] [code : i64]) : unit
  (set! (array-ref l.counts code) (+ (array-ref l.counts code) 1)))

;; Record a decision without counting it, while explaining. A site that
;; counts elsewhere uses this so the name is copied only when explaining.
(define (record!
  [l : (&mut Ledger)]
  [code : i64]
  [name : (& str)]
  [a : i64]
  [b : i64]) : unit
  (when
    l.enabled
    (strings.push-ref! (&mut l.names) (string.copy name))
    (records.push-ref! (&mut l.records) (Record code (- l.names.len 1) a b))))

(define (set-enabled! [l : (&mut Ledger)] [enabled : bool]) : unit
  (set! (deref l).enabled enabled))

(define (note!
  [l : (&mut Ledger)]
  [code : i64]
  [name : (& str)]
  [a : i64]
  [b : i64]) : unit
  (count! l code)
  (record! l code name a b))

;; An archive path or member name; inputs name it by the returned index.
;; Archives render only their file name, so the text does not depend on where
;; the build ran.
(define (file! [l : (&mut Ledger)] [path : (& str)]) : i64
  (strings.push-ref! (&mut l.files) (string.copy path))
  (- l.files.len 1))

(define (open-input!
  [l : (&mut Ledger)]
  [file : i64]
  [member : i64]
  [name : (& str)]
  [first : i64]) : unit
  (let
    [label : i64
      (if (string.eq name "")
        -1
        (file! l name))]
    (inputs.push-ref! (&mut l.inputs) (Input first -1 file member label))))

(define (close-input! [l : (&mut Ledger)] [past : i64]) : unit
  (when
    (> l.inputs.len 0)
    (set! (array-ref l.inputs.slots (- l.inputs.len 1)).past past)))

;; The input a section came from, or -1 for a linker-generated section.
(define (input-of [l : (& Ledger)] [section : i64]) : i64
  (let
    [lo : i64 0]
    [hi : i64 l.inputs.len]
    (while (< lo hi)
      (let
        [mid : i64 (/ (+ lo hi) 2)]
        (if (<= (array-ref l.inputs.slots mid).first section)
          (set! lo (+ mid 1))
          (set! hi mid))))
    (if (= lo 0)
      -1
      (let
        [past : i64 (array-ref l.inputs.slots (- lo 1)).past]
        (if (or (< past 0) (< section past))
          (- lo 1)
          -1)))))

(define (member-label
  [l : (& Ledger)]
  [file : i64]
  [member : i64]
  [label : i64]) : String
  (cond
    [(< file 0) "primary object"]
    [(< member 0) (fs.basename (& (array-ref l.files.slots file)))]
    [(< label 0)
      (cat.str-cat
        (fs.basename (& (array-ref l.files.slots file)))
        " member "
        (string.int->string member))]
    [else
      (cat.str-cat
        (fs.basename (& (array-ref l.files.slots file)))
        "("
        (string.copy (& (array-ref l.files.slots label)))
        ")")]))

;; The loaded input for an archive member, or -1 if it was never loaded.
(define (member-input [l : (& Ledger)] [file : i64] [member : i64]) : i64
  (let
    [found : i64 -1]
    (for [i (iterator.range 0 l.inputs.len)]
      (when
        (and
          (= (array-ref l.inputs.slots i).file file)
          (= (array-ref l.inputs.slots i).member member))
        (set! found i)
        (break)))
    found))

(define (input-label [l : (& Ledger)] [input : i64]) : String
  (if (< input 0)
    "linker-generated input"
    (member-label
      l
      (array-ref l.inputs.slots input).file
      (array-ref l.inputs.slots input).member
      (array-ref l.inputs.slots input).label)))

(define (section-input-label [l : (& Ledger)] [section : i64]) : String
  (if (< section 0)
    "an absolute definition"
    (input-label l (input-of l section))))

(define (member-reason [code : i64]) : String
  (cond
    [(= code member-loaded) "loaded"]
    [(= code member-already-loaded) "skipped: already loaded"]
    [(= code member-satisfied) "skipped: symbol already defined"]
    [else "skipped: member does not define the common symbol"]))

;; The archive (and member) a limit record names, or "" when it names none.
(define (limit-subject [l : (& Ledger)] [r : (& Record)]) : String
  (cond
    [(< r.a 0) ""]
    [(< r.b 0) (fs.basename (& (array-ref l.files.slots r.a)))]
    [else (member-label l r.a r.b -1)]))

;; Input text a diagnostic shows is quoted and bounded: at most this many
;; bytes, cut back to a UTF-8 boundary.
(define quote-limit : i64
  64)

(define (hex-digit [n : i64]) : u8
  (cast
    (if (< n 10)
      (+ n 48)
      (+ n 87))
    : u8))

;; `text` in double quotes for a diagnostic. Quotes, backslashes, control
;; bytes and DEL become `\xNN`, so input can neither forge a diagnostic line
;; nor emit a terminal sequence; past `quote-limit` bytes the rest is counted.
(define (quoted [text : (& str)]) : String
  (let
    [n (string.string-length text)]
    [cut
      (if (> n quote-limit)
        quote-limit
        n)]
    [out (buf.byte-buf-builder-with-capacity (+ cut 24))]
    (while (and
      (< cut n)
      (> cut 0)
      (= (bit-and (cast (string.string-ref text cut) : i64) 0xc0) 0x80))
      (-= cut 1))
    (buf.byte-buf-builder-push (&mut out) (cast 34 : u8))
    (for [i (iterator.range 0 cut)]
      (let
        [c (cast (string.string-ref text i) : i64)]
        (if (or (< c 32) (= c 127) (= c 34) (= c 92))
          (begin
            (buf.byte-buf-builder-push (&mut out) (cast 92 : u8))
            (buf.byte-buf-builder-push (&mut out) (cast 120 : u8))
            (buf.byte-buf-builder-push (&mut out) (hex-digit (shr c 4)))
            (buf.byte-buf-builder-push (&mut out) (hex-digit (bit-and c 15))))
          (buf.byte-buf-builder-push (&mut out) (cast c : u8)))))
    (buf.byte-buf-builder-push (&mut out) (cast 34 : u8))
    (if (< cut n)
      (cat.str-cat
        (buf.byte-buf-builder-to-string (& out))
        "...(+"
        (string.int->string (- n cut))
        " bytes)")
      (buf.byte-buf-builder-to-string (& out)))))

;; The note a duplicate-definition failure carries.
(define (duplicate-note [l : (& Ledger)] [first : i64] [again : i64]) : String
  (cat.str-cat
    "\nnote: first defined in "
    (section-input-label l first)
    ", again in "
    (section-input-label l again)))

;; The note an undefined-reference failure carries.
(define (reference-note
  [l : (& Ledger)]
  [section-name : (& str)]
  [section : i64]) : String
  (cat.str-cat
    "\nnote: referenced from section "
    (string.copy section-name)
    " in "
    (section-input-label l section)))