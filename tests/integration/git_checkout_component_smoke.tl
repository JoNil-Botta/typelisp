(import git_checkout_component_core as component)
(import stdlib.byte_buf)
(import stdlib.format)
(import stdlib.git_checkout_unicode_key as unicode_key)
(import stdlib.io)
(import stdlib.iterator)
(import stdlib.string)
(import stdlib.string_utf8 as utf8)

(define (require [ok : bool] [label : (& str)]) : unit
  (unless ok (io.panic label)))

(define (check-admitted
  [item : (& component.Component)]
  [input : (& str)]
  [key : (& str)]
  [units : i64]) : unit
  (require
    (string.eq (component.original item) input)
    "exact original spelling")
  (require (string.eq (component.key item) key) "opaque comparison key")
  (require
    (= (component.original-size item) (string.string-length input))
    "original byte count")
  (require (= (component.utf16-size item) units) "original UTF-16 count")
  (require
    (= (component.key-size item) (string.string-length key))
    "key byte count")
  (let
    [expected : String (format.format-debug-string-core input)]
    (require
      (string.eq (component.context item) (& expected))
      "admitted escaped context")))

(define (accept
  [input : (& str)]
  [key : (& str)]
  [units : i64]
  [limits : component.Limits]) : unit
  (match (component.admit input limits)
    [(component.Admitted item) (check-admitted (& item) input key units)]
    [(component.Rejected failure)
      (io.eprintln
        "unexpected rejection at {} for {}"
        failure.offset
        failure.context)
      (io.panic "expected admitted component")]))

(define (failure-name [kind : (& component.ComponentErrorKind)]) : String
  (match kind
    [(component.InvalidLimits) "profile"]
    [(component.Empty) "empty"]
    [(component.InputLimit) "input"]
    [(component.ForbiddenScalar _) "forbidden"]
    [(component.Utf16Limit) "utf16"]
    [(component.DotComponent) "dot"]
    [(component.TrailingSpaceOrDot) "trailing"]
    [(component.DeviceName) "device"]
    [(component.GitControlName) "git"]
    [(component.UnicodeKey key-kind)
      (match key-kind
        [(unicode_key.InvalidUtf8 failure) (utf8.error-kind-name failure.kind)]
        [(unicode_key.Noncharacter) "noncharacter"]
        [(unicode_key.Unassigned) "unassigned"]
        [(unicode_key.OutputLimit) "key"]
        [_ "unexpected key failure"])]))

(define (reject
  [input : (& str)]
  [kind : (& str)]
  [offset : i64]
  [limits : component.Limits]) : component.AdmissionError
  (let
    [original : String (string.copy input)]
    (match (component.admit input limits)
      [(component.Rejected failure)
        (let
          [actual : String (failure-name (& failure.kind))]
          (unless
            (and (string.eq (& actual) kind) (= failure.offset offset))
            (io.eprintln
              "expected {} at {}, got {} at {} for {}"
              (string.copy kind)
              offset
              actual
              failure.offset
              failure.context)
            (io.panic "component rejection differs")))
        (require
          (string.eq input (& original))
          "rejection changed original bytes")
        failure]
      [_
        (io.eprintln
          "expected {} at {} for {}"
          (string.copy kind)
          offset
          (format.format-debug-string-core input))
        (io.panic "expected rejected component")])))

(define (reject-v1 [input : (& str)] [kind : (& str)] [offset : i64]) : unit
  (let
    [failure : component.AdmissionError
      (reject input kind offset (component.v1-limits))]
    [escaped : String (format.format-debug-string-core input)]
    (require
      (string.eq (& failure.context) (& escaped))
      "rejected escaped context")
    (require (= failure.omitted-context-bytes 0) "complete v1 context")))

(define (reject-utf8
  [input : (& str)]
  [kind : (& str)]
  [start : i64]
  [offset : i64]) : unit
  (let
    [failure : component.AdmissionError
      (reject input kind offset (component.v1-limits))]
    (match (& failure.kind)
      [(component.UnicodeKey (unicode_key.InvalidUtf8 details))
        (require (= details.sequence-start start) "UTF-8 sequence start")
        (require (= details.failure-offset offset) "UTF-8 failure byte")]
      [_ (io.panic "expected UTF-8 detail")])))

(define (scalar-text [value : i64]) : String
  (match (utf8.encode-scalar value)
    [(utf8.Encoded output) output]
    [_ (io.panic "invalid fixture scalar")]))

(define (octet-string [data : (& (Slice u8))]) : String
  (let
    [buf : byte_buf.ByteBuf (byte_buf.with-capacity (length data))]
    (for [index (iterator.range 0 (length data))]
      (set! buf (byte_buf.push buf (array-ref data index))))
    (byte_buf.to-string buf)))

(defmacro (octets [first : Expr] [rest : Expr ...]) : String
  `(let
    [data (array (cast ,first : u8) ,@rest)]
    (octet-string (slice-view (& data) 0 (array-length data)))))

(define (assert-utf8) : unit
  (for [width (iterator.range 2 5)]
    (let
      [valid : String
        (cond [(= width 2) "xé"] [(= width 3) "x€"] [else "x😀"])]
      (for [position (iterator.range 1 width)]
        (reject-utf8
          (string.slice-view (& valid) 0 (+ 1 position))
          "Truncated"
          1
          (+ 1 position))
        (let
          [broken : String
            (string.concat (string.slice-view (& valid) 0 (+ 1 position)) "Z")]
          (reject-utf8 (& broken) "InvalidContinuation" 1 (+ 1 position))))))
  (reject-utf8 (octets 120 0xff) "InvalidLead" 1 1)
  (reject-utf8 (octets 120 0xc0 0xaf) "InvalidLead" 1 1)
  (reject-utf8 (octets 120 0xc1 0xbf) "InvalidLead" 1 1)
  (reject-utf8 (octets 120 0xf5 0x80 0x80 0x80) "InvalidLead" 1 1)
  (reject-utf8 (octets 120 0x80) "UnexpectedContinuation" 1 1)
  (reject-utf8 (octets 120 0xe0 0x9f) "Overlong" 1 2)
  (reject-utf8 (octets 120 0xf0 0x8f) "Overlong" 1 2)
  (reject-utf8 (octets 120 0xed 0xa0) "Surrogate" 1 2)
  (reject-utf8 (octets 120 0xf4 0x90) "OutOfRange" 1 2)
  (reject-v1 (octets 120 0xcd 0xb8) "unassigned" 1)
  (reject-v1 (octets 120 0xef 0xb7 0x90) "noncharacter" 1)
  (reject-v1 (octets 120 0xf4 0x8f 0xbf 0xbf) "noncharacter" 1)
  (accept "é😀" "é😀" 3 (component.v1-limits))
  (let
    [private-use : String (octets 0xee 0x80 0x80 0xf4 0x8f 0xbf 0xbd)]
    (accept (& private-use) (& private-use) 3 (component.v1-limits)))
  (accept "𐐀" "𐐨" 2 (component.v1-limits))
  (accept "꟎" "꟏" 1 (component.v1-limits)))

(define (assert-forbidden [input : (& str)] [scalar : u32]) : unit
  (let
    [failure : component.AdmissionError
      (reject input "forbidden" 0 (component.v1-limits))]
    (match (& failure.kind)
      [(component.ForbiddenScalar actual)
        (require (= actual scalar) "rejected scalar detail")]
      [_ (io.panic "expected forbidden scalar detail")])))

(define (assert-devices) : unit
  (let
    [bases : (Array String 6)
      (array "CoN" "pRn" "aUX" "nUl" "conIN$" "CONouT$")]
    (for [index (iterator.range 0 (length bases))]
      (let
        [base : (& bases str) (& (array-ref bases index))]
        [ext : String (string.concat base " .txt.log")]
        (reject-v1 base "device" 0)
        (reject-v1 (& ext) "device" 0))))
  (reject-v1 "CON .txt" "device" 0)
  (reject-v1 "conout$.log" "device" 0)
  (let
    [digits : (Array String 12)
      (array "1" "2" "3" "4" "5" "6" "7" "8" "9" "¹" "²" "³")]
    (for [index (iterator.range 0 (length digits))]
      (let
        [digit : (& digits str) (& (array-ref digits index))]
        [com : String (string.concat "cOm" digit)]
        [lpt : String (string.concat3-borrowed "LpT" digit "  .txt.log")]
        (reject-v1 (& com) "device" 0)
        (reject-v1 (& lpt) "device" 0))))
  (accept "COM0" "com0" 4 (component.v1-limits))
  (accept "COM10" "com10" 5 (component.v1-limits))
  (accept "COM1x.txt" "com1x.txt" 9 (component.v1-limits))
  (accept "LPTé.txt" "lpté.txt" 8 (component.v1-limits))
  (accept "LPT0" "lpt0" 4 (component.v1-limits))
  (accept "CONIN" "conin" 5 (component.v1-limits))
  (accept "CONOUT" "conout" 6 (component.v1-limits))
  (accept "xCON" "xcon" 4 (component.v1-limits))
  (accept "CONx" "conx" 4 (component.v1-limits))
  (accept " CON" " con" 4 (component.v1-limits))
  (accept "CΟN" "cοn" 3 (component.v1-limits))
  (accept "ＣＯＮ" "con" 3 (component.v1-limits))
  (accept "CON .txt" "con .txt" 8 (component.v1-limits))
  (accept "COM⁴" "com4" 4 (component.v1-limits)))

(define (assert-controls) : unit
  (reject-v1 "" "empty" 0)
  (reject-v1 "." "dot" 0)
  (reject-v1 ".." "dot" 0)
  (reject-v1 "x." "trailing" 1)
  (reject-v1 "x " "trailing" 1)
  (for [code (iterator.range 0 32)]
    (let
      [input : String (scalar-text code)]
      (assert-forbidden (& input) (cast code : u32))))
  (let
    [punctuation : String "<>:\"/\\|?*"]
    (for [index (iterator.range 0 (string.string-length (& punctuation)))]
      (assert-forbidden
        (string.slice-view (& punctuation) index 1)
        (cast (string.string-ref (& punctuation) index) : u32))))
  ;; Git t1014-read-tree-confusing.sh plus every HFS ignored scalar in utf8.c.
  (reject-v1 ".git" "git" 0)
  (reject-v1 ".GIT" "git" 0)
  (reject-v1 "git~1" "git" 0)
  (reject-v1 ".git. " "trailing" 5)
  (reject-v1 ".\\.GIT\\foobar" "forbidden" 1)
  (reject-v1 ".git\\foobar" "forbidden" 4)
  (reject-v1 ".git...:alternate-stream" "forbidden" 7)
  (reject-v1 "．ＧＩＴ" "git" 0)
  (reject-v1 "ＧＩＴ～１" "git" 0)
  (let
    [ignored : (Array i64 16)
      (array
        0x200c
        0x200d
        0x200e
        0x200f
        0x202a
        0x202b
        0x202c
        0x202d
        0x202e
        0x206a
        0x206b
        0x206c
        0x206d
        0x206e
        0x206f
        0xfeff)]
    (for [code (& ignored)]
      (let
        [invisible : String (scalar-text (deref code))]
        [first : String (string.concat (& invisible) ".Git")]
        [middle : String (string.concat3-borrowed ".gI" (& invisible) "T")]
        [last : String (string.concat ".GiT" (& invisible))]
        (reject-v1 (& first) "git" 0)
        (reject-v1 (& middle) "git" 0)
        (reject-v1 (& last) "git" 0))))
  (let
    [ordinary : (Array String 6)
      (array
        ".gitignore"
        ".gitattributes"
        ".gitmodules"
        ".mailmap"
        ".git.txt"
        "git~2")]
    (for [index (iterator.range 0 (length ordinary))]
      (let
        [name : (& ordinary str) (& (array-ref ordinary index))]
        (accept name name (string.string-length name) (component.v1-limits)))))
  (accept (scalar-text 0xad) "" 1 (component.Limits 2 1 0))
  (accept "／＼：" "/\\:" 3 (component.v1-limits))
  (accept "．" "." 1 (component.v1-limits))
  (accept "．．" ".." 2 (component.v1-limits))
  (accept "／git" "/git" 4 (component.v1-limits))
  (accept "Å" "å" 1 (component.v1-limits))
  (accept "Å" "å" 2 (component.v1-limits))
  (accept "Straße" "strasse" 6 (component.v1-limits)))

(define (repeated [text : (& str)] [count : i64]) : String
  (let
    [buf : byte_buf.ByteBuf
      (byte_buf.with-capacity (* count (string.string-length text)))]
    (for [_ (iterator.range 0 count)]
      (set! buf (byte_buf.append-bytes buf (byte_buf.str-as-bytes text))))
    (byte_buf.to-string buf)))

(define (assert-limits) : unit
  (let
    [ascii : String (repeated "a" 255)]
    [over-ascii : String (repeated "a" 256)]
    [over : String (repeated (octets 0xff) 256)]
    [bad : component.AdmissionError
      (reject (& over) "input" 255 (component.v1-limits))]
    [shown : String (repeated "\\xff" 255)]
    [expected : String (string.concat3-borrowed "\"" (& shown) "\"")]
    (accept (& ascii) (& ascii) 255 (component.v1-limits))
    (let
      [_ (reject (& over-ascii) "input" 255 (component.v1-limits))]
      unit)
    (require
      (string.eq (& bad.context) (& expected))
      "bounded full Debug escape")
    (require (= (string.string-length (& bad.context)) 1022) "context maximum")
    (require (= bad.omitted-context-bytes 1) "oversize context omission count"))
  (let
    [prefix : String (repeated "a" 254)]
    [input : String (string.concat (& prefix) "é!")]
    [bad : component.AdmissionError
      (reject (& input) "input" 255 (component.v1-limits))]
    [expected : String (string.concat3-borrowed "\"" (& prefix) "\\xc3\"")]
    (require
      (string.eq (& bad.context) (& expected))
      "diagnostic cutoff splits a scalar by byte")
    (require (= bad.omitted-context-bytes 2) "split scalar omission count"))
  (accept "😀é" "😀é" 3 (component.Limits 6 3 6))
  (let
    [_ (reject "😀é" "input" 5 (component.Limits 5 0 0))]
    [_ (reject "😀é" "utf16" 4 (component.Limits 6 2 6))]
    [_ (reject "é😀" "utf16" 2 (component.Limits 6 2 6))]
    [_ (reject "😀é" "key" 4 (component.Limits 6 3 5))]
    unit)
  (let
    [expanded : String "صلى الله عليه وسلم"]
    [input : String (repeated "ﷺ" 85)]
    [key : String (repeated (& expanded) 85)]
    [size : i64 (string.string-length (& key))]
    [_ (reject (& input) "key" 252 (component.Limits 255 255 (- size 1)))]
    (accept (& input) (& key) 85 (component.v1-limits))
    (accept (& input) (& key) 85 (component.Limits 255 85 size)))
  (let
    [profiles : (Array component.Limits 7)
      (array
        (component.Limits -1 1 1)
        (component.Limits 1 -1 1)
        (component.Limits 1 1 -1)
        (component.Limits 256 255 16384)
        (component.Limits 255 256 16384)
        (component.Limits 255 255 16385)
        (component.Limits 9223372036854775807 1 1))]
    (for [profile (& profiles)]
      (let
        [bad : component.AdmissionError (reject "" "profile" 0 (deref profile))]
        (require
          (string.eq (& bad.context) "")
          "invalid profile has no context")))))

(define (assert-precedence) : unit
  (reject-v1 (octets 97 47 0xff) "forbidden" 1)
  (reject-v1 (octets 0xff 47 97) "InvalidLead" 0)
  (reject-v1 (octets 120 0xe1 47) "InvalidContinuation" 2)
  (reject-v1 (octets 0xcd 0xb8 47) "unassigned" 0)
  (reject-v1 (octets 47 0xcd 0xb8) "forbidden" 0)
  (reject-v1 (octets 0xef 0xbf 0xbf 46) "noncharacter" 0)
  (reject-v1 "con." "trailing" 3)
  (reject-v1 ".git " "trailing" 4)
  (let
    [_ (reject "" "empty" 0 (component.Limits 0 0 0))]
    [_ (reject "a/." "key" 0 (component.Limits 3 3 0))]
    [_ (reject "a/." "forbidden" 1 (component.Limits 3 3 1))]
    [_ (reject "a/." "utf16" 0 (component.Limits 3 0 1))]
    [_
      (reject
        (octets 120 0xef 0xbf 0xbf)
        "noncharacter"
        1
        (component.Limits 4 1 16384))]
    [_
      (reject
        (octets 120 0xcd 0xb8)
        "unassigned"
        1
        (component.Limits 3 1 16384))]
    [_ (reject ".git" "key" 3 (component.Limits 4 4 3))]
    [_ (reject "CON" "utf16" 2 (component.Limits 3 2 16384))]
    [escaped : component.AdmissionError
      (reject
        (octets 0 9 10 13 92 34 27 0xff)
        "forbidden"
        0
        (component.v1-limits))]
    (require
      (string.eq (& escaped.context) "\"\\0\\t\\n\\r\\\\\\\"\\x1b\\xff\"")
      "literal Debug escape oracle")))

(define (assert-key-error-order) : unit
  ;; U+0F73 expands to U+0F71 U+0F72, which reorder before U+0301.
  (let
    [marks : String (octets 0xcc 0x81 0xe0 0xbd 0xb3)]
    [key : String (octets 0xe0 0xbd 0xb1 0xe0 0xbd 0xb2 0xcc 0x81)]
    [_ (reject (& marks) "key" 2 (component.Limits 5 2 6))]
    [_ (reject (& marks) "utf16" 2 (component.Limits 5 1 6))]
    (accept (& marks) (& key) 2 (component.Limits 5 2 8))
    (require
      (string.eq (& marks) (octets 0xcc 0x81 0xe0 0xbd 0xb3))
      "admitted combining marks retain their original order"))
  ;; A sharp-s expands to "ss" before the invalid lead byte is reached.
  (let
    [broken : String (octets 0xc3 0x9f 0xff)]
    [_ (reject (& broken) "key" 0 (component.Limits 3 2 1))]
    [_ (reject (& broken) "InvalidLead" 2 (component.Limits 3 2 2))]
    [slash-first : String (octets 47 0xc3 0x9f 0xff)]
    [_ (reject (& slash-first) "forbidden" 0 (component.Limits 4 3 2))]
    [_ (reject (& slash-first) "forbidden" 0 (component.Limits 4 3 3))]
    ;; At byte two the forbidden slash and the first excess key byte coincide.
    [_ (reject "ß/" "forbidden" 2 (component.Limits 3 2 2))]
    unit))

(define (overwrite! [text : (& str)] [offset : i64] [value : u8]) : unit
  ;; Each caller supplies fresh owned storage with no other live borrow.
  (unsafe
    (ptr-write!
      (ptr-offset (ptr-cast (string-data text) : (MutPtr u8)) offset)
      value)))

(define (assert-ownership) : unit
  (let
    [source : String (string.copy "abc")]
    (match (component.admit (& source) (component.v1-limits))
      [(component.Admitted first)
        (require
          (string.eq (& source) "abc")
          "admission leaves input unchanged")
        (overwrite! (& source) 0 0xff)
        (let
          [failure : component.AdmissionError
            (reject (& source) "InvalidLead" 0 (component.v1-limits))]
          (require
            (string.eq (& source) (octets 0xff 98 99))
            "rejection leaves input unchanged")
          (overwrite! (& source) 0 90)
          (check-admitted (& first) "abc" "abc" 3)
          (require
            (string.eq (& failure.context) "\"\\xffbc\"")
            "owned error context")
          (accept (& source) "zbc" 3 (component.v1-limits)))]
      [_ (io.panic "mutable source fixture must admit")])))

(define (assert-seeded-corpus) : unit
  (let
    [seed : i64 7261]
    (for [trial (iterator.range 0 512)]
      (set! seed (% (+ (* seed 1103515245) 12345) 2147483648))
      (let
        [size : i64 (+ 1 (% seed 255))]
        [offset : i64 (% (/ seed 256) size)]
        [alignment : i64 (% trial 16)]
        [padding : String (repeated "p" alignment)]
        [exact : String (repeated "Q" size)]
        [key : String (repeated "q" size)]
        [buffer : String
          (string.concat3-borrowed (& padding) (& exact) "suffix")]
        (accept
          (string.slice-view (& buffer) alignment size)
          (& key)
          size
          (component.v1-limits))
        (let
          [bad : u8
            (cond [(= (% trial 3) 0) 0xff] [(= (% trial 3) 1) 47] [else 0])]
          (overwrite! (& buffer) (+ alignment offset) bad)
          (reject-v1
            (string.slice-view (& buffer) alignment size)
            (if (= bad 0xff)
              "InvalidLead"
              "forbidden")
            offset)
          (overwrite! (& buffer) (+ alignment offset) 81)
          (require
            (string.eq (string.slice-view (& buffer) alignment size) (& exact))
            "seeded source restoration"))))))

(define (main) : i64
  (assert-utf8)
  (assert-devices)
  (assert-controls)
  (assert-limits)
  (assert-precedence)
  (assert-key-error-order)
  (assert-ownership)
  (assert-seeded-corpus)
  42)