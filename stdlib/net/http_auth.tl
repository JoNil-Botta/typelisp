;# Bounded, scheme-independent parsing of WWW-Authenticate (RFC 9110 §11).
;#
;# Pass a checked response head from `stdlib.net.http_head_codec`. Challenges
;# and their parameters retain field order. Scheme and parameter names are
;# lowercase ASCII. Token68 and token values retain case and quoted values
;# have quoted-pair escapes removed. Output bytes live in the active arena.
;#
;# ```typelisp run
;# ;; doctest-exit: 0
;# (import stdlib.byte_buf)
;# (import stdlib.net.http_auth)
;# (import stdlib.net.http_head_codec as codec)
;# (import stdlib.string)
;# (define (main) : i64
;#   (let
;#     [wire : String "HTTP/1.1 401 Unauthorized\r\nWWW-Authenticate: Example realm=\"demo\"\r\n\r\n"]
;#     [parser : codec.HttpResponseParser
;#       (codec.response-parser-default (HttpResponseToOther) (HttpConnectDenied))]
;#     (match (codec.response-parser-feed parser (byte_buf.str-as-bytes (& wire)))
;#       [(HttpResponseFeedComplete head _)
;#         (match (http_auth.parse-challenges (& head) (http_auth.default-auth-limits))
;#           [(OkHttpAuthParse challenges)
;#             (if (= (http_auth.challenge-count (& challenges)) 1)
;#               (let
;#                 [challenge (http_auth.challenge-ref (& challenges) 0)]
;#                 [scheme (byte_buf.bytes-to-string (byte_buf.as-bytes (& challenge.scheme)))]
;#                 [expected : String "example"]
;#                 (if (string.eq (& scheme) (& expected)) 0 1))
;#               1)]
;#           [(ErrHttpAuthParse _) 1])]
;#       [_ 1])))
;# ```
(import stdlib.byte_buf)
(import stdlib.net.http_head_codec)
(import stdlib.net.http_types)
(import stdlib.vector)

;: Inclusive, nonnegative bounds. Field bytes measure each trimmed
;: WWW-Authenticate value. Token bytes include token68 padding and the wire
;: contents of quoted strings (including escapes, excluding quotes). Retained
;: bytes count names and decoded values. Work units charge one per header,
;: eight per matching field byte, and one plus twice the name length per
;: equal-length duplicate check (one unit for unequal lengths).
(defstruct HttpAuthLimits
  (max-field-bytes i64)
  (max-challenges i64)
  (max-params-per-challenge i64)
  (max-token-bytes i64)
  (max-retained-bytes i64)
  (max-work i64))

;: Conservative bounds for ordinary responses.
(define (default-auth-limits) : HttpAuthLimits
  (HttpAuthLimits 8192 32 32 4096 16384 262144))

;: One ordered parameter. The value is data for the caller.
(defstruct HttpAuthParam
  (name byte_buf.ByteBuf)
  (value byte_buf.ByteBuf))

(import (vector.vector HttpAuthParam core) as params)

;: One checked challenge, including unrecognized schemes. A nonempty
;: `token68` excludes parameters. A bare challenge has neither.
(defstruct HttpAuthChallenge
  (scheme byte_buf.ByteBuf)
  (token68 byte_buf.ByteBuf)
  (parameters params.Vec))

(import (vector.vector HttpAuthChallenge core) as challenges)

;: Ordered collection of checked challenges.
(defstruct HttpAuthChallenges
  (items challenges.Vec))

;: Stable syntax and limit categories.
(defenum HttpAuthErrorKind
  (HttpAuthInvalidLimits)
  (HttpAuthSyntax)
  (HttpAuthDuplicateParam)
  (HttpAuthFieldTooLong)
  (HttpAuthTooManyChallenges)
  (HttpAuthTooManyParams)
  (HttpAuthTokenTooLong)
  (HttpAuthRetainedLimit)
  (HttpAuthWorkLimit))

;: The zero-based header index in the checked head and byte offset in its
;: trimmed value. An offset may point to the end of the value. Invalid limits
;: use index -1 and offset 0. No error retains peer text.
(defstruct HttpAuthError
  (kind HttpAuthErrorKind)
  (field-index i64)
  (offset i64))

;: A complete list or a redacted error.
(defenum HttpAuthParseResult
  (OkHttpAuthParse HttpAuthChallenges)
  (ErrHttpAuthParse HttpAuthError))

;: Number of challenges in the parsed list.
(define (challenge-count [list : (& list HttpAuthChallenges)]) : i64
  (challenges.len (& list.items)))

;: Borrow challenge `index`, where `0 <= index < challenge-count`.
(define (challenge-ref [list : (& list HttpAuthChallenges)] [index : i64]) : (&
    list
    HttpAuthChallenge)
  (let
    [items : (& list (Slice HttpAuthChallenge))
      (challenges.view (& list.items))]
    (& (array-ref items index))))

;: Number of parameters in a challenge.
(define (param-count [challenge : (& challenge HttpAuthChallenge)]) : i64
  (params.len (& challenge.parameters)))

;: Borrow parameter `index`, where `0 <= index < param-count`.
(define (param-ref [challenge : (& challenge HttpAuthChallenge)] [index : i64]) : (&
    challenge
    HttpAuthParam)
  (let
    [items : (& challenge (Slice HttpAuthParam))
      (params.view (& challenge.parameters))]
    (& (array-ref items index))))

;: Parser state shared by all matching fields in one response head.
(defstruct AuthBudget
  (limits HttpAuthLimits)
  (retained-left i64)
  (work-left i64)
  (field-index i64))

;: Result of a parser step that only updates parser state.
(defenum AuthStep
  (OkAuth unit)
  (ErrAuth HttpAuthError))

;: Source span and decoded byte count of a validated parameter value.
;: For quoted strings the span excludes the delimiters.
(defstruct AuthValue
  (start i64)
  (end i64)
  (decoded-size i64)
  (quoted bool))

;: Allocation-free result of scanning a parameter value.
(defenum AuthValueResult
  (OkAuthValue AuthValue)
  (ErrAuthValue HttpAuthError))

;: Create an error using the field index of the current parse.
(define (auth-error
  [budget : (& budget AuthBudget)]
  [kind : HttpAuthErrorKind]
  [offset : i64]) : HttpAuthError
  (HttpAuthError kind budget.field-index offset))

;: Validate the inclusive input, output, and work bounds.
(define (auth-limits-valid? [limits : (& limits HttpAuthLimits)]) : bool
  (and
    (>= limits.max-field-bytes 0)
    (>= limits.max-challenges 0)
    (>= limits.max-params-per-challenge 0)
    (>= limits.max-token-bytes 0)
    (>= limits.max-retained-bytes 0)
    (>= limits.max-work 0)))

;: Charge retained bytes before allocating the corresponding storage.
(define (reserve-bytes!
  [budget : (&mut budget AuthBudget)]
  [size : i64]
  [offset : i64]) : AuthStep
  (when
    (> size budget.retained-left)
    (return (ErrAuth (auth-error (& budget) (HttpAuthRetainedLimit) offset))))
  (set! budget.retained-left (- budget.retained-left size))
  (OkAuth unit))

;: Reject a token or quoted span at its first byte beyond the limit.
(define (check-token-size
  [budget : (& budget AuthBudget)]
  [start : i64]
  [end : i64]) : AuthStep
  (if (> (- end start) budget.limits.max-token-bytes)
    (ErrAuth
      (auth-error
        budget
        (HttpAuthTokenTooLong)
        (+ start budget.limits.max-token-bytes)))
    (OkAuth unit)))

;: Copy a checked identifier while folding uppercase ASCII.
(define (normalized-name [value : (& value bytes)] [start : i64] [end : i64]) : byte_buf.ByteBuf
  (let
    [out : byte_buf.ByteBuf (byte_buf.with-capacity (- end start))]
    [pos : i64 start]
    (while (< pos end)
      (set!
        out
        (byte_buf.push
          out
          (http_types.ascii-lower (byte_buf.bytes-ref value pos))))
      (+= pos 1))
    out))

;: Test the token68 alphabet before any trailing padding.
(define (token68-byte? [byte : u8]) : bool
  (let
    [code : i64 (cast byte : i64)]
    (or
      (and (>= code 48) (<= code 57))
      (and (>= code 65) (<= code 90))
      (and (>= code 97) (<= code 122))
      (= code 45)
      (= code 46)
      (= code 95)
      (= code 126)
      (= code 43)
      (= code 47))))

;: End of a complete token68, or -1 if the payload needs auth-param parsing.
(define (token68-end [value : (& value bytes)] [start : i64]) : i64
  (let
    [end : i64 start]
    (while (token68-byte? (byte_buf.bytes-get value end 0))
      (+= end 1))
    (when (= end start) (return -1))
    (while (= (byte_buf.bytes-get value end 0) 61)
      (+= end 1))
    ; A terminal value such as "name=" fits token68. With bytes after the
    ; padding, auth-param parsing must supply the name and value instead.
    (let
      [after : i64 (http_head_codec.skip-ows value end)]
      (if (or
        (= after (byte_buf.bytes-length value))
        (= (byte_buf.bytes-get value after 0) 44))
        end
        -1))))

;: Test the bytes allowed in quoted pairs. The scanner handles the unescaped
;: quote and backslash separately.
(define (quoted-payload-byte? [byte : u8]) : bool
  (or (= byte 9) (and (>= byte 32) (!= byte 127))))

;: Validate a token or quoted string and determine its decoded length.
(define (scan-auth-value
  [value : (& value bytes)]
  [start : i64]
  [budget : (& budget AuthBudget)]) : AuthValueResult
  (unless
    (= (byte_buf.bytes-get value start 0) 34)
    (let
      [end : i64 (http_head_codec.skip-token value start)]
      (when
        (= end start)
        (return (ErrAuthValue (auth-error budget (HttpAuthSyntax) start))))
      (try (check-token-size budget start end))
      (return (OkAuthValue (AuthValue start end (- end start) false)))))
  (let
    [content : i64 (+ start 1)]
    [pos : i64 content]
    [size : i64 0]
    (while (< pos (byte_buf.bytes-length value))
      (let
        [byte : u8 (byte_buf.bytes-ref value pos)]
        (when
          (= byte 34)
          (return (OkAuthValue (AuthValue content pos size true))))
        (when (= byte 92) (+= pos 1))
        (unless
          (quoted-payload-byte? (byte_buf.bytes-get value pos 0))
          (return (ErrAuthValue (auth-error budget (HttpAuthSyntax) pos))))
        (+= pos 1)
        (try (check-token-size budget content pos))
        (+= size 1)))
    (ErrAuthValue (auth-error budget (HttpAuthSyntax) pos))))

;: Copy a checked parameter value, removing quoted-pair escapes.
(define (copy-auth-value
  [value : (& value bytes)]
  [range : (& range AuthValue)]) : byte_buf.ByteBuf
  (unless
    range.quoted
    (return (http_types.copy-byte-range value range.start range.decoded-size)))
  (let
    [out : byte_buf.ByteBuf (byte_buf.with-capacity range.decoded-size)]
    [pos : i64 range.start]
    (while (< pos range.end)
      (when (= (byte_buf.bytes-ref value pos) 92) (+= pos 1))
      (set! out (byte_buf.push out (byte_buf.bytes-ref value pos)))
      (+= pos 1))
    out))

;: Reject duplicates and enforce limits before retaining a parameter.
(define (append-param!
  [challenge : (&mut challenge HttpAuthChallenge)]
  [value : (& value bytes)]
  [start : i64]
  [end : i64]
  [range : (& range AuthValue)]
  [budget : (&mut budget AuthBudget)]) : AuthStep
  (let
    [count : i64 (param-count challenge)]
    [name : (& value bytes)
      (byte_buf.bytes-slice-view value start (- end start))]
    [size : i64 (- end start)]
    [i : i64 0]
    (when
      (>= count budget.limits.max-params-per-challenge)
      (return (ErrAuth (auth-error (& budget) (HttpAuthTooManyParams) start))))
    (while (< i count)
      (let
        [prior : (& challenge HttpAuthParam) (param-ref challenge i)]
        [same-size : bool (= size (byte_buf.len (& prior.name)))]
        (when
          (or
            (= budget.work-left 0)
            (and same-size (> size (/ (- budget.work-left 1) 2))))
          (return (ErrAuth (auth-error (& budget) (HttpAuthWorkLimit) start))))
        (set! budget.work-left (- budget.work-left 1))
        (when
          same-size
          (set! budget.work-left (- budget.work-left (* 2 size)))
          (when
            (http_types.bytes-eq-ascii-case
              name
              (byte_buf.as-bytes (& prior.name)))
            (return
              (ErrAuth (auth-error (& budget) (HttpAuthDuplicateParam) start)))))
        (+= i 1)))
    (try (reserve-bytes! budget size start))
    (try (reserve-bytes! budget range.decoded-size range.start))
    (params.push-ref!
      (&mut challenge.parameters)
      (HttpAuthParam
        (normalized-name value start end)
        (copy-auth-value value range)))
    (OkAuth unit)))

;: Append a checked scheme and optional token68 with an empty parameter list.
(define (append-challenge!
  [list : (&mut list HttpAuthChallenges)]
  [scheme : byte_buf.ByteBuf]
  [token68 : byte_buf.ByteBuf]) : unit
  (challenges.push-ref!
    (&mut list.items)
    (HttpAuthChallenge
      scheme
      token68
      (params.Vec (__tl_make-array HttpAuthParam 0) 0))))

;: A comma followed by token BWS "=" belongs to the current parameter list.
;: The same rule applies at a repeated field boundary, which acts as a comma.
(define (parse-auth-field!
  [list : (&mut list HttpAuthChallenges)]
  [value : (& value bytes)]
  [budget : (&mut budget AuthBudget)]) : AuthStep
  (let
    [len : i64 (byte_buf.bytes-length value)]
    [pos : i64 0]
    [can-add-param : bool
      (and
        (> (challenge-count list) 0)
        (> (param-count (challenge-ref list (- (challenge-count list) 1))) 0))]
    (while (< pos len)
      (set! pos (http_head_codec.skip-ows value pos))
      (when (= pos len) (break))
      (when (= (byte_buf.bytes-ref value pos) 44) (+= pos 1) (continue))
      (let
        [end : i64 (http_head_codec.skip-token value pos)]
        [after : i64 (http_head_codec.skip-ows value end)]
        (when
          (= end pos)
          (return (ErrAuth (auth-error (& budget) (HttpAuthSyntax) pos))))
        (try (check-token-size (& budget) pos end))
        (if (and can-add-param (= (byte_buf.bytes-get value after 0) 61))
          (let
            [start : i64 (http_head_codec.skip-ows value (+ after 1))]
            [range : AuthValue (try (scan-auth-value value start (& budget)))]
            [next : i64
              (http_head_codec.skip-ows
                value
                (+
                  range.end
                  (if range.quoted
                    1
                    0)))]
            (unless
              (or (= next len) (= (byte_buf.bytes-get value next 0) 44))
              (return (ErrAuth (auth-error (& budget) (HttpAuthSyntax) next))))
            (let
              [last : i64 (- (challenge-count list) 1)]
              (try
                (append-param!
                  (&mut (array-ref list.items.slots last))
                  value
                  pos
                  end
                  (& range)
                  budget)))
            (set! pos next))
          (let
            [has-space : bool (= (byte_buf.bytes-get value end 0) 32)]
            [payload : i64 end]
            (when
              (>= (challenge-count list) budget.limits.max-challenges)
              (return
                (ErrAuth
                  (auth-error (& budget) (HttpAuthTooManyChallenges) pos))))
            (while (= (byte_buf.bytes-get value payload 0) 32)
              (+= payload 1))
            (let
              [token-end : i64
                (if has-space
                  (token68-end value payload)
                  -1)]
              (try (reserve-bytes! budget (- end pos) pos))
              (cond
                [(>= token-end 0)
                  (try (check-token-size (& budget) payload token-end))
                  (try (reserve-bytes! budget (- token-end payload) payload))
                  (append-challenge!
                    list
                    (normalized-name value pos end)
                    (http_types.copy-byte-range
                      value
                      payload
                      (- token-end payload)))
                  (set! pos (http_head_codec.skip-ows value token-end))
                  (set! can-add-param false)]
                [(or (= after len) (= (byte_buf.bytes-get value after 0) 44))
                  (append-challenge!
                    list
                    (normalized-name value pos end)
                    (byte_buf.with-capacity 1))
                  (set! pos after)
                  (set! can-add-param has-space)]
                [(and has-space (= payload after))
                  (let
                    [name-end : i64 (http_head_codec.skip-token value payload)]
                    [equals : i64 (http_head_codec.skip-ows value name-end)]
                    (unless
                      (and
                        (> name-end payload)
                        (= (byte_buf.bytes-get value equals 0) 61))
                      (return
                        (ErrAuth
                          (auth-error (& budget) (HttpAuthSyntax) equals)))))
                  (append-challenge!
                    list
                    (normalized-name value pos end)
                    (byte_buf.with-capacity 1))
                  (set! pos payload)
                  (set! can-add-param true)]
                [else
                  (return
                    (ErrAuth (auth-error (& budget) (HttpAuthSyntax) after)))]))))))
    (OkAuth unit)))

;: Enumerate WWW-Authenticate challenges in a checked response head. A head
;: without challenges returns an empty list. The caller interprets the status
;: code. No partial collection is returned on failure.
(define (parse-challenges
  [head : (& head http_types.HttpResponseHead)]
  [limits : HttpAuthLimits]) : HttpAuthParseResult
  (unless
    (auth-limits-valid? (& limits))
    (return (ErrHttpAuthParse (HttpAuthError (HttpAuthInvalidLimits) -1 0))))
  (let
    [budget : AuthBudget
      (AuthBudget limits limits.max-retained-bytes limits.max-work 0)]
    [list : HttpAuthChallenges (HttpAuthChallenges (challenges.new))]
    [count : i64 (http_types.headers-len (& head.headers))]
    (while (< budget.field-index count)
      (when
        (= budget.work-left 0)
        (return
          (ErrHttpAuthParse (auth-error (& budget) (HttpAuthWorkLimit) 0))))
      (set! budget.work-left (- budget.work-left 1))
      (let
        [field : (& head http_types.HttpHeaderField)
          (http_types.headers-ref (& head.headers) budget.field-index)]
        (when
          (http_head_codec.name-eq-string (& field.name) "www-authenticate")
          (let
            [value : (& head bytes)
              (http_types.header-value-bytes (& field.value))]
            [size : i64 (byte_buf.bytes-length value)]
            (when
              (> size budget.limits.max-field-bytes)
              (return
                (ErrHttpAuthParse
                  (auth-error
                    (& budget)
                    (HttpAuthFieldTooLong)
                    budget.limits.max-field-bytes))))
            (when
              (> size (/ budget.work-left 8))
              (return
                (ErrHttpAuthParse (auth-error (& budget) (HttpAuthWorkLimit) 0))))
            (set! budget.work-left (- budget.work-left (* 8 size)))
            (try (parse-auth-field! (&mut list) value (&mut budget))))))
      (set! budget.field-index (+ budget.field-index 1)))
    (OkHttpAuthParse list)))