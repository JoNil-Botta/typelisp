;; compiler_embedded_stdlib.tl - Compressed stdlib source fallback: each module's
;; source with its inline tests blanked (#8713) and its non-directive comments
;; stripped while preserving line breaks. The same frame carries the omitted
;; ranges after this projection. Source-facing tools restore the original text.
(import compiler_abort as abort)
(import stdlib.arena)
(import stdlib.byte_buf_core as bytes)
(import stdlib.byte_le)
(cfg test (import compiler_embedded_stdlib_payload_seed as payload))
(cfg (not test) (import compiler_embedded_stdlib_payload as payload))
(import stdlib.iterator)
(import compiler_lzss as lzss)
(import lex as lexer)
(import stdlib.string)
(import stdlib.str_cat_runtime as str_cat)
(import stdlib.text_buf)

(defenum CompilerEmbeddedStdlibSource
  (CompilerEmbeddedStdlibNoSource)
  (CompilerEmbeddedStdlibSomeSource String))

;; The 16 MiB ceiling is far above any individual embedded source module while
;; rejecting corrupt length headers before they can request an unbounded
;; allocation.
(define (compiler-embedded-stdlib-source-limit) : i64
  16777216)

(define (compiler-embedded-stdlib-bytes->string
  [bytes : (& bytes (__tl_dyn-array u8))]) : String
  (if (= (array-length bytes) 0)
    ""
    (let
      [data : (MutPtr u8)
        (unsafe
          (__tl_array-data (deref bytes)))]
      (unsafe
        (string-from-bytes (ptr-cast data : (Ptr u8)) (array-length bytes))))))

;; The shared dictionary every source frame is coded after, expanded on the
;; first lookup into the fixed model's owner arena, which is never released.
(define compiler-embedded-stdlib-dictionary : (__tl_dyn-array
    (__tl_dyn-array u8))
  (__tl_make-array (__tl_dyn-array u8) 1))
(define compiler-embedded-stdlib-dictionary-ready : bool
  false)

(define (compiler-embedded-stdlib-dictionary-ensure!) : unit
  (unless
    compiler-embedded-stdlib-dictionary-ready
    (lzss.compiler-lzss-fixed-model-ensure!)
    (in-arena
      (unsafe
        (arena.from-raw-handle lzss.compiler-lzss-fixed-model-owner))
      (set!
        (array-ref compiler-embedded-stdlib-dictionary 0)
        (compiler-embedded-stdlib-dictionary-decode)))
    (set! compiler-embedded-stdlib-dictionary-ready true)))

(define (compiler-embedded-stdlib-dictionary-decode) : (__tl_dyn-array u8)
  (payload.compiler-embedded-stdlib-payload-with-dictionary
    compiler-embedded-stdlib-dictionary-decode-frame))

(define (compiler-embedded-stdlib-dictionary-decode-frame
  [compressed : (& compressed (__tl_dyn-array u8))]) : (__tl_dyn-array u8)
  (let
    [none : (__tl_dyn-array u8) (__tl_make-array u8 0)]
    (match (lzss.compiler-lzss-decode
      compressed
      (& none)
      (compiler-embedded-stdlib-source-limit))
      [(Ok bytes) bytes]
      [(Err _)
        (abort.compiler-abort
          "tl: compiler_embedded_stdlib.compiler-embedded-stdlib-dictionary-decode: invalid embedded stdlib dictionary\n")
        none])))

(define (compiler-embedded-stdlib-view-prefix) : String
  ";;!tl-embedded-views:")

;; The marker and projected byte count are compiler-owned, before either view.
;; A seed that predates source views emits the compile projection alone;
;; this can still build a successor, and carries no canonical source. The
;; count may be followed by `:` and the original source's fingerprint.
(define (compiler-embedded-stdlib-view-boundary [text : (& str)]) : i64
  (let
    [prefix : String (compiler-embedded-stdlib-view-prefix)]
    [start : i64 (string.string-length (& prefix))]
    [end : i64 (string.index-of-byte text start (cast 10 : u8))]
    (if (not (string.is-string-prefix-at text (& prefix) 0))
      -1
      (let
        [count : i64 0]
        [digits-end : i64 (compiler-embedded-stdlib-view-count-end text end)]
        (when
          (or (<= digits-end start) (> (- digits-end start) 8))
          (abort.compiler-abort
            "tl: invalid embedded stdlib source view header\n"))
        (for [i (iterator.range start digits-end)]
          (let
            [digit : i64 (- (cast (string.string-ref text i) : i64) 48)]
            (when
              (or (< digit 0) (> digit 9))
              (abort.compiler-abort
                "tl: invalid embedded stdlib source view size\n"))
            (set! count (+ (* count 10) digit))))
        (+ end 1 count)))))

;; The end of the header's projected byte count: the `:` before the recorded
;; fingerprint, or the header's line break `end` when none is recorded.
(define (compiler-embedded-stdlib-view-count-end [text : (& str)] [end : i64]) : i64
  (let
    [start : i64 (string.string-length (compiler-embedded-stdlib-view-prefix))]
    [colon : i64 (string.index-of-byte text start (cast 58 : u8))]
    (if (and (>= colon 0) (< colon end))
      colon
      end)))

;; The fingerprint of `src` a source-view header records: its byte length and
;; two independent 64-bit hashes of its bytes, read a word at a time.
(define (compiler-embedded-stdlib-source-fingerprint [src : (& src str)]) : String
  (let
    [n : i64 (string-length src)]
    [words : i64 (shr n 3)]
    [prime1 : u64 (cast -7046029288634856825 : u64)]
    [prime2 : u64 (cast -4417276706812531889 : u64)]
    [prime3 : u64 (cast 1609587929392839161 : u64)]
    [prime4 : u64 (cast -8796714831421723037 : u64)]
    [a : u64 prime3]
    [b : u64 prime4]
    [i : i64 0]
    (while (< i words)
      (let
        [word : u64
          (unsafe
            (ptr-read (ptr-offset (ptr-cast (string-data src) : (Ptr u64)) i)))]
        (set!
          a
          (* (compiler-embedded-stdlib-rotl (+ a (* word prime2)) 31) prime1))
        (set!
          b
          (+
            (* (compiler-embedded-stdlib-rotl (bit-xor b word) 27) prime1)
            prime4)))
      (+= i 1))
    (set! i (shl words 3))
    (while (< i n)
      (let
        [byte : u64 (cast (string.string-ref src i) : u64)]
        (set!
          a
          (*
            (compiler-embedded-stdlib-rotl (bit-xor a (* byte prime3)) 11)
            prime1))
        (set!
          b
          (* (compiler-embedded-stdlib-rotl (+ b (* byte prime1)) 23) prime2)))
      (+= i 1))
    (str_cat.str-cat
      (string.int->string n)
      ":"
      (string.int->string
        (cast
          (compiler-embedded-stdlib-avalanche (bit-xor a (cast n : u64)))
          : i64))
      ":"
      (string.int->string
        (cast (compiler-embedded-stdlib-avalanche (+ b (cast n : u64))) : i64)))))

(define (compiler-embedded-stdlib-rotl [value : u64] [count : i64]) : u64
  (bit-or (shl value count) (shr value (- 64 count))))

;; The xxHash64 final avalanche: every input bit reaches every output bit.
(define (compiler-embedded-stdlib-avalanche [value : u64]) : u64
  (let
    [x1 : u64
      (* (bit-xor value (shr value 33)) (cast -4417276706812531889 : u64))]
    [x2 : u64 (* (bit-xor x1 (shr x1 29)) (cast 1609587929392839161 : u64))]
    (bit-xor x2 (shr x2 32))))

;: The fingerprint a source-view `header` records for its original source,
;: or "" when it records none.
(define (compiler-embedded-stdlib-header-fingerprint [header : (& str)]) : String
  (let
    [end : i64 (string.index-of-byte header 0 (cast 10 : u8))]
    [count-end : i64
      (if (< end 0)
        -1
        (compiler-embedded-stdlib-view-count-end header end))]
    (if (and
      (string.is-string-prefix-at
        header
        (compiler-embedded-stdlib-view-prefix)
        0)
      (>= count-end 0)
      (< count-end end))
      (string.substring header (+ count-end 1) (- (- end count-end) 1))
      "")))

;; What a caller asks of one embedded module's compressed frame.
(defenum CompilerEmbeddedStdlibPayloadQuery
  (CompilerEmbeddedStdlibPayloadPresence)
  (CompilerEmbeddedStdlibPayloadFingerprint)
  (CompilerEmbeddedStdlibPayloadView bool))

(defenum CompilerEmbeddedStdlibPayloadAnswer
  (CompilerEmbeddedStdlibPayloadMissing)
  (CompilerEmbeddedStdlibPayloadPresent)
  (CompilerEmbeddedStdlibPayloadRecorded String)
  (CompilerEmbeddedStdlibPayloadSource String))

(define (compiler-embedded-stdlib-payload-answer
  [compressed : (& compressed (__tl_dyn-array u8))]
  [query : CompilerEmbeddedStdlibPayloadQuery]) : CompilerEmbeddedStdlibPayloadAnswer
  (match query
    [(CompilerEmbeddedStdlibPayloadPresence)
      (CompilerEmbeddedStdlibPayloadPresent)]
    [(CompilerEmbeddedStdlibPayloadFingerprint)
      (CompilerEmbeddedStdlibPayloadRecorded
        (compiler-embedded-stdlib-header-fingerprint
          (& (compiler-embedded-stdlib-frame-header compressed))))]
    [(CompilerEmbeddedStdlibPayloadView canonical?)
      (match (compiler-embedded-stdlib-source-view compressed canonical?)
        [(CompilerEmbeddedStdlibSomeSource source)
          (CompilerEmbeddedStdlibPayloadSource source)]
        [(CompilerEmbeddedStdlibNoSource)
          (CompilerEmbeddedStdlibPayloadMissing)])]))

;; The payload table's query chain. Each module's frame is read through a
;; borrow of its immutable buffer, so callers' effect summaries record no
;; payload global as written.
(payload.compiler-embedded-stdlib-payload-define-query
  compiler-embedded-stdlib-payload-answer
  CompilerEmbeddedStdlibPayloadQuery
  CompilerEmbeddedStdlibPayloadAnswer
  (CompilerEmbeddedStdlibPayloadMissing))

;: Whether `src` is byte for byte the source the embedded module `suffix` was
;: built from, by the fingerprint its frame header records, decoding nothing
;: past that header. False when the frame records no fingerprint.
(define (compiler-embedded-stdlib-source-matches-recorded?
  [suffix : String]
  [src : (& src str)]) : bool
  (match (compiler-embedded-stdlib-payload-query
    (& suffix)
    (CompilerEmbeddedStdlibPayloadFingerprint))
    [(CompilerEmbeddedStdlibPayloadRecorded recorded)
      (and
        (> (string.string-length (& recorded)) 0)
        (string.eq
          (& recorded)
          (& (compiler-embedded-stdlib-source-fingerprint src))))]
    [_ false]))

(define (compiler-embedded-stdlib-prefix-size) : i64
  (+ (string.string-length (compiler-embedded-stdlib-view-prefix)) 60))

;; Records after the projection are (projected offset, byte length), two
;; little-endian u32 fields, followed by that many original source bytes.
;; The projection retains only the line breaks in each omitted range.
(define (compiler-embedded-stdlib-restore-source
  [frame : (& frame (__tl_dyn-array u8))]
  [text : (& text str)]
  [start : i64]
  [boundary : i64]) : String
  (let
    [out : text_buf.TextBuf (text_buf.empty)]
    [total : i64 (array-length frame)]
    [patch : i64 boundary]
    [copied : i64 start]
    (while (< patch total)
      (when
        (< (- total patch) 8)
        (abort.compiler-abort "tl: truncated embedded stdlib source record\n"))
      (let
        [at : i64 (+ start (byte_le.read-u32 frame patch))]
        [len : i64 (byte_le.read-u32 frame (+ patch 4))]
        [body : i64 (+ patch 8)]
        (when
          (or (< at copied) (> at boundary) (<= len 0) (> len (- total body)))
          (abort.compiler-abort "tl: invalid embedded stdlib source record\n"))
        (let
          [omitted : String (string.substring text body len)]
          [next : i64
            (+ at (compiler-embedded-stdlib-line-break-count (& omitted)))]
          (when
            (> next boundary)
            (abort.compiler-abort
              "tl: embedded stdlib source record exceeds projection\n"))
          (text_buf.append! out (string.substring text copied (- at copied)))
          (text_buf.append! out omitted)
          (set! copied next)
          (set! patch (+ body len)))))
    (text_buf.append! out (string.substring text copied (- boundary copied)))
    (text_buf.render out)))

;; The decoded start of the frame `compressed`, long enough to hold its
;; whole source-view header.
(define (compiler-embedded-stdlib-frame-header
  [compressed : (& compressed (__tl_dyn-array u8))]) : String
  (compiler-embedded-stdlib-dictionary-ensure!)
  (match (lzss.compiler-lzss-decode-frame-prefix
    compressed
    (& (array-ref compiler-embedded-stdlib-dictionary 0))
    (compiler-embedded-stdlib-source-limit)
    (compiler-embedded-stdlib-prefix-size))
    [(Ok prefix) (compiler-embedded-stdlib-bytes->string (& prefix))]
    [(Err _)
      (abort.compiler-abort "tl: invalid embedded stdlib source payload\n")
      ""]))

(define (compiler-embedded-stdlib-source-view
  [compressed : (& compressed (__tl_dyn-array u8))]
  [canonical? : bool]) : CompilerEmbeddedStdlibSource
  (let
    [limit : i64 (compiler-embedded-stdlib-source-limit)]
    [header : String (compiler-embedded-stdlib-frame-header compressed)]
    [boundary : i64 (compiler-embedded-stdlib-view-boundary (& header))]
    (when
      (and canonical? (< boundary 0))
      (return (CompilerEmbeddedStdlibNoSource)))
    (match (if (or canonical? (< boundary 0))
      (lzss.compiler-lzss-decode
        compressed
        (& (array-ref compiler-embedded-stdlib-dictionary 0))
        limit)
      (lzss.compiler-lzss-decode-frame-prefix
        compressed
        (& (array-ref compiler-embedded-stdlib-dictionary 0))
        limit
        boundary))
      [(Ok bytes)
        (let
          [text : String (compiler-embedded-stdlib-bytes->string (& bytes))]
          [size : i64 (string.string-length (& text))]
          (when
            (> boundary size)
            (abort.compiler-abort "tl: truncated embedded stdlib source view\n"))
          (CompilerEmbeddedStdlibSomeSource
            (if (< boundary 0)
              text
              (let
                [start : i64
                  (+ (string.index-of-byte (& header) 0 (cast 10 : u8)) 1)]
                (if canonical?
                  (compiler-embedded-stdlib-restore-source
                    (& bytes)
                    (& text)
                    start
                    boundary)
                  (string.substring (& text) start (- boundary start)))))))]
      [(Err _)
        (abort.compiler-abort "tl: invalid embedded stdlib source payload\n")
        (CompilerEmbeddedStdlibNoSource)])))

(define (compiler-embedded-stdlib-lookup-view
  [suffix : String]
  [canonical? : bool]) : CompilerEmbeddedStdlibSource
  (match (compiler-embedded-stdlib-payload-query
    (& suffix)
    (CompilerEmbeddedStdlibPayloadView canonical?))
    [(CompilerEmbeddedStdlibPayloadSource source)
      (CompilerEmbeddedStdlibSomeSource source)]
    [_ (CompilerEmbeddedStdlibNoSource)]))

(define (compiler-embedded-stdlib-lookup [suffix : String]) : CompilerEmbeddedStdlibSource
  (compiler-embedded-stdlib-lookup-view suffix false))

;; Whether `suffix` names an embedded module, from the payload table alone:
;; presence checks need no decoded source.
(define (compiler-embedded-stdlib-contains? [suffix : String]) : bool
  (match (compiler-embedded-stdlib-payload-query
    (& suffix)
    (CompilerEmbeddedStdlibPayloadPresence))
    [(CompilerEmbeddedStdlibPayloadMissing) false]
    [_ true]))

(define (compiler-embedded-stdlib-suffix-count) : i64
  (payload.compiler-embedded-stdlib-payload-suffix-count))

(define (compiler-embedded-stdlib-suffix-at [index : i64]) : String
  (payload.compiler-embedded-stdlib-payload-suffix-at index))

;; Whether `c` ends an atom: whitespace or one of `()[]";'`,`. Most source
;; bytes are letters, past `;`, so they take the three-compare branch.
(define (compiler-embedded-stdlib-delimiter? [c : char]) : bool
  (if (> c ';')
    (or (= c '[') (= c ']') (= c '`'))
    (or
      (lexer.is-space c)
      (= c '(')
      (= c ')')
      (= c '"')
      (= c ';')
      (= c '\'')
      (= c ','))))

;; The end of the atom starting at `start`: the first delimiter, or `n`.
(define (compiler-embedded-stdlib-atom-end
  [src : (& src str)]
  [start : i64]
  [n : i64]) : i64
  (let
    [j : i64 start]
    [keep : bool true]
    (while (and keep (< j n))
      (if (compiler-embedded-stdlib-delimiter? (string.string-ref src j))
        (set! keep false)
        (+= j 1)))
    j))

;; Whether the atom at `start..end` of `src` is exactly `text`.
(define (compiler-embedded-stdlib-atom-is?
  [src : (& src str)]
  [start : i64]
  [end : i64]
  [text : (& text str)]) : bool
  (if (= (- end start) (string-length text))
    (string.is-string-prefix-at src text start)
    false))

;; The index of the first byte at or after `start` that is not whitespace.
(define (compiler-embedded-stdlib-skip-space
  [src : (& src str)]
  [start : i64]
  [n : i64]) : i64
  (let
    [j : i64 start]
    [keep : bool true]
    (while (and keep (< j n))
      (if (lexer.is-space (string.string-ref src j))
        (+= j 1)
        (set! keep false)))
    j))

;; The end of the comment whose `;` precedes `start`: its line break, or `n`.
(define (compiler-embedded-stdlib-comment-end
  [src : (& src str)]
  [start : i64]
  [n : i64]) : i64
  (let
    [newline : i64 (string.index-of-byte src start (cast 10 : u8))]
    (if (< newline 0)
      n
      newline)))

;; Whether the comment at `start..end` of `src` (from its first `;` to its
;; line break) is strippable (prose or `;:`/`;#` doc comment). A `name:`
;; directive on a `;`/`;;` comment such as `lint-allow:` or `doctest-exit:` is
;; kept.
(define (compiler-embedded-stdlib-prose-comment?
  [src : (& src str)]
  [start : i64]
  [end : i64]) : bool
  (let
    [j : i64 (+ start 1)]
    (if (and
      (< j end)
      (or (= (string.string-ref src j) ':') (= (string.string-ref src j) '#')))
      true
      (begin
        (while (and (< j end) (= (string.string-ref src j) ';'))
          (+= j 1))
        (while (and (< j end) (= (string.string-ref src j) ' '))
          (+= j 1))
        (let
          [k : i64 j]
          (while (and
            (< k end)
            (let
              [c : char (string.string-ref src k)]
              (or
                (and (>= c 'a') (<= c 'z'))
                (and (> k j) (>= c '0') (<= c '9'))
                (and (> k j) (= c '-')))))
            (+= k 1))
          (not (and (> k j) (< k end) (= (string.string-ref src k) ':'))))))))

;; What the top-level form whose `(` precedes `start` is: 1 an inline
;; `(test ...)`, 2 a `(cfg test ...)` (blanked only with exactly one body), 0
;; anything else.
(define (compiler-embedded-stdlib-inline-test-head
  [src : (& src str)]
  [start : i64]
  [n : i64]) : i64
  (let
    [head : i64 (compiler-embedded-stdlib-skip-space src start n)]
    [head-end : i64 (compiler-embedded-stdlib-atom-end src head n)]
    (cond
      [(compiler-embedded-stdlib-atom-is? src head head-end "test") 1]
      [(compiler-embedded-stdlib-atom-is? src head head-end "cfg")
        (let
          [predicate : i64 (compiler-embedded-stdlib-skip-space src head-end n)]
          (if (compiler-embedded-stdlib-atom-is?
            src
            predicate
            (compiler-embedded-stdlib-atom-end src predicate n)
            "test")
            2
            0))]
      [else 0])))

;; What the payload drops from a source, as byte ranges whose line breaks
;; alone are kept: each top-level inline test, every `(test ...)` form and
;; every `(cfg test BODY)` form with exactly one body (#8713); and each
;; non-directive comment (prose or `;:`/`;#` doc) outside those forms along
;; with its immediately preceding horizontal whitespace before its line break.
(defenum CompilerEmbeddedStdlibTestRanges
  ;; The lexer's scanners reject a string or character literal, or the
  ;; brackets do not balance: nothing is blanked.
  (Unscannable)
  ;; Each range's first and last byte, flattened in source order, and how
  ;; many ranges there are.
  (Ranges (__tl_dyn-array i64) i64))

(define (compiler-embedded-stdlib-ranges-push
  [ranges : (__tl_dyn-array i64)]
  [count : i64]
  [start : i64]
  [end : i64]) : (__tl_dyn-array i64)
  (let
    [out : (__tl_dyn-array i64)
      (if (< (+ (* count 2) 1) (array-length ranges))
        ranges
        (let
          [grown : (__tl_dyn-array i64)
            (__tl_make-array i64 (* (array-length ranges) 2))]
          (for [k (iterator.range 0 (* count 2))]
            (set! (array-ref grown k) (array-ref ranges k)))
          grown))]
    (set! (array-ref out (* count 2)) start)
    (set! (array-ref out (+ (* count 2) 1)) end)
    out))

;; One pass over `src` that finds what its payload drops. Strings, character
;; literals and comments are skipped with the lexer's own scanners, so a `(test`
;; inside one is not a form. A strippable comment (prose or `;:`/`;#` doc) is
;; dropped along with its preceding horizontal whitespace only outside any form
;; that may yet be blanked, so the ranges stay in order and disjoint and every
;; kept token retains its exact line and column.
(define (compiler-embedded-stdlib-inline-test-ranges [src : (& src str)]) : CompilerEmbeddedStdlibTestRanges
  (let
    [n : i64 (string-length src)]
    [i : i64 0]
    [line-start : i64 0]
    [line-has-code : bool false]
    [depth : i64 0]
    [start : i64 -1]
    [kind : i64 0]
    [elements : i64 0]
    [valid : bool true]
    [ranges : (__tl_dyn-array i64) (__tl_make-array i64 16)]
    [count : i64 0]
    (while (and valid (< i n))
      (let
        [c : char (string.string-ref src i)]
        (cond
          [(not (compiler-embedded-stdlib-delimiter? c))
            (set! line-has-code true)
            (when (= depth 1) (+= elements 1))
            (set! i (compiler-embedded-stdlib-atom-end src (+ i 1) n))]
          [(lexer.is-space c)
            (let
              [j : i64 i]
              (while (and (< j n) (lexer.is-space (string.string-ref src j)))
                (when
                  (= (string.string-ref src j) '\n')
                  (set! line-start (+ j 1))
                  (set! line-has-code false))
                (+= j 1))
              (set! i j))]
          [(= c ';')
            (let
              [end : i64 (compiler-embedded-stdlib-comment-end src (+ i 1) n)]
              [cut : i64
                (if (and (> end i) (= (string.string-ref src (- end 1)) '\r'))
                  (- end 1)
                  end)]
              (when
                (and
                  (or (= depth 0) (= kind 0))
                  (compiler-embedded-stdlib-prose-comment? src i cut))
                (let
                  [drop-start : i64
                    (if (not line-has-code)
                      line-start
                      (let
                        [ws : i64 i]
                        (while (and
                          (> ws line-start)
                          (let
                            [prev : char (string.string-ref src (- ws 1))]
                            (or (= prev ' ') (= prev '\t'))))
                          (-= ws 1))
                        ws))]
                  (when
                    (> cut drop-start)
                    (set!
                      ranges
                      (compiler-embedded-stdlib-ranges-push
                        ranges
                        count
                        drop-start
                        (- cut 1)))
                    (+= count 1))))
              (set! i end))]
          [(= c '"')
            (set! line-has-code true)
            (when (= depth 1) (+= elements 1))
            (match (lexer.scan-str-end-result src (+ i 1) n)
              [(Ok end) (set! i (+ end 1))]
              [(Err _) (set! valid false)])]
          [(= c '\'')
            (set! line-has-code true)
            (match (lexer.apostrophe-char-literal-result src i n)
              [(Ok _ end)
                (when (= depth 1) (+= elements 1))
                (set! i end)]
              [(No) (+= i 1)]
              [(Err _ _) (set! valid false)])]
          [(= c '`')
            (set! line-has-code true)
            (+= i 1)]
          [(= c ',')
            (set! line-has-code true)
            (if (and (< (+ i 1) n) (= (string.string-ref src (+ i 1)) '@'))
              (+= i 2)
              (+= i 1))]
          [(or (= c '(') (= c '['))
            (set! line-has-code true)
            (when (= depth 1) (+= elements 1))
            (when
              (and (= depth 0) (= c '('))
              (set! start i)
              (set!
                kind
                (compiler-embedded-stdlib-inline-test-head src (+ i 1) n))
              (set! elements 0))
            (+= depth 1)
            (+= i 1)]
          [else
            (set! line-has-code true)
            (-= depth 1)
            (cond
              [(< depth 0) (set! valid false)]
              [(and (= depth 0) (>= start 0))
                (when
                  (or (= kind 1) (and (= kind 2) (= elements 3)))
                  (set!
                    ranges
                    (compiler-embedded-stdlib-ranges-push ranges count start i))
                  (+= count 1))
                (set! start -1)]
              [else unit])
            (+= i 1)])))
    (if (and valid (= depth 0))
      (Ranges ranges count)
      (Unscannable))))

;; The source a module's payload embeds. Each top-level inline test is
;; replaced by the line breaks it contained: every `(test ...)` form and every
;; `(cfg test BODY)` form with exactly one body. Each non-directive comment
;; (prose, `;:` or `;#` doc) outside those forms is dropped along with its
;; immediately preceding horizontal whitespace while keeping `\r`/`\n` line
;; breaks; `name:` directives (`lint-allow:`, `doctest-exit:`, etc.) are kept
;; whole. All other bytes are kept. Tokens retain their line numbers, while
;; a range removed earlier on the same line shifts their columns. A source
;; the lexer's scanners reject, or one whose brackets do not balance, is
;; returned unchanged.
(define (compiler-embedded-stdlib-pack-source
  [src : (& src str)]
  [projection : String]
  [patch : String]) : String
  (str_cat.str-cat
    (compiler-embedded-stdlib-view-prefix)
    (string.int->string (string.string-length (& projection)))
    ":"
    (compiler-embedded-stdlib-source-fingerprint src)
    "\n"
    projection
    patch))

(define (compiler-embedded-stdlib-omission-retains-byte? [b : char]) : bool
  (or (= b '\n') (= b '\r')))

(define (compiler-embedded-stdlib-project [src : String] [pack? : bool]) : String
  (match (compiler-embedded-stdlib-inline-test-ranges (& src))
    [(Unscannable)
      (if pack?
        (compiler-embedded-stdlib-pack-source (& src) (string.copy (& src)) "")
        src)]
    [(Ranges ranges count)
      (let
        [n : i64 (string-length (& src))]
        [out : text_buf.TextBuf (text_buf.empty)]
        [patch : bytes.ByteBufBuilder (bytes.byte-buf-builder-new)]
        [copied : i64 0]
        (for [k (iterator.range 0 count)]
          (let
            [start : i64 (array-ref ranges (* k 2))]
            [end : i64 (+ (array-ref ranges (+ (* k 2) 1)) 1)]
            (text_buf.append!
              out
              (string.substring (& src) copied (- start copied)))
            (when
              pack?
              (byte_le.push-u32! (&mut patch) out.len)
              (byte_le.push-u32! (&mut patch) (- end start))
              (bytes.byte-buf-builder-append-string
                (&mut patch)
                (string.substring (& src) start (- end start))))
            (for [j (iterator.range start end)]
              (let
                [b : char (string.string-ref (& src) j)]
                (when
                  (compiler-embedded-stdlib-omission-retains-byte? b)
                  (text_buf.append! out (string.substring (& src) j 1)))))
            (set! copied end)))
        (text_buf.append! out (string.substring (& src) copied (- n copied)))
        (let
          [projection : String (text_buf.render out)]
          (if pack?
            (compiler-embedded-stdlib-pack-source
              (& src)
              projection
              (bytes.byte-buf-builder-finish-string (& patch)))
            projection)))]))

(define (compiler-embedded-stdlib-payload-source [src : String]) : String
  (compiler-embedded-stdlib-project src false))

(define (compiler-embedded-stdlib-source-views [source : (& str)]) : String
  (compiler-embedded-stdlib-project (string.copy source) true))

;; Whether `left[left-start, left-start + len)` equals `right[right-start,
;; right-start + len)`. The left span must lie inside `left`; a right span past
;; the end of `right` is unequal.
(define (compiler-embedded-stdlib-span-eq?
  [left : (& left str)]
  [left-start : i64]
  [right : (& right str)]
  [right-start : i64]
  [len : i64]) : bool
  (if (> (+ right-start len) (string-length right))
    false
    (unsafe
      (let
        [lp : (Ptr u8) (ptr-offset (string-data left) left-start)]
        [rp : (Ptr u8) (ptr-offset (string-data right) right-start)]
        (string.string-bytes-eq lp rp len)))))

;: The parts of `src` its payload form drops: each dropped range's first byte
;: and exact text, in source order. With the payload form they determine `src`
;: exactly, so a batch keeps them, not the whole text, as the proof that a
;: module matched its embedded copy (#8765).
(defstruct CompilerEmbeddedStdlibDroppedSpans
  (starts (__tl_dyn-array i64))
  (texts (__tl_dyn-array String))
  (count i64))

(defenum CompilerEmbeddedStdlibMaybeDropped
  (NoDropped)
  (SomeDropped CompilerEmbeddedStdlibDroppedSpans))

(define (compiler-embedded-stdlib-dropped-spans [src : (& src str)]) : CompilerEmbeddedStdlibMaybeDropped
  (match (compiler-embedded-stdlib-inline-test-ranges src)
    [(Unscannable) (NoDropped)]
    [(Ranges ranges count)
      (let
        [starts : (__tl_dyn-array i64) (__tl_make-array i64 count)]
        [texts : (__tl_dyn-array String) (__tl_make-array String count)]
        (for [k (iterator.range 0 count)]
          (let
            [start : i64 (array-ref ranges (* k 2))]
            [end : i64 (array-ref ranges (+ (* k 2) 1))]
            (set! (array-ref starts k) start)
            (set!
              (array-ref texts k)
              (string.substring src start (+ (- end start) 1)))))
        (SomeDropped (CompilerEmbeddedStdlibDroppedSpans starts texts count)))]))

(define (compiler-embedded-stdlib-line-break-count [text : (& text str)]) : i64
  (let
    [n : i64 (string-length text)]
    [breaks : i64 0]
    (for [j (iterator.range 0 n)]
      (let
        [b : char (string.string-ref text j)]
        (when (compiler-embedded-stdlib-omission-retains-byte? b) (+= breaks 1))))
    breaks))

;: Whether `src` is exactly the text `dropped` was taken from, given that
;: text's payload form `blanked`: the payload keeps a dropped range's line
;: breaks only, so the text is `blanked`'s kept spans interleaved with the
;: dropped texts at their starts. Compared in place, a word at a time, with no
;: scan of `src`.
(define (compiler-embedded-stdlib-source-matches-dropped?
  [src : (& src str)]
  [blanked : (& blanked str)]
  [dropped : (& dropped CompilerEmbeddedStdlibDroppedSpans)]) : bool
  (let
    [n : i64 (string-length src)]
    [m : i64 (string-length blanked)]
    [copied : i64 0]
    [at : i64 0]
    [k : i64 0]
    [ok : bool true]
    (while (and ok (< k dropped.count))
      (let
        [start : i64 (array-ref dropped.starts k)]
        [len : i64 (string-length (& (array-ref dropped.texts k)))]
        [kept : i64 (- start copied)]
        ;; The dropped text first: its bound check keeps `start` inside `src`.
        (if (and
          (>= kept 0)
          (compiler-embedded-stdlib-span-eq?
            (& (array-ref dropped.texts k))
            0
            src
            start
            len)
          (compiler-embedded-stdlib-span-eq? src copied blanked at kept))
          (begin
            (set!
              at
              (+
                at
                kept
                (compiler-embedded-stdlib-line-break-count
                  (& (array-ref dropped.texts k)))))
            (set! copied (+ start len)))
          (set! ok false)))
      (+= k 1))
    (and
      ok
      (= (+ at (- n copied)) m)
      (compiler-embedded-stdlib-span-eq? src copied blanked at (- n copied)))))

;: Whether `src` as its payload embeds it equals `blanked`, without building
;: that text (#8731): each kept span of `src` is compared in place against
;: `blanked` a word at a time, and each dropped range's line breaks byte by
;: byte. It answers exactly what comparing
;: (compiler-embedded-stdlib-payload-source src) with `blanked` answers.
(define (compiler-embedded-stdlib-source-matches-blanked?
  [src : (& src str)]
  [blanked : (& blanked str)]) : bool
  (match (compiler-embedded-stdlib-inline-test-ranges src)
    [(Unscannable) (string.eq src blanked)]
    [(Ranges ranges count)
      (let
        [n : i64 (string-length src)]
        [m : i64 (string-length blanked)]
        [copied : i64 0]
        [at : i64 0]
        [k : i64 0]
        [ok : bool true]
        (while (and ok (< k count))
          (let
            [start : i64 (array-ref ranges (* k 2))]
            [end : i64 (array-ref ranges (+ (* k 2) 1))]
            [kept : i64 (- start copied)]
            [j : i64 start]
            (if (compiler-embedded-stdlib-span-eq? src copied blanked at kept)
              (+= at kept)
              (set! ok false))
            (while (and ok (<= j end))
              (let
                [b : char (string.string-ref src j)]
                (when
                  (compiler-embedded-stdlib-omission-retains-byte? b)
                  (if (< at m)
                    (if (= (string.string-ref blanked at) b)
                      (+= at 1)
                      (set! ok false))
                    (set! ok false))))
              (+= j 1))
            (set! copied (+ end 1)))
          (+= k 1))
        (if ok
          (and
            (= (+ at (- n copied)) m)
            (compiler-embedded-stdlib-span-eq?
              src
              copied
              blanked
              at
              (- n copied)))
          false))]))