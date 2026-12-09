;# Rust-style literal formatting for Strings and direct writer sinks.
;#
;# `format` parses a string-literal template during macro expansion. It supports
;# implicit `{}`, indexed `{0}`, explicit named, and call-site-captured `{name}`
;# selections; escapes use `{{` / `}}`. Format specifications share one parsed
;# plan supporting byte fill, alignment, sign, alternate/zero flags, width, and
;# literal/dollar/star precision counts. The generated expression evaluates
;# each supplied value once and uses one flat `str-cat` expansion. Nonnumeric
;# Display precision truncates rendered TypeLisp bytes before padding; float
;# precision selects exact fixed decimal with round-half-to-even. Fixed-width
;# integers additionally support binary, octal, and lower/uppercase hexadecimal
;# selectors with width-correct signed bit patterns. The `e` and `E` selectors
;# normalize every integer and source-width float to Rust exponent notation;
;# their precision counts digits after the leading digit.
;# Primitive Debug selectors `?`, `x?`, and `X?` cover unit, bool, every fixed
;# integer, f32/f64, quoted byte Strings/str/chars, checked references, raw
;# pointers, and retained Arguments. Debug-hex changes integer leaves only.
;# `args` retains that plan with borrow-checked anchors for later replay without
;# constructing the final combined String. `format` materializes retained
;# Arguments, while `write!` and `writeln!` replay them through the same
;# canonical destination adapters and return `FormatResult`.
;#
;# Nominal structs and enums participate through their canonical owner module.
;# A module's common primary type defines `to-string`; additional nominal types
;# use `to-string-<NominalName>`. A hook must have the exact shared-borrow
;# signature `(& T) -> String`. For allocation-free default Display output it
;# may instead define `format-write` (or `format-write-<NominalName>`) with
;# signature `(& T, &mut Formatter) -> unit`. Every String/writer/stdio target
;# uses that direct hook; option-bearing placeholders fall back to `to-string`
;# so the shared option engine can transform the complete rendered value.
;# Defining both applicable spellings in either hook family is ambiguous.
;#
;# ```lisp test=run name=format-basic exit=42 stdout=""
;# (import stdlib.format)
;# (import stdlib.string)
;#
;# (define (main) : i64
;#   (let [name : String "Ada"]
;#     (if (string.eq (format.format "hello, {}" name) "hello, Ada") 42 1)))
;# ```
;#
;# ```lisp test=run name=format-retained-arguments exit=42 stdout=""
;# (import stdlib.format)
;# (import stdlib.string)
;#
;# (define (main) : i64
;#   (let
;#     [name : String "Ada"]
;#     [arguments (format.args "hello, {}" name)]
;#     (if (string.eq (format.format arguments) "hello, Ada") 42 1)))
;# ```
;#
;# Default Display placeholder values are `String`, all eight fixed-width
;# integer types, `bool`, `char`, `f64`, and `f32`. The `e`/`E` selectors accept
;# every integer and float type. The `p` selector and raw-pointer Debug require
;# an unsafe call-site context. Nominal Debug hooks receive the value, Formatter
;# and current DebugContext. Debug builders add punctuation and recurse with
;# the same context across String and streaming destinations.
(import stdlib.clone)
(import stdlib.comptime)
(import stdlib.format_writer_core)
(import stdlib.str_cat)
(import stdlib.string)

;: Runtime panic entry used by formatting without depending on `stdlib.io`.
;:
;: `tl_abort_string` accepts the same two-word string handle for owned `String`
;: and borrowed `str`; this declaration intentionally takes the owned form so
;: importing formatting does not introduce reference-typed runtime ABI state.
(extern (format-runtime-abort-string [message : String]) : never (:symbol "tl_abort_string"))

;: Render one supported ASCII/control character as a String for formatting.
(define (format-char-string [value : char]) : String
  (let
    [code : i64 (cast value : i64)]
    [printable : String
      " !\"#$%&'()*+,-./0123456789:;<=>?@ABCDEFGHIJKLMNOPQRSTUVWXYZ[\\]^_`abcdefghijklmnopqrstuvwxyz{|}~"]
    (cond
      [(= code 9) "\t"]
      [(= code 10) "\n"]
      [(= code 13) "\r"]
      [(and (>= code 32) (<= code 126))
        (string.substring printable (- code 32) 1)]
      [else
        (format-runtime-abort-string "format: unsupported non-printable char")])))

;: Classify one byte for delimiter-aware Debug escaping.
;:
;: Class 0 is literal, 1..6 are NUL/tab/LF/CR/backslash/active-delimiter,
;: and 7 is fixed-width hexadecimal. Keeping this decision in one function
;: makes the count and write passes use exactly the same escape policy.
(define (format-debug-byte-class [byte : u8] [delimiter : u8]) : i64
  (let
    [code : i64 (cast byte : i64)]
    (cond
      [(= code 0) 1]
      [(= code 9) 2]
      [(= code 10) 3]
      [(= code 13) 4]
      [(= code 92) 5]
      [(= byte delimiter) 6]
      [(and (>= code 32) (<= code 126)) 0]
      [else 7])))

;: Return the byte width of one classified Debug escape.
(define (format-debug-byte-width [escape-class : i64]) : i64
  (if (= escape-class 0)
    1
    (if (= escape-class 7)
      4
      2)))

;: Add one escape width while keeping output length in signed-i64 range.
(define (format-debug-checked-length-add [current : i64] [amount : i64]) : i64
  (if (> current (- 9223372036854775807 amount))
    (format-runtime-abort-string "format: Debug output length overflow")
    (+ current amount)))

;: Read either a raw range byte or the inline byte used by the char wrapper.
(unsafe
  (define (format-debug-source-byte
    [source : (Ptr u8)]
    [index : i64]
    [single-byte : u8]
    [single-byte-source? : bool]) : u8
    (if single-byte-source?
      single-byte
      (unsafe
        (ptr-read (ptr-offset source index))))))

;: Count the exact quoted Debug output before allocation or destination writes.
(unsafe
  (define (format-debug-rendered-length
    [source : (Ptr u8)]
    [source-len : i64]
    [single-byte : u8]
    [single-byte-source? : bool]
    [delimiter : u8]) : i64
    (let
      [index : i64 0]
      [output-len : i64 2]
      (while (< index source-len)
        (let
          [byte : u8
            (unsafe
              (format-debug-source-byte
                source
                index
                single-byte
                single-byte-source?))]
          [escape-class : i64 (format-debug-byte-class byte delimiter)]
          (set!
            output-len
            (format-debug-checked-length-add
              output-len
              (format-debug-byte-width escape-class)))
          (set! index (+ index 1))))
      output-len)))

;: Convert one four-bit value to a lowercase ASCII hexadecimal digit.
(define (format-debug-hex-digit [value : i64]) : u8
  (cast
    (if (< value 10)
      (+ 48 value)
      (+ 87 value))
    : u8))

;: Write one byte into a caller-validated Debug destination range.
(unsafe
  (define (format-debug-write-code!
    [dst : (MutPtr u8)]
    [offset : i64]
    [byte : u8]) : unit
    (unsafe
      (ptr-write! (ptr-offset dst offset) byte))))

;: Write one classified Debug byte and return the next destination cursor.
(unsafe
  (define (format-debug-write-byte!
    [dst : (MutPtr u8)]
    [cursor : i64]
    [byte : u8]
    [escape-class : i64]) : i64
    (if (= escape-class 0)
      (unsafe
        (format-debug-write-code! dst cursor byte))
      (begin
        (unsafe
          (format-debug-write-code! dst cursor (cast 92 : u8)))
        (match escape-class
          [1
            (unsafe
              (format-debug-write-code! dst (+ cursor 1) (cast 48 : u8)))]
          [2
            (unsafe
              (format-debug-write-code! dst (+ cursor 1) (cast 116 : u8)))]
          [3
            (unsafe
              (format-debug-write-code! dst (+ cursor 1) (cast 110 : u8)))]
          [4
            (unsafe
              (format-debug-write-code! dst (+ cursor 1) (cast 114 : u8)))]
          [5
            (unsafe
              (format-debug-write-code! dst (+ cursor 1) (cast 92 : u8)))]
          [6
            (unsafe
              (format-debug-write-code! dst (+ cursor 1) byte))]
          [_
            (unsafe
              (format-debug-write-code! dst (+ cursor 1) (cast 120 : u8)))
            (unsafe
              (format-debug-write-code!
                dst
                (+ cursor 2)
                (format-debug-hex-digit (/ (cast byte : i64) 16))))
            (unsafe
              (format-debug-write-code!
                dst
                (+ cursor 3)
                (format-debug-hex-digit (% (cast byte : i64) 16))))])))
    (+ cursor (format-debug-byte-width escape-class))))

;: Render a byte range with one active quote delimiter.
;:
;: The count pass completes, including every checked length addition, before
;: allocation or destination derivation. The write pass then fills exactly one
;: fresh String allocation without constructing per-byte chunk Strings.
(unsafe
  (define (format-debug-bytes-core
    [source : (Ptr u8)]
    [source-len : i64]
    [single-byte : u8]
    [single-byte-source? : bool]
    [delimiter : u8]) : String
    (let
      [output-len : i64
        (unsafe
          (format-debug-rendered-length
            source
            source-len
            single-byte
            single-byte-source?
            delimiter))]
      [dst : (MutPtr u8) (string.string-runtime-alloc output-len)]
      [index : i64 0]
      [cursor : i64 1]
      (unsafe
        (format-debug-write-code! dst 0 delimiter))
      (while (< index source-len)
        (let
          [byte : u8
            (unsafe
              (format-debug-source-byte
                source
                index
                single-byte
                single-byte-source?))]
          [escape-class : i64 (format-debug-byte-class byte delimiter)]
          (set!
            cursor
            (unsafe
              (format-debug-write-byte! dst cursor byte escape-class)))
          (set! index (+ index 1))))
      (unsafe
        (format-debug-write-code! dst cursor delimiter))
      (unsafe
        (string-from-bytes (ptr-cast dst : (Ptr u8)) output-len)))))

;: Render owned String or borrowed str bytes as double-quoted Debug text.
(define (format-debug-string-core [value : (& value str)]) : String
  (unsafe
    (format-debug-bytes-core
      (unsafe
        (string-data value))
      (string.string-length value)
      (cast 0 : u8)
      false
      (cast 34 : u8))))

;: Render one byte-oriented char as single-quoted Debug text.
(define (format-debug-char-core [value : char]) : String
  (unsafe
    (format-debug-bytes-core
      (ptr-null : (Ptr u8))
      1
      (cast value : u8)
      true
      (cast 39 : u8))))

;: Common runtime formatting options produced by the literal template plan.
;:
;: Alignment uses `0` for the value category's default, `1` for left, `2` for
;: center, and `3` for right. Sign uses `0` for absent, `1` for `+`, and `2` for
;: Rust's currently unused `-` spelling. Width and fill count TypeLisp bytes,
;: not Unicode scalars or terminal columns. `alternate` is retained for the
;: type-specific formatter siblings even where default Display ignores it.
;: Precision is resolved before this shared transport: `precision-present`
;: distinguishes an omitted count from an explicit zero.
(defstruct FormatOptions
  (fill char)
  (alignment i64)
  (sign i64)
  (alternate bool)
  (sign-aware-zero-pad bool)
  (width i64)
  (precision-present bool)
  (precision i64))

;: Integer-leaf policy carried by primitive and recursive Debug formatting.
;:
;: Lower/upper hexadecimal affect only fixed-width integer leaves. Every other
;: Debug-capable value keeps its ordinary Debug spelling.
(defenum DebugIntegerMode
  (DebugDecimal)
  (DebugLowerHex)
  (DebugUpperHex))

;: Debug integer modes named for generated code in modules that do not import
;: stdlib.format; qualified variant names resolve only through an import.
;: Functions rather than values, so stdlib.format needs no module initializer.
(define (debug-mode-decimal) : DebugIntegerMode
  (DebugDecimal))

;: Lower-hexadecimal Debug integer mode for generated code.
(define (debug-mode-lower-hex) : DebugIntegerMode
  (DebugLowerHex))

;: Upper-hexadecimal Debug integer mode for generated code.
(define (debug-mode-upper-hex) : DebugIntegerMode
  (DebugUpperHex))

;: Immutable options shared by primitive and custom Debug.
;:
;: `format-options.alternate` is the pretty/alternate intent. Keeping the
;: resolved common options intact lets recursive Debug dispatch propagate
;: one value without rebuilding dynamic width or precision counts.
(defstruct DebugOptions
  (format-options FormatOptions)
  (integer-mode DebugIntegerMode))

;: Result of streaming one immutable format plan into a destination.
;:
;: Formatting itself is deterministic and infallible apart from language
;: traps/allocation failure. `FormatErr` therefore carries only a destination
;: write status. Once a formatter observes an error, later writes are skipped
;: and the first status is retained.
(defenum FormatResult
  (:must-use)
  (FormatOk)
  (FormatErr i64))

;: Bounded destination callback used by `Formatter`.
;:
;: The callback receives its adapter context and one owned byte string. Zero
;: means success; every nonzero value is a destination error. Passing the
;: bounded value instead of raw pointer/length pairs keeps formatter callbacks
;: ordinary safe function values.
(defstruct Formatter
  (write-raw (-> i64 String i64))
  (context i64)
  (status i64))

;: Private growable destination used only when retained Arguments are
;: materialized as a String. The public Arguments package itself contains only
;: a capture-free renderer and a tuple of shared anchors.
(defstruct ArgumentsStringSink
  (slots (__tl_dyn-array u8))
  (len i64))

;: Copy bytes into the growable String sink at raw `address`.
;: The address must name a live, exclusively leased ArgumentsStringSink cell.
(unsafe
  (define (arguments-string-write-raw [address : i64] [data : String]) : i64
    (let
      [count : i64 (string.string-length (& data))]
      (if (<= count 0)
        0
        (let
          [slot : (MutPtr ArgumentsStringSink)
            (unsafe
              (int->ptr (cast address : u64) : (MutPtr ArgumentsStringSink)))]
          [sink : ArgumentsStringSink
            (unsafe
              (ptr-read (ptr-cast slot : (Ptr ArgumentsStringSink))))]
          [required : i64
            (if (> sink.len (- 9223372036854775807 count))
              (format-runtime-abort-string
                "format: Arguments output length overflow")
              (+ sink.len count))]
          (if (> required (array-length sink.slots))
            (let
              [old-capacity : i64 (array-length sink.slots)]
              [new-capacity : i64
                (if (< old-capacity 1)
                  64
                  old-capacity)]
              (while (< new-capacity required)
                (if (> new-capacity (/ 9223372036854775807 2))
                  (set! new-capacity required)
                  (set! new-capacity (* new-capacity 2))))
              (let
                [larger : (__tl_dyn-array u8) (__tl_make-array u8 new-capacity)]
                (if (> sink.len 0)
                  (unsafe
                    (string.str-copy-bytes-into
                      (ptr-cast (__tl_array-data sink.slots) : (Ptr u8))
                      (__tl_array-data larger)
                      0
                      sink.len))
                  unit)
                (set! sink.slots larger)))
            unit)
          (unsafe
            (string.str-copy-bytes-into
              (string-data (& data))
              (__tl_array-data sink.slots)
              sink.len
              count))
          (set! sink.len required)
          (unsafe
            (ptr-write! slot sink))
          0)))))

;: Validate and lease the internal Arguments String sink before raw access.
;: This ordinary safe function may be retained as a formatter callback.
(define (arguments-string-write-capability [context : i64] [data : String]) : i64
  (let
    [address : i64
      (unsafe
        (format_writer_core.format-writer-acquire-address
          context
          (format_writer_core.format-writer-key ArgumentsStringSink)))]
    (if (= address 0)
      format_writer_core.invalid-context-status
      (let
        [status : i64
          (unsafe
            (arguments-string-write-raw address data))]
        (unsafe
          (format_writer_core.format-writer-release context))
        status))))

;: Construct a formatter backed by one concrete destination adapter.
(define (formatter-writer [context : i64] [write-raw : (-> i64 String i64)]) : Formatter
  (Formatter write-raw context 0))

;: Place one formatter in fixed caller-owned storage for synchronous writes.
(define (formatter-cell [formatter : Formatter]) : (Array Formatter 1)
  (array formatter))

;: Signature probe used for canonical writer-adapter reflection.
(define (formatter-unreachable-write-raw [_context : i64] [_data : String]) : i64
  1)

;: Write one bounded byte string, preserving the first destination failure.
(define (formatter-write-raw!
  [formatter : (&mut formatter Formatter)]
  [data : String]) : unit
  (if (<= (string.string-length (& data)) 0)
    unit
    (if (!= formatter.status 0)
      unit
      (let
        [status : i64 (formatter.write-raw formatter.context data)]
        (if (= status 0)
          unit
          (set! formatter.status status))))))

;: Write one rendered String without constructing a combined output String.
(define (formatter-write-string!
  [formatter : (&mut formatter Formatter)]
  [text : String]) : unit
  (formatter-write-raw! formatter text))

;: Check and reborrow a caller's exclusive Formatter reference.
(define (formatter-borrow [formatter : (&mut Formatter)]) : (&mut Formatter)
  formatter)

;: Commit the Formatter state returned by a retained renderer.
(define (formatter-resume! [formatter : (&mut Formatter)] [updated : Formatter]) : i64
  (set! (deref formatter) updated)
  updated.status)

;: Return the current formatter result.
(define (formatter-result [formatter : (& formatter Formatter)]) : FormatResult
  (if (= formatter.status 0)
    (FormatOk)
    (FormatErr formatter.status)))

;: Write through the Formatter stored at a caller-owned stack-cell address.
;:
;: Writer macros use this opaque scalar address for their synchronous
;: caller-owned Formatter cell and recover the updated value afterward.
(unsafe
  (define (formatter-write-string-at! [address : i64] [text : String]) : unit
    (unsafe
      (formatter-write-raw-at! address text))))

;: `formatter-write-raw!` on the Formatter stored at `address`. The cell is read
;: and updated through its fields, in place: reading the whole Formatter into a
;: value would be a private copy to write back.
(unsafe
  (define (formatter-write-raw-at! [address : i64] [data : String]) : unit
    (let
      [slot : (MutPtr Formatter)
        (unsafe
          (int->ptr (cast address : u64) : (MutPtr Formatter)))]
      (if (<= (string.string-length (& data)) 0)
        unit
        (if (!=
          (unsafe
            (deref slot).status)
          0)
          unit
          (let
            [write-raw : (-> i64 String i64)
              (unsafe
                (deref slot).write-raw)]
            [status : i64
              (write-raw
                (unsafe
                  (deref slot).context)
                data)]
            (if (= status 0)
              unit
              (unsafe
                (set! (deref slot).status status)))))))))

;: Read the result of the Formatter stored at `address`.
(unsafe
  (define (formatter-result-at [address : i64]) : FormatResult
    (let
      [status : i64
        (unsafe
          (formatter-status-at address))]
      (if (= status 0)
        (FormatOk)
        (FormatErr status)))))

;: Read the raw destination status stored at `address`.
;:
;: Immediate streaming plans return this scalar status before the public macro
;: converts it to `FormatResult`.
(unsafe
  (define (formatter-status-at [address : i64]) : i64
    (let
      [slot : (Ptr Formatter)
        (unsafe
          (int->ptr (cast address : u64) : (Ptr Formatter)))]
      (unsafe
        (deref slot).status))))

;: Validate one runtime-provided width before allocation or arithmetic.
(define (format-width-count-runtime [count : i64]) : i64
  (if (< count 0)
    (format-runtime-abort-string
      "format: dynamic width argument must be nonnegative")
    count))

;: Validate one runtime-provided precision before rendering or allocation.
(define (format-precision-count-runtime [count : i64]) : i64
  (if (< count 0)
    (format-runtime-abort-string "format: precision count must be nonnegative")
    count))

;: Fill a caller-validated live destination byte range.
;:
;: The caller must guarantee that `[start, start + count)` is in bounds for
;: `dst`; this helper performs no independent allocation or range check.
(unsafe
  (define (format-write-fill!
    [dst : (MutPtr u8)]
    [start : i64]
    [count : i64]
    [fill : char]) : unit
    (let
      [index : i64 0]
      [byte : u8 (cast fill : u8)]
      (while (< index count)
        (unsafe
          (ptr-write! (ptr-offset dst (+ start index)) byte))
        (set! index (+ index 1))))))

;: Copy between caller-validated live source and destination byte ranges.
;:
;: The caller must guarantee that both ranges are in bounds. A zero-byte copy
;: does not derive a source pointer, which keeps empty rendered values valid.
(unsafe
  (define (format-copy-rendered-range!
    [rendered : (& rendered str)]
    [source-start : i64]
    [dst : (MutPtr u8)]
    [destination-start : i64]
    [count : i64]) : unit
    (if (= count 0)
      unit
      (let
        [source : (Ptr u8)
          (unsafe
            (ptr-offset (string-data rendered) source-start))]
        (unsafe
          (string.str-copy-bytes-into source dst destination-start count))))))

;: Resolve the byte length visible to shared Display padding.
;:
;: Numeric renderers own their precision semantics, so this shared fallback
;: truncates only nonnumeric output. TypeLisp text and `char` are byte-oriented:
;: the precision boundary neither decodes nor validates UTF-8.
(define (format-borrowed-display-length
  [rendered-len : i64]
  [numeric? : bool]
  [options : (& FormatOptions)]) : i64
  (if (if numeric?
    false
    (if options.precision-present
      (< options.precision rendered-len)
      false))
    options.precision
    rendered-len))

;: Resolve the Display padding length for options held by value.
(define (format-rendered-display-length
  [rendered-len : i64]
  [numeric? : bool]
  [options : FormatOptions]) : i64
  (format-borrowed-display-length rendered-len numeric? (& options)))

;: Layout can reuse the rendered text or replace it with a fresh String: in the
;: active arena inside `with-arena`, heap memory outside one.
(defenum FormatLayout
  (KeepRendered)
  (ReplaceRendered String))

;: Calculate shared Display precision, byte width, alignment, sign and zero padding.
;:
;: The value renderer has already chosen Display/type-specific text. Padding
;: therefore follows nonnumeric byte truncation and composes with owner-module
;: `to-string`. Numeric zero padding keeps a leading sign and a
;: `0x`/`0X`/`0o`/`0b` prefix before the inserted zeroes.
(define (format-layout
  [rendered : (& str)]
  [numeric? : bool]
  [options : (& FormatOptions)]) : FormatLayout
  ;; FormatOptions is public; parser validation is not a caller capability.
  (when
    (or
      (< options.width 0)
      (and options.precision-present (< options.precision 0)))
    (format-runtime-abort-string "format: negative width or precision"))
  (let
    [rendered-len : i64 (string.string-length rendered)]
    [display-len : i64
      (format-borrowed-display-length rendered-len numeric? options)]
    [source-sign-len : i64
      (if (if numeric?
        (> rendered-len 0)
        false)
        (if (= (cast (string.string-ref rendered 0) : i64) 45)
          1
          0)
        0)]
    [source-nan? : bool
      (if (and numeric? (= rendered-len 3))
        (and
          (= (cast (string.string-ref rendered 0) : i64) 78)
          (= (cast (string.string-ref rendered 1) : i64) 97)
          (= (cast (string.string-ref rendered 2) : i64) 78))
        false)]
    [add-plus? : bool
      (if (if numeric?
        (= options.sign 1)
        false)
        (and (= source-sign-len 0) (not source-nan?))
        false)]
    [output-sign-len : i64
      (if (or add-plus? (= source-sign-len 1))
        1
        0)]
    [prefix-len : i64 0]
    (if (if numeric?
      (>= (- rendered-len source-sign-len) 2)
      false)
      (let
        [first : i64 (cast (string.string-ref rendered source-sign-len) : i64)]
        [second : i64
          (cast (string.string-ref rendered (+ source-sign-len 1)) : i64)]
        (if (if (= first 48)
          (or (= second 120) (= second 88) (= second 111) (= second 98))
          false)
          (set! prefix-len 2)
          unit))
      unit)
    (let
      [content-len : i64 (+ (- display-len source-sign-len) output-sign-len)]
      [output-len : i64
        (if (> options.width content-len)
          options.width
          content-len)]
      [padding : i64 (- output-len content-len)]
      (if (and (= display-len rendered-len) (= padding 0) (not add-plus?))
        (KeepRendered)
        (let
          [dst : (MutPtr u8) (string.string-runtime-alloc output-len)]
          [zero-pad? : bool
            (if numeric?
              options.sign-aware-zero-pad
              false)]
          (if zero-pad?
            (let
              [cursor : i64 0]
              (if (= output-sign-len 1)
                (begin
                  (unsafe
                    (ptr-write!
                      dst
                      (cast
                        (if add-plus?
                          43
                          45)
                        : u8)))
                  (set! cursor 1))
                unit)
              (unsafe
                (format-copy-rendered-range!
                  rendered
                  source-sign-len
                  dst
                  cursor
                  prefix-len))
              (set! cursor (+ cursor prefix-len))
              (unsafe
                (format-write-fill! dst cursor padding '0'))
              (set! cursor (+ cursor padding))
              (unsafe
                (format-copy-rendered-range!
                  rendered
                  (+ source-sign-len prefix-len)
                  dst
                  cursor
                  (- rendered-len (+ source-sign-len prefix-len)))))
            (let
              [alignment : i64
                (if (= options.alignment 0)
                  (if numeric?
                    3
                    1)
                  options.alignment)]
              [left-padding : i64
                (match alignment
                  [1 0]
                  [2 (/ padding 2)]
                  [_ padding])]
              [right-padding : i64 (- padding left-padding)]
              [cursor : i64 left-padding]
              (unsafe
                (format-write-fill! dst 0 left-padding options.fill))
              (if (= output-sign-len 1)
                (begin
                  (unsafe
                    (ptr-write!
                      (ptr-offset dst cursor)
                      (cast
                        (if add-plus?
                          43
                          45)
                        : u8)))
                  (set! cursor (+ cursor 1)))
                unit)
              (unsafe
                (format-copy-rendered-range!
                  rendered
                  source-sign-len
                  dst
                  cursor
                  (- display-len source-sign-len)))
              (unsafe
                (format-write-fill!
                  dst
                  (- output-len right-padding)
                  right-padding
                  options.fill))))
          (ReplaceRendered
            (unsafe
              (string-from-bytes (ptr-cast dst : (Ptr u8)) output-len))))))))

;: Apply the layout, reusing the owned input when it needs no changes.
(define (format-apply-options
  [rendered : String]
  [numeric? : bool]
  [options : FormatOptions]) : String
  (match (format-layout (& rendered) numeric? (& options))
    [(KeepRendered) rendered]
    [(ReplaceRendered text) text]))

;: Write a scoped render while the source and any replacement are live.
(define (format-write-layout!
  [formatter : (&mut Formatter)]
  [write-piece : (-> (&mut sink Formatter) (& piece str) unit)]
  [text : (& str)]
  [numeric? : bool]
  [options : (& FormatOptions)]) : unit
  (match (format-layout text numeric? options)
    [(KeepRendered) (write-piece formatter text)]
    [(ReplaceRendered replacement) (write-piece formatter (& replacement))]))

;; The deterministic pure-TypeLisp f64 renderer is defined below the template
;; parser. Keeping it in this module makes `stdlib.format` independent of I/O.
;: Render one supported format placeholder through the shared dispatch path.
(defmacro (format-value-resolved
  [value-type-expr : type]
  [value : comptime.Expr]
  [fill-expr : comptime.Expr]
  [alignment-expr : comptime.Expr]
  [sign-expr : comptime.Expr]
  [alternate-expr : comptime.Expr]
  [zero-expr : comptime.Expr]
  [width-kind-expr : comptime.Expr]
  [width-type-source : type]
  [width-value : comptime.Expr]
  [precision-kind-expr : comptime.Expr]
  [precision-type-source : type]
  [precision-value : comptime.Expr]
  [selector-expr : comptime.Expr]) : String
  `(stdlib.format.format-value-for-writer
    ,(comptime.type-expr value-type-expr)
    ,value
    ,fill-expr
    ,alignment-expr
    ,sign-expr
    ,alternate-expr
    ,zero-expr
    ,width-kind-expr
    ,(comptime.type-expr width-type-source)
    ,width-value
    ,precision-kind-expr
    ,(comptime.type-expr precision-type-source)
    ,precision-value
    ,selector-expr
    0
    0))

;: Render one placeholder, optionally into a borrowed piece writer.
;:
;: With `write-piece` and `formatter` both zero this is `format-value-resolved`.
;: Otherwise the render, or its layout replacement, reaches `write-piece` while
;: it is live, and the expansion yields an empty String.
(defmacro (format-value-for-writer
  [value-type-expr : type]
  [value : comptime.Expr]
  [fill-expr : comptime.Expr]
  [alignment-expr : comptime.Expr]
  [sign-expr : comptime.Expr]
  [alternate-expr : comptime.Expr]
  [zero-expr : comptime.Expr]
  [width-kind-expr : comptime.Expr]
  [width-type-source : type]
  [width-value : comptime.Expr]
  [precision-kind-expr : comptime.Expr]
  [precision-type-source : type]
  [precision-value : comptime.Expr]
  [selector-expr : comptime.Expr]
  [write-piece : comptime.Expr]
  [formatter : comptime.Expr]) : String
  (match fill-expr
    [(comptime.Expr.Int fill-code)
      (match alignment-expr
        [(comptime.Expr.Int alignment)
          (match sign-expr
            [(comptime.Expr.Int sign)
              (match alternate-expr
                [(comptime.Expr.Int alternate)
                  (match zero-expr
                    [(comptime.Expr.Int zero)
                      (match width-kind-expr
                        [(comptime.Expr.Int width-kind)
                          (match precision-kind-expr
                            [(comptime.Expr.Int precision-kind)
                              (let
                                [selector : String
                                  (comptime.expr-string-value selector-expr)]
                                [argument-type : comptime.Expr value-type-expr]
                                [argument-kind : String
                                  (type-kind argument-type)]
                                [borrowed? : bool
                                  (if (string.eq argument-kind "ref")
                                    true
                                    (string.eq argument-kind "mut-ref"))]
                                [value-type : comptime.Expr
                                  (if borrowed?
                                    (comptime.reference-element-type
                                      argument-type)
                                    argument-type)]
                                [raw-value-kind : String (type-kind value-type)]
                                [arguments? : bool
                                  (if (string.eq raw-value-kind "tuple")
                                    (if (= (tuple-element-count value-type) 2)
                                      (if (string.eq
                                        (type-kind
                                          (tuple-element-type value-type 0))
                                        "function")
                                        (string.eq
                                          (type-kind
                                            (tuple-element-type value-type 1))
                                          "tuple")
                                        false)
                                      false)
                                    false)]
                                [value-kind : String
                                  (if arguments?
                                    "arguments"
                                    raw-value-kind)]
                                [radix-selector? : bool
                                  (match selector
                                    ["b" true]
                                    ["o" true]
                                    ["x" true]
                                    ["X" true]
                                    [_ false])]
                                [pointer-selector? : bool
                                  (string.eq selector "p")]
                                [exponent-selector? : bool
                                  (if (string.eq selector "e")
                                    true
                                    (string.eq selector "E"))]
                                [uppercase-exponent? : bool
                                  (string.eq selector "E")]
                                [uppercase-exponent-expr : comptime.Expr
                                  (comptime.expr-bool uppercase-exponent?)]
                                [special-selector? : bool
                                  (if radix-selector?
                                    true
                                    (if pointer-selector?
                                      true
                                      exponent-selector?))]
                                [raw-pointer? : bool
                                  (match value-kind
                                    ["ptr" true]
                                    ["mut-ptr" true]
                                    [_ false])]
                                [supported-pointer-argument? : bool
                                  (if raw-pointer?
                                    (if borrowed?
                                      (string.eq argument-kind "ref")
                                      true)
                                    false)]
                                [nominal? : bool
                                  (match value-kind
                                    ["struct" true]
                                    ["enum" true]
                                    ["region" true]
                                    [_ false])]
                                [value-key : String (type-key value-type)]
                                ;; Ownership-safe macro capture presents a
                                ;; non-place string expression as a shared
                                ;; borrow of its temporary `str` payload. Keep
                                ;; selector diagnostics at the source-level
                                ;; value type rather than exposing that
                                ;; generated capture owner.
                                [diagnostic-value-key : String
                                  (if (string.eq value-kind "str")
                                    "String"
                                    value-key)]
                                [owner : String
                                  (if nominal?
                                    (type-nominal-module value-type)
                                    "")]
                                [nominal-name : String
                                  (if nominal?
                                    (type-nominal-name value-type)
                                    "")]
                                ;; Owner-hook diagnostics name the source
                                ;; spelling and module, never the internal key.
                                [owner-display : String
                                  (if (string.eq owner "")
                                    "the main module"
                                    (comptime.string-append "module " owner))]
                                [plain-name : String "to-string"]
                                [qualified-name : String
                                  (comptime.string-append
                                    "to-string-"
                                    nominal-name)]
                                [plain-present? : bool
                                  (if nominal?
                                    (comptime.module-value? owner plain-name)
                                    false)]
                                [qualified-present? : bool
                                  (if nominal?
                                    (comptime.module-value?
                                      owner
                                      qualified-name)
                                    false)]
                                [direct-plain-name : String "format-write"]
                                [direct-qualified-name : String
                                  (comptime.string-append
                                    "format-write-"
                                    nominal-name)]
                                [direct-plain-present? : bool
                                  (if nominal?
                                    (comptime.module-value?
                                      owner
                                      direct-plain-name)
                                    false)]
                                [direct-qualified-present? : bool
                                  (if nominal?
                                    (comptime.module-value?
                                      owner
                                      direct-qualified-name)
                                    false)]
                                [direct-hook-dispatch : i64
                                  (+
                                    (if direct-plain-present?
                                      1
                                      0)
                                    (if direct-qualified-present?
                                      2
                                      0))]
                                [direct-hook-present? : bool
                                  (if direct-plain-present?
                                    true
                                    direct-qualified-present?)]
                                [default-options? : bool
                                  (if (= fill-code 32)
                                    (if (= alignment 0)
                                      (if (= sign 0)
                                        (if (= alternate 0)
                                          (if (= zero 0)
                                            (if (= width-kind 0)
                                              (if (= precision-kind 0)
                                                (string.eq selector "")
                                                false)
                                              false)
                                            false)
                                          false)
                                        false)
                                      false)
                                    false)]
                                [plain-contract : String
                                  (comptime.string-append
                                    "to-string : (-> (& "
                                    (comptime.string-append
                                      nominal-name
                                      ") String)"))]
                                [qualified-contract : String
                                  (comptime.string-append
                                    qualified-name
                                    (comptime.string-append
                                      " : (-> (& "
                                      (comptime.string-append
                                        nominal-name
                                        ") String)")))]
                                [expected-contract : String
                                  (comptime.string-append
                                    plain-contract
                                    (comptime.string-append
                                      " or "
                                      qualified-contract))]
                                [plain-matches? : bool
                                  (if plain-present?
                                    (comptime.function-shared-borrow-returns-string?
                                      (comptime.module-value-type
                                        owner
                                        plain-name)
                                      value-type)
                                    false)]
                                [qualified-matches? : bool
                                  (if qualified-present?
                                    (comptime.function-shared-borrow-returns-string?
                                      (comptime.module-value-type
                                        owner
                                        qualified-name)
                                      value-type)
                                    false)]
                                [hook-dispatch : i64
                                  (if special-selector?
                                    4
                                    (+
                                      (if plain-matches?
                                        1
                                        0)
                                      (if qualified-matches?
                                        2
                                        0)))]
                                [hook-present? : bool
                                  (if plain-present?
                                    true
                                    qualified-present?)]
                                [integral? : bool
                                  (match value-kind
                                    ["i8" true]
                                    ["i16" true]
                                    ["i32" true]
                                    ["i64" true]
                                    ["u8" true]
                                    ["u16" true]
                                    ["u32" true]
                                    ["u64" true]
                                    [_ false])]
                                [float? : bool
                                  (match value-kind
                                    ["f64" true]
                                    ["f32" true]
                                    [_ false])]
                                [numeric? : bool
                                  (if integral?
                                    true
                                    (if float?
                                      true
                                      pointer-selector?))]
                                [use-direct-hook? : bool
                                  (if nominal?
                                    (if default-options?
                                      direct-hook-present?
                                      false)
                                    false)]
                                [direct-rendered : comptime.Expr
                                  (match direct-hook-dispatch
                                    [1
                                      `(stdlib.format.format-direct-hook-materialize
                                        ,(comptime.type-expr argument-type)
                                        ,value
                                        ,(comptime.module-value-expr
                                          owner
                                          direct-plain-name))]
                                    [2
                                      `(stdlib.format.format-direct-hook-materialize
                                        ,(comptime.type-expr argument-type)
                                        ,value
                                        ,(comptime.module-value-expr
                                          owner
                                          direct-qualified-name))]
                                    [3
                                      (comptime.comptime-error
                                        (comptime.string-append
                                          "format: ambiguous direct Formatter hooks for "
                                          (comptime.string-append
                                            nominal-name
                                            (comptime.string-append
                                              " in "
                                              owner-display))))]
                                    [_ (comptime.expr-string "")])]
                                [display-rendered : comptime.Expr
                                  (if nominal?
                                    (if use-direct-hook?
                                      direct-rendered
                                      (match hook-dispatch
                                        [4 (comptime.expr-string "")]
                                        [3
                                          (comptime.comptime-error
                                            (comptime.string-append
                                              "format: ambiguous owner hooks for "
                                              (comptime.string-append
                                                nominal-name
                                                (comptime.string-append
                                                  " in "
                                                  (comptime.string-append
                                                    owner-display
                                                    (comptime.string-append
                                                      "; define only one of "
                                                      expected-contract))))))]
                                        [1
                                          (if borrowed?
                                            `(,(comptime.module-value-expr
                                                owner
                                                plain-name)
                                              ,value)
                                            (comptime.expr-shared-call1
                                              (comptime.module-value-expr
                                                owner
                                                plain-name)
                                              value))]
                                        [2
                                          (if borrowed?
                                            `(,(comptime.module-value-expr
                                                owner
                                                qualified-name)
                                              ,value)
                                            (comptime.expr-shared-call1
                                              (comptime.module-value-expr
                                                owner
                                                qualified-name)
                                              value))]
                                        [_
                                          (if hook-present?
                                            (comptime.comptime-error
                                              (comptime.string-append
                                                "format: owner hook has wrong signature for "
                                                (comptime.string-append
                                                  nominal-name
                                                  (comptime.string-append
                                                    " in "
                                                    (comptime.string-append
                                                      owner-display
                                                      (comptime.string-append
                                                        "; expected "
                                                        expected-contract))))))
                                            (comptime.comptime-error
                                              (comptime.string-append
                                                "format: unsupported nominal type "
                                                (comptime.string-append
                                                  nominal-name
                                                  (comptime.string-append
                                                    " defined in "
                                                    (comptime.string-append
                                                      owner-display
                                                      (comptime.string-append
                                                        "; expected "
                                                        expected-contract)))))))]))
                                    (match value-kind
                                      ["string"
                                        (if borrowed?
                                          `(stdlib.string.copy ,value)
                                          value)]
                                      ["str" `(stdlib.string.copy ,value)]
                                      ["i8"
                                        (if borrowed?
                                          `(stdlib.string.int->string
                                            (cast (deref ,value) : i64))
                                          `(stdlib.string.int->string
                                            (cast ,value : i64)))]
                                      ["i16"
                                        (if borrowed?
                                          `(stdlib.string.int->string
                                            (cast (deref ,value) : i64))
                                          `(stdlib.string.int->string
                                            (cast ,value : i64)))]
                                      ["i32"
                                        (if borrowed?
                                          `(stdlib.string.int->string
                                            (cast (deref ,value) : i64))
                                          `(stdlib.string.int->string
                                            (cast ,value : i64)))]
                                      ["i64"
                                        (if borrowed?
                                          `(stdlib.string.int->string
                                            (deref ,value))
                                          `(stdlib.string.int->string ,value))]
                                      ["u8"
                                        (if borrowed?
                                          `(stdlib.format.format-u64-core
                                            (cast (deref ,value) : u64))
                                          `(stdlib.format.format-u64-core
                                            (cast ,value : u64)))]
                                      ["u16"
                                        (if borrowed?
                                          `(stdlib.format.format-u64-core
                                            (cast (deref ,value) : u64))
                                          `(stdlib.format.format-u64-core
                                            (cast ,value : u64)))]
                                      ["u32"
                                        (if borrowed?
                                          `(stdlib.format.format-u64-core
                                            (cast (deref ,value) : u64))
                                          `(stdlib.format.format-u64-core
                                            (cast ,value : u64)))]
                                      ["u64"
                                        (if borrowed?
                                          `(stdlib.format.format-u64-core
                                            (deref ,value))
                                          `(stdlib.format.format-u64-core
                                            ,value))]
                                      ["bool"
                                        (if borrowed?
                                          `(if (deref ,value)
                                            "true"
                                            "false")
                                          `(if ,value
                                            "true"
                                            "false"))]
                                      ["char"
                                        (if borrowed?
                                          `(stdlib.format.format-char-string
                                            (deref ,value))
                                          `(stdlib.format.format-char-string
                                            ,value))]
                                      ["f64"
                                        (if borrowed?
                                          `(stdlib.format.format-float-core
                                            (deref ,value))
                                          `(stdlib.format.format-float-core
                                            ,value))]
                                      ["f32"
                                        (if borrowed?
                                          `(stdlib.format.format-f32-core
                                            (deref ,value))
                                          `(stdlib.format.format-f32-core
                                            ,value))]
                                      ["arguments"
                                        (if borrowed?
                                          `(stdlib.format.format-arguments-materialize
                                            (deref ,value))
                                          `(stdlib.format.format-arguments-materialize
                                            ,value))]
                                      ["ptr"
                                        (if special-selector?
                                          (comptime.expr-string "")
                                          (comptime.comptime-error
                                            (comptime.string-append
                                              "format: unsupported argument type "
                                              value-key)))]
                                      ["mut-ptr"
                                        (if special-selector?
                                          (comptime.expr-string "")
                                          (comptime.comptime-error
                                            (comptime.string-append
                                              "format: unsupported argument type "
                                              value-key)))]
                                      [_
                                        (if special-selector?
                                          (comptime.expr-string "")
                                          (comptime.comptime-error
                                            (comptime.string-append
                                              "format: unsupported argument type "
                                              value-key)))]))]
                                [radix-value : comptime.Expr
                                  (match value-kind
                                    ["i8"
                                      (if borrowed?
                                        `(cast (cast (deref ,value) : u8) : u64)
                                        `(cast (cast ,value : u8) : u64))]
                                    ["i16"
                                      (if borrowed?
                                        `(cast
                                          (cast (deref ,value) : u16)
                                          : u64)
                                        `(cast (cast ,value : u16) : u64))]
                                    ["i32"
                                      (if borrowed?
                                        `(cast
                                          (cast (deref ,value) : u32)
                                          : u64)
                                        `(cast (cast ,value : u32) : u64))]
                                    ["i64"
                                      (if borrowed?
                                        `(cast (deref ,value) : u64)
                                        `(cast ,value : u64))]
                                    ["u8"
                                      (if borrowed?
                                        `(cast (deref ,value) : u64)
                                        `(cast ,value : u64))]
                                    ["u16"
                                      (if borrowed?
                                        `(cast (deref ,value) : u64)
                                        `(cast ,value : u64))]
                                    ["u32"
                                      (if borrowed?
                                        `(cast (deref ,value) : u64)
                                        `(cast ,value : u64))]
                                    ["u64"
                                      (if borrowed?
                                        `(deref ,value)
                                        value)]
                                    [_ (comptime.expr-int 0)])]
                                [radix-shift : i64
                                  (match selector
                                    ["b" 1]
                                    ["o" 3]
                                    [_ 4])]
                                [radix-uppercase : i64
                                  (if (string.eq selector "X")
                                    1
                                    0)]
                                [rendered
                                  : comptime.Expr
                                  ;; Macro CTFE runs before cond is available.
                                  ;; lint-allow: nested-if-ladder
                                  (if radix-selector?
                                    (if integral?
                                      `(stdlib.format.format-u64-radix-core
                                        ,radix-value
                                        ,(comptime.expr-int radix-shift)
                                        (!=
                                          ,(comptime.expr-int radix-uppercase)
                                          0)
                                        (!= ,alternate-expr 0))
                                      (comptime.comptime-error
                                        (comptime.string-append
                                          "format: radix selector '"
                                          (comptime.string-append
                                            selector
                                            (comptime.string-append
                                              "' requires a fixed-width integer argument; got "
                                              (type-key argument-type))))))
                                    (if pointer-selector?
                                      (if supported-pointer-argument?
                                        (if borrowed?
                                          `(stdlib.format.format-pointer-core
                                            (ptr->int (deref ,value)))
                                          `(stdlib.format.format-pointer-core
                                            (ptr->int ,value)))
                                        (comptime.comptime-error
                                          (comptime.string-append
                                            "format: 'p' selector requires (Ptr T), (MutPtr T), or a shared borrow of a raw-pointer value; got "
                                            (type-key argument-type))))
                                      (if exponent-selector?
                                        (comptime.expr-string "")
                                        display-rendered)))]
                                (if exponent-selector?
                                  (if (if integral?
                                    true
                                    float?)
                                    unit
                                    (comptime.comptime-error
                                      (comptime.string-append
                                        (comptime.string-append
                                          "format: '"
                                          selector)
                                        (comptime.string-append
                                          "' selector requires an integer or float argument; got "
                                          diagnostic-value-key))))
                                  unit)
                                (if (string.eq selector "")
                                  unit
                                  (if special-selector?
                                    unit
                                    (comptime.comptime-error
                                      (comptime.string-append
                                        "format: type selector is parsed but not supported yet: "
                                        selector))))
                                (if (= sign 1)
                                  (if numeric?
                                    unit
                                    (comptime.comptime-error
                                      "format: '+' sign requires a numeric argument"))
                                  unit)
                                (let
                                  [resolved-width : comptime.Expr
                                    `(stdlib.format.format-count-resolved
                                      ,width-kind-expr
                                      ,(comptime.type-expr width-type-source)
                                      ,width-value
                                      "width")]
                                  [resolved-precision : comptime.Expr
                                    `(stdlib.format.format-count-resolved
                                      ,precision-kind-expr
                                      ,(comptime.type-expr
                                        precision-type-source)
                                      ,precision-value
                                      "precision")]
                                  [precision-applies?
                                    : bool
                                    ;; lint-allow: nested-if-ladder
                                    (if (= precision-kind 0)
                                      false
                                      (if exponent-selector?
                                        true
                                        (if integral?
                                          false
                                          (not pointer-selector?))))]
                                  [default-options? : bool
                                    (if (= fill-code 32)
                                      (if (= alignment 0)
                                        (if (= sign 0)
                                          (if (= alternate 0)
                                            (if (= zero 0)
                                              (if (= width-kind 0)
                                                (not precision-applies?)
                                                false)
                                              false)
                                            false)
                                          false)
                                        false)
                                      false)]
                                  [width-runtime? : bool (> width-kind 1)]
                                  [precision-runtime? : bool
                                    (> precision-kind 1)]
                                  [width-name : String
                                    (comptime.syntax-name-fresh
                                      "__tl_format_resolved_width")]
                                  [precision-name : String
                                    (comptime.syntax-name-fresh
                                      "__tl_format_resolved_precision")]
                                  [width-var : comptime.Expr
                                    (comptime.expr-var width-name)]
                                  [precision-var : comptime.Expr
                                    (comptime.expr-var precision-name)]
                                  [transported-width : comptime.Expr
                                    (if width-runtime?
                                      width-var
                                      resolved-width)]
                                  [pointer-alternate? : bool
                                    (if pointer-selector?
                                      (= alternate 1)
                                      false)]
                                  [effective-width : comptime.Expr
                                    (if pointer-alternate?
                                      (if (= width-kind 0)
                                        (comptime.expr-int 18)
                                        transported-width)
                                      transported-width)]
                                  [effective-zero : comptime.Expr
                                    (if pointer-alternate?
                                      (comptime.expr-int 1)
                                      zero-expr)]
                                  [transported-precision : comptime.Expr
                                    (if precision-runtime?
                                      precision-var
                                      resolved-precision)]
                                  [rendered-with-precision : comptime.Expr
                                    (if exponent-selector?
                                      (match value-kind
                                        ["i8"
                                          (if borrowed?
                                            `(stdlib.format.format-i64-exponent-core
                                              (cast (deref ,value) : i64)
                                              (!= ,precision-kind-expr 0)
                                              ,transported-precision
                                              ,uppercase-exponent-expr)
                                            `(stdlib.format.format-i64-exponent-core
                                              (cast ,value : i64)
                                              (!= ,precision-kind-expr 0)
                                              ,transported-precision
                                              ,uppercase-exponent-expr))]
                                        ["i16"
                                          (if borrowed?
                                            `(stdlib.format.format-i64-exponent-core
                                              (cast (deref ,value) : i64)
                                              (!= ,precision-kind-expr 0)
                                              ,transported-precision
                                              ,uppercase-exponent-expr)
                                            `(stdlib.format.format-i64-exponent-core
                                              (cast ,value : i64)
                                              (!= ,precision-kind-expr 0)
                                              ,transported-precision
                                              ,uppercase-exponent-expr))]
                                        ["i32"
                                          (if borrowed?
                                            `(stdlib.format.format-i64-exponent-core
                                              (cast (deref ,value) : i64)
                                              (!= ,precision-kind-expr 0)
                                              ,transported-precision
                                              ,uppercase-exponent-expr)
                                            `(stdlib.format.format-i64-exponent-core
                                              (cast ,value : i64)
                                              (!= ,precision-kind-expr 0)
                                              ,transported-precision
                                              ,uppercase-exponent-expr))]
                                        ["i64"
                                          (if borrowed?
                                            `(stdlib.format.format-i64-exponent-core
                                              (deref ,value)
                                              (!= ,precision-kind-expr 0)
                                              ,transported-precision
                                              ,uppercase-exponent-expr)
                                            `(stdlib.format.format-i64-exponent-core
                                              ,value
                                              (!= ,precision-kind-expr 0)
                                              ,transported-precision
                                              ,uppercase-exponent-expr))]
                                        ["u8"
                                          (if borrowed?
                                            `(stdlib.format.format-u64-exponent-core
                                              (cast (deref ,value) : u64)
                                              (!= ,precision-kind-expr 0)
                                              ,transported-precision
                                              ,uppercase-exponent-expr)
                                            `(stdlib.format.format-u64-exponent-core
                                              (cast ,value : u64)
                                              (!= ,precision-kind-expr 0)
                                              ,transported-precision
                                              ,uppercase-exponent-expr))]
                                        ["u16"
                                          (if borrowed?
                                            `(stdlib.format.format-u64-exponent-core
                                              (cast (deref ,value) : u64)
                                              (!= ,precision-kind-expr 0)
                                              ,transported-precision
                                              ,uppercase-exponent-expr)
                                            `(stdlib.format.format-u64-exponent-core
                                              (cast ,value : u64)
                                              (!= ,precision-kind-expr 0)
                                              ,transported-precision
                                              ,uppercase-exponent-expr))]
                                        ["u32"
                                          (if borrowed?
                                            `(stdlib.format.format-u64-exponent-core
                                              (cast (deref ,value) : u64)
                                              (!= ,precision-kind-expr 0)
                                              ,transported-precision
                                              ,uppercase-exponent-expr)
                                            `(stdlib.format.format-u64-exponent-core
                                              (cast ,value : u64)
                                              (!= ,precision-kind-expr 0)
                                              ,transported-precision
                                              ,uppercase-exponent-expr))]
                                        ["u64"
                                          (if borrowed?
                                            `(stdlib.format.format-u64-exponent-core
                                              (deref ,value)
                                              (!= ,precision-kind-expr 0)
                                              ,transported-precision
                                              ,uppercase-exponent-expr)
                                            `(stdlib.format.format-u64-exponent-core
                                              ,value
                                              (!= ,precision-kind-expr 0)
                                              ,transported-precision
                                              ,uppercase-exponent-expr))]
                                        ["f64"
                                          (if borrowed?
                                            `(stdlib.format.format-float-exponent-core
                                              (deref ,value)
                                              (!= ,precision-kind-expr 0)
                                              ,transported-precision
                                              ,uppercase-exponent-expr)
                                            `(stdlib.format.format-float-exponent-core
                                              ,value
                                              (!= ,precision-kind-expr 0)
                                              ,transported-precision
                                              ,uppercase-exponent-expr))]
                                        ["f32"
                                          (if borrowed?
                                            `(stdlib.format.format-f32-exponent-core
                                              (deref ,value)
                                              (!= ,precision-kind-expr 0)
                                              ,transported-precision
                                              ,uppercase-exponent-expr)
                                            `(stdlib.format.format-f32-exponent-core
                                              ,value
                                              (!= ,precision-kind-expr 0)
                                              ,transported-precision
                                              ,uppercase-exponent-expr))]
                                        [_ rendered])
                                      (if (if float?
                                        (!= precision-kind 0)
                                        false)
                                        (match value-kind
                                          ["f64"
                                            (if borrowed?
                                              `(stdlib.format.format-float-fixed-core
                                                (deref ,value)
                                                ,transported-precision)
                                              `(stdlib.format.format-float-fixed-core
                                                ,value
                                                ,transported-precision))]
                                          ["f32"
                                            (if borrowed?
                                              `(stdlib.format.format-f32-fixed-core
                                                (deref ,value)
                                                ,transported-precision)
                                              `(stdlib.format.format-f32-fixed-core
                                                ,value
                                                ,transported-precision))]
                                          [_ rendered])
                                        rendered))]
                                  [borrow-layout? : bool
                                    (match write-piece
                                      [(comptime.Expr.Int _) false]
                                      [_ true])]
                                  [formatted : comptime.Expr
                                    (if default-options?
                                      (if borrow-layout?
                                        `(let
                                          [__tl_format_rendered
                                            ,rendered-with-precision]
                                          (,write-piece
                                            ,formatter
                                            (& __tl_format_rendered))
                                          "")
                                        rendered-with-precision)
                                      (let
                                        [layout-options : comptime.Expr
                                          `(stdlib.format.FormatOptions
                                            (cast ,fill-expr : char)
                                            ,alignment-expr
                                            ,sign-expr
                                            (!= ,alternate-expr 0)
                                            (!= ,effective-zero 0)
                                            ,effective-width
                                            (!= ,precision-kind-expr 0)
                                            ,transported-precision)]
                                        (if borrow-layout?
                                          `(let
                                            [__tl_format_layout_text
                                              ,rendered-with-precision]
                                            [__tl_format_layout_options
                                              ,layout-options]
                                            (stdlib.format.format-write-layout!
                                              ,formatter
                                              ,write-piece
                                              (& __tl_format_layout_text)
                                              ,(comptime.expr-bool numeric?)
                                              (& __tl_format_layout_options))
                                            "")
                                          `(stdlib.format.format-apply-options
                                            ,rendered-with-precision
                                            ,(comptime.expr-bool numeric?)
                                            ,layout-options))))]
                                  [precision-checked : comptime.Expr
                                    (if precision-runtime?
                                      (comptime.expr-let-scope
                                        precision-name
                                        resolved-precision
                                        formatted)
                                      formatted)]
                                  (if width-runtime?
                                    (comptime.expr-let-scope
                                      width-name
                                      resolved-width
                                      precision-checked)
                                    precision-checked)))]
                            [_
                              (comptime.comptime-error
                                "format: internal precision option is malformed")])]
                        [_
                          (comptime.comptime-error
                            "format: internal width option is malformed")])]
                    [_
                      (comptime.comptime-error
                        "format: internal zero option is malformed")])]
                [_
                  (comptime.comptime-error
                    "format: internal alternate option is malformed")])]
            [_
              (comptime.comptime-error
                "format: internal sign option is malformed")])]
        [_
          (comptime.comptime-error
            "format: internal alignment option is malformed")])]
    [_ (comptime.comptime-error "format: internal fill option is malformed")]))

;: Debug state supplied to an owner hook. Only Debug child dispatch spends
;: the remaining depth, and only aggregate entries advance indentation.
(defstruct DebugContext
  (options DebugOptions)
  (remaining-depth i64)
  (indentation i64)
  (width-present bool))

;: Read the resolved options for a custom Debug layout.
(define (debug-options [context : DebugContext]) : DebugOptions
  context.options)

;: Whether a Debug child can be entered.
(define (debug-has-depth? [context : DebugContext]) : bool
  (> context.remaining-depth 0))

;: Pass the same options to a child with one fewer remaining descent.
(define (debug-descend [context : DebugContext]) : DebugContext
  (DebugContext
    context.options
    (- context.remaining-depth 1)
    context.indentation
    context.width-present))

;: Record a hook failure while preserving any earlier destination error.
(define (debug-note-result!
  [formatter : (&mut Formatter)]
  [result : FormatResult]) : unit
  (match result
    [(FormatOk) unit]
    [(FormatErr status)
      (when (= formatter.status 0) (set! formatter.status status))]))

;: Signature witness for the arguments following a shared nominal receiver.
(define (debug-hook-tail
  [_formatter : (&mut Formatter)]
  [_context : DebugContext]) : FormatResult
  FormatOk)

;: Look up a registered Debug implementation and check the complete writer ABI.
(defmacro (debug-registered!
  [T : type]
  [expected : type]
  [value : comptime.Expr]
  [formatter : comptime.Expr]
  [context : comptime.Expr]) : unit
  (let
    [owner : String
      (comptime.string-append "stdlib.debug.generated." (type-key T))]
    (if (comptime.module-value? owner "debug-root")
      (let
        [signature : comptime.Expr
          (comptime.module-value-type owner "debug-root")]
        ;; Borrowing a reference place reborrows its referent. The
        ;; reference registration therefore takes that checked shared view.
        [receiver-type : comptime.Expr
          (match (type-kind T)
            ["ref" (comptime.reference-element-type T)]
            ["mut-ref" (comptime.reference-element-type T)]
            [_ T])]
        [matches : bool false]
        (if (string.eq (type-kind signature) "function")
          (if (= (function-param-count signature) 3)
            (let
              [receiver : comptime.Expr (function-param-type signature 0)]
              [sink : comptime.Expr (function-param-type signature 1)]
              (if (string.eq (type-kind receiver) "ref")
                (if (string.eq (type-kind sink) "mut-ref")
                  (set!
                    matches
                    (if (string.eq
                      (type-key (comptime.reference-element-type receiver))
                      (type-key receiver-type))
                      (if (string.eq
                        (type-key (comptime.reference-element-type sink))
                        (type-key
                          (comptime.reference-element-type
                            (function-param-type expected 1))))
                        (if (string.eq
                          (type-key (function-param-type signature 2))
                          (type-key (function-param-type expected 2)))
                          (string.eq
                            (type-key (function-return-type signature))
                            (type-key (function-return-type expected)))
                          false)
                        false)
                      false))
                  unit)
                unit))
            unit)
          unit)
        (if matches
          (let
            [root : comptime.Expr
              (comptime.module-value-expr owner "debug-root")]
            `(let
              [result (,root (& ,value) ,formatter ,context)]
              (stdlib.format.debug-note-result! ,formatter result)))
          (comptime.comptime-error "format: wrong-shaped structural Debug root")))
      (let
        [kind : String (type-kind T)]
        [nominal : bool
          (match kind
            ["struct" true]
            ["enum" true]
            [_ false])]
        [name : String
          (if nominal
            (if (string.eq (type-nominal-module T) "")
              (type-nominal-name T)
              (comptime.string-append
                (type-nominal-module T)
                (comptime.string-append "." (type-nominal-name T))))
            (type-key T))]
        [reason : String
          (if nominal
            "format: Debug is not implemented for nominal type "
            "format: Debug is not implemented for type ")]
        ;; Keys are opaque and cannot be pasted into a type position. Build
        ;; the import operand from reflection while keeping nominal types atomic.
        [todo : comptime.ExprList
          (comptime.expr-list-cons
            (comptime.type-expr T)
            (comptime.expr-list-empty))]
        [spelling : String ""]
        [recoverable : bool true]
        [explicit-type : bool false]
        (while (> (comptime.expr-list-length todo) 0)
          (let
            [part : comptime.Expr (comptime.expr-list-nth todo 0)]
            [rest : comptime.ExprList (comptime.expr-list-empty)]
            [i : i64 (- (comptime.expr-list-length todo) 1)]
            (while (> i 0)
              (set!
                rest
                (comptime.expr-list-cons (comptime.expr-list-nth todo i) rest))
              (set! i (- i 1)))
            (if (comptime.expr-string? part)
              (set!
                spelling
                (comptime.string-append
                  spelling
                  (comptime.expr-string-value part)))
              (let
                [ty : comptime.Expr (comptime.expr-list-type-nth todo 0)]
                [kind : String (type-kind ty)]
                [constructor : String
                  (match kind
                    ["array" "Array"]
                    ["dyn-array" "__tl_dyn-array"]
                    ["slice" "Slice"]
                    ["tuple" "Tuple"]
                    ["ref" "&"]
                    ["mut-ref" "&mut"]
                    ["box" "Box"]
                    ["function" "->"]
                    [_ ""])]
                (if (string.eq constructor "")
                  (let
                    [leaf : String
                      (match kind
                        ["string" "String"]
                        ["struct" (type-nominal-name ty)]
                        ["enum" (type-nominal-name ty)]
                        [_ kind])]
                    [arguments : comptime.ExprList
                      (comptime.expr-call-args `,ty)]
                    [nominal-args : bool
                      (match kind
                        ["struct" (> (comptime.expr-list-length arguments) 1)]
                        ["enum" (> (comptime.expr-list-length arguments) 1)]
                        [_ false])]
                    [owner : String
                      (match kind
                        ["struct" (type-nominal-module ty)]
                        ["enum" (type-nominal-module ty)]
                        [_ ""])]
                    (if (match kind
                      ["ptr" true]
                      ["mut-ptr" true]
                      ["region" true]
                      ["invalidate" true]
                      ["c-function" true]
                      [_ false])
                      (set! recoverable false)
                      unit)
                    (if nominal-args
                      (begin
                        (set! explicit-type true)
                        (set! spelling (comptime.string-append spelling "(")))
                      unit)
                    (if (string.eq owner "")
                      unit
                      (set!
                        spelling
                        (comptime.string-append
                          spelling
                          (comptime.string-append owner "."))))
                    (set! spelling (comptime.string-append spelling leaf))
                    (if nominal-args
                      (begin
                        (set! i 1)
                        (while (< i (comptime.expr-list-length arguments))
                          (match (comptime.expr-list-nth arguments i)
                            [(comptime.Expr.Var lifetime)
                              (set!
                                spelling
                                (comptime.string-append
                                  spelling
                                  (comptime.string-append " " lifetime)))]
                            [_ (set! recoverable false)])
                          (set! i (+ i 1)))
                        (set! spelling (comptime.string-append spelling ")")))
                      unit))
                  (let
                    [array-size : i64
                      (if (string.eq kind "array")
                        (array-length ty)
                        0)]
                    [suffix : String
                      (if (string.eq kind "array")
                        (comptime.string-append
                          " "
                          (comptime.string-append
                            (comptime.int->string array-size)
                            ")"))
                        ")")]
                    [count : i64
                      (match kind
                        ["tuple" (tuple-element-count ty)]
                        ["function" (+ 1 (function-param-count ty))]
                        [_ 1])]
                    (set!
                      spelling
                      (comptime.string-append
                        spelling
                        (comptime.string-append "(" constructor)))
                    (set!
                      rest
                      (comptime.expr-list-cons
                        (comptime.expr-string suffix)
                        rest))
                    (set! i (- count 1))
                    (while (>= i 0)
                      (let
                        [child : comptime.Expr
                          (match kind
                            ["tuple" (tuple-element-type ty i)]
                            ["function"
                              (if (= i (function-param-count ty))
                                (function-return-type ty)
                                (function-param-type ty i))]
                            ["box" (box-element-type ty)]
                            ["ref" (reference-element-type ty)]
                            ["mut-ref" (reference-element-type ty)]
                            [_ (array-element-type ty)])]
                        (set!
                          rest
                          (comptime.expr-list-cons
                            (comptime.type-expr child)
                            rest))
                        (set!
                          rest
                          (comptime.expr-list-cons
                            (comptime.expr-string " ")
                            rest))
                        (set! i (- i 1))))))))
            (set! todo rest)))
        (if recoverable
          (if explicit-type
            (set!
              spelling
              (comptime.string-append
                "(type "
                (comptime.string-append spelling ")")))
            unit)
          (set! spelling "<root-type>"))
        (let
          [suffix : String
            (if recoverable
              ") as type-debug)"
              ") as type-debug), substituting the operand's declared type for <root-type>")]
          (comptime.comptime-error
            (comptime.string-append
              reason
              (comptime.string-append
                name
                (comptime.string-append
                  "; missing structural Debug registration; bring (import stdlib.debug) into scope, then add (import (stdlib.debug.derive "
                  (comptime.string-append spelling suffix))))))))))

;: Supply the canonical signature at a type-operand boundary.
(defmacro (debug-registration-call!
  [T : type]
  [value : comptime.Expr]
  [formatter : comptime.Expr]
  [context : comptime.Expr]) : unit
  `(stdlib.format.debug-registered!
    ,T
    (->
      (& ,T)
      (&mut stdlib.format.Formatter)
      stdlib.format.DebugContext
      stdlib.format.FormatResult)
    ,value
    ,formatter
    ,context))

;: Invoke an owner hook without ever constructing a first-class function value.
(defmacro (debug-owner-call!
  [T : type]
  [value : comptime.Expr]
  [formatter : comptime.Expr]
  [context : comptime.Expr]) : unit
  (let
    [info : comptime.ExprList
      (comptime.borrowed-owner-hook
        T
        "debug"
        (comptime.module-value-type "stdlib.format" "debug-hook-tail"))]
    [hook : comptime.Expr (comptime.expr-int 0)]
    [module : String (type-nominal-module T)]
    [length : i64 (__tl_string_length module)]
    [generated : bool false]
    (if (= (comptime.expr-list-length info) 2)
      (set! hook (comptime.expr-list-nth info 1))
      unit)
    ;; A generated `hashmap.Map` / `set.Set` has no hook; its Debug is
    ;; rendered on demand.
    (if (= (comptime.expr-list-length info) 1)
      (match (type-nominal-name T)
        ["Map"
          (if (> length 25)
            (set!
              generated
              (string.eq
                (comptime.string-slice module 0 25)
                "stdlib.hashmap.generated."))
            unit)]
        ["Set"
          (if (> length 21)
            (set!
              generated
              (string.eq
                (comptime.string-slice module 0 21)
                "stdlib.set.generated."))
            unit)]
        [_ unit])
      unit)
    (if generated
      `(let
        [result
          (stdlib.format.debug-unordered!
            ,(comptime.type-expr T)
            (& ,value)
            ,formatter
            ,context)]
        (stdlib.format.debug-note-result! ,formatter result))
      `(stdlib.format.debug-owner-dispatch!
        ,(comptime.type-expr T)
        ,(comptime.expr-list-nth info 0)
        ,hook
        ,value
        ,formatter
        ,context))))

;: Render a generated `hashmap.Map` or `set.Set` on demand, at its first Debug
;: use, history-independently. Bucket order depends on capacity and
;: insertion/removal history, so every occupied key/value is rendered once
;: into an owned fragment with exactly the child context a builder entry would
;: pass, and the fragments are emitted ordered by their rendered bytes (map:
;: key, then value) for the active mode; equal contents print identically. The
;: scan calls the owner module's `len` and `next-occupied` and borrows its
;: `slots` directly: a map `GeneratedHashmapSlot` struct with `key`/`value`
;: fields, or a set `Slot` enum whose `Occupied` payload is the key. When a key
;: or value type lacks safe Debug (a primitive, a safe owner hook, or a safe
;: derive registration), this reports the ordinary missing-Debug diagnostic
;: for `T`. Each child hook runs exactly
;: once, in unspecified relative order; the first child-hook error stops the
;: scan and is returned before any output.
(defmacro (debug-unordered!
  [T : type]
  [borrowed : comptime.Expr]
  [formatter : comptime.Expr]
  [context : comptime.Expr]) : FormatResult
  (let
    [owner : String (type-nominal-module T)]
    [map? : bool (string.eq (type-nominal-name T) "Map")]
    [slot : comptime.Expr T]
    [key-type : comptime.Expr T]
    [value-type : comptime.Expr T]
    [ready : bool true]
    [index : i64 0]
    [field : i64 0]
    [fields : i64 (struct-field-count T)]
    ;; The slot type is the element of the owner's `slots` array.
    (while (< field fields)
      (if (string.eq (struct-field-name T field) "slots")
        (set! slot (array-element-type (struct-field-type T field)))
        unit)
      (set! field (+ field 1)))
    (set! field 0)
    (set!
      fields
      (if map?
        (struct-field-count slot)
        (enum-variant-count slot)))
    ;; A map slot has `key`/`value` fields; a set slot's `Occupied` payload is
    ;; its key.
    (while (< field fields)
      (if map?
        (match (struct-field-name slot field)
          ["key" (set! key-type (struct-field-type slot field))]
          ["value" (set! value-type (struct-field-type slot field))]
          [_ unit])
        (if (string.eq (enum-variant-name slot field) "Occupied")
          (set! key-type (enum-variant-payload-type slot field 0))
          unit))
      (set! field (+ field 1)))
    (set!
      value-type
      (if map?
        value-type
        key-type))
    (while (if ready
      (< index 2)
      false)
      (let
        [operand : comptime.Expr
          (if (= index 0)
            key-type
            value-type)]
        [kind : String (type-kind operand)]
        [leaf : bool
          (match kind
            ["unit" true]
            ["bool" true]
            ["char" true]
            ["string" true]
            ["f32" true]
            ["f64" true]
            ["i8" true]
            ["i16" true]
            ["i32" true]
            ["i64" true]
            ["u8" true]
            ["u16" true]
            ["u32" true]
            ["u64" true]
            [_ false])]
        [nominal : bool
          (match kind
            ["struct" true]
            ["enum" true]
            [_ false])]
        [info : comptime.ExprList
          (if nominal
            (comptime.borrowed-owner-hook
              operand
              "debug"
              (comptime.module-value-type "stdlib.format" "debug-hook-tail"))
            (comptime.expr-list-cons
              (comptime.expr-int 0)
              (comptime.expr-list-empty)))]
        [status : i64 3]
        [registration : String
          (comptime.string-append "stdlib.debug.generated." (type-key operand))]
        (match (comptime.expr-list-nth info 0)
          [(comptime.Expr.Int n) (set! status n)]
          [_ unit])
        ;; Pointers are neither leaves nor nominal, and have no safe registration.
        (match status
          [1 (set! leaf true)]
          [0
            (if (comptime.module-value? registration "debug-root")
              (if (comptime.module-value?
                registration
                "debug-root-requires-unsafe")
                unit
                (set! leaf true))
              unit)]
          [_ unit])
        (if leaf
          unit
          (set! ready false))
        (set! index (+ index 1))))
    (if ready
      (let
        [next : comptime.Expr
          (comptime.module-value-expr owner "next-occupied")]
        [len : comptime.Expr (comptime.module-value-expr owner "len")]
        [child : comptime.Expr `stdlib.format.debug-unordered-entry-context]
        [finish : comptime.Expr
          (if map?
            `stdlib.format.debug-unordered-finish-map!
            `stdlib.format.debug-unordered-finish-set!)]
        ;; The generated module imports the format-free byte ordering when
        ;; stdlib.format is loaded.
        [order : comptime.Expr
          (comptime.module-value-expr "stdlib.debug_unordered" "record-order")]
        [stride : comptime.Expr
          (if map?
            `2
            `1)]
        [length : comptime.Expr
          (if map?
            `(* 2 __tl_debug_unordered_entries)
            `__tl_debug_unordered_entries)]
        [slot-expr : comptime.Expr
          `(&
            (array-ref
              (__tl-project-field-name __tl_debug_unordered_collection "slots")
              __tl_debug_unordered_scan))]
        [render : comptime.Expr
          (if map?
            `(let
              [__tl_debug_unordered_slot ,slot-expr]
              (set!
                (array-ref
                  __tl_debug_unordered_fragments
                  (* __tl_debug_unordered_count 2))
                (stdlib.format.format-materialize-at!
                  stdlib.format.debug-unordered-fragment!
                  ,(comptime.type-expr key-type)
                  (__tl-project-field-name __tl_debug_unordered_slot "key")
                  __tl_debug_unordered_child
                  __tl_debug_unordered_status))
              (set!
                (array-ref
                  __tl_debug_unordered_fragments
                  (+ (* __tl_debug_unordered_count 2) 1))
                (stdlib.format.format-materialize-at!
                  stdlib.format.debug-unordered-fragment!
                  ,(comptime.type-expr value-type)
                  (__tl-project-field-name __tl_debug_unordered_slot "value")
                  __tl_debug_unordered_child
                  __tl_debug_unordered_status)))
            ;; The variant resolves against the scrutinee's enum.
            `(match ,slot-expr
              [(Occupied __tl_debug_unordered_key _)
                (set!
                  (array-ref
                    __tl_debug_unordered_fragments
                    __tl_debug_unordered_count)
                  (stdlib.format.format-materialize-at!
                    stdlib.format.debug-unordered-fragment!
                    ,(comptime.type-expr value-type)
                    __tl_debug_unordered_key
                    __tl_debug_unordered_child
                    __tl_debug_unordered_status))]
              [_ unit]))]
        `(let
          [__tl_debug_unordered_context : stdlib.format.DebugContext ,context]
          [__tl_debug_unordered_collection ,borrowed]
          [__tl_debug_unordered_child : stdlib.format.DebugContext
            (,child __tl_debug_unordered_context)]
          [__tl_debug_unordered_entries : i64
            (,len __tl_debug_unordered_collection)]
          [__tl_debug_unordered_fragments : (__tl_dyn-array String)
            (__tl_make-array String ,length)]
          [__tl_debug_unordered_count : i64 0]
          [__tl_debug_unordered_status : i64 0]
          [__tl_debug_unordered_scan : i64
            (,next __tl_debug_unordered_collection 0)]
          (while (if (= __tl_debug_unordered_status 0)
            (< __tl_debug_unordered_count __tl_debug_unordered_entries)
            false)
            ,render
            (set! __tl_debug_unordered_count (+ __tl_debug_unordered_count 1))
            (set!
              __tl_debug_unordered_scan
              (,next
                __tl_debug_unordered_collection
                (+ __tl_debug_unordered_scan 1))))
          (let
            [__tl_debug_unordered_order : (__tl_dyn-array i64)
              (,order
                (& __tl_debug_unordered_fragments)
                ,stride
                __tl_debug_unordered_count)]
            (,finish
              ,formatter
              __tl_debug_unordered_context
              __tl_debug_unordered_fragments
              __tl_debug_unordered_order
              __tl_debug_unordered_count
              __tl_debug_unordered_status))))
      `(stdlib.format.debug-owner-dispatch!
        ,(comptime.type-expr T)
        0
        0
        (deref ,borrowed)
        ,formatter
        ,context))))

;: Render one `debug-unordered!` key or value exactly as a builder entry child
;: would, into a scratch Formatter, and move a child-hook error into `status`.
(defmacro (debug-unordered-fragment!
  [T : type]
  [formatter : comptime.Expr]
  [value : comptime.Expr]
  [context : comptime.Expr]
  [status : comptime.Expr]) : String
  `(begin
    (stdlib.format.debug-child-resolved!
      ,(comptime.type-expr T)
      ,value
      ,formatter
      ,context)
    (stdlib.format.debug-unordered-take-status! ,formatter (&mut ,status))))

;: Context a builder entry passes to its children: one more indentation level.
(define (debug-unordered-entry-context [context : DebugContext]) : DebugContext
  (DebugContext
    context.options
    context.remaining-depth
    (+ context.indentation 1)
    context.width-present))

;: Move the scratch Formatter's first error into `status` and clear it, so the
;: String sink never treats a child-hook error as its own failure.
(define (debug-unordered-take-status!
  [formatter : (&mut formatter Formatter)]
  [status : (&mut status i64)]) : String
  (when
    (!= formatter.status 0)
    (when (= (deref status) 0) (set! (deref status) formatter.status))
    (set! formatter.status 0))
  "")

;: Write one pre-rendered entry with the builder's punctuation and layout.
;: A nonempty `key` is a map key followed by `": "`; set entries pass "".
(define (debug-unordered-emit-entry!
  [state : (&mut builder (DebugBuilderState sink))]
  [key : String]
  [value : String]) : unit
  (debug-builder-before! state)
  (when
    (> (string.string-length (& key)) 0)
    (formatter-write-string! state.formatter key)
    (formatter-write-string! state.formatter ": "))
  (formatter-write-string! state.formatter value)
  (debug-builder-after! state))

;: Report the first child-hook error without writing any collection output.
(define (debug-unordered-scan-failed
  [sink : (&mut sink Formatter)]
  [status : i64]) : FormatResult
  (debug-note-result! sink (FormatErr status))
  (FormatErr status))

;: Emit `count` rendered key/value records as a map in `order`, the canonical
;: record order from `stdlib.debug_unordered.record-order`.
(define (debug-unordered-finish-map!
  [sink : (&mut sink Formatter)]
  [context : DebugContext]
  [fragments : (__tl_dyn-array String)]
  [order : (__tl_dyn-array i64)]
  [count : i64]
  [status : i64]) : FormatResult
  (if (!= status 0)
    (debug-unordered-scan-failed sink status)
    (let
      [builder (debug-map sink context)]
      [i : i64 0]
      (while (< i count)
        (let
          [record : i64 (array-ref order i)]
          (debug-unordered-emit-entry!
            (debug-map-state (&mut builder))
            (replace! (array-ref fragments (* record 2)) "")
            (replace! (array-ref fragments (+ (* record 2) 1)) "")))
        (set! i (+ i 1)))
      (debug-map-finish builder))))

;: Emit `count` rendered values as a set in `order`, the canonical record
;: order from `stdlib.debug_unordered.record-order`.
(define (debug-unordered-finish-set!
  [sink : (&mut sink Formatter)]
  [context : DebugContext]
  [fragments : (__tl_dyn-array String)]
  [order : (__tl_dyn-array i64)]
  [count : i64]
  [status : i64]) : FormatResult
  (if (!= status 0)
    (debug-unordered-scan-failed sink status)
    (let
      [builder (debug-set sink context)]
      [i : i64 0]
      (while (< i count)
        (debug-unordered-emit-entry!
          (debug-set-state (&mut builder))
          ""
          (replace! (array-ref fragments (array-ref order i)) ""))
        (set! i (+ i 1)))
      (debug-set-finish builder))))

;: Invoke a classified owner hook or diagnose its canonical signature.
(defmacro (debug-owner-dispatch!
  [T : type]
  [status-expr : comptime.Expr]
  [hook : comptime.Expr]
  [value : comptime.Expr]
  [formatter : comptime.Expr]
  [context : comptime.Expr]) : unit
  (match status-expr
    [(comptime.Expr.Int status)
      (if (= status 0)
        `(stdlib.format.debug-registration-call! ,T ,value ,formatter ,context)
        (if (if (= status 1)
          true
          (= status 2))
          `(let
            [result (,hook (& ,value) ,formatter ,context)]
            (stdlib.format.debug-note-result! ,formatter result))
          (let
            [canonical-module : String (type-nominal-module T)]
            [nominal : String (type-nominal-name T)]
            [owner : String
              (if (string.eq canonical-module "")
                "<entry module>"
                canonical-module)]
            [expected : String
              (comptime.string-append
                "; expected debug or debug-"
                (comptime.string-append
                  nominal
                  (comptime.string-append
                    " : (-> (& "
                    (comptime.string-append
                      nominal
                      ") (&mut stdlib.format.Formatter) stdlib.format.DebugContext stdlib.format.FormatResult)"))))]
            [reason : String
              (if (= status 0)
                "format: Debug is not implemented for nominal type "
                (if (= status 3)
                  "format: wrong-shaped Debug hook for nominal type "
                  "format: ambiguous Debug hooks for nominal type "))]
            (comptime.comptime-error
              (comptime.string-append
                reason
                (comptime.string-append
                  nominal
                  (comptime.string-append
                    " in canonical module "
                    (comptime.string-append owner expected))))))))]
    [_ (comptime.comptime-error "format: invalid Debug hook classification")]))

;: Render an integer in the requested Debug mode and apply its layout.
(define (debug-integer
  [signed : i64]
  [bits : u64]
  [signed? : bool]
  [options : DebugOptions]) : String
  (let
    [rendered : String
      (match options.integer-mode
        [(DebugDecimal)
          (if signed?
            (string.int->string signed)
            (format-u64-core bits))]
        [(DebugLowerHex)
          (format-u64-radix-core bits 4 false options.format-options.alternate)]
        [(DebugUpperHex)
          (format-u64-radix-core bits 4 true options.format-options.alternate)])]
    (format-apply-options rendered true options.format-options)))

;: Render an f64 with resolved Debug precision and layout.
(define (debug-float64 [value : f64] [options : FormatOptions]) : String
  (format-apply-options
    (if options.precision-present
      (format-float-fixed-core value options.precision)
      (format-float-debug-core value))
    true
    options))

;: Render an f32 with resolved Debug precision and layout.
(define (debug-float32 [value : f32] [options : FormatOptions]) : String
  (format-apply-options
    (if options.precision-present
      (format-f32-fixed-core value options.precision)
      (format-f32-debug-core value))
    true
    options))

;: Render an exposed raw pointer address with resolved Debug layout.
(define (debug-pointer [address : u64] [context : DebugContext]) : String
  (let
    [options : FormatOptions context.options.format-options]
    (when
      options.alternate
      (set! options.sign-aware-zero-pad true)
      (unless context.width-present (set! options.width 18)))
    (format-apply-options (format-pointer-core address) true options)))

;: Render one value at the current Debug depth through the shared Formatter.
(defmacro (debug-render-resolved!
  [T : type]
  [value : comptime.Expr]
  [formatter : comptime.Expr]
  [context : comptime.Expr]) : unit
  (let
    [kind : String (type-kind T)]
    [options : comptime.Expr `(stdlib.format.debug-options ,context)]
    [integer? : bool
      (match kind
        ["i8" true]
        ["i16" true]
        ["i32" true]
        ["i64" true]
        ["u8" true]
        ["u16" true]
        ["u32" true]
        ["u64" true]
        [_ false])]
    [reference? : bool
      (match kind
        ["ref" true]
        ["mut-ref" true]
        [_ false])]
    [nominal? : bool
      (match kind
        ["struct" true]
        ["enum" true]
        [_ false])]
    ;; Macro CTFE runs before cond is available.
    ;; lint-allow: nested-if-ladder
    (if (string.eq kind "region")
      `(stdlib.format.debug-projection! (& ,value) ,formatter ,context)
      (if nominal?
        `(stdlib.format.debug-owner-call!
          ,(comptime.type-expr T)
          ,value
          ,formatter
          ,context)
        (if (if (if reference?
          true
          (string.eq kind "box"))
          (comptime.module-value?
            (comptime.string-append "stdlib.debug.generated." (type-key T))
            "debug-root")
          false)
          `(stdlib.format.debug-registration-call!
            ,T
            ,value
            ,formatter
            ,context)
          (if reference?
            (let
              [element : comptime.Expr (comptime.reference-element-type T)]
              (match (type-kind element)
                ["str"
                  `(stdlib.format.debug-child-dispatch!
                    ,formatter
                    ,context
                    stdlib.format.debug-render-str!
                    ,value)]
                ["bytes"
                  (let
                    [render
                      (if (string.eq kind "mut-ref")
                        `stdlib.format.debug-render-mut-bytes!
                        `stdlib.format.debug-render-bytes!)]
                    `(stdlib.format.debug-child-dispatch!
                      ,formatter
                      ,context
                      ,render
                      ,value))]
                [_
                  `(stdlib.format.debug-child-resolved!
                    ,(comptime.type-expr element)
                    (deref ,value)
                    ,formatter
                    ,context)]))
            (if (string.eq kind "box")
              `(stdlib.format.debug-child-dispatch!
                ,formatter
                ,context
                stdlib.format.debug-box-element!
                ,(comptime.type-expr (box-element-type T))
                ,value)
              ;; Replay validates that the renderer matches its own anchor tuple.
              (if (if (string.eq kind "tuple")
                (if (= (tuple-element-count T) 2)
                  (if (string.eq
                    (type-kind (tuple-element-type T 0))
                    "function")
                    (string.eq (type-kind (tuple-element-type T 1)) "tuple")
                    false)
                  false)
                false)
                `(stdlib.format.debug-arguments!
                  ,(comptime.type-expr T)
                  ,value
                  ,formatter)
                (if (match kind
                  ["tuple" true]
                  ["array" true]
                  ["dyn-array" true]
                  ["slice" true]
                  [_ false])
                  `(stdlib.format.debug-registration-call!
                    ,T
                    ,value
                    ,formatter
                    ,context)
                  (let
                    [common : comptime.Expr
                      `(stdlib.format.debug-layout ,context)]
                    [rendered : comptime.Expr
                      (if integer?
                        (let
                          [name : String
                            (comptime.syntax-name-fresh "__tl_debug_integer")]
                          [v : comptime.Expr (comptime.expr-var name)]
                          [signed? : bool
                            (match kind
                              ["i8" true]
                              ["i16" true]
                              ["i32" true]
                              ["i64" true]
                              [_ false])]
                          [bits : comptime.Expr
                            (match kind
                              ["i8" `(cast (cast ,v : u8) : u64)]
                              ["i16" `(cast (cast ,v : u16) : u64)]
                              ["i32" `(cast (cast ,v : u32) : u64)]
                              [_ `(cast ,v : u64)])]
                          (comptime.expr-let-scope
                            name
                            value
                            `(stdlib.format.debug-integer
                              (cast ,v : i64)
                              ,bits
                              ,(comptime.expr-bool signed?)
                              ,options)))
                        (match kind
                          ["bool"
                            `(stdlib.format.format-apply-options
                              (if ,value
                                "true"
                                "false")
                              false
                              ,common)]
                          ["unit"
                            `(begin
                              ,value
                              (stdlib.format.format-apply-options
                                "()"
                                false
                                ,common))]
                          ["char"
                            `(stdlib.format.format-debug-char-core ,value)]
                          ["string"
                            `(stdlib.format.format-debug-string-core (& ,value))]
                          ["f32" `(stdlib.format.debug-float32 ,value ,common)]
                          ["f64" `(stdlib.format.debug-float64 ,value ,common)]
                          ["ptr"
                            `(stdlib.format.debug-pointer
                              (ptr->int ,value)
                              ,context)]
                          ["mut-ptr"
                            `(stdlib.format.debug-pointer
                              (ptr->int ,value)
                              ,context)]
                          [_
                            (comptime.comptime-error
                              (comptime.string-append
                                "format: Debug is not implemented for type "
                                (type-key T)))]))]
                    `(stdlib.format.formatter-write-string!
                      ,formatter
                      ,rendered)))))))))))

;: Whether this Formatter can accept another write.
(define (debug-formatter-ready? [formatter : (& Formatter)]) : bool
  (= formatter.status 0))

;: Read the common layout options from an inherited Debug context.
(define (debug-layout [context : DebugContext]) : FormatOptions
  context.options.format-options)

;: Write a quoted Debug string slice to the supplied Formatter.
(define (debug-render-str!
  [value : (& str)]
  [formatter : (&mut Formatter)]
  [_context : DebugContext]) : unit
  (formatter-write-string! formatter (format-debug-string-core value)))

;: A shared borrow introduced for a region-tagged projection is transport,
;: so only a real checked reference or a builder entry spends depth.
(defmacro (debug-projection!
  [borrowed : comptime.Expr]
  [formatter : comptime.Expr]
  [context : comptime.Expr]) : unit
  (let
    [borrow-type : comptime.Expr (comptime.expr-type borrowed)]
    [referent : comptime.Expr (comptime.reference-element-type borrow-type)]
    (match (type-kind referent)
      ["str" `(stdlib.format.debug-render-str! ,borrowed ,formatter ,context)]
      ["bytes"
        `(stdlib.format.debug-render-resolved!
          ,(comptime.type-expr borrow-type)
          ,borrowed
          ,formatter
          ,context)]
      [_
        `(stdlib.format.debug-render-resolved!
          ,(comptime.type-expr referent)
          (deref ,borrowed)
          ,formatter
          ,context)])))

;: Borrow the Box after checking depth, including when the Box is a temporary.
(defmacro (debug-box-element!
  [T : type]
  [value : comptime.Expr]
  [formatter : comptime.Expr]
  [context : comptime.Expr]) : unit
  (let
    [name : String (comptime.syntax-name-fresh "__tl_debug_box")]
    [borrowed : comptime.Expr (comptime.expr-var name)]
    (comptime.expr-shared-let-scope
      name
      value
      `(stdlib.format.debug-render-resolved!
        ,(comptime.type-expr T)
        (deref (deref ,borrowed))
        ,formatter
        ,context))))

;: Dispatch a child lazily so depth elision also skips its projection.
(defmacro (debug-child-dispatch!
  [formatter : comptime.Expr]
  [context : comptime.Expr]
  [render : comptime.Expr]
  [operands : comptime.Expr ...]) : unit
  `(let
    [ctx ,context]
    [sink (stdlib.format.formatter-borrow ,formatter)]
    (if (stdlib.format.debug-formatter-ready? sink)
      (if (stdlib.format.debug-has-depth? ctx)
        (,render ,@operands sink (stdlib.format.debug-descend ctx))
        (stdlib.format.formatter-write-string! sink "..."))
      unit)))

;: Dispatch a child with an already resolved type through the depth guard.
(defmacro (debug-child-resolved!
  [T : type]
  [value : comptime.Expr]
  [formatter : comptime.Expr]
  [context : comptime.Expr]) : unit
  `(stdlib.format.debug-child-dispatch!
    ,formatter
    ,context
    stdlib.format.debug-render-resolved!
    ,(comptime.type-expr T)
    ,value))

;: Write one Debug child from an owner hook or a generated renderer.
(defmacro (debug-child!
  [formatter : comptime.Expr]
  [context : comptime.Expr]
  [value : comptime.Expr]) : unit
  `(stdlib.format.debug-child-resolved!
    ,(comptime.type-expr (comptime.expr-type value))
    ,value
    ,formatter
    ,context))

;: Replay a retained plan against the current exclusively borrowed formatter.
(defmacro (debug-arguments!
  [T : type]
  [value : comptime.Expr]
  [formatter : comptime.Expr]) : unit
  `(begin
    (stdlib.format.format-arguments-render-at-resolved!
      ,(comptime.type-expr T)
      0
      ,value
      ,formatter)
    unit))

;; All five roles share the punctuation state and hold the same exclusive loan.
;: Delimiter and separator policy shared by the Debug builder roles.
(defenum DebugBuilderKind
  (List)
  (Tuple)
  (Variant)
  (Struct)
  (Map)
  (Set))

;: Exclusive Formatter loan, inherited context and punctuation state.
(defstruct DebugBuilderState
  (:lifetimes sink)
  (formatter (&mut sink Formatter))
  (context DebugContext)
  (kind DebugBuilderKind)
  (entries i64))

;: List builder with square brackets.
(defstruct DebugList
  (:lifetimes sink)
  (state (DebugBuilderState sink)))

;: Tuple or tuple-variant builder with parentheses.
(defstruct DebugTuple
  (:lifetimes sink)
  (state (DebugBuilderState sink)))

;: Named struct builder with named fields.
(defstruct DebugStruct
  (:lifetimes sink)
  (state (DebugBuilderState sink)))

;: Map builder with key/value entries.
(defstruct DebugMap
  (:lifetimes sink)
  (state (DebugBuilderState sink)))

;: Set builder with brace-delimited entries.
(defstruct DebugSet
  (:lifetimes sink)
  (state (DebugBuilderState sink)))

;: Write the opening text and hold the Formatter loan for the builder.
(define (debug-builder
  [formatter : (&mut sink Formatter)]
  [context : DebugContext]
  [kind : DebugBuilderKind]
  [prefix : String]) : (DebugBuilderState sink)
  (formatter-write-string! formatter prefix)
  (DebugBuilderState formatter context kind 0))

;: Open a list and retain the supplied Formatter and Debug context.
(define (debug-list
  [formatter : (&mut sink Formatter)]
  [context : DebugContext]) : (DebugList sink)
  (DebugList (debug-builder formatter context DebugBuilderKind.List "[")))

;: Open a tuple and retain the supplied Formatter and Debug context.
(define (debug-tuple
  [formatter : (&mut sink Formatter)]
  [context : DebugContext]) : (DebugTuple sink)
  (DebugTuple (debug-builder formatter context DebugBuilderKind.Tuple "(")))

;: Start a named variant with optional parenthesized payloads.
(define (debug-variant
  [formatter : (&mut sink Formatter)]
  [context : DebugContext]
  [name : String]) : (DebugTuple sink)
  (DebugTuple (debug-builder formatter context DebugBuilderKind.Variant name)))

;: Start a named struct with optional named fields.
(define (debug-struct
  [formatter : (&mut sink Formatter)]
  [context : DebugContext]
  [name : String]) : (DebugStruct sink)
  (DebugStruct (debug-builder formatter context DebugBuilderKind.Struct name)))

;: Open a map and retain the supplied Formatter and Debug context.
(define (debug-map [formatter : (&mut sink Formatter)] [context : DebugContext]) : (DebugMap
    sink)
  (DebugMap (debug-builder formatter context DebugBuilderKind.Map "{")))

;: Open a set and retain the supplied Formatter and Debug context.
(define (debug-set [formatter : (&mut sink Formatter)] [context : DebugContext]) : (DebugSet
    sink)
  (DebugSet (debug-builder formatter context DebugBuilderKind.Set "{")))

;: Write four ASCII spaces for each aggregate indentation level.
(define (debug-indent! [formatter : (&mut Formatter)] [levels : i64]) : unit
  (let
    [level : i64 0]
    (while (and (< level levels) (debug-formatter-ready? formatter))
      (formatter-write-string! formatter "    ")
      (+= level 1))))

;: Write the entry separator and supply its aggregate indentation.
(define (debug-builder-before!
  [state : (&mut builder (DebugBuilderState sink))]) : DebugContext
  (let
    [context : DebugContext (clone.deep state.context)]
    [pretty? : bool context.options.format-options.alternate]
    [indentation : i64 (+ context.indentation 1)]
    (if (= state.entries 0)
      (match state.kind
        [(DebugBuilderKind.Struct)
          (formatter-write-string!
            state.formatter
            (if pretty?
              " {"
              " { "))]
        [(DebugBuilderKind.Variant)
          (formatter-write-string! state.formatter "(")]
        [_ unit])
      (unless pretty? (formatter-write-string! state.formatter ", ")))
    (when
      pretty?
      (formatter-write-string! state.formatter "\n")
      (debug-indent! state.formatter indentation))
    (set!
      state.entries
      (if (= state.entries 0)
        1
        2))
    (DebugContext
      context.options
      context.remaining-depth
      indentation
      context.width-present)))

;: Write the trailing comma for one pretty entry.
(define (debug-builder-after! [state : (&mut builder (DebugBuilderState sink))]) : unit
  (when
    state.context.options.format-options.alternate
    (formatter-write-string! state.formatter ",")))

;: Consume builder state and report the first Formatter failure.
(define (debug-builder-finish [state : (DebugBuilderState sink)]) : FormatResult
  (let
    [pretty? : bool state.context.options.format-options.alternate]
    (when
      (and pretty? (> state.entries 0))
      (formatter-write-string! state.formatter "\n")
      (debug-indent! state.formatter state.context.indentation))
    (match state.kind
      [(DebugBuilderKind.List) (formatter-write-string! state.formatter "]")]
      [(DebugBuilderKind.Tuple)
        (when
          (and (not pretty?) (= state.entries 1))
          (formatter-write-string! state.formatter ","))
        (formatter-write-string! state.formatter ")")]
      [(DebugBuilderKind.Variant)
        (when (> state.entries 0) (formatter-write-string! state.formatter ")"))]
      [(DebugBuilderKind.Struct)
        (when
          (> state.entries 0)
          (formatter-write-string!
            state.formatter
            (if pretty?
              "}"
              " }")))]
      [(or (DebugBuilderKind.Map) (DebugBuilderKind.Set))
        (formatter-write-string! state.formatter "}")])
    (formatter-result state.formatter)))

;: Consume a list builder and report the formatter's first error, if any.
(define (debug-list-finish [builder : (DebugList sink)]) : FormatResult
  (debug-builder-finish builder.state))

;: Consume a tuple builder and report the formatter's first error, if any.
(define (debug-tuple-finish [builder : (DebugTuple sink)]) : FormatResult
  (debug-builder-finish builder.state))

;: Consume a struct builder and report the formatter's first error, if any.
(define (debug-struct-finish [builder : (DebugStruct sink)]) : FormatResult
  (debug-builder-finish builder.state))

;: Consume a map builder and report the formatter's first error, if any.
(define (debug-map-finish [builder : (DebugMap sink)]) : FormatResult
  (debug-builder-finish builder.state))

;: Consume a set builder and report the formatter's first error, if any.
(define (debug-set-finish [builder : (DebugSet sink)]) : FormatResult
  (debug-builder-finish builder.state))

;: Reborrow the punctuation state of a list builder.
(define (debug-list-state [builder : (&mut builder (DebugList sink))]) : (&mut
    builder
    (DebugBuilderState sink))
  (&mut builder.state))

;: Reborrow the punctuation state of a tuple builder.
(define (debug-tuple-state [builder : (&mut builder (DebugTuple sink))]) : (&mut
    builder
    (DebugBuilderState sink))
  (&mut builder.state))

;: Reborrow the punctuation state of a struct builder.
(define (debug-struct-state [builder : (&mut builder (DebugStruct sink))]) : (&mut
    builder
    (DebugBuilderState sink))
  (&mut builder.state))

;: Reborrow the punctuation state of a map builder.
(define (debug-map-state [builder : (&mut builder (DebugMap sink))]) : (&mut
    builder
    (DebugBuilderState sink))
  (&mut builder.state))

;: Reborrow the punctuation state of a set builder.
(define (debug-set-state [builder : (&mut builder (DebugSet sink))]) : (&mut
    builder
    (DebugBuilderState sink))
  (&mut builder.state))

;: Write an entry through the common builder state. Child expressions stay
;: inside the depth and writer-status guards in debug-child!.
(defmacro (debug-builder-entry!
  [state-expr : comptime.Expr]
  [prefix-kind : comptime.Expr]
  [prefix : comptime.Expr]
  [value : comptime.Expr]) : unit
  `(stdlib.format.debug-builder-render!
    ,state-expr
    ,prefix-kind
    ,prefix
    stdlib.format.debug-render-resolved!
    ,(comptime.type-expr (comptime.expr-type value))
    ,value))

;: Apply the same punctuation and depth guard to a statically selected renderer.
(defmacro (debug-builder-render!
  [state-expr : comptime.Expr]
  [prefix-kind : comptime.Expr]
  [prefix : comptime.Expr]
  [render : comptime.Expr]
  [operands : comptime.Expr ...]) : unit
  (let
    [name : String (comptime.syntax-name-fresh "__tl_debug_builder")]
    [state : comptime.Expr (comptime.expr-var name)]
    [formatter : comptime.Expr (comptime.expr-struct-get state "formatter")]
    [context-name : String
      (comptime.syntax-name-fresh "__tl_debug_entry_context")]
    [context : comptime.Expr (comptime.expr-var context-name)]
    [write-prefix : comptime.Expr
      (match prefix-kind
        [(comptime.Expr.Int kind)
          (if (= kind 1)
            `(stdlib.format.debug-entry-field ,formatter ,prefix)
            (if (= kind 2)
              `(begin
                (stdlib.format.debug-child! ,formatter ,context ,prefix)
                (stdlib.format.formatter-write-string! ,formatter ": "))
              `unit))]
        [_ (comptime.comptime-error "format: malformed Debug builder prefix")])]
    (comptime.expr-let-scope
      name
      state-expr
      (comptime.expr-let-scope
        context-name
        `(stdlib.format.debug-builder-before! ,state)
        `(begin
          ,write-prefix
          (stdlib.format.debug-child-dispatch!
            ,formatter
            ,context
            ,render
            ,@operands)
          (stdlib.format.debug-builder-after! ,state))))))

;: Write a named field prefix and the space before its value.
(define (debug-entry-field [formatter : (&mut Formatter)] [name : String]) : unit
  (formatter-write-string! formatter name)
  (formatter-write-string! formatter ": "))

;: Add an entry to a list builder.
(defmacro (debug-list-entry! [builder : comptime.Expr] [value : comptime.Expr]) : unit
  `(stdlib.format.debug-builder-entry!
    (stdlib.format.debug-list-state ,builder)
    0
    unit
    ,value))

;: Whether the list's destination can accept another write.
(define (debug-list-ready? [builder : (& (DebugList sink))]) : bool
  (debug-formatter-ready? builder.state.formatter))

;: Open a byte list only when the destination and depth allow reading it.
(define (debug-byte-list-open?
  [formatter : (&mut Formatter)]
  [context : DebugContext]) : bool
  (if (debug-formatter-ready? formatter)
    (if (debug-has-depth? context)
      true
      (begin
        (formatter-write-string! formatter "...")
        false))
    false))

;: Read a byte through a checked shared view.
(define (debug-byte-ref [view : (& bytes)] [index : i64]) : u8
  (if (< index 0)
    (string.tl_oob_abort)
    (if (>= index (string-length view))
      (string.tl_oob_abort)
      (unsafe
        (ptr-read (ptr-offset (string-data view) index))))))

;: Read and render one view byte under the list entry guards.
(define (debug-bytes-entry!
  [builder : (&mut builder (DebugList sink))]
  [view : (& bytes)]
  [index : i64]) : bool
  (debug-list-entry! builder (debug-byte-ref view index))
  (debug-list-ready? builder))

;: Render the logical range of an immutable byte view.
(define (debug-render-bytes!
  [view : (& bytes)]
  [formatter : (&mut sink Formatter)]
  [context : DebugContext]) : unit
  (if (debug-byte-list-open? formatter context)
    (let
      [builder (debug-list formatter context)]
      (if (debug-list-ready? (& builder))
        (let
          [limit (string-length view)]
          [index : i64 0]
          (while (< index limit)
            (if (debug-bytes-entry! (&mut builder) view index)
              (set! index (+ index 1))
              (break))))
        unit)
      (let
        [_finished (debug-list-finish builder)]
        unit)
      unit)
    unit))

;: Render a mutable byte view through a checked shared reborrow.
(define (debug-render-mut-bytes!
  [view : (&mut bytes)]
  [formatter : (&mut sink Formatter)]
  [context : DebugContext]) : unit
  (debug-render-bytes! (& view) formatter context))

;: Add an entry to a tuple builder.
(defmacro (debug-tuple-entry! [builder : comptime.Expr] [value : comptime.Expr]) : unit
  `(stdlib.format.debug-builder-entry!
    (stdlib.format.debug-tuple-state ,builder)
    0
    unit
    ,value))

;: Add a named field to a struct builder.
(defmacro (debug-struct-field!
  [builder : comptime.Expr]
  [field : comptime.Expr]
  [value : comptime.Expr]) : unit
  `(stdlib.format.debug-builder-entry!
    (stdlib.format.debug-struct-state ,builder)
    1
    ,field
    ,value))

;: Add a key/value entry to a map builder.
(defmacro (debug-map-entry!
  [builder : comptime.Expr]
  [key : comptime.Expr]
  [value : comptime.Expr]) : unit
  `(stdlib.format.debug-builder-entry!
    (stdlib.format.debug-map-state ,builder)
    2
    ,key
    ,value))

;: Add an entry to a set builder.
(defmacro (debug-set-entry! [builder : comptime.Expr] [value : comptime.Expr]) : unit
  `(stdlib.format.debug-builder-entry!
    (stdlib.format.debug-set-state ,builder)
    0
    unit
    ,value))

;: Resolve dynamic count operands without weakening their exact i64 contract.
(defmacro (format-count-resolved
  [kind-expr : comptime.Expr]
  [T : type]
  [value : comptime.Expr]
  [count-name : comptime.Expr]) : comptime.Expr
  (match kind-expr
    [(comptime.Expr.Int kind)
      (if (= kind 0)
        (comptime.expr-int 0)
        (if (= kind 1)
          value
          (let
            [name : String (comptime.expr-string-value count-name)]
            [check : comptime.Expr
              (if (string.eq name "width")
                `stdlib.format.format-width-count-runtime
                `stdlib.format.format-precision-count-runtime)]
            [type-name : String (type-kind T)]
            [message : String
              (comptime.string-append
                "format: dynamic "
                (comptime.string-append
                  name
                  " argument must have exact type i64"))]
            (match type-name
              ["i64" `(,check ,value)]
              ["ref"
                (if (string.eq
                  (type-kind (comptime.reference-element-type T))
                  "i64")
                  `(,check (deref ,value))
                  (comptime.comptime-error message))]
              ["mut-ref"
                (if (string.eq
                  (type-kind (comptime.reference-element-type T))
                  "i64")
                  `(,check (deref ,value))
                  (comptime.comptime-error message))]
              [_ (comptime.comptime-error message)]))))]
    [_ (comptime.comptime-error "format: internal count option is malformed")]))

;: Run the Debug root through one checked exclusive Formatter loan.
(defmacro (format-debug-at!
  [T : type]
  [formatter : comptime.Expr]
  [value : comptime.Expr]
  [context : comptime.Expr]
  [transported-expr : comptime.Expr]) : String
  (match transported-expr
    [(comptime.Expr.Int transported)
      (let
        [body : comptime.Expr
          (if (= transported 1)
            `(stdlib.format.debug-projection! ,value sink root-context)
            `(stdlib.format.debug-render-resolved!
              ,(comptime.type-expr T)
              ,value
              sink
              root-context))]
        `(let
          [sink (stdlib.format.formatter-borrow ,formatter)]
          [root-context ,context]
          (when (stdlib.format.debug-formatter-ready? sink) ,body)
          ""))]
    [_ (comptime.comptime-error "format: internal Debug capture is malformed")]))

;: Resolve the options once and initiate one top-level Debug context.
(defmacro (format-debug-root-resolved!
  [prefix : comptime.Expr]
  [transported-expr : comptime.Expr]
  [T : type]
  [value : comptime.Expr]
  [width-source : type]
  [width : comptime.Expr]
  [precision-source : type]
  [precision : comptime.Expr]
  [fill-expr : comptime.Expr]
  [alignment-expr : comptime.Expr]
  [sign-expr : comptime.Expr]
  [alternate-expr : comptime.Expr]
  [zero-expr : comptime.Expr]
  [width-kind-expr : comptime.Expr]
  [precision-kind-expr : comptime.Expr]
  [selector-expr : comptime.Expr]) : String
  (match prefix
    [(comptime.Expr.Call _ items)
      (let
        [mode : comptime.Expr
          (match (comptime.expr-string-value selector-expr)
            ["x?" `(stdlib.format.debug-mode-lower-hex)]
            ["X?" `(stdlib.format.debug-mode-upper-hex)]
            [_ `(stdlib.format.debug-mode-decimal)])]
        [context : comptime.Expr
          `(stdlib.format.DebugContext
            (stdlib.format.DebugOptions
              (stdlib.format.FormatOptions
                (cast ,fill-expr : char)
                ,alignment-expr
                ,sign-expr
                (!= ,alternate-expr 0)
                (!= ,zero-expr 0)
                (stdlib.format.format-count-resolved
                  ,width-kind-expr
                  ,(comptime.type-expr width-source)
                  ,width
                  "width")
                (!= ,precision-kind-expr 0)
                (stdlib.format.format-count-resolved
                  ,precision-kind-expr
                  ,(comptime.type-expr precision-source)
                  ,precision
                  "precision"))
              ,mode)
            64
            0
            (!= ,width-kind-expr 0))]
        [type-literal : comptime.Expr (comptime.type-expr T)]
        (if (= (comptime.expr-list-length items) 0)
          `(stdlib.format.format-materialize-at!
            stdlib.format.format-debug-at!
            ,type-literal
            ,value
            ,context
            ,transported-expr)
          `(stdlib.format.format-debug-at!
            ,type-literal
            ,(comptime.expr-list-nth items 0)
            ,value
            ,context
            ,transported-expr)))]
    [_
      (comptime.comptime-error "format: internal terminal prefix is malformed")]))

;: Finish a classified value/count triplet by invoking one central terminal.
;: `prefix` is empty for String materialization and carries the exclusive
;: Formatter reference for streaming. All three source types are preserved by retained
;: renderer markers instead of being re-reflected from generated syntax.
(defmacro (format-classified-call
  [terminal : comptime.Expr]
  [prefix : comptime.Expr]
  [value-source : type]
  [value-runtime : comptime.Expr]
  [width-source : type]
  [width-runtime : comptime.Expr]
  [precision-source : type]
  [precision-runtime : comptime.Expr]
  [fill-expr : comptime.Expr]
  [alignment-expr : comptime.Expr]
  [sign-expr : comptime.Expr]
  [alternate-expr : comptime.Expr]
  [zero-expr : comptime.Expr]
  [width-kind-expr : comptime.Expr]
  [precision-kind-expr : comptime.Expr]
  [selector-expr : comptime.Expr]) : String
  (match prefix
    [(comptime.Expr.Call _ prefix-items)
      (let
        [selector : String (comptime.expr-string-value selector-expr)]
        [debug-selector? : bool
          (match selector
            ["?" true]
            ["x?" true]
            ["X?" true]
            [_ false])]
        [source-kind : String (type-kind value-source)]
        [source-reference? : bool
          (if (string.eq source-kind "ref")
            true
            (string.eq source-kind "mut-ref"))]
        [element-type : comptime.Expr
          (if source-reference?
            (comptime.reference-element-type value-source)
            value-source)]
        [element-kind : String (type-kind element-type)]
        ;; Borrowing a tagged value gives the formatter the referent's
        ;; shape. The borrow keeps its owner live through the formatting call.
        (if debug-selector?
          (let
            ;; The parser already records synthetic shared captures in its
            ;; generated binding names. That borrow is transport for Debug.
            [transported : i64 0]
            (match value-runtime
              [(comptime.Expr.Var name)
                (if (> (string.string-length name) 12)
                  (if (= (cast (string.string-ref name 12) : i64) 115)
                    (set! transported 1)
                    unit)
                  unit)]
              [_ unit])
            `(stdlib.format.format-debug-root-resolved!
              ,prefix
              ,(comptime.expr-int transported)
              ,(comptime.type-expr value-source)
              ,value-runtime
              ,(comptime.type-expr width-source)
              ,width-runtime
              ,(comptime.type-expr precision-source)
              ,precision-runtime
              ,fill-expr
              ,alignment-expr
              ,sign-expr
              ,alternate-expr
              ,zero-expr
              ,width-kind-expr
              ,precision-kind-expr
              ,selector-expr))
          (if (string.eq element-kind "region")
            (let
              [name : String
                (comptime.syntax-name-fresh "__tl_format_tagged_value")]
              [borrowed : comptime.Expr (comptime.expr-var name)]
              [place : comptime.Expr
                (if source-reference?
                  `(deref ,value-runtime)
                  value-runtime)]
              (comptime.expr-shared-let-scope
                name
                place
                `(stdlib.format.format-classify-value
                  ,terminal
                  ,prefix
                  ,borrowed
                  ,fill-expr
                  ,alignment-expr
                  ,sign-expr
                  ,alternate-expr
                  ,zero-expr
                  ,width-kind-expr
                  (__tl_format_typed_argument
                    ,(comptime.type-expr width-source)
                    0
                    ,width-runtime)
                  ,precision-kind-expr
                  (__tl_format_typed_argument
                    ,(comptime.type-expr precision-source)
                    0
                    ,precision-runtime)
                  ,selector-expr)))
            `(,terminal
              ,(comptime.type-expr value-source)
              ,@prefix-items
              ,value-runtime
              ,fill-expr
              ,alignment-expr
              ,sign-expr
              ,alternate-expr
              ,zero-expr
              ,width-kind-expr
              ,(comptime.type-expr width-source)
              ,width-runtime
              ,precision-kind-expr
              ,(comptime.type-expr precision-source)
              ,precision-runtime
              ,selector-expr))))]
    [_
      (comptime.comptime-error "format: internal terminal prefix is malformed")]))

;: Preserve the reflected type of a dynamic precision argument for dispatch.
(defmacro (format-classify-precision
  [terminal : comptime.Expr]
  [prefix : comptime.Expr]
  [value-source : type]
  [value-runtime : comptime.Expr]
  [width-source : type]
  [width-runtime : comptime.Expr]
  [precision-value : comptime.Expr]
  [fill-expr : comptime.Expr]
  [alignment-expr : comptime.Expr]
  [sign-expr : comptime.Expr]
  [alternate-expr : comptime.Expr]
  [zero-expr : comptime.Expr]
  [width-kind-expr : comptime.Expr]
  [precision-kind-expr : comptime.Expr]
  [selector-expr : comptime.Expr]) : String
  (match precision-value
    [(comptime.Expr.Call callee items)
      (if (= (comptime.expr-list-length items) 3)
        (match callee
          [(comptime.Expr.Var name)
            (if (string.eq name "__tl_format_typed_argument")
              `(stdlib.format.format-classified-call
                ,terminal
                ,prefix
                ,(comptime.type-expr value-source)
                ,value-runtime
                ,(comptime.type-expr width-source)
                ,width-runtime
                ,(comptime.expr-list-nth items 0)
                ,(comptime.expr-list-nth items 2)
                ,fill-expr
                ,alignment-expr
                ,sign-expr
                ,alternate-expr
                ,zero-expr
                ,width-kind-expr
                ,precision-kind-expr
                ,selector-expr)
              `(stdlib.format.format-classified-call
                ,terminal
                ,prefix
                ,(comptime.type-expr value-source)
                ,value-runtime
                ,(comptime.type-expr width-source)
                ,width-runtime
                ,(comptime.type-expr (comptime.expr-type precision-value))
                ,precision-value
                ,fill-expr
                ,alignment-expr
                ,sign-expr
                ,alternate-expr
                ,zero-expr
                ,width-kind-expr
                ,precision-kind-expr
                ,selector-expr))]
          [_
            `(stdlib.format.format-classified-call
              ,terminal
              ,prefix
              ,(comptime.type-expr value-source)
              ,value-runtime
              ,(comptime.type-expr width-source)
              ,width-runtime
              ,(comptime.type-expr (comptime.expr-type precision-value))
              ,precision-value
              ,fill-expr
              ,alignment-expr
              ,sign-expr
              ,alternate-expr
              ,zero-expr
              ,width-kind-expr
              ,precision-kind-expr
              ,selector-expr)])
        `(stdlib.format.format-classified-call
          ,terminal
          ,prefix
          ,(comptime.type-expr value-source)
          ,value-runtime
          ,(comptime.type-expr width-source)
          ,width-runtime
          ,(comptime.type-expr (comptime.expr-type precision-value))
          ,precision-value
          ,fill-expr
          ,alignment-expr
          ,sign-expr
          ,alternate-expr
          ,zero-expr
          ,width-kind-expr
          ,precision-kind-expr
          ,selector-expr))]
    [_
      `(stdlib.format.format-classified-call
        ,terminal
        ,prefix
        ,(comptime.type-expr value-source)
        ,value-runtime
        ,(comptime.type-expr width-source)
        ,width-runtime
        ,(comptime.type-expr (comptime.expr-type precision-value))
        ,precision-value
        ,fill-expr
        ,alignment-expr
        ,sign-expr
        ,alternate-expr
        ,zero-expr
        ,width-kind-expr
        ,precision-kind-expr
        ,selector-expr)]))

;: Preserve the reflected type of a dynamic width argument for dispatch.
(defmacro (format-classify-width
  [terminal : comptime.Expr]
  [prefix : comptime.Expr]
  [value-source : type]
  [value-runtime : comptime.Expr]
  [width-value : comptime.Expr]
  [precision-value : comptime.Expr]
  [fill-expr : comptime.Expr]
  [alignment-expr : comptime.Expr]
  [sign-expr : comptime.Expr]
  [alternate-expr : comptime.Expr]
  [zero-expr : comptime.Expr]
  [width-kind-expr : comptime.Expr]
  [precision-kind-expr : comptime.Expr]
  [selector-expr : comptime.Expr]) : String
  (match width-value
    [(comptime.Expr.Call callee items)
      (if (= (comptime.expr-list-length items) 3)
        (match callee
          [(comptime.Expr.Var name)
            (if (string.eq name "__tl_format_typed_argument")
              `(stdlib.format.format-classify-precision
                ,terminal
                ,prefix
                ,(comptime.type-expr value-source)
                ,value-runtime
                ,(comptime.expr-list-nth items 0)
                ,(comptime.expr-list-nth items 2)
                ,precision-value
                ,fill-expr
                ,alignment-expr
                ,sign-expr
                ,alternate-expr
                ,zero-expr
                ,width-kind-expr
                ,precision-kind-expr
                ,selector-expr)
              `(stdlib.format.format-classify-precision
                ,terminal
                ,prefix
                ,(comptime.type-expr value-source)
                ,value-runtime
                ,(comptime.type-expr (comptime.expr-type width-value))
                ,width-value
                ,precision-value
                ,fill-expr
                ,alignment-expr
                ,sign-expr
                ,alternate-expr
                ,zero-expr
                ,width-kind-expr
                ,precision-kind-expr
                ,selector-expr))]
          [_
            `(stdlib.format.format-classify-precision
              ,terminal
              ,prefix
              ,(comptime.type-expr value-source)
              ,value-runtime
              ,(comptime.type-expr (comptime.expr-type width-value))
              ,width-value
              ,precision-value
              ,fill-expr
              ,alignment-expr
              ,sign-expr
              ,alternate-expr
              ,zero-expr
              ,width-kind-expr
              ,precision-kind-expr
              ,selector-expr)])
        `(stdlib.format.format-classify-precision
          ,terminal
          ,prefix
          ,(comptime.type-expr value-source)
          ,value-runtime
          ,(comptime.type-expr (comptime.expr-type width-value))
          ,width-value
          ,precision-value
          ,fill-expr
          ,alignment-expr
          ,sign-expr
          ,alternate-expr
          ,zero-expr
          ,width-kind-expr
          ,precision-kind-expr
          ,selector-expr))]
    [_
      `(stdlib.format.format-classify-precision
        ,terminal
        ,prefix
        ,(comptime.type-expr value-source)
        ,value-runtime
        ,(comptime.type-expr (comptime.expr-type width-value))
        ,width-value
        ,precision-value
        ,fill-expr
        ,alignment-expr
        ,sign-expr
        ,alternate-expr
        ,zero-expr
        ,width-kind-expr
        ,precision-kind-expr
        ,selector-expr)]))

;: Classify a formatting value and its dynamic count operands once.
(defmacro (format-classify-value
  [terminal : comptime.Expr]
  [prefix : comptime.Expr]
  [value : comptime.Expr]
  [fill-expr : comptime.Expr]
  [alignment-expr : comptime.Expr]
  [sign-expr : comptime.Expr]
  [alternate-expr : comptime.Expr]
  [zero-expr : comptime.Expr]
  [width-kind-expr : comptime.Expr]
  [width-value : comptime.Expr]
  [precision-kind-expr : comptime.Expr]
  [precision-value : comptime.Expr]
  [selector-expr : comptime.Expr]) : String
  (match value
    [(comptime.Expr.Call callee items)
      (if (= (comptime.expr-list-length items) 3)
        (match callee
          [(comptime.Expr.Var name)
            (if (string.eq name "__tl_format_typed_argument")
              `(stdlib.format.format-classify-width
                ,terminal
                ,prefix
                ,(comptime.expr-list-nth items 0)
                ,(comptime.expr-list-nth items 2)
                ,width-value
                ,precision-value
                ,fill-expr
                ,alignment-expr
                ,sign-expr
                ,alternate-expr
                ,zero-expr
                ,width-kind-expr
                ,precision-kind-expr
                ,selector-expr)
              `(stdlib.format.format-classify-width
                ,terminal
                ,prefix
                ,(comptime.type-expr (comptime.expr-type value))
                ,value
                ,width-value
                ,precision-value
                ,fill-expr
                ,alignment-expr
                ,sign-expr
                ,alternate-expr
                ,zero-expr
                ,width-kind-expr
                ,precision-kind-expr
                ,selector-expr))]
          [_
            `(stdlib.format.format-classify-width
              ,terminal
              ,prefix
              ,(comptime.type-expr (comptime.expr-type value))
              ,value
              ,width-value
              ,precision-value
              ,fill-expr
              ,alignment-expr
              ,sign-expr
              ,alternate-expr
              ,zero-expr
              ,width-kind-expr
              ,precision-kind-expr
              ,selector-expr)])
        `(stdlib.format.format-classify-width
          ,terminal
          ,prefix
          ,(comptime.type-expr (comptime.expr-type value))
          ,value
          ,width-value
          ,precision-value
          ,fill-expr
          ,alignment-expr
          ,sign-expr
          ,alternate-expr
          ,zero-expr
          ,width-kind-expr
          ,precision-kind-expr
          ,selector-expr))]
    [_
      `(stdlib.format.format-classify-width
        ,terminal
        ,prefix
        ,(comptime.type-expr (comptime.expr-type value))
        ,value
        ,width-value
        ,precision-value
        ,fill-expr
        ,alignment-expr
        ,sign-expr
        ,alternate-expr
        ,zero-expr
        ,width-kind-expr
        ,precision-kind-expr
        ,selector-expr)]))

;: Unwrap retained-renderer type witnesses before entering the central
;: formatting dispatcher. Ordinary callers pass through unchanged.
(defmacro (format-value
  [value : comptime.Expr]
  [fill-expr : comptime.Expr]
  [alignment-expr : comptime.Expr]
  [sign-expr : comptime.Expr]
  [alternate-expr : comptime.Expr]
  [zero-expr : comptime.Expr]
  [width-kind-expr : comptime.Expr]
  [width-value : comptime.Expr]
  [precision-kind-expr : comptime.Expr]
  [precision-value : comptime.Expr]
  [selector-expr : comptime.Expr]) : String
  `(stdlib.format.format-classify-value
    stdlib.format.format-value-resolved
    (__tl_format_terminal_prefix)
    ,value
    ,fill-expr
    ,alignment-expr
    ,sign-expr
    ,alternate-expr
    ,zero-expr
    ,width-kind-expr
    ,width-value
    ,precision-kind-expr
    ,precision-value
    ,selector-expr))

;: Invoke one validated owner-module direct hook through the live Formatter.
;: Owned values receive a generated shared scope so the hook never consumes them.
(defmacro (format-direct-hook-call-at!
  [source-type : type]
  [formatter : comptime.Expr]
  [runtime-value : comptime.Expr]
  [hook : comptime.Expr]) : String
  (let
    [source-kind : String (type-kind source-type)]
    [borrowed? : bool
      (if (string.eq source-kind "ref")
        true
        (string.eq source-kind "mut-ref"))]
    [value-name : String
      (comptime.syntax-name-fresh "__tl_format_direct_value")]
    [value-ref : comptime.Expr (comptime.expr-var value-name)]
    [body : comptime.Expr
      `(begin
        (,hook
          ,(if borrowed?
            runtime-value
            value-ref)
          ,formatter)
        "")]
    (if borrowed?
      body
      (comptime.expr-shared-let-scope value-name runtime-value body))))

;: Materialize a synchronous Formatter renderer into one String.
(defmacro (format-materialize-at!
  [render : comptime.Expr]
  [source-type : comptime.Expr]
  [operands : comptime.Expr ...]) : String
  `(let
    [__tl_format_direct_sink
      (stdlib.format.ArgumentsStringSink (__tl_make-array u8 64) 0)]
    [__tl_format_direct_sink_cell (array __tl_format_direct_sink)]
    [__tl_format_direct_sink_address : i64
      (unsafe
        (cast
          (ptr->int
            (ptr-cast (__tl_array-data __tl_format_direct_sink_cell) : (Ptr u8)))
          : i64))]
    [__tl_format_direct_sink_token : i64
      (unsafe
        (stdlib.format_writer_core.format-writer-register
          __tl_format_direct_sink_address
          (stdlib.format_writer_core.format-writer-key
            stdlib.format.ArgumentsStringSink)))]
    [__tl_format_direct_formatter
      (stdlib.format.formatter-writer
        __tl_format_direct_sink_token
        stdlib.format.arguments-string-write-capability)]
    [__tl_format_direct_ignored : String
      (,render ,source-type (&mut __tl_format_direct_formatter) ,@operands)]
    [__tl_format_direct_status : i64 __tl_format_direct_formatter.status]
    [__tl_format_direct_unregistered : unit
      (unsafe
        (stdlib.format_writer_core.format-writer-unregister
          __tl_format_direct_sink_token))]
    [__tl_format_direct_finished (array-ref __tl_format_direct_sink_cell 0)]
    (if (!= __tl_format_direct_status 0)
      (stdlib.format.format-runtime-abort-string
        "format: internal direct-hook String sink failed")
      (if (= __tl_format_direct_finished.len 0)
        ""
        (unsafe
          (string-from-bytes
            (ptr-cast
              (__tl_array-data __tl_format_direct_finished.slots)
              : (Ptr u8))
            __tl_format_direct_finished.len))))))

;: Use the common String sink for a direct Display owner hook.
(defmacro (format-direct-hook-materialize
  [source-type : type]
  [runtime-value : comptime.Expr]
  [hook : comptime.Expr]) : String
  `(stdlib.format.format-materialize-at!
    stdlib.format.format-direct-hook-call-at!
    ,(comptime.type-expr source-type)
    ,runtime-value
    ,hook))

;: Stream one value through the same conversion path used by `format`.
;:
;: The conversion may allocate its scalar or owner `to-string` result, but it
;: never constructs a combined String for the complete format plan.
(defmacro (format-stream-value-at-resolved!
  [source-type : type]
  [formatter : comptime.Expr]
  [runtime-value : comptime.Expr]
  [fill-expr : comptime.Expr]
  [alignment-expr : comptime.Expr]
  [sign-expr : comptime.Expr]
  [alternate-expr : comptime.Expr]
  [zero-expr : comptime.Expr]
  [width-kind-expr : comptime.Expr]
  [width-source : type]
  [width-value : comptime.Expr]
  [precision-kind-expr : comptime.Expr]
  [precision-source : type]
  [precision-value : comptime.Expr]
  [selector-expr : comptime.Expr]) : String
  `(stdlib.format.format-stream-piece-at-resolved!
    ,(comptime.type-expr source-type)
    ,formatter
    0
    ,runtime-value
    ,fill-expr
    ,alignment-expr
    ,sign-expr
    ,alternate-expr
    ,zero-expr
    ,width-kind-expr
    ,(comptime.type-expr width-source)
    ,width-value
    ,precision-kind-expr
    ,(comptime.type-expr precision-source)
    ,precision-value
    ,selector-expr))

;: Stream one value like `format-stream-value-at-resolved!`, writing its pieces
;: through `write-piece` when it is not zero.
(defmacro (format-stream-piece-at-resolved!
  [source-type : type]
  [formatter : comptime.Expr]
  [write-piece : comptime.Expr]
  [runtime-value : comptime.Expr]
  [fill-expr : comptime.Expr]
  [alignment-expr : comptime.Expr]
  [sign-expr : comptime.Expr]
  [alternate-expr : comptime.Expr]
  [zero-expr : comptime.Expr]
  [width-kind-expr : comptime.Expr]
  [width-source : type]
  [width-value : comptime.Expr]
  [precision-kind-expr : comptime.Expr]
  [precision-source : type]
  [precision-value : comptime.Expr]
  [selector-expr : comptime.Expr]) : String
  (let
    [fallback-name : String
      (comptime.syntax-name-fresh "__tl_format_stream_piece")]
    [fallback-var : comptime.Expr (comptime.expr-var fallback-name)]
    [fallback-value : comptime.Expr
      `(stdlib.format.format-value-for-writer
        ,(comptime.type-expr source-type)
        ,runtime-value
        ,fill-expr
        ,alignment-expr
        ,sign-expr
        ,alternate-expr
        ,zero-expr
        ,width-kind-expr
        ,(comptime.type-expr width-source)
        ,width-value
        ,precision-kind-expr
        ,(comptime.type-expr precision-source)
        ,precision-value
        ,selector-expr
        ,write-piece
        ,formatter)]
    [fallback : comptime.Expr
      (match write-piece
        [(comptime.Expr.Int _)
          (comptime.expr-let-scope
            fallback-name
            fallback-value
            `(begin
              (stdlib.format.formatter-write-string! ,formatter ,fallback-var)
              ""))]
        [_ fallback-value])]
    [direct : comptime.Expr
      `(stdlib.format.format-stream-default-for-writer!
        ,(comptime.type-expr source-type)
        ,formatter
        ,runtime-value
        ,fill-expr
        ,alignment-expr
        ,sign-expr
        ,alternate-expr
        ,zero-expr
        ,width-kind-expr
        ,(comptime.type-expr width-source)
        ,width-value
        ,precision-kind-expr
        ,(comptime.type-expr precision-source)
        ,precision-value
        ,selector-expr
        ,write-piece)]
    (match fill-expr
      [(comptime.Expr.Int fill)
        (if (= fill 32)
          (match alignment-expr
            [(comptime.Expr.Int alignment)
              (if (= alignment 0)
                (match sign-expr
                  [(comptime.Expr.Int sign)
                    (if (= sign 0)
                      (match alternate-expr
                        [(comptime.Expr.Int alternate)
                          (if (= alternate 0)
                            (match zero-expr
                              [(comptime.Expr.Int zero)
                                (if (= zero 0)
                                  (match width-kind-expr
                                    [(comptime.Expr.Int width-kind)
                                      (if (= width-kind 0)
                                        (match precision-kind-expr
                                          [(comptime.Expr.Int precision-kind)
                                            (if (= precision-kind 0)
                                              (if (string.eq
                                                (comptime.expr-string-value
                                                  selector-expr)
                                                "")
                                                direct
                                                fallback)
                                              fallback)]
                                          [_ fallback])
                                        fallback)]
                                    [_ fallback])
                                  fallback)]
                              [_ fallback])
                            fallback)]
                        [_ fallback])
                      fallback)]
                  [_ fallback])
                fallback)]
            [_ fallback])
          fallback)]
      [_ fallback])))

;: Resolve and invoke a nominal owner's direct formatter hook when available.
(defmacro (format-stream-direct-owner-at-resolved!
  [source-type : type]
  [formatter : comptime.Expr]
  [runtime-value : comptime.Expr]) : String
  `(stdlib.format.format-stream-owner-for-writer!
    ,(comptime.type-expr source-type)
    ,formatter
    ,runtime-value
    0))

;: Invoke a nominal owner's direct formatter hook, or write the default render
;: through `write-piece` (zero: the Formatter) when the owner defines none.
(defmacro (format-stream-owner-for-writer!
  [source-type : type]
  [formatter : comptime.Expr]
  [runtime-value : comptime.Expr]
  [write-piece : comptime.Expr]) : String
  (let
    [source-kind : String (type-kind source-type)]
    [borrowed? : bool
      (if (string.eq source-kind "ref")
        true
        (string.eq source-kind "mut-ref"))]
    [value-type : comptime.Expr
      (if borrowed?
        (comptime.reference-element-type source-type)
        source-type)]
    [owner : String (type-nominal-module value-type)]
    [nominal-name : String (type-nominal-name value-type)]
    [owner-display : String
      (if (string.eq owner "")
        "the main module"
        (comptime.string-append "module " owner))]
    [plain-name : String "format-write"]
    [qualified-name : String
      (comptime.string-append "format-write-" nominal-name)]
    [plain-present? : bool (comptime.module-value? owner plain-name)]
    [qualified-present? : bool (comptime.module-value? owner qualified-name)]
    [dispatch : i64
      (+
        (if plain-present?
          1
          0)
        (if qualified-present?
          2
          0))]
    [fallback-name : String
      (comptime.syntax-name-fresh "__tl_format_direct_piece")]
    [fallback-var : comptime.Expr (comptime.expr-var fallback-name)]
    [fallback-value : comptime.Expr
      `(stdlib.format.format-value-resolved
        ,(comptime.type-expr source-type)
        ,runtime-value
        32
        0
        0
        0
        0
        0
        ,(comptime.type-expr source-type)
        0
        0
        ,(comptime.type-expr source-type)
        0
        "")]
    [write-call : comptime.Expr
      (match write-piece
        [(comptime.Expr.Int _)
          `(stdlib.format.formatter-write-string! ,formatter ,fallback-var)]
        [_ `(,write-piece ,formatter (& ,fallback-var))])]
    [fallback : comptime.Expr
      (comptime.expr-let-scope
        fallback-name
        fallback-value
        `(begin
          ,write-call
          ""))]
    (match dispatch
      [3
        (comptime.comptime-error
          (comptime.string-append
            "format: ambiguous direct Formatter hooks for "
            (comptime.string-append
              nominal-name
              (comptime.string-append " in " owner-display))))]
      [1
        `(stdlib.format.format-direct-hook-call-at!
          ,(comptime.type-expr source-type)
          ,formatter
          ,runtime-value
          ,(comptime.module-value-expr owner plain-name))]
      [2
        `(stdlib.format.format-direct-hook-call-at!
          ,(comptime.type-expr source-type)
          ,formatter
          ,runtime-value
          ,(comptime.module-value-expr owner qualified-name))]
      [_ fallback])))

;: Stream one default-display value, preferring its canonical direct hook.
(defmacro (format-stream-value-at-default-resolved!
  [source-type : type]
  [formatter : comptime.Expr]
  [runtime-value : comptime.Expr]
  [fill-expr : comptime.Expr]
  [alignment-expr : comptime.Expr]
  [sign-expr : comptime.Expr]
  [alternate-expr : comptime.Expr]
  [zero-expr : comptime.Expr]
  [width-kind-expr : comptime.Expr]
  [width-source : type]
  [width-value : comptime.Expr]
  [precision-kind-expr : comptime.Expr]
  [precision-source : type]
  [precision-value : comptime.Expr]
  [selector-expr : comptime.Expr]) : String
  `(stdlib.format.format-stream-default-for-writer!
    ,(comptime.type-expr source-type)
    ,formatter
    ,runtime-value
    ,fill-expr
    ,alignment-expr
    ,sign-expr
    ,alternate-expr
    ,zero-expr
    ,width-kind-expr
    ,(comptime.type-expr width-source)
    ,width-value
    ,precision-kind-expr
    ,(comptime.type-expr precision-source)
    ,precision-value
    ,selector-expr
    0))

;: Stream one default-display value, writing a render that has no direct hook
;: through `write-piece` (zero: the Formatter).
(defmacro (format-stream-default-for-writer!
  [source-type : type]
  [formatter : comptime.Expr]
  [runtime-value : comptime.Expr]
  [fill-expr : comptime.Expr]
  [alignment-expr : comptime.Expr]
  [sign-expr : comptime.Expr]
  [alternate-expr : comptime.Expr]
  [zero-expr : comptime.Expr]
  [width-kind-expr : comptime.Expr]
  [width-source : type]
  [width-value : comptime.Expr]
  [precision-kind-expr : comptime.Expr]
  [precision-source : type]
  [precision-value : comptime.Expr]
  [selector-expr : comptime.Expr]
  [write-piece : comptime.Expr]) : String
  (let
    [source-kind : String (type-kind source-type)]
    [borrowed? : bool
      (if (string.eq source-kind "ref")
        true
        (string.eq source-kind "mut-ref"))]
    [value-type : comptime.Expr
      (if borrowed?
        (comptime.reference-element-type source-type)
        source-type)]
    [raw-value-kind : String (type-kind value-type)]
    [arguments? : bool
      (if (string.eq raw-value-kind "tuple")
        (if (= (tuple-element-count value-type) 2)
          (if (string.eq
            (type-kind (tuple-element-type value-type 0))
            "function")
            (string.eq (type-kind (tuple-element-type value-type 1)) "tuple")
            false)
          false)
        false)]
    [value-kind : String
      (if arguments?
        (if borrowed?
          "arguments-borrowed"
          "arguments")
        raw-value-kind)]
    [fallback-name : String
      (comptime.syntax-name-fresh "__tl_format_default_piece")]
    [fallback-var : comptime.Expr (comptime.expr-var fallback-name)]
    [fallback-value : comptime.Expr
      `(stdlib.format.format-value-resolved
        ,(comptime.type-expr source-type)
        ,runtime-value
        ,fill-expr
        ,alignment-expr
        ,sign-expr
        ,alternate-expr
        ,zero-expr
        ,width-kind-expr
        ,(comptime.type-expr width-source)
        ,width-value
        ,precision-kind-expr
        ,(comptime.type-expr precision-source)
        ,precision-value
        ,selector-expr)]
    [write-call : comptime.Expr
      (match write-piece
        [(comptime.Expr.Int _)
          `(stdlib.format.formatter-write-string! ,formatter ,fallback-var)]
        [_ `(,write-piece ,formatter (& ,fallback-var))])]
    [fallback : comptime.Expr
      (comptime.expr-let-scope
        fallback-name
        fallback-value
        `(begin
          ,write-call
          ""))]
    (match value-kind
      ["arguments"
        `(begin
          (stdlib.format.format-arguments-render-at-resolved!
            ,(comptime.type-expr value-type)
            0
            ,runtime-value
            ,formatter)
          "")]
      ["arguments-borrowed"
        `(begin
          (stdlib.format.format-arguments-render-at-resolved!
            ,(comptime.type-expr value-type)
            1
            ,runtime-value
            ,formatter)
          "")]
      ["struct"
        `(stdlib.format.format-stream-owner-for-writer!
          ,(comptime.type-expr source-type)
          ,formatter
          ,runtime-value
          ,write-piece)]
      ["enum"
        `(stdlib.format.format-stream-owner-for-writer!
          ,(comptime.type-expr source-type)
          ,formatter
          ,runtime-value
          ,write-piece)]
      ["region"
        `(stdlib.format.format-stream-owner-for-writer!
          ,(comptime.type-expr source-type)
          ,formatter
          ,runtime-value
          ,write-piece)]
      [_ fallback])))

;: Classify and stream one value through an exclusive Formatter reference.
(defmacro (format-stream-value-at!
  [formatter : comptime.Expr]
  [value : comptime.Expr]
  [fill-expr : comptime.Expr]
  [alignment-expr : comptime.Expr]
  [sign-expr : comptime.Expr]
  [alternate-expr : comptime.Expr]
  [zero-expr : comptime.Expr]
  [width-kind-expr : comptime.Expr]
  [width-value : comptime.Expr]
  [precision-kind-expr : comptime.Expr]
  [precision-value : comptime.Expr]
  [selector-expr : comptime.Expr]) : String
  `(stdlib.format.format-classify-value
    stdlib.format.format-stream-value-at-resolved!
    (__tl_format_terminal_prefix ,formatter)
    ,value
    ,fill-expr
    ,alignment-expr
    ,sign-expr
    ,alternate-expr
    ,zero-expr
    ,width-kind-expr
    ,width-value
    ,precision-kind-expr
    ,precision-value
    ,selector-expr))

;: Return a type witness for a bound operand that can receive the live Formatter.
(defmacro (format-writer-hook-probe [candidate : comptime.Expr]) : comptime.Expr
  (let
    [source-type : comptime.Expr (comptime.expr-type candidate)]
    [source-reference? : bool
      (match (type-kind source-type)
        ["ref" true]
        ["mut-ref" true]
        [_ false])]
    [value-type : comptime.Expr
      (if source-reference?
        (comptime.reference-element-type source-type)
        source-type)]
    [value-kind : String (type-kind value-type)]
    (if (string.eq value-kind "region")
      ;; Repeat the probe through the same shared reborrow used by
      ;; format-classified-call. A plain region type hides its referent shape.
      (let
        [name : String (comptime.syntax-name-fresh "__tl_format_stream_probe")]
        [reference : comptime.Expr (comptime.expr-var name)]
        [place : comptime.Expr
          (if source-reference?
            `(deref ,candidate)
            candidate)]
        (comptime.expr-shared-let-scope
          name
          place
          `(stdlib.format.format-writer-hook-probe ,reference)))
      (let
        [owner? : bool
          (match value-kind
            ["struct" true]
            ["enum" true]
            [_ false])]
        [may-change? : bool false]
        (if owner?
          (let
            [owner : String (type-nominal-module value-type)]
            [plain-name : String "format-write"]
            [qualified-name : String
              (comptime.string-append
                "format-write-"
                (type-nominal-name value-type))]
            [plain-present? : bool (comptime.module-value? owner plain-name)]
            [qualified-present? : bool
              (comptime.module-value? owner qualified-name)]
            (set!
              may-change?
              (if plain-present?
                true
                qualified-present?)))
          (if (string.eq value-kind "tuple")
            (set!
              may-change?
              (if (= (tuple-element-count value-type) 2)
                (if (string.eq
                  (type-kind (tuple-element-type value-type 0))
                  "function")
                  (string.eq
                    (type-kind (tuple-element-type value-type 1))
                    "tuple")
                  false)
                false))
            unit))
        (if may-change?
          (comptime.expr-bool true)
          (comptime.expr-int 0))))))

;: Split a writer pair into its Formatter and piece writer, probe each bound
;: operand for a live-Formatter hook, and emit the plan with `format-stream-plan!`.
(defmacro (format-prepare-stream-plan!
  [pair : comptime.Expr]
  [plan : comptime.Expr]
  [values : comptime.Expr ...]) : i64
  (let
    [writers : comptime.ExprList (comptime.expr-call-args pair)]
    [probes : comptime.ExprList (comptime.expr-list-empty)]
    [index : i64 (comptime.expr-list-length values)]
    (while (> index 0)
      (set! index (- index 1))
      (set!
        probes
        (comptime.expr-list-cons
          `(stdlib.format.format-writer-hook-probe
            ,(comptime.expr-list-nth values index))
          probes)))
    `(stdlib.format.format-stream-plan!
      ,(comptime.expr-list-nth writers 0)
      ,(comptime.expr-list-nth writers 1)
      ,plan
      (__tl_format_operands ,@values)
      (tuple 0 ,@probes))))

;: Emit the complete plan, switching to the live writer after the first possible hook.
(defmacro (format-stream-plan!
  [formatter : comptime.Expr]
  [write-piece : comptime.Expr]
  [plan : comptime.Expr]
  [operands : comptime.Expr]
  [probes : comptime.Expr]) : i64
  (let
    [pieces : comptime.ExprList (comptime.expr-call-args plan)]
    [count : i64 (comptime.expr-list-length pieces)]
    [names : comptime.ExprList (comptime.expr-call-args operands)]
    [types : comptime.Expr (comptime.expr-type probes)]
    [borrow-until : i64 count]
    [index : i64 0]
    (while (< index borrow-until)
      (let
        [piece : comptime.Expr (comptime.expr-list-nth pieces index)]
        (if (comptime.expr-string? piece)
          unit
          (let
            [fields : comptime.ExprList (comptime.expr-call-args piece)]
            ;; Field layout matches format-classify-value: the value at
            ;; slot 0, and a dynamic width and precision operand at 7 and 9.
            [slot : i64 1]
            [selector : String
              (comptime.expr-string-value (comptime.expr-list-nth fields 10))]
            [default? : bool (string.eq selector "")]
            (while (if default?
              (< slot 10)
              false)
              (if (if (= slot 7)
                false
                (!= slot 9))
                (let
                  [expected : i64
                    (if (= slot 1)
                      32
                      0)]
                  (match (comptime.expr-list-nth fields slot)
                    [(comptime.Expr.Int value)
                      (set! default? (= value expected))]
                    [_ (set! default? false)]))
                unit)
              (set! slot (+ slot 1)))
            (if (match selector
              ["?" true]
              ["x?" true]
              ["X?" true]
              [_ false])
              (set! borrow-until (+ index 1))
              (if default?
                (let
                  [name : String
                    (match (comptime.expr-list-nth fields 0)
                      [(comptime.Expr.Var found) found]
                      [_
                        (comptime.comptime-error
                          "format: expected bound stream operand")])]
                  [slot : i64 0]
                  (while (< slot (comptime.expr-list-length names))
                    (match (comptime.expr-list-nth names slot)
                      [(comptime.Expr.Var found)
                        (if (string.eq name found)
                          (begin
                            (if (string.eq
                              (type-kind (tuple-element-type types (+ slot 1)))
                              "bool")
                              (set! borrow-until (+ index 1))
                              unit)
                            (set! slot (comptime.expr-list-length names)))
                          unit)]
                      [_ unit])
                    (set! slot (+ slot 1))))
                unit)))))
      (set! index (+ index 1)))
    (let
      [write-items : comptime.ExprList (comptime.expr-list-empty)]
      [write-index : i64 (- count 1)]
      [repeat-formatter? : bool
        (match formatter
          [(comptime.Expr.Var _) false]
          [_ true])]
      (while (>= write-index 0)
        (let
          [writer : comptime.Expr
            (if (< write-index borrow-until)
              write-piece
              (comptime.expr-int 0))]
          [piece : comptime.Expr (comptime.expr-list-nth pieces write-index)]
          [write-item : comptime.Expr
            (if (comptime.expr-string? piece)
              (let
                [write-name : String
                  (comptime.syntax-name-fresh "__tl_format_stream_piece")]
                [write-var : comptime.Expr (comptime.expr-var write-name)]
                [write-body : comptime.Expr
                  (match writer
                    [(comptime.Expr.Int _)
                      `(stdlib.format.formatter-write-string!
                        ,formatter
                        ,write-var)]
                    [_ `(,writer ,formatter (& ,write-var))])]
                (comptime.expr-let-scope write-name piece write-body))
              ;; Field classification already emits the write.
              (let
                [fields : comptime.ExprList (comptime.expr-call-args piece)]
                [field-write : comptime.Expr
                  `(stdlib.format.format-classify-value
                    stdlib.format.format-stream-piece-at-resolved!
                    (__tl_format_terminal_prefix ,formatter ,writer)
                    ,@fields)]
                ;; Public formatter expressions also ran at the discarded
                ;; empty write. Keep that evaluation and the final status read.
                (if repeat-formatter?
                  `(begin
                    ,field-write
                    ,(comptime.expr-struct-get formatter "status"))
                  field-write)))]
          (set! write-items (comptime.expr-list-cons write-item write-items))
          (set! write-index (- write-index 1))))
      `(begin
        ,@write-items
        ,(comptime.expr-struct-get formatter "status")))))

;: Mark one explicit named argument for `format`.
;:
;: This wrapper expands to private marker syntax consumed by `format`; using it
;: outside a format argument is invalid. Imported module aliases expand to the
;: same marker.
(defmacro (named [name : comptime.Expr] [value : comptime.Expr]) : comptime.Expr
  `(__tl_format_named_argument ,name ,value))

;: Classify and bind one direct format operand before continuing expansion.
;:
;: Reborrow mutable operands for the capture lifetime. Their original
;: reference kind remains visible to every selector; Debug takes its
;: shared view only inside the child-depth guard.
;: Matching the direct operand preserves a call callee's compiler-owned syntax
;: identity. The private marker emitted by `named` is consumed here; every other
;: call is reconstructed as an ordinary positional value.
(defmacro (format-expand-call
  [plan : comptime.Expr]
  [argument-carrier : comptime.Expr]
  [stream-formatter : comptime.Expr]
  [argument-index : comptime.Expr]
  [named-seen : comptime.Expr]
  [positional-vars : comptime.Expr]
  [named-names : comptime.Expr]
  [named-vars : comptime.Expr]
  [bindings : comptime.Expr]
  [argument : comptime.Expr]) : comptime.Expr
  (match argument-index
    [(comptime.Expr.Int index)
      (match named-seen
        [(comptime.Expr.Int named-state)
          (match positional-vars
            [(comptime.Expr.Call _ positional-items)
              (match named-names
                [(comptime.Expr.Call _ named-name-items)
                  (match named-vars
                    [(comptime.Expr.Call _ named-var-items)
                      (match bindings
                        [(comptime.Expr.Call _ binding-items)
                          (if (= named-state 2)
                            ;; The named operand is now a direct macro input,
                            ;; so its type is available for retention.
                            (let
                              [sink-name : String
                                (match stream-formatter
                                  [(comptime.Expr.Var sink-found) sink-found]
                                  [_ ""])]
                              [borrow-mode : i64 1]
                              [fresh-name : String
                                (comptime.syntax-name-fresh
                                  (comptime.string-append
                                    "__tl_format_shared_named_"
                                    (comptime.int->string index)))]
                              [fresh-var : comptime.Expr
                                (comptime.expr-var fresh-name)]
                              ;; Use the same value binding as a positional
                              ;; integer in Arguments.
                              (if (string.eq
                                sink-name
                                "__tl_format_retained_sink")
                                (let
                                  [value-kind : String
                                    (type-kind (comptime.expr-type argument))]
                                  (set!
                                    borrow-mode
                                    (match value-kind
                                      ["i8" 0]
                                      ["i16" 0]
                                      ["i32" 0]
                                      ["i64" 0]
                                      ["u8" 0]
                                      ["u16" 0]
                                      ["u32" 0]
                                      ["u64" 0]
                                      [_ 1])))
                                unit)
                              (if (= borrow-mode 0)
                                (set!
                                  fresh-var
                                  (comptime.expr-var
                                    (comptime.syntax-name-fresh
                                      (comptime.string-append
                                        "__tl_format_named_"
                                        (comptime.int->string index)))))
                                unit)
                              `(stdlib.format.format-expand
                                ,plan
                                ,argument-carrier
                                ,stream-formatter
                                ,(comptime.expr-int (+ index 1))
                                ,(comptime.expr-int 1)
                                ,positional-vars
                                ,named-names
                                (__tl_format_named_vars
                                  ,@named-var-items
                                  ,fresh-var)
                                (__tl_format_bindings
                                  ,@binding-items
                                  ,(comptime.expr-begin-unit
                                    (comptime.expr-list-cons
                                      fresh-var
                                      (comptime.expr-list-cons
                                        argument
                                        (comptime.expr-list-empty)))))))
                            (match argument
                              [(comptime.Expr.Call callee call-items)
                                (let
                                  [callee-name : String
                                    (match callee
                                      [(comptime.Expr.Var found) found]
                                      [_ ""])]
                                  [named-wrapper? : bool
                                    (string.eq
                                      callee-name
                                      "__tl_format_named_argument")]
                                  (if named-wrapper?
                                    (if (!=
                                      (comptime.expr-list-length call-items)
                                      2)
                                      (comptime.comptime-error
                                        "format: named argument wrapper expects a name and value")
                                      (let
                                        [name-expr : comptime.Expr
                                          (comptime.expr-list-nth call-items 0)]
                                        [value-expr : comptime.Expr
                                          (comptime.expr-list-nth call-items 1)]
                                        [argument-name : String
                                          (match name-expr
                                            [(comptime.Expr.Var found) found]
                                            [_
                                              (comptime.comptime-error
                                                "format: named argument name must be an identifier")])]
                                        [duplicate? : bool false]
                                        [name-index : i64 0]
                                        (if (string.eq argument-name "_")
                                          (comptime.comptime-error
                                            "format: bare '_' is not a named argument identifier")
                                          unit)
                                        (while (<
                                          name-index
                                          (comptime.expr-list-length
                                            named-name-items))
                                          (if (string.eq
                                            (comptime.expr-string-value
                                              (comptime.expr-list-nth
                                                named-name-items
                                                name-index))
                                            argument-name)
                                            (set! duplicate? true)
                                            unit)
                                          (set! name-index (+ name-index 1)))
                                        (if duplicate?
                                          (comptime.comptime-error
                                            (comptime.string-append
                                              "format: duplicate named argument "
                                              argument-name))
                                          unit)
                                        `(stdlib.format.format-expand-call
                                          ,plan
                                          ,argument-carrier
                                          ,stream-formatter
                                          ,argument-index
                                          ,(comptime.expr-int 2)
                                          ,positional-vars
                                          (__tl_format_named_names
                                            ,@named-name-items
                                            ,(comptime.expr-string
                                              argument-name))
                                          ,named-vars
                                          ,bindings
                                          ,value-expr)))
                                    (if (!= named-state 0)
                                      (comptime.comptime-error
                                        "format: positional argument follows named argument")
                                      (let
                                        [argument-value : comptime.Expr
                                          `(,callee ,@call-items)]
                                        [value-kind : String
                                          (type-kind
                                            (comptime.expr-type argument-value))]
                                        [borrow-mode : i64
                                          (match value-kind
                                            ["string" 1]
                                            ["struct" 1]
                                            ["enum" 1]
                                            ["box" 1]
                                            ["array" 1]
                                            ["dyn-array" 1]
                                            ["tuple" 1]
                                            ["region" 1]
                                            [_ 0])]
                                        [anchor : comptime.Expr
                                          (if (string.eq value-kind "mut-ref")
                                            `(&mut (deref ,argument-value))
                                            argument-value)]
                                        [fresh-name : String
                                          (comptime.syntax-name-fresh
                                            (comptime.string-append
                                              "__tl_format_positional_"
                                              (comptime.int->string index)))]
                                        [fresh-var : comptime.Expr
                                          (comptime.expr-var fresh-name)]
                                        (if (= borrow-mode 1)
                                          (set!
                                            fresh-var
                                            (comptime.expr-var
                                              (comptime.string-append
                                                "__tl_format_shared_"
                                                fresh-name)))
                                          unit)
                                        `(stdlib.format.format-expand
                                          ,plan
                                          ,argument-carrier
                                          ,stream-formatter
                                          ,(comptime.expr-int (+ index 1))
                                          ,(comptime.expr-int 0)
                                          (__tl_format_positional_vars
                                            ,@positional-items
                                            ,fresh-var)
                                          ,named-names
                                          ,named-vars
                                          (__tl_format_bindings
                                            ,@binding-items
                                            ,(comptime.expr-begin-unit
                                              (comptime.expr-list-cons
                                                fresh-var
                                                (comptime.expr-list-cons
                                                  anchor
                                                  (comptime.expr-list-empty))))))))))]
                              [_
                                (if (!= named-state 0)
                                  (comptime.comptime-error
                                    "format: positional argument follows named argument")
                                  (let
                                    [value-type : comptime.Expr
                                      (comptime.expr-type argument)]
                                    [value-kind : String (type-kind value-type)]
                                    [sink-name : String
                                      (match stream-formatter
                                        [(comptime.Expr.Var sink-found)
                                          sink-found]
                                        [_ ""])]
                                    [string-sink? : bool
                                      (string.eq
                                        sink-name
                                        "__tl_format_string_sink")]
                                    [borrow-mode : i64
                                      (match value-kind
                                        ["string"
                                          (if string-sink?
                                            1
                                            (if (comptime.expr-string? argument)
                                              0
                                              1))]
                                        ["struct" 1]
                                        ["enum" 1]
                                        ["box" 1]
                                        ["array" 1]
                                        ["dyn-array" 1]
                                        ["tuple" 1]
                                        ["region" 1]
                                        [_ 0])]
                                    [anchor : comptime.Expr
                                      (if (string.eq value-kind "mut-ref")
                                        `(&mut (deref ,argument))
                                        argument)]
                                    [fresh-name : String
                                      (comptime.syntax-name-fresh
                                        (comptime.string-append
                                          "__tl_format_positional_"
                                          (comptime.int->string index)))]
                                    [fresh-var : comptime.Expr
                                      (comptime.expr-var fresh-name)]
                                    (if (= borrow-mode 1)
                                      (set!
                                        fresh-var
                                        (comptime.expr-var
                                          (comptime.string-append
                                            "__tl_format_shared_"
                                            fresh-name)))
                                      unit)
                                    `(stdlib.format.format-expand
                                      ,plan
                                      ,argument-carrier
                                      ,stream-formatter
                                      ,(comptime.expr-int (+ index 1))
                                      ,(comptime.expr-int 0)
                                      (__tl_format_positional_vars
                                        ,@positional-items
                                        ,fresh-var)
                                      ,named-names
                                      ,named-vars
                                      (__tl_format_bindings
                                        ,@binding-items
                                        ,(comptime.expr-begin-unit
                                          (comptime.expr-list-cons
                                            fresh-var
                                            (comptime.expr-list-cons
                                              anchor
                                              (comptime.expr-list-empty))))))))]))]
                        [_
                          (comptime.comptime-error
                            "format: internal binding carrier is malformed")])]
                    [_
                      (comptime.comptime-error
                        "format: internal named variable carrier is malformed")])]
                [_
                  (comptime.comptime-error
                    "format: internal named argument carrier is malformed")])]
            [_
              (comptime.comptime-error
                "format: internal positional carrier is malformed")])]
        [_
          (comptime.comptime-error
            "format: internal named-argument state is malformed")])]
    [_
      (comptime.comptime-error
        "format: internal argument index is not an integer")]))

;: Bind supplied arguments, validate a completed plan, and emit it into the
;: sink named by `stream-formatter`: `__tl_format_string_sink` builds one flat
;: `str-cat`, `__tl_format_retained_sink` finishes a retained Arguments
;: package, and a streaming sink supplies an expression for a Formatter
;: borrow. The private writer pair also carries an optional piece writer.
(defmacro (format-expand
  [plan : comptime.Expr]
  [argument-carrier : comptime.Expr]
  [stream-formatter : comptime.Expr]
  [argument-index : comptime.Expr]
  [named-seen : comptime.Expr]
  [positional-vars : comptime.Expr]
  [named-names : comptime.Expr]
  [named-vars : comptime.Expr]
  [bindings : comptime.Expr]) : comptime.Expr
  (let
    [sink-name : String
      (match stream-formatter
        [(comptime.Expr.Var sink-found) sink-found]
        [_ ""])]
    [sink-mode : i64
      (match sink-name
        ["__tl_format_string_sink" 1]
        ["__tl_format_retained_sink" 2]
        [_ 0])]
    (match argument-index
      [(comptime.Expr.Int index)
        (match argument-carrier
          [(comptime.Expr.Call carrier-tag arguments)
            (if (< index (comptime.expr-list-length arguments))
              (let
                [argument : comptime.Expr
                  (comptime.expr-list-nth arguments index)]
                `(stdlib.format.format-expand-call
                  ,plan
                  ,argument-carrier
                  ,stream-formatter
                  ,argument-index
                  ,named-seen
                  ,positional-vars
                  ,named-names
                  ,named-vars
                  ,bindings
                  ,argument))
              (if (= sink-mode 2)
                `(stdlib.format.format-expand-arguments-finish
                  ,plan
                  ,positional-vars
                  ,named-names
                  ,named-vars
                  ,bindings)
                (match plan
                  [(comptime.Expr.Call _ plan-pieces)
                    (match positional-vars
                      [(comptime.Expr.Call _ positional-items)
                        (match named-names
                          [(comptime.Expr.Call _ named-name-items)
                            (match named-vars
                              [(comptime.Expr.Call _ named-var-items)
                                (match bindings
                                  [(comptime.Expr.Call _ binding-items)
                                    (let
                                      [plan-len : i64
                                        (comptime.expr-list-length plan-pieces)]
                                      [positional-count : i64
                                        (comptime.expr-list-length
                                          positional-items)]
                                      [capture-names : comptime.ExprList
                                        (comptime.expr-list-empty)]
                                      [plan-marker : String
                                        (match carrier-tag
                                          [(comptime.Expr.Var name) name]
                                          [_ ""])]
                                      [capture-vars : comptime.ExprList
                                        (comptime.expr-list-empty)]
                                      [capture-bindings : comptime.ExprList
                                        (comptime.expr-list-empty)]
                                      [capture-count : i64 0]
                                      [plan-index : i64 (- plan-len 1)]
                                      ;; Validate every placeholder carrier and
                                      ;; every positional value/count reference.
                                      (while (>= plan-index 0)
                                        (let
                                          [piece : comptime.Expr
                                            (comptime.expr-list-nth
                                              plan-pieces
                                              plan-index)]
                                          [fields : comptime.ExprList
                                            (comptime.expr-list-empty)]
                                          (match piece
                                            [(comptime.Expr.Begin found-fields)
                                              (set! fields found-fields)]
                                            [_ unit])
                                          (if (comptime.expr-string? piece)
                                            unit
                                            (if (!=
                                              (comptime.expr-list-length fields)
                                              14)
                                              (comptime.comptime-error
                                                "format: internal placeholder plan is malformed")
                                              (let
                                                [selector-kind : i64 -1]
                                                [implicit-state : i64 -1]
                                                [width-kind : i64 -1]
                                                [precision-kind : i64 -1]
                                                (match (comptime.expr-list-nth
                                                  fields
                                                  0)
                                                  [(comptime.Expr.Int found)
                                                    (set! selector-kind found)]
                                                  [_ unit])
                                                (match (comptime.expr-list-nth
                                                  fields
                                                  2)
                                                  [(comptime.Expr.Int found)
                                                    (set! implicit-state found)]
                                                  [_ unit])
                                                (match (comptime.expr-list-nth
                                                  fields
                                                  8)
                                                  [(comptime.Expr.Int found)
                                                    (set! width-kind found)]
                                                  [_ unit])
                                                (match (comptime.expr-list-nth
                                                  fields
                                                  10)
                                                  [(comptime.Expr.Int found)
                                                    (set! precision-kind found)]
                                                  [_ unit])
                                                (if (= selector-kind 0)
                                                  (match (comptime.expr-list-nth
                                                    fields
                                                    1)
                                                    [(comptime.Expr.Int
                                                        selected)
                                                      (if (>=
                                                        selected
                                                        positional-count)
                                                        (if (!=
                                                          implicit-state
                                                          0)
                                                          (comptime.comptime-error
                                                            "format: not enough arguments for placeholders")
                                                          (comptime.comptime-error
                                                            (comptime.string-append
                                                              "format: positional argument index is out of range: "
                                                              (comptime.int->string
                                                                selected))))
                                                        unit)]
                                                    [_
                                                      (comptime.comptime-error
                                                        "format: internal positional selector is malformed")])
                                                  (if (= selector-kind 1)
                                                    (let
                                                      [selector-value : comptime.Expr
                                                        (comptime.expr-list-nth
                                                          fields
                                                          1)]
                                                      (if (not
                                                        (comptime.expr-string?
                                                          selector-value))
                                                        (comptime.comptime-error
                                                          "format: internal named selector is malformed")
                                                        unit))
                                                    (comptime.comptime-error
                                                      "format: internal selector kind is malformed")))
                                                ;; Macro CTFE cannot invoke `cond`.
                                                ;; lint-allow: nested-if-ladder
                                                (if (= width-kind 2)
                                                  (match (comptime.expr-list-nth
                                                    fields
                                                    9)
                                                    [(comptime.Expr.Int
                                                        selected)
                                                      (if (>=
                                                        selected
                                                        positional-count)
                                                        (comptime.comptime-error
                                                          (comptime.string-append
                                                            "format: dynamic width argument index is out of range: "
                                                            (comptime.int->string
                                                              selected)))
                                                        unit)]
                                                    [_
                                                      (comptime.comptime-error
                                                        "format: internal width reference is malformed")])
                                                  (if (< width-kind 0)
                                                    (comptime.comptime-error
                                                      "format: internal width kind is malformed")
                                                    (if (> width-kind 3)
                                                      (comptime.comptime-error
                                                        "format: internal width kind is malformed")
                                                      unit)))
                                                ;; Macro CTFE cannot invoke `cond`.
                                                ;; lint-allow: nested-if-ladder
                                                (if (if (= precision-kind 2)
                                                  true
                                                  (= precision-kind 4))
                                                  (match (comptime.expr-list-nth
                                                    fields
                                                    11)
                                                    [(comptime.Expr.Int
                                                        selected)
                                                      (if (>=
                                                        selected
                                                        positional-count)
                                                        (comptime.comptime-error
                                                          (comptime.string-append
                                                            "format: dynamic precision argument index is out of range: "
                                                            (comptime.int->string
                                                              selected)))
                                                        unit)]
                                                    [_
                                                      (comptime.comptime-error
                                                        "format: internal precision reference is malformed")])
                                                  (if (< precision-kind 0)
                                                    (comptime.comptime-error
                                                      "format: internal precision kind is malformed")
                                                    (if (> precision-kind 4)
                                                      (comptime.comptime-error
                                                        "format: internal precision kind is malformed")
                                                      unit))))))
                                          (set! plan-index (- plan-index 1))))
                                      ;; Every positional value/count reference
                                      ;; counts as a use. Scanner-resolved star
                                      ;; counts have already advanced the implicit
                                      ;; iterator; dollar references have not.
                                      (let
                                        [positional-index : i64 0]
                                        (while (<
                                          positional-index
                                          positional-count)
                                          (let
                                            [used? : bool false]
                                            [piece-index : i64 0]
                                            (while (< piece-index plan-len)
                                              (let
                                                [piece : comptime.Expr
                                                  (comptime.expr-list-nth
                                                    plan-pieces
                                                    piece-index)]
                                                [fields : comptime.ExprList
                                                  (comptime.expr-list-empty)]
                                                [slot : i64 0]
                                                (match piece
                                                  [(comptime.Expr.Begin
                                                      found-fields)
                                                    (set! fields found-fields)]
                                                  [_ unit])
                                                (if (=
                                                  (comptime.expr-list-length
                                                    fields)
                                                  14)
                                                  (while (< slot 3)
                                                    (let
                                                      [reference-kind : i64 -1]
                                                      [reference-value : comptime.Expr
                                                        (comptime.expr-int 0)]
                                                      (if (= slot 0)
                                                        (begin
                                                          (match (comptime.expr-list-nth
                                                            fields
                                                            0)
                                                            [(comptime.Expr.Int
                                                                found)
                                                              (set!
                                                                reference-kind
                                                                found)]
                                                            [_ unit])
                                                          (set!
                                                            reference-value
                                                            (comptime.expr-list-nth
                                                              fields
                                                              1)))
                                                        (if (= slot 1)
                                                          (begin
                                                            (match (comptime.expr-list-nth
                                                              fields
                                                              8)
                                                              [(comptime.Expr.Int
                                                                  found)
                                                                (set!
                                                                  reference-kind
                                                                  found)]
                                                              [_ unit])
                                                            (set!
                                                              reference-value
                                                              (comptime.expr-list-nth
                                                                fields
                                                                9)))
                                                          (begin
                                                            (match (comptime.expr-list-nth
                                                              fields
                                                              10)
                                                              [(comptime.Expr.Int
                                                                  found)
                                                                (set!
                                                                  reference-kind
                                                                  found)]
                                                              [_ unit])
                                                            (set!
                                                              reference-value
                                                              (comptime.expr-list-nth
                                                                fields
                                                                11)))))
                                                      (if (= slot 0)
                                                        (if (= reference-kind 0)
                                                          (match reference-value
                                                            [(comptime.Expr.Int
                                                                selected)
                                                              (if (=
                                                                selected
                                                                positional-index)
                                                                (set!
                                                                  used?
                                                                  true)
                                                                unit)]
                                                            [_ unit])
                                                          unit)
                                                        (if (if (=
                                                          reference-kind
                                                          2)
                                                          true
                                                          (if (= slot 2)
                                                            (= reference-kind 4)
                                                            false))
                                                          (match reference-value
                                                            [(comptime.Expr.Int
                                                                selected)
                                                              (if (=
                                                                selected
                                                                positional-index)
                                                                (set!
                                                                  used?
                                                                  true)
                                                                unit)]
                                                            [_ unit])
                                                          unit))
                                                      (set! slot (+ slot 1))))
                                                  unit)
                                                (set!
                                                  piece-index
                                                  (+ piece-index 1))))
                                            (if (not used?)
                                              (comptime.comptime-error
                                                (comptime.string-append
                                                  "format: not enough placeholders for arguments; unused positional argument "
                                                  (comptime.int->string
                                                    positional-index)))
                                              unit)
                                            (set!
                                              positional-index
                                              (+ positional-index 1)))))
                                      ;; Explicit named values may be selected as
                                      ;; either the rendered value or a count.
                                      (let
                                        [named-index : i64 0]
                                        (while (<
                                          named-index
                                          (comptime.expr-list-length
                                            named-name-items))
                                          (let
                                            [name : String
                                              (comptime.expr-string-value
                                                (comptime.expr-list-nth
                                                  named-name-items
                                                  named-index))]
                                            [used? : bool false]
                                            [piece-index : i64 0]
                                            (while (< piece-index plan-len)
                                              (let
                                                [piece : comptime.Expr
                                                  (comptime.expr-list-nth
                                                    plan-pieces
                                                    piece-index)]
                                                [fields : comptime.ExprList
                                                  (comptime.expr-list-empty)]
                                                [slot : i64 0]
                                                (match piece
                                                  [(comptime.Expr.Begin
                                                      found-fields)
                                                    (set! fields found-fields)]
                                                  [_ unit])
                                                (if (=
                                                  (comptime.expr-list-length
                                                    fields)
                                                  14)
                                                  (while (< slot 3)
                                                    (let
                                                      [reference-kind : i64 -1]
                                                      [reference-value : comptime.Expr
                                                        (comptime.expr-int 0)]
                                                      (if (= slot 0)
                                                        (begin
                                                          (match (comptime.expr-list-nth
                                                            fields
                                                            0)
                                                            [(comptime.Expr.Int
                                                                found)
                                                              (set!
                                                                reference-kind
                                                                found)]
                                                            [_ unit])
                                                          (set!
                                                            reference-value
                                                            (comptime.expr-list-nth
                                                              fields
                                                              1)))
                                                        (if (= slot 1)
                                                          (begin
                                                            (match (comptime.expr-list-nth
                                                              fields
                                                              8)
                                                              [(comptime.Expr.Int
                                                                  found)
                                                                (set!
                                                                  reference-kind
                                                                  found)]
                                                              [_ unit])
                                                            (set!
                                                              reference-value
                                                              (comptime.expr-list-nth
                                                                fields
                                                                9)))
                                                          (begin
                                                            (match (comptime.expr-list-nth
                                                              fields
                                                              10)
                                                              [(comptime.Expr.Int
                                                                  found)
                                                                (set!
                                                                  reference-kind
                                                                  found)]
                                                              [_ unit])
                                                            (set!
                                                              reference-value
                                                              (comptime.expr-list-nth
                                                                fields
                                                                11)))))
                                                      (if (= slot 0)
                                                        (if (= reference-kind 1)
                                                          (if (string.eq
                                                            (comptime.expr-string-value
                                                              reference-value)
                                                            name)
                                                            (set! used? true)
                                                            unit)
                                                          unit)
                                                        (if (= reference-kind 3)
                                                          (if (string.eq
                                                            (comptime.expr-string-value
                                                              reference-value)
                                                            name)
                                                            (set! used? true)
                                                            unit)
                                                          unit))
                                                      (set! slot (+ slot 1))))
                                                  unit)
                                                (set!
                                                  piece-index
                                                  (+ piece-index 1))))
                                            (if (not used?)
                                              (comptime.comptime-error
                                                (comptime.string-append
                                                  "format: unused named argument "
                                                  name))
                                              unit)
                                            (set! named-index (+ named-index 1)))))
                                      ;; Discover selector/count captures in
                                      ;; template order, once per lexical name.
                                      (set! plan-index (- plan-len 1))
                                      (while (>= plan-index 0)
                                        (let
                                          [piece : comptime.Expr
                                            (comptime.expr-list-nth
                                              plan-pieces
                                              plan-index)]
                                          [fields : comptime.ExprList
                                            (comptime.expr-list-empty)]
                                          [slot : i64 0]
                                          (match piece
                                            [(comptime.Expr.Begin found-fields)
                                              (set! fields found-fields)]
                                            [_ unit])
                                          (if (=
                                            (comptime.expr-list-length fields)
                                            14)
                                            (while (< slot 3)
                                              (let
                                                [reference-kind : i64 -1]
                                                [reference-value : comptime.Expr
                                                  (comptime.expr-int 0)]
                                                [named-reference? : bool false]
                                                (if (= slot 0)
                                                  (begin
                                                    (match (comptime.expr-list-nth
                                                      fields
                                                      0)
                                                      [(comptime.Expr.Int found)
                                                        (set!
                                                          reference-kind
                                                          found)]
                                                      [_ unit])
                                                    (set!
                                                      reference-value
                                                      (comptime.expr-list-nth
                                                        fields
                                                        1)))
                                                  (if (= slot 1)
                                                    (begin
                                                      (match (comptime.expr-list-nth
                                                        fields
                                                        8)
                                                        [(comptime.Expr.Int
                                                            found)
                                                          (set!
                                                            reference-kind
                                                            found)]
                                                        [_ unit])
                                                      (set!
                                                        reference-value
                                                        (comptime.expr-list-nth
                                                          fields
                                                          9)))
                                                    (begin
                                                      (match (comptime.expr-list-nth
                                                        fields
                                                        10)
                                                        [(comptime.Expr.Int
                                                            found)
                                                          (set!
                                                            reference-kind
                                                            found)]
                                                        [_ unit])
                                                      (set!
                                                        reference-value
                                                        (comptime.expr-list-nth
                                                          fields
                                                          11)))))
                                                (if (= slot 0)
                                                  (if (= reference-kind 1)
                                                    (set! named-reference? true)
                                                    unit)
                                                  (if (= reference-kind 3)
                                                    (set! named-reference? true)
                                                    unit))
                                                (if named-reference?
                                                  (let
                                                    [name : String
                                                      (comptime.expr-string-value
                                                        reference-value)]
                                                    [explicit-index : i64 -1]
                                                    [capture-index : i64 -1]
                                                    [explicit-scan : i64 0]
                                                    [capture-scan : i64 0]
                                                    (while (<
                                                      explicit-scan
                                                      (comptime.expr-list-length
                                                        named-name-items))
                                                      (if (string.eq
                                                        (comptime.expr-string-value
                                                          (comptime.expr-list-nth
                                                            named-name-items
                                                            explicit-scan))
                                                        name)
                                                        (set!
                                                          explicit-index
                                                          explicit-scan)
                                                        unit)
                                                      (set!
                                                        explicit-scan
                                                        (+ explicit-scan 1)))
                                                    (while (<
                                                      capture-scan
                                                      (comptime.expr-list-length
                                                        capture-names))
                                                      (if (string.eq
                                                        (comptime.expr-string-value
                                                          (comptime.expr-list-nth
                                                            capture-names
                                                            capture-scan))
                                                        name)
                                                        (set!
                                                          capture-index
                                                          capture-scan)
                                                        unit)
                                                      (set!
                                                        capture-scan
                                                        (+ capture-scan 1)))
                                                    (if (< explicit-index 0)
                                                      (if (< capture-index 0)
                                                        (let
                                                          [capture-expr : comptime.Expr
                                                            (comptime.expr-var
                                                              name)]
                                                          [fresh-name : String
                                                            (comptime.syntax-name-fresh
                                                              (comptime.string-append
                                                                "__tl_format_shared_capture_"
                                                                (comptime.int->string
                                                                  capture-count)))]
                                                          [fresh-var : comptime.Expr
                                                            (comptime.expr-var
                                                              fresh-name)]
                                                          [entry-items : comptime.ExprList
                                                            (comptime.expr-list-cons
                                                              fresh-var
                                                              (comptime.expr-list-cons
                                                                capture-expr
                                                                (comptime.expr-list-empty)))]
                                                          (set!
                                                            capture-names
                                                            (comptime.expr-list-cons
                                                              (comptime.expr-string
                                                                name)
                                                              capture-names))
                                                          (set!
                                                            capture-vars
                                                            (comptime.expr-list-cons
                                                              fresh-var
                                                              capture-vars))
                                                          (set!
                                                            capture-bindings
                                                            (comptime.expr-list-cons
                                                              (comptime.expr-begin-unit
                                                                entry-items)
                                                              capture-bindings))
                                                          (set!
                                                            capture-count
                                                            (+ capture-count 1)))
                                                        unit)
                                                      unit))
                                                  unit)
                                                (set! slot (+ slot 1))))
                                            unit)
                                          (set! plan-index (- plan-index 1))))
                                      ;; Render the reverse plan into forward flat
                                      ;; concat operands while resolving names.
                                      (let
                                        [output : comptime.ExprList
                                          (comptime.expr-list-empty)]
                                        [piece-index : i64 0]
                                        (while (< piece-index plan-len)
                                          (let
                                            [piece : comptime.Expr
                                              (comptime.expr-list-nth
                                                plan-pieces
                                                piece-index)]
                                            [fields : comptime.ExprList
                                              (comptime.expr-list-empty)]
                                            (match piece
                                              [(comptime.Expr.Begin
                                                  found-fields)
                                                (set! fields found-fields)]
                                              [_ unit])
                                            (if (comptime.expr-string? piece)
                                              (set!
                                                output
                                                (comptime.expr-list-cons
                                                  piece
                                                  output))
                                              (let
                                                [selector-kind : i64 -1]
                                                [selected : comptime.Expr
                                                  (comptime.expr-int 0)]
                                                [width-kind : i64 -1]
                                                [resolved-width : comptime.Expr
                                                  (comptime.expr-int 0)]
                                                [precision-kind : i64 -1]
                                                [resolved-precision : comptime.Expr
                                                  (comptime.expr-int 0)]
                                                (match (comptime.expr-list-nth
                                                  fields
                                                  0)
                                                  [(comptime.Expr.Int found)
                                                    (set! selector-kind found)]
                                                  [_ unit])
                                                (if (= selector-kind 0)
                                                  (match (comptime.expr-list-nth
                                                    fields
                                                    1)
                                                    [(comptime.Expr.Int
                                                        selected-index)
                                                      (set!
                                                        selected
                                                        (comptime.expr-list-nth
                                                          positional-items
                                                          selected-index))]
                                                    [_ unit])
                                                  (let
                                                    [name : String
                                                      (comptime.expr-string-value
                                                        (comptime.expr-list-nth
                                                          fields
                                                          1))]
                                                    [scan : i64 0]
                                                    (while (<
                                                      scan
                                                      (comptime.expr-list-length
                                                        named-name-items))
                                                      (if (string.eq
                                                        (comptime.expr-string-value
                                                          (comptime.expr-list-nth
                                                            named-name-items
                                                            scan))
                                                        name)
                                                        (set!
                                                          selected
                                                          (comptime.expr-list-nth
                                                            named-var-items
                                                            scan))
                                                        unit)
                                                      (set! scan (+ scan 1)))
                                                    (set! scan 0)
                                                    (while (<
                                                      scan
                                                      (comptime.expr-list-length
                                                        capture-names))
                                                      (if (string.eq
                                                        (comptime.expr-string-value
                                                          (comptime.expr-list-nth
                                                            capture-names
                                                            scan))
                                                        name)
                                                        (set!
                                                          selected
                                                          (comptime.expr-list-nth
                                                            capture-vars
                                                            scan))
                                                        unit)
                                                      (set! scan (+ scan 1)))))
                                                (match (comptime.expr-list-nth
                                                  fields
                                                  8)
                                                  [(comptime.Expr.Int found)
                                                    (set! width-kind found)]
                                                  [_ unit])
                                                (if (= width-kind 2)
                                                  (match (comptime.expr-list-nth
                                                    fields
                                                    9)
                                                    [(comptime.Expr.Int
                                                        width-index)
                                                      (set!
                                                        resolved-width
                                                        (comptime.expr-list-nth
                                                          positional-items
                                                          width-index))]
                                                    [_ unit])
                                                  (if (= width-kind 3)
                                                    (let
                                                      [name : String
                                                        (comptime.expr-string-value
                                                          (comptime.expr-list-nth
                                                            fields
                                                            9))]
                                                      [scan : i64 0]
                                                      (while (<
                                                        scan
                                                        (comptime.expr-list-length
                                                          named-name-items))
                                                        (if (string.eq
                                                          (comptime.expr-string-value
                                                            (comptime.expr-list-nth
                                                              named-name-items
                                                              scan))
                                                          name)
                                                          (set!
                                                            resolved-width
                                                            (comptime.expr-list-nth
                                                              named-var-items
                                                              scan))
                                                          unit)
                                                        (set! scan (+ scan 1)))
                                                      (set! scan 0)
                                                      (while (<
                                                        scan
                                                        (comptime.expr-list-length
                                                          capture-names))
                                                        (if (string.eq
                                                          (comptime.expr-string-value
                                                            (comptime.expr-list-nth
                                                              capture-names
                                                              scan))
                                                          name)
                                                          (set!
                                                            resolved-width
                                                            (comptime.expr-list-nth
                                                              capture-vars
                                                              scan))
                                                          unit)
                                                        (set! scan (+ scan 1))))
                                                    (set!
                                                      resolved-width
                                                      (comptime.expr-list-nth
                                                        fields
                                                        9))))
                                                (match (comptime.expr-list-nth
                                                  fields
                                                  10)
                                                  [(comptime.Expr.Int found)
                                                    (set! precision-kind found)]
                                                  [_ unit])
                                                (if (if (= precision-kind 2)
                                                  true
                                                  (= precision-kind 4))
                                                  (match (comptime.expr-list-nth
                                                    fields
                                                    11)
                                                    [(comptime.Expr.Int
                                                        precision-index)
                                                      (set!
                                                        resolved-precision
                                                        (comptime.expr-list-nth
                                                          positional-items
                                                          precision-index))]
                                                    [_ unit])
                                                  (if (= precision-kind 3)
                                                    (let
                                                      [name : String
                                                        (comptime.expr-string-value
                                                          (comptime.expr-list-nth
                                                            fields
                                                            11))]
                                                      [scan : i64 0]
                                                      (while (<
                                                        scan
                                                        (comptime.expr-list-length
                                                          named-name-items))
                                                        (if (string.eq
                                                          (comptime.expr-string-value
                                                            (comptime.expr-list-nth
                                                              named-name-items
                                                              scan))
                                                          name)
                                                          (set!
                                                            resolved-precision
                                                            (comptime.expr-list-nth
                                                              named-var-items
                                                              scan))
                                                          unit)
                                                        (set! scan (+ scan 1)))
                                                      (set! scan 0)
                                                      (while (<
                                                        scan
                                                        (comptime.expr-list-length
                                                          capture-names))
                                                        (if (string.eq
                                                          (comptime.expr-string-value
                                                            (comptime.expr-list-nth
                                                              capture-names
                                                              scan))
                                                          name)
                                                          (set!
                                                            resolved-precision
                                                            (comptime.expr-list-nth
                                                              capture-vars
                                                              scan))
                                                          unit)
                                                        (set! scan (+ scan 1))))
                                                    (set!
                                                      resolved-precision
                                                      (comptime.expr-list-nth
                                                        fields
                                                        11))))
                                                (if (= sink-mode 1)
                                                  (set!
                                                    output
                                                    (comptime.expr-list-cons
                                                      `(stdlib.format.format-value
                                                        ,selected
                                                        ,(comptime.expr-list-nth
                                                          fields
                                                          3)
                                                        ,(comptime.expr-list-nth
                                                          fields
                                                          4)
                                                        ,(comptime.expr-list-nth
                                                          fields
                                                          5)
                                                        ,(comptime.expr-list-nth
                                                          fields
                                                          6)
                                                        ,(comptime.expr-list-nth
                                                          fields
                                                          7)
                                                        ,(comptime.expr-list-nth
                                                          fields
                                                          8)
                                                        ,resolved-width
                                                        ,(comptime.expr-list-nth
                                                          fields
                                                          10)
                                                        ,resolved-precision
                                                        ,(comptime.expr-list-nth
                                                          fields
                                                          12))
                                                      output))
                                                  (set!
                                                    output
                                                    (comptime.expr-list-cons
                                                      `(__tl_format_stream_value
                                                        ,selected
                                                        ,(comptime.expr-list-nth
                                                          fields
                                                          3)
                                                        ,(comptime.expr-list-nth
                                                          fields
                                                          4)
                                                        ,(comptime.expr-list-nth
                                                          fields
                                                          5)
                                                        ,(comptime.expr-list-nth
                                                          fields
                                                          6)
                                                        ,(comptime.expr-list-nth
                                                          fields
                                                          7)
                                                        ,(comptime.expr-list-nth
                                                          fields
                                                          8)
                                                        ,resolved-width
                                                        ,(comptime.expr-list-nth
                                                          fields
                                                          10)
                                                        ,resolved-precision
                                                        ,(comptime.expr-list-nth
                                                          fields
                                                          12))
                                                      output)))))
                                            (set! piece-index (+ piece-index 1))))
                                        (let
                                          [result : comptime.Expr
                                            `(stdlib.str_cat.str-cat ,@output)]
                                          [write-items : comptime.ExprList
                                            (comptime.expr-list-empty)]
                                          [write-index : i64
                                            (-
                                              (comptime.expr-list-length output)
                                              1)]
                                          [capture-index : i64 0]
                                          [binding-index : i64
                                            (-
                                              (comptime.expr-list-length
                                                binding-items)
                                              1)]
                                          (if (string.eq
                                            plan-marker
                                            "__tl_format_writer_pair")
                                            (set!
                                              result
                                              `(stdlib.format.format-prepare-stream-plan!
                                                ,stream-formatter
                                                (__tl_format_stream_plan
                                                  ,@output)
                                                ,@positional-items
                                                ,@named-var-items
                                                ,@capture-vars))
                                            (if (= sink-mode 1)
                                              unit
                                              (begin
                                                (while (>= write-index 0)
                                                  (let
                                                    [write-name : String
                                                      (comptime.syntax-name-fresh
                                                        "__tl_format_stream_piece")]
                                                    [write-var : comptime.Expr
                                                      (comptime.expr-var
                                                        write-name)]
                                                    [piece : comptime.Expr
                                                      (comptime.expr-list-nth
                                                        output
                                                        write-index)]
                                                    [write-value : comptime.Expr
                                                      (if (comptime.expr-string?
                                                        piece)
                                                        piece
                                                        (let
                                                          [fields : comptime.ExprList
                                                            (comptime.expr-call-args
                                                              piece)]
                                                          `(stdlib.format.format-stream-value-at!
                                                            ,stream-formatter
                                                            ,@fields)))]
                                                    [write-body : comptime.Expr
                                                      `(stdlib.format.formatter-write-string!
                                                        ,stream-formatter
                                                        ,write-var)]
                                                    [write-item : comptime.Expr
                                                      (comptime.expr-let-scope
                                                        write-name
                                                        write-value
                                                        write-body)]
                                                    ;; Fields stream themselves. Public formatter expressions also
                                                    ;; run at the outer empty write, before the final status read.
                                                    (if (string.eq sink-name "")
                                                      unit
                                                      (if (comptime.expr-string?
                                                        piece)
                                                        unit
                                                        (set!
                                                          write-item
                                                          write-value)))
                                                    (set!
                                                      write-items
                                                      (comptime.expr-list-cons
                                                        write-item
                                                        write-items))
                                                    (set!
                                                      write-index
                                                      (- write-index 1))))
                                                (set!
                                                  result
                                                  `(begin
                                                    ,@write-items
                                                    ,(comptime.expr-struct-get
                                                      stream-formatter
                                                      "status"))))))
                                          ;; Captures are reverse template
                                          ;; order; supplied bindings are
                                          ;; forward source order. The letter
                                          ;; s at generated-name offset 12
                                          ;; marks a shared binding.
                                          (while (<
                                            capture-index
                                            (comptime.expr-list-length
                                              capture-bindings))
                                            (match (comptime.expr-list-nth
                                              capture-bindings
                                              capture-index)
                                              [(comptime.Expr.Begin entry)
                                                (match (comptime.expr-list-nth
                                                  entry
                                                  0)
                                                  [(comptime.Expr.Var
                                                      binding-name)
                                                    (let
                                                      [init : comptime.Expr
                                                        (comptime.expr-list-nth
                                                          entry
                                                          1)]
                                                      (if (=
                                                        (cast
                                                          (string.string-ref
                                                            binding-name
                                                            12)
                                                          : i64)
                                                        115)
                                                        (set!
                                                          result
                                                          (comptime.expr-shared-let-scope
                                                            binding-name
                                                            init
                                                            result))
                                                        (set!
                                                          result
                                                          (comptime.expr-let-scope
                                                            binding-name
                                                            init
                                                            result))))]
                                                  [_
                                                    (comptime.comptime-error
                                                      "format: internal capture binding is malformed")])]
                                              [_
                                                (comptime.comptime-error
                                                  "format: internal capture binding is malformed")])
                                            (set!
                                              capture-index
                                              (+ capture-index 1)))
                                          (while (>= binding-index 0)
                                            (match (comptime.expr-list-nth
                                              binding-items
                                              binding-index)
                                              [(comptime.Expr.Begin entry)
                                                (match (comptime.expr-list-nth
                                                  entry
                                                  0)
                                                  [(comptime.Expr.Var
                                                      binding-name)
                                                    (let
                                                      [init : comptime.Expr
                                                        (comptime.expr-list-nth
                                                          entry
                                                          1)]
                                                      (if (=
                                                        (cast
                                                          (string.string-ref
                                                            binding-name
                                                            12)
                                                          : i64)
                                                        115)
                                                        (set!
                                                          result
                                                          (comptime.expr-shared-let-scope
                                                            binding-name
                                                            init
                                                            result))
                                                        (set!
                                                          result
                                                          (comptime.expr-let-scope
                                                            binding-name
                                                            init
                                                            result))))]
                                                  [_
                                                    (comptime.comptime-error
                                                      "format: internal supplied binding is malformed")])]
                                              [_
                                                (comptime.comptime-error
                                                  "format: internal supplied binding is malformed")])
                                            (set!
                                              binding-index
                                              (- binding-index 1)))
                                          result)))]
                                  [_
                                    (comptime.comptime-error
                                      "format: internal binding carrier is malformed")])]
                              [_
                                (comptime.comptime-error
                                  "format: internal named variable carrier is malformed")])]
                          [_
                            (comptime.comptime-error
                              "format: internal named argument carrier is malformed")])]
                      [_
                        (comptime.comptime-error
                          "format: internal positional carrier is malformed")])]
                  [_
                    (comptime.comptime-error
                      "format: internal plan carrier is malformed")])))]
          [_
            (comptime.comptime-error
              "format: internal argument carrier is malformed")])]
      [_
        (comptime.comptime-error
          "format: internal argument index is not an integer")])))

;: Parse one literal template and expand it into the sink named by
;: `stream-formatter` (see `format-expand`).
;:
;: Each placeholder is one `__tl_format_placeholder` plan record containing
;: value selection plus all common options. Argument expansion resolves value
;: and count references, evaluates supplied values once in source order,
;: captures missing names at the call site, then emits either one flat
;: `str-cat` or immediate writer calls.
(defmacro (format-parse
  [template : comptime.Expr]
  [argument-carrier : comptime.Expr]
  [stream-formatter : comptime.Expr]) : comptime.Expr
  (if (comptime.expr-string? template)
    (let
      [text : String (comptime.expr-string-value template)]
      [template-len : i64 (string.string-length text)]
      [plan-pieces : comptime.ExprList (comptime.expr-list-empty)]
      [index : i64 0]
      [literal-start : i64 0]
      [next-implicit : i64 0]
      (while (< index template-len)
        (let
          [code : i64 (cast (string.string-ref text index) : i64)]
          (if (= code 123)
            (if (>= (+ index 1) template-len)
              (comptime.comptime-error "format: unmatched '{'")
              (let
                [following : i64
                  (cast (string.string-ref text (+ index 1)) : i64)]
                (if (= following 123)
                  (begin
                    (if (> index literal-start)
                      (set!
                        plan-pieces
                        (comptime.expr-list-cons
                          (comptime.expr-string
                            (comptime.string-slice
                              text
                              literal-start
                              (- index literal-start)))
                          plan-pieces))
                      unit)
                    (set!
                      plan-pieces
                      (comptime.expr-list-cons
                        (comptime.expr-string "{")
                        plan-pieces))
                    (set! index (+ index 2))
                    (set! literal-start index))
                  (let
                    [close : i64 (+ index 1)]
                    [searching : bool true]
                    (while searching
                      (if (< close template-len)
                        (if (!= (cast (string.string-ref text close) : i64) 125)
                          (set! close (+ close 1))
                          (set! searching false))
                        (set! searching false)))
                    (if (>= close template-len)
                      (comptime.comptime-error "format: unmatched '{'")
                      unit)
                    (if (> index literal-start)
                      (set!
                        plan-pieces
                        (comptime.expr-list-cons
                          (comptime.expr-string
                            (comptime.string-slice
                              text
                              literal-start
                              (- index literal-start)))
                          plan-pieces))
                      unit)
                    (let
                      [placeholder-start : i64 (+ index 1)]
                      [placeholder-end : i64 close]
                      [trimming : bool true]
                      (while trimming
                        (if (> placeholder-end placeholder-start)
                          (let
                            [whitespace-code : i64
                              (cast
                                (string.string-ref text (- placeholder-end 1))
                                : i64)]
                            ;; CTFE cannot invoke the surface `cond` macro.
                            ;; lint-allow: nested-if-ladder
                            (if (if (= whitespace-code 9)
                              true
                              (if (= whitespace-code 10)
                                true
                                (if (= whitespace-code 11)
                                  true
                                  (if (= whitespace-code 12)
                                    true
                                    (if (= whitespace-code 13)
                                      true
                                      (= whitespace-code 32))))))
                              (set! placeholder-end (- placeholder-end 1))
                              (set! trimming false)))
                          (set! trimming false)))
                      (let
                        [colon : i64 -1]
                        [scan : i64 placeholder-start]
                        [argument-end : i64 placeholder-end]
                        [selector-kind : i64 0]
                        [selector-value : comptime.Expr (comptime.expr-int 0)]
                        [implicit-state : i64 0]
                        [fill-code : i64 32]
                        [alignment : i64 0]
                        [sign : i64 0]
                        [alternate : i64 0]
                        [zero : i64 0]
                        [width-kind : i64 0]
                        [width-value : comptime.Expr (comptime.expr-int 0)]
                        [precision-kind : i64 0]
                        [precision-value : comptime.Expr (comptime.expr-int 0)]
                        [type-selector : String ""]
                        [valid-type-selector? : bool false]
                        (while (< scan placeholder-end)
                          (if (if (< colon 0)
                            (= (cast (string.string-ref text scan) : i64) 58)
                            false)
                            (set! colon scan)
                            unit)
                          (set! scan (+ scan 1)))
                        (if (>= colon 0)
                          (set! argument-end colon)
                          unit)
                        ;; Parse the value selector before the colon.
                        (if (= placeholder-start argument-end)
                          (begin
                            (set! selector-kind 0)
                            (set!
                              selector-value
                              (comptime.expr-int next-implicit))
                            (set! implicit-state 1)
                            (set! next-implicit (+ next-implicit 1)))
                          (let
                            [first-code : i64
                              (cast
                                (string.string-ref text placeholder-start)
                                : i64)]
                            [argument-len : i64
                              (- argument-end placeholder-start)]
                            [argument-scan : i64 placeholder-start]
                            [has-hash : bool false]
                            [has-whitespace : bool false]
                            [has-non-ascii : bool false]
                            (while (< argument-scan argument-end)
                              (let
                                [argument-code : i64
                                  (cast
                                    (string.string-ref text argument-scan)
                                    : i64)]
                                (if (= argument-code 35)
                                  (set! has-hash true)
                                  unit)
                                ;; CTFE cannot invoke the surface
                                ;; `cond` macro.
                                ;; lint-allow: nested-if-ladder
                                (if (if (= argument-code 9)
                                  true
                                  (if (= argument-code 10)
                                    true
                                    (if (= argument-code 11)
                                      true
                                      (if (= argument-code 12)
                                        true
                                        (if (= argument-code 13)
                                          true
                                          (= argument-code 32))))))
                                  (set! has-whitespace true)
                                  unit)
                                (if (>= argument-code 128)
                                  (set! has-non-ascii true)
                                  unit)
                                (set! argument-scan (+ argument-scan 1))))
                            (if has-hash
                              (comptime.comptime-error
                                "format: Rust raw identifiers use the TypeLisp spelling without 'r#'")
                              unit)
                            (if has-whitespace
                              (comptime.comptime-error
                                "format: whitespace is only allowed immediately before '}'")
                              unit)
                            (if has-non-ascii
                              (comptime.comptime-error
                                "format: placeholder names and whitespace are ASCII-only")
                              unit)
                            (if (if (>= first-code 48)
                              (<= first-code 57)
                              false)
                              (let
                                [value : i64 0]
                                [digit-index : i64 placeholder-start]
                                (while (< digit-index argument-end)
                                  (let
                                    [digit-code : i64
                                      (cast
                                        (string.string-ref text digit-index)
                                        : i64)]
                                    (if (not
                                      (if (>= digit-code 48)
                                        (<= digit-code 57)
                                        false))
                                      (comptime.comptime-error
                                        "format: malformed positional argument index")
                                      unit)
                                    (let
                                      [digit : i64 (- digit-code 48)]
                                      (if (if (> value 922337203685477580)
                                        true
                                        (if (= value 922337203685477580)
                                          (> digit 7)
                                          false))
                                        (comptime.comptime-error
                                          "format: positional argument index overflow")
                                        unit)
                                      (set! value (+ (* value 10) digit)))
                                    (set! digit-index (+ digit-index 1))))
                                (set! selector-kind 0)
                                (set! selector-value (comptime.expr-int value)))
                              (let
                                [name : String
                                  (comptime.string-slice
                                    text
                                    placeholder-start
                                    argument-len)]
                                [name-index : i64 0]
                                [valid? : bool true]
                                (if (string.eq name "_")
                                  (comptime.comptime-error
                                    "format: bare '_' is not a captured identifier")
                                  unit)
                                (while (< name-index argument-len)
                                  (let
                                    [name-code : i64
                                      (cast
                                        (string.string-ref name name-index)
                                        : i64)]
                                    [folded : i64
                                      (if (if (>= name-code 65)
                                        (<= name-code 90)
                                        false)
                                        (+ name-code 32)
                                        name-code)]
                                    ;; CTFE cannot invoke `cond`.
                                    ;; lint-allow: nested-if-ladder
                                    (if (not
                                      ;; lint-allow: nested-if-ladder
                                      (if (if (>= folded 97)
                                        (<= folded 122)
                                        false)
                                        true
                                        (if (if (>= name-code 48)
                                          (<= name-code 57)
                                          false)
                                          true
                                          (if (if (>= name-code 42)
                                            (<= name-code 63)
                                            false)
                                            (if (!= name-code 44)
                                              (!= name-code 59)
                                              false)
                                            (if (= name-code 33)
                                              true
                                              (if (if (>= name-code 37)
                                                (<= name-code 38)
                                                false)
                                                true
                                                (= name-code 95)))))))
                                      (set! valid? false)
                                      unit))
                                  (set! name-index (+ name-index 1)))
                                (if valid?
                                  (begin
                                    (set! selector-kind 1)
                                    (set!
                                      selector-value
                                      (comptime.expr-string name)))
                                  (comptime.comptime-error
                                    "format: malformed captured argument identifier"))))))
                        ;; Parse the stable format_spec grammar.
                        (let
                          [cursor : i64
                            (if (>= colon 0)
                              (+ colon 1)
                              placeholder-end)]
                          (if (< cursor placeholder-end)
                            (let
                              [first-align : i64 0]
                              [second-align : i64 0]
                              (let
                                [alignment-code : i64
                                  (cast (string.string-ref text cursor) : i64)]
                                ;; Macro CTFE cannot invoke `cond`.
                                ;; lint-allow: nested-if-ladder
                                (if (= alignment-code 60)
                                  (set! first-align 1)
                                  (if (= alignment-code 94)
                                    (set! first-align 2)
                                    (if (= alignment-code 62)
                                      (set! first-align 3)
                                      unit))))
                              (if (< (+ cursor 1) placeholder-end)
                                (let
                                  [alignment-code : i64
                                    (cast
                                      (string.string-ref text (+ cursor 1))
                                      : i64)]
                                  ;; Macro CTFE cannot invoke `cond`.
                                  ;; lint-allow: nested-if-ladder
                                  (if (= alignment-code 60)
                                    (set! second-align 1)
                                    (if (= alignment-code 94)
                                      (set! second-align 2)
                                      (if (= alignment-code 62)
                                        (set! second-align 3)
                                        unit))))
                                unit)
                              (if (!= first-align 0)
                                (begin
                                  (set! alignment first-align)
                                  (set! cursor (+ cursor 1)))
                                (if (!= second-align 0)
                                  (begin
                                    (set!
                                      fill-code
                                      (cast
                                        (string.string-ref text cursor)
                                        : i64))
                                    (set! alignment second-align)
                                    (set! cursor (+ cursor 2)))
                                  (let
                                    [align-scan : i64 (+ cursor 2)]
                                    [late-align? : bool false]
                                    (while (< align-scan placeholder-end)
                                      (let
                                        [alignment-code : i64
                                          (cast
                                            (string.string-ref text align-scan)
                                            : i64)]
                                        (if (if (= alignment-code 60)
                                          true
                                          (if (= alignment-code 94)
                                            true
                                            (= alignment-code 62)))
                                          (set! late-align? true)
                                          unit))
                                      (set! align-scan (+ align-scan 1)))
                                    (if late-align?
                                      (comptime.comptime-error
                                        "format: fill must be exactly one TypeLisp byte before alignment")
                                      unit)))))
                            unit)
                          (if (< cursor placeholder-end)
                            (let
                              [sign-code : i64
                                (cast (string.string-ref text cursor) : i64)]
                              (if (= sign-code 43)
                                (begin
                                  (set! sign 1)
                                  (set! cursor (+ cursor 1)))
                                (if (= sign-code 45)
                                  (begin
                                    (set! sign 2)
                                    (set! cursor (+ cursor 1)))
                                  unit)))
                            unit)
                          (if (if (< cursor placeholder-end)
                            (= (cast (string.string-ref text cursor) : i64) 35)
                            false)
                            (begin
                              (set! alternate 1)
                              (set! cursor (+ cursor 1)))
                            unit)
                          ;; `0$` is a dynamic width reference, not
                          ;; the zero-padding flag.
                          (if (if (< cursor placeholder-end)
                            (= (cast (string.string-ref text cursor) : i64) 48)
                            false)
                            (let
                              [zero-scan : i64 cursor]
                              [zero-scanning? : bool true]
                              (while zero-scanning?
                                (if (< zero-scan placeholder-end)
                                  (let
                                    [digit-code : i64
                                      (cast
                                        (string.string-ref text zero-scan)
                                        : i64)]
                                    (if (>= digit-code 48)
                                      (if (<= digit-code 57)
                                        (set! zero-scan (+ zero-scan 1))
                                        (set! zero-scanning? false))
                                      (set! zero-scanning? false)))
                                  (set! zero-scanning? false)))
                              (if (if (= zero-scan (+ cursor 1))
                                (if (< zero-scan placeholder-end)
                                  (=
                                    (cast
                                      (string.string-ref text zero-scan)
                                      : i64)
                                    36)
                                  false)
                                false)
                                unit
                                (begin
                                  (set! zero 1)
                                  (set! cursor (+ cursor 1)))))
                            unit)
                          ;; Width: inline integer, N$, or name$.
                          (let
                            [width-digit? : bool false]
                            (if (< cursor placeholder-end)
                              (let
                                [digit-code : i64
                                  (cast (string.string-ref text cursor) : i64)]
                                (if (>= digit-code 48)
                                  (if (<= digit-code 57)
                                    (set! width-digit? true)
                                    unit)
                                  unit))
                              unit)
                            (if width-digit?
                              (let
                                [width-number : i64 0]
                                [width-scan : i64 cursor]
                                [width-scanning? : bool true]
                                (while width-scanning?
                                  (if (< width-scan placeholder-end)
                                    (let
                                      [digit-code : i64
                                        (cast
                                          (string.string-ref text width-scan)
                                          : i64)]
                                      (if (>= digit-code 48)
                                        (if (<= digit-code 57)
                                          (let
                                            [digit : i64 (- digit-code 48)]
                                            (if (if (>
                                              width-number
                                              922337203685477580)
                                              true
                                              (if (=
                                                width-number
                                                922337203685477580)
                                                (> digit 7)
                                                false))
                                              (comptime.comptime-error
                                                "format: width integer overflow")
                                              unit)
                                            (set!
                                              width-number
                                              (+ (* width-number 10) digit))
                                            (set! width-scan (+ width-scan 1)))
                                          (set! width-scanning? false))
                                        (set! width-scanning? false)))
                                    (set! width-scanning? false)))
                                (if (if (< width-scan placeholder-end)
                                  (=
                                    (cast
                                      (string.string-ref text width-scan)
                                      : i64)
                                    36)
                                  false)
                                  (begin
                                    (set! width-kind 2)
                                    (set!
                                      width-value
                                      (comptime.expr-int width-number))
                                    (set! cursor (+ width-scan 1)))
                                  (begin
                                    (set! width-kind 1)
                                    (set!
                                      width-value
                                      (comptime.expr-int width-number))
                                    (set! cursor width-scan))))
                              (if (if (< cursor placeholder-end)
                                (!=
                                  (cast (string.string-ref text cursor) : i64)
                                  46)
                                false)
                                (let
                                  [name-scan : i64 cursor]
                                  [name-scanning? : bool true]
                                  (while name-scanning?
                                    (if (< name-scan placeholder-end)
                                      (let
                                        [name-code : i64
                                          (cast
                                            (string.string-ref text name-scan)
                                            : i64)]
                                        [folded : i64
                                          (if (if (>= name-code 65)
                                            (<= name-code 90)
                                            false)
                                            (+ name-code 32)
                                            name-code)]
                                        ;; CTFE cannot invoke `cond`.
                                        ;; lint-allow: nested-if-ladder
                                        (if (if (>= folded 97)
                                          (<= folded 122)
                                          false)
                                          (set! name-scan (+ name-scan 1))
                                          (if (if (>= name-code 48)
                                            (<= name-code 57)
                                            false)
                                            (set! name-scan (+ name-scan 1))
                                            (if (if (>= name-code 42)
                                              (<= name-code 63)
                                              false)
                                              (if (!= name-code 44)
                                                (if (!= name-code 59)
                                                  (set!
                                                    name-scan
                                                    (+ name-scan 1))
                                                  (set! name-scanning? false))
                                                (set! name-scanning? false))
                                              (if (= name-code 33)
                                                (set! name-scan (+ name-scan 1))
                                                (if (if (>= name-code 37)
                                                  (<= name-code 38)
                                                  false)
                                                  (set!
                                                    name-scan
                                                    (+ name-scan 1))
                                                  (if (= name-code 95)
                                                    (set!
                                                      name-scan
                                                      (+ name-scan 1))
                                                    (set! name-scanning? false))))))))
                                      (set! name-scanning? false)))
                                  (if (if (< name-scan placeholder-end)
                                    (=
                                      (cast
                                        (string.string-ref text name-scan)
                                        : i64)
                                      36)
                                    false)
                                    (let
                                      [width-name : String
                                        (comptime.string-slice
                                          text
                                          cursor
                                          (- name-scan cursor))]
                                      (if (= name-scan cursor)
                                        (comptime.comptime-error
                                          "format: malformed dynamic width name")
                                        unit)
                                      (if (string.eq width-name "_")
                                        (comptime.comptime-error
                                          "format: bare '_' is not a dynamic width name")
                                        unit)
                                      (set! width-kind 3)
                                      (set!
                                        width-value
                                        (comptime.expr-string width-name))
                                      (set! cursor (+ name-scan 1)))
                                    unit))
                                unit)))
                          ;; Precision shares the independent implicit
                          ;; value iterator. For `{:.*}`, the selector
                          ;; provisionally consumed the count slot, so
                          ;; move the value to the following slot.
                          (if (if (< cursor placeholder-end)
                            (= (cast (string.string-ref text cursor) : i64) 46)
                            false)
                            (begin
                              (set! cursor (+ cursor 1))
                              (if (>= cursor placeholder-end)
                                (comptime.comptime-error
                                  "format: precision requires a count or '*'")
                                unit)
                              (if (=
                                (cast (string.string-ref text cursor) : i64)
                                42)
                                (begin
                                  (set! precision-kind 4)
                                  (set!
                                    precision-value
                                    (if (= implicit-state 1)
                                      selector-value
                                      (comptime.expr-int next-implicit)))
                                  (if (= implicit-state 1)
                                    (set!
                                      selector-value
                                      (comptime.expr-int next-implicit))
                                    unit)
                                  (set! next-implicit (+ next-implicit 1))
                                  (set! cursor (+ cursor 1)))
                                (let
                                  [precision-digit? : bool false]
                                  (let
                                    [digit-code : i64
                                      (cast
                                        (string.string-ref text cursor)
                                        : i64)]
                                    (if (>= digit-code 48)
                                      (if (<= digit-code 57)
                                        (set! precision-digit? true)
                                        unit)
                                      unit))
                                  (if precision-digit?
                                    (let
                                      [precision-number : i64 0]
                                      [precision-scan : i64 cursor]
                                      [precision-scanning? : bool true]
                                      (while precision-scanning?
                                        (if (< precision-scan placeholder-end)
                                          (let
                                            [digit-code : i64
                                              (cast
                                                (string.string-ref
                                                  text
                                                  precision-scan)
                                                : i64)]
                                            (if (>= digit-code 48)
                                              (if (<= digit-code 57)
                                                (let
                                                  [digit : i64
                                                    (- digit-code 48)]
                                                  (if (if (>
                                                    precision-number
                                                    922337203685477580)
                                                    true
                                                    (if (=
                                                      precision-number
                                                      922337203685477580)
                                                      (> digit 7)
                                                      false))
                                                    (comptime.comptime-error
                                                      "format: precision integer overflow")
                                                    unit)
                                                  (set!
                                                    precision-number
                                                    (+
                                                      (* precision-number 10)
                                                      digit))
                                                  (set!
                                                    precision-scan
                                                    (+ precision-scan 1)))
                                                (set! precision-scanning? false))
                                              (set! precision-scanning? false)))
                                          (set! precision-scanning? false)))
                                      (if (if (< precision-scan placeholder-end)
                                        (=
                                          (cast
                                            (string.string-ref
                                              text
                                              precision-scan)
                                            : i64)
                                          36)
                                        false)
                                        (begin
                                          (set! precision-kind 2)
                                          (set!
                                            precision-value
                                            (comptime.expr-int precision-number))
                                          (set! cursor (+ precision-scan 1)))
                                        (begin
                                          (set! precision-kind 1)
                                          (set!
                                            precision-value
                                            (comptime.expr-int precision-number))
                                          (set! cursor precision-scan))))
                                    (let
                                      [precision-scan : i64 cursor]
                                      [precision-name-scanning? : bool true]
                                      (while precision-name-scanning?
                                        (if (< precision-scan placeholder-end)
                                          (let
                                            [name-code : i64
                                              (cast
                                                (string.string-ref
                                                  text
                                                  precision-scan)
                                                : i64)]
                                            [folded : i64
                                              (if (if (>= name-code 65)
                                                (<= name-code 90)
                                                false)
                                                (+ name-code 32)
                                                name-code)]
                                            ;; CTFE cannot invoke `cond`.
                                            ;; lint-allow: nested-if-ladder
                                            (if (if (>= folded 97)
                                              (<= folded 122)
                                              false)
                                              (set!
                                                precision-scan
                                                (+ precision-scan 1))
                                              (if (if (>= name-code 48)
                                                (<= name-code 57)
                                                false)
                                                (set!
                                                  precision-scan
                                                  (+ precision-scan 1))
                                                (if (if (>= name-code 42)
                                                  (<= name-code 63)
                                                  false)
                                                  (if (!= name-code 44)
                                                    (if (!= name-code 59)
                                                      (set!
                                                        precision-scan
                                                        (+ precision-scan 1))
                                                      (set!
                                                        precision-name-scanning?
                                                        false))
                                                    (set!
                                                      precision-name-scanning?
                                                      false))
                                                  (if (= name-code 33)
                                                    (set!
                                                      precision-scan
                                                      (+ precision-scan 1))
                                                    (if (if (>= name-code 37)
                                                      (<= name-code 38)
                                                      false)
                                                      (set!
                                                        precision-scan
                                                        (+ precision-scan 1))
                                                      (if (= name-code 95)
                                                        (set!
                                                          precision-scan
                                                          (+ precision-scan 1))
                                                        (set!
                                                          precision-name-scanning?
                                                          false))))))))
                                          (set! precision-name-scanning? false)))
                                      (if (if (< precision-scan placeholder-end)
                                        (=
                                          (cast
                                            (string.string-ref
                                              text
                                              precision-scan)
                                            : i64)
                                          36)
                                        false)
                                        (let
                                          [precision-name : String
                                            (comptime.string-slice
                                              text
                                              cursor
                                              (- precision-scan cursor))]
                                          (if (= precision-scan cursor)
                                            (comptime.comptime-error
                                              "format: malformed dynamic precision name")
                                            unit)
                                          (if (string.eq precision-name "_")
                                            (comptime.comptime-error
                                              "format: bare '_' is not a dynamic precision name")
                                            unit)
                                          (set! precision-kind 3)
                                          (set!
                                            precision-value
                                            (comptime.expr-string
                                              precision-name))
                                          (set! cursor (+ precision-scan 1)))
                                        (comptime.comptime-error
                                          "format: malformed precision count")))))))
                            unit)
                          (set!
                            type-selector
                            (comptime.string-slice
                              text
                              cursor
                              (- placeholder-end cursor)))
                          (if (string.eq type-selector "")
                            (set! valid-type-selector? true)
                            unit)
                          (if (string.eq type-selector "?")
                            (set! valid-type-selector? true)
                            unit)
                          (if (string.eq type-selector "x?")
                            (set! valid-type-selector? true)
                            unit)
                          (if (string.eq type-selector "X?")
                            (set! valid-type-selector? true)
                            unit)
                          (if (string.eq type-selector "o")
                            (set! valid-type-selector? true)
                            unit)
                          (if (string.eq type-selector "x")
                            (set! valid-type-selector? true)
                            unit)
                          (if (string.eq type-selector "X")
                            (set! valid-type-selector? true)
                            unit)
                          (if (string.eq type-selector "p")
                            (set! valid-type-selector? true)
                            unit)
                          (if (string.eq type-selector "b")
                            (set! valid-type-selector? true)
                            unit)
                          (if (string.eq type-selector "e")
                            (set! valid-type-selector? true)
                            unit)
                          (if (string.eq type-selector "E")
                            (set! valid-type-selector? true)
                            unit)
                          (if (not valid-type-selector?)
                            (comptime.comptime-error
                              "format: malformed, duplicated, or out-of-order format specifier")
                            unit)
                          (let
                            [placeholder : comptime.Expr
                              (comptime.expr-begin-unit
                                (comptime.expr-list-cons
                                  (comptime.expr-int selector-kind)
                                  (comptime.expr-list-cons
                                    selector-value
                                    (comptime.expr-list-cons
                                      (comptime.expr-int implicit-state)
                                      (comptime.expr-list-cons
                                        (comptime.expr-int fill-code)
                                        (comptime.expr-list-cons
                                          (comptime.expr-int alignment)
                                          (comptime.expr-list-cons
                                            (comptime.expr-int sign)
                                            (comptime.expr-list-cons
                                              (comptime.expr-int alternate)
                                              (comptime.expr-list-cons
                                                (comptime.expr-int zero)
                                                (comptime.expr-list-cons
                                                  (comptime.expr-int width-kind)
                                                  (comptime.expr-list-cons
                                                    width-value
                                                    (comptime.expr-list-cons
                                                      (comptime.expr-int
                                                        precision-kind)
                                                      (comptime.expr-list-cons
                                                        precision-value
                                                        (comptime.expr-list-cons
                                                          (comptime.expr-string
                                                            type-selector)
                                                          (comptime.expr-list-empty)))))))))))))))]
                            (set!
                              plan-pieces
                              (comptime.expr-list-cons placeholder plan-pieces))))
                        (set! index (+ close 1))
                        (set! literal-start index)))))))
            (if (= code 125)
              (if (if (< (+ index 1) template-len)
                (= (cast (string.string-ref text (+ index 1)) : i64) 125)
                false)
                (begin
                  (if (> index literal-start)
                    (set!
                      plan-pieces
                      (comptime.expr-list-cons
                        (comptime.expr-string
                          (comptime.string-slice
                            text
                            literal-start
                            (- index literal-start)))
                        plan-pieces))
                    unit)
                  (set!
                    plan-pieces
                    (comptime.expr-list-cons
                      (comptime.expr-string "}")
                      plan-pieces))
                  (set! index (+ index 2))
                  (set! literal-start index))
                (comptime.comptime-error "format: unmatched '}'"))
              (set! index (+ index 1))))))
      (if (> template-len literal-start)
        (set!
          plan-pieces
          (comptime.expr-list-cons
            (comptime.expr-string
              (comptime.string-slice
                text
                literal-start
                (- template-len literal-start)))
            plan-pieces))
        unit)
      (let
        [plan : comptime.Expr
          (comptime.expr-call
            (comptime.expr-var "__tl_format_plan")
            plan-pieces)]
        `(stdlib.format.format-expand
          ,plan
          ,argument-carrier
          ,stream-formatter
          0
          0
          (__tl_format_positional_vars)
          (__tl_format_named_names)
          (__tl_format_named_vars)
          (__tl_format_bindings))))
    (comptime.comptime-error "format: template must be a string literal")))

;: Low-level scalar renderer call. The caller must validate the renderer,
;: live formatter cell and matching anchor storage before calling.
(unsafe
  (define (arguments-renderer-call-at
    [renderer-address : i64]
    [formatter-address : i64]
    [anchors-address : i64]) : i64
    (let
      [call-addresses : (Array i64 2) (array formatter-address anchors-address)]
      [status : i64
        ((unsafe
            (ptr-read
              (int->ptr
                (cast renderer-address : u64)
                : (Ptr (-> (Ptr i64) i64)))))
          (unsafe
            (ptr-cast (__tl_array-data call-addresses) : (Ptr i64))))]
      ;; The post-call reload keeps this caller-owned cell live across the
      ;; indirect call instead of allowing a tail call to discard its frame.
      ;; Renderers preserve the first word, so the added delta is always zero.
      (+ status (- (array-ref call-addresses 0) formatter-address)))))

;: Pair a renderer typed for the exact anchor tuple with that tuple.
;: The renderer owns the Formatter state during its synchronous call and
;: returns it to the caller. The checked anchor borrow imposes no allocation.
(defmacro (format-arguments-package
  [plan : comptime.Expr]
  [anchors : comptime.Expr]
  [argument-kinds : comptime.Expr]
  [argument-names : comptime.Expr]) : comptime.Expr
  (match argument-kinds
    [(comptime.Expr.Call _ kind-items)
      (match argument-names
        [(comptime.Expr.Call _ name-items)
          (if (!=
            (comptime.expr-list-length kind-items)
            (comptime.expr-list-length name-items))
            (comptime.comptime-error
              "format: internal retained argument metadata is malformed")
            (let
              [anchors-type : comptime.Expr (comptime.expr-type anchors)]
              [anchors-value : comptime.Expr `renderer-anchors]
              [positional : comptime.ExprList (comptime.expr-list-empty)]
              [named : comptime.ExprList (comptime.expr-list-empty)]
              [names : comptime.ExprList (comptime.expr-list-empty)]
              [bindings : comptime.ExprList (comptime.expr-list-empty)]
              [index : i64 (- (comptime.expr-list-length kind-items) 1)]
              (if (!=
                (tuple-element-count anchors-type)
                (comptime.expr-list-length kind-items))
                (comptime.comptime-error
                  "format: internal retained anchor count is malformed")
                unit)
              (while (>= index 0)
                (match (comptime.expr-list-nth kind-items index)
                  [(comptime.Expr.Int kind)
                    (let
                      [projection : comptime.Expr
                        (comptime.expr-tuple-ref anchors-value index)]
                      [source : comptime.Expr
                        (tuple-element-type anchors-type index)]
                      [borrowed-anchor? : bool (>= kind 2)]
                      [direct-mutable? : bool
                        (string.eq (type-kind source) "mut-ref")]
                      ;; Preserve Debug's distinction between a checked
                      ;; reference operand and a borrow used for transport.
                      [transport? : bool
                        (if borrowed-anchor?
                          true
                          (match (type-kind source)
                            ["string" true]
                            ["struct" true]
                            ["enum" true]
                            ["region" true]
                            ["tuple" true]
                            ["box" true]
                            [_ false]))]
                      [prefix : String
                        (if transport?
                          "__tl_format_shared_anchor_"
                          "__tl_format_anchor_")]
                      [binding-name : String
                        (comptime.syntax-name-fresh
                          (comptime.string-append
                            prefix
                            (comptime.int->string index)))]
                      [variable : comptime.Expr
                        (comptime.expr-var binding-name)]
                      [operand : comptime.Expr variable]
                      [init : comptime.Expr
                        (if borrowed-anchor?
                          projection
                          (if transport?
                            `(& ,projection)
                            projection))]
                      ;; Byte views support a checked shared reborrow. Leave
                      ;; other mutable references in place in the tuple.
                      (if direct-mutable?
                        (if borrowed-anchor?
                          unit
                          (let
                            [element : comptime.Expr
                              (comptime.reference-element-type source)]
                            [element-kind : String (type-kind element)]
                            (if (string.eq element-kind "bytes")
                              (begin
                                (set! init `(& ,projection))
                                (set! direct-mutable? false))
                              unit)))
                        unit)
                      (if direct-mutable?
                        (set!
                          operand
                          `(__tl_format_typed_argument ,source 0 ,projection))
                        unit)
                      (if direct-mutable?
                        unit
                        (set!
                          bindings
                          (comptime.expr-list-cons
                            (comptime.expr-begin-unit
                              (comptime.expr-list-cons
                                variable
                                (comptime.expr-list-cons
                                  init
                                  (comptime.expr-list-empty))))
                            bindings)))
                      (if (if (= kind 0)
                        true
                        (= kind 2))
                        (set!
                          positional
                          (comptime.expr-list-cons operand positional))
                        (match (comptime.expr-list-nth name-items index)
                          [(comptime.Expr.Var name)
                            (set!
                              names
                              (comptime.expr-list-cons
                                (comptime.expr-string name)
                                names))
                            (set! named (comptime.expr-list-cons operand named))]
                          [_
                            (comptime.comptime-error
                              "format: internal retained argument name is malformed")])))]
                  [_
                    (comptime.comptime-error
                      "format: internal retained argument kind is malformed")])
                (set! index (- index 1)))
              (let
                [body : comptime.Expr
                  `(stdlib.format.format-expand
                    ,plan
                    (__tl_format_arguments)
                    renderer-sink
                    0
                    0
                    (__tl_format_positional_vars ,@positional)
                    (__tl_format_named_names ,@names)
                    (__tl_format_named_vars ,@named)
                    (__tl_format_bindings))]
                ;; Use type syntax values so both the source evaluator and
                ;; native template builder can splice the dependent signature.
                [anchor-reference : comptime.Expr
                  (comptime.expr-call
                    (comptime.expr-var "&")
                    (comptime.expr-list-cons
                      (comptime.type-expr anchors-type)
                      (comptime.expr-list-empty)))]
                [renderer-type : comptime.Expr
                  (comptime.expr-call
                    (comptime.expr-var "->")
                    (comptime.expr-list-cons
                      `stdlib.format.Formatter
                      (comptime.expr-list-cons
                        anchor-reference
                        (comptime.expr-list-cons
                          `stdlib.format.Formatter
                          (comptime.expr-list-empty)))))]
                [binding-index : i64 (- (comptime.expr-list-length bindings) 1)]
                (while (>= binding-index 0)
                  (match (comptime.expr-list-nth bindings binding-index)
                    [(comptime.Expr.Begin entry)
                      (match (comptime.expr-list-nth entry 0)
                        [(comptime.Expr.Var binding-name)
                          (set!
                            body
                            (comptime.expr-let-scope
                              binding-name
                              (comptime.expr-list-nth entry 1)
                              body))]
                        [_
                          (comptime.comptime-error
                            "format: internal retained binding name is malformed")])]
                    [_
                      (comptime.comptime-error
                        "format: internal retained binding is malformed")])
                  (set! binding-index (- binding-index 1)))
                ;; Give the public callable its own bound lifetime. The
                ;; lambda names its input lifetime to borrow projections locally.
                `(let
                  [renderer : ,renderer-type
                    (lambda ([renderer-formatter : stdlib.format.Formatter]
                      [renderer-anchors : (& captures ,anchors-type)]) : stdlib.format.Formatter
                      (let
                        [renderer-sink (&mut renderer-formatter)]
                        ,body
                        renderer-formatter))]
                  (tuple renderer ,anchors)))))]
        [_
          (comptime.comptime-error
            "format: internal retained argument names are malformed")])]
    [_
      (comptime.comptime-error
        "format: internal retained argument kinds are malformed")]))

;: Finish an Arguments package after the standard streaming binder has
;: classified every supplied operand. Reusing that binder is important: each
;: operand is typechecked before reflection, so nested Arguments can be copied
;: while ordinary owned values remain shared anchors.
(defmacro (format-expand-arguments-finish
  [plan : comptime.Expr]
  [positional-vars : comptime.Expr]
  [named-names : comptime.Expr]
  [named-vars : comptime.Expr]
  [bindings : comptime.Expr]) : comptime.Expr
  (match plan
    [(comptime.Expr.Call _ plan-pieces)
      (match positional-vars
        [(comptime.Expr.Call _ positional-items)
          (match named-names
            [(comptime.Expr.Call _ named-name-items)
              (match named-vars
                [(comptime.Expr.Call _ named-var-items)
                  (match bindings
                    [(comptime.Expr.Call _ supplied-bindings)
                      (let
                        [supplied-vars : comptime.ExprList
                          (comptime.expr-list-empty)]
                        [supplied-kinds : comptime.ExprList
                          (comptime.expr-list-empty)]
                        [supplied-names : comptime.ExprList
                          (comptime.expr-list-empty)]
                        [ordered-vars : comptime.ExprList
                          (comptime.expr-list-empty)]
                        [ordered-kinds : comptime.ExprList
                          (comptime.expr-list-empty)]
                        [ordered-names : comptime.ExprList
                          (comptime.expr-list-empty)]
                        [explicit-names : comptime.ExprList named-name-items]
                        [capture-bindings : comptime.ExprList
                          (comptime.expr-list-empty)]
                        [capture-vars : comptime.ExprList
                          (comptime.expr-list-empty)]
                        [capture-kinds : comptime.ExprList
                          (comptime.expr-list-empty)]
                        [capture-argument-names : comptime.ExprList
                          (comptime.expr-list-empty)]
                        [capture-names : comptime.ExprList
                          (comptime.expr-list-empty)]
                        [capture-count : i64 0]
                        [supplied-index : i64 0]
                        ;; Build each group in reverse with constant-start
                        ;; forward loops, then reverse the combined metadata
                        ;; once. This keeps positional values before named
                        ;; values without requiring a reflected length in a
                        ;; let initializer.
                        (while (<
                          supplied-index
                          (comptime.expr-list-length positional-items))
                          (set!
                            supplied-vars
                            (comptime.expr-list-cons
                              (comptime.expr-list-nth
                                positional-items
                                supplied-index)
                              supplied-vars))
                          (match (comptime.expr-list-nth
                            positional-items
                            supplied-index)
                            [(comptime.Expr.Var name)
                              (if (=
                                (cast (string.string-ref name 12) : i64)
                                115)
                                (set!
                                  supplied-kinds
                                  (comptime.expr-list-cons
                                    (comptime.expr-int 2)
                                    supplied-kinds))
                                (set!
                                  supplied-kinds
                                  (comptime.expr-list-cons
                                    (comptime.expr-int 0)
                                    supplied-kinds)))]
                            [_
                              (comptime.comptime-error
                                "format: internal retained argument is malformed")])
                          (set!
                            supplied-names
                            (comptime.expr-list-cons
                              (comptime.expr-int 0)
                              supplied-names))
                          (set! supplied-index (+ supplied-index 1)))
                        (set! supplied-index 0)
                        (while (<
                          supplied-index
                          (comptime.expr-list-length named-var-items))
                          (let
                            [named-var : comptime.Expr
                              (comptime.expr-list-nth
                                named-var-items
                                supplied-index)]
                            (set!
                              supplied-vars
                              (comptime.expr-list-cons named-var supplied-vars))
                            (match named-var
                              [(comptime.Expr.Var name)
                                ;; The binder gives copied named integers a
                                ;; value binding, just like copied positional values.
                                (if (=
                                  (cast (string.string-ref name 12) : i64)
                                  115)
                                  (set!
                                    supplied-kinds
                                    (comptime.expr-list-cons
                                      (comptime.expr-int 3)
                                      supplied-kinds))
                                  (set!
                                    supplied-kinds
                                    (comptime.expr-list-cons
                                      (comptime.expr-int 1)
                                      supplied-kinds)))]
                              [_
                                (comptime.comptime-error
                                  "format: internal retained argument is malformed")]))
                          (set!
                            supplied-names
                            (comptime.expr-list-cons
                              (comptime.expr-var
                                (comptime.expr-string-value
                                  (comptime.expr-list-nth
                                    named-name-items
                                    supplied-index)))
                              supplied-names))
                          (set! supplied-index (+ supplied-index 1)))
                        (set! supplied-index 0)
                        (while (<
                          supplied-index
                          (comptime.expr-list-length supplied-vars))
                          (set!
                            ordered-vars
                            (comptime.expr-list-cons
                              (comptime.expr-list-nth
                                supplied-vars
                                supplied-index)
                              ordered-vars))
                          (set!
                            ordered-kinds
                            (comptime.expr-list-cons
                              (comptime.expr-list-nth
                                supplied-kinds
                                supplied-index)
                              ordered-kinds))
                          (set!
                            ordered-names
                            (comptime.expr-list-cons
                              (comptime.expr-list-nth
                                supplied-names
                                supplied-index)
                              ordered-names))
                          (set! supplied-index (+ supplied-index 1)))
                        (set! supplied-vars ordered-vars)
                        (set! supplied-kinds ordered-kinds)
                        (set! supplied-names ordered-names)
                        ;; Find all implicit named selector, width, and precision
                        ;; captures. `plan-pieces` is reverse-template order, so this
                        ;; matches the established formatter capture traversal.
                        (let
                          [plan-index : i64 0]
                          (while (<
                            plan-index
                            (comptime.expr-list-length plan-pieces))
                            (let
                              [piece : comptime.Expr
                                (comptime.expr-list-nth plan-pieces plan-index)]
                              [fields : comptime.ExprList
                                (comptime.expr-list-empty)]
                              [slot : i64 0]
                              (match piece
                                [(comptime.Expr.Begin found-fields)
                                  (set! fields found-fields)]
                                [_ unit])
                              (if (= (comptime.expr-list-length fields) 14)
                                (while (< slot 3)
                                  (let
                                    [reference-kind : i64 -1]
                                    [reference-value : comptime.Expr
                                      (comptime.expr-int 0)]
                                    [named-reference? : bool false]
                                    (if (= slot 0)
                                      (begin
                                        (match (comptime.expr-list-nth fields 0)
                                          [(comptime.Expr.Int found)
                                            (set! reference-kind found)]
                                          [_ unit])
                                        (set!
                                          reference-value
                                          (comptime.expr-list-nth fields 1)))
                                      (if (= slot 1)
                                        (begin
                                          (match (comptime.expr-list-nth
                                            fields
                                            8)
                                            [(comptime.Expr.Int found)
                                              (set! reference-kind found)]
                                            [_ unit])
                                          (set!
                                            reference-value
                                            (comptime.expr-list-nth fields 9)))
                                        (begin
                                          (match (comptime.expr-list-nth
                                            fields
                                            10)
                                            [(comptime.Expr.Int found)
                                              (set! reference-kind found)]
                                            [_ unit])
                                          (set!
                                            reference-value
                                            (comptime.expr-list-nth fields 11)))))
                                    (if (= slot 0)
                                      (if (= reference-kind 1)
                                        (set! named-reference? true)
                                        unit)
                                      (if (= reference-kind 3)
                                        (set! named-reference? true)
                                        unit))
                                    (if named-reference?
                                      (let
                                        [name : String
                                          (comptime.expr-string-value
                                            reference-value)]
                                        [explicit? : bool false]
                                        [captured? : bool false]
                                        [scan : i64 0]
                                        (while (<
                                          scan
                                          (comptime.expr-list-length
                                            explicit-names))
                                          (if (string.eq
                                            (comptime.expr-string-value
                                              (comptime.expr-list-nth
                                                explicit-names
                                                scan))
                                            name)
                                            (set! explicit? true)
                                            unit)
                                          (set! scan (+ scan 1)))
                                        (set! scan 0)
                                        (while (<
                                          scan
                                          (comptime.expr-list-length
                                            capture-names))
                                          (if (string.eq
                                            (comptime.expr-string-value
                                              (comptime.expr-list-nth
                                                capture-names
                                                scan))
                                            name)
                                            (set! captured? true)
                                            unit)
                                          (set! scan (+ scan 1)))
                                        (if (if explicit?
                                          true
                                          captured?)
                                          unit
                                          (let
                                            [capture-source : comptime.Expr
                                              (comptime.expr-var name)]
                                            [capture-name : String
                                              (comptime.syntax-name-fresh
                                                (comptime.string-append
                                                  "__tl_format_shared_capture_"
                                                  (comptime.int->string
                                                    capture-count)))]
                                            [capture-var : comptime.Expr
                                              (comptime.expr-var capture-name)]
                                            [entry : comptime.Expr
                                              (comptime.expr-begin-unit
                                                (comptime.expr-list-cons
                                                  capture-var
                                                  (comptime.expr-list-cons
                                                    capture-source
                                                    (comptime.expr-list-empty))))]
                                            (set!
                                              capture-names
                                              (comptime.expr-list-cons
                                                (comptime.expr-string name)
                                                capture-names))
                                            (set!
                                              capture-bindings
                                              (comptime.expr-list-cons
                                                entry
                                                capture-bindings))
                                            (set!
                                              capture-vars
                                              (comptime.expr-list-cons
                                                capture-var
                                                capture-vars))
                                            (set!
                                              capture-kinds
                                              (comptime.expr-list-cons
                                                (comptime.expr-int 3)
                                                capture-kinds))
                                            (set!
                                              capture-argument-names
                                              (comptime.expr-list-cons
                                                (comptime.expr-var name)
                                                capture-argument-names))
                                            (set!
                                              capture-count
                                              (+ capture-count 1)))))
                                      unit)
                                    (set! slot (+ slot 1))))
                                unit)
                              (set! plan-index (+ plan-index 1)))))
                        (let
                          [result : comptime.Expr
                            `(stdlib.format.format-arguments-package
                              ,plan
                              (tuple ,@supplied-vars ,@capture-vars)
                              (__tl_format_retained_kinds
                                ,@supplied-kinds
                                ,@capture-kinds)
                              (__tl_format_retained_names
                                ,@supplied-names
                                ,@capture-argument-names))]
                          [capture-index : i64 0]
                          [ordered-bindings : comptime.ExprList
                            (comptime.expr-list-empty)]
                          [binding-index : i64 0]
                          (while (<
                            binding-index
                            (comptime.expr-list-length supplied-bindings))
                            (set!
                              ordered-bindings
                              (comptime.expr-list-cons
                                (comptime.expr-list-nth
                                  supplied-bindings
                                  binding-index)
                                ordered-bindings))
                            (set! binding-index (+ binding-index 1)))
                          (set! binding-index 0)
                          (while (<
                            capture-index
                            (comptime.expr-list-length capture-bindings))
                            (match (comptime.expr-list-nth
                              capture-bindings
                              capture-index)
                              [(comptime.Expr.Begin entry)
                                (match (comptime.expr-list-nth entry 0)
                                  [(comptime.Expr.Var binding-name)
                                    (set!
                                      result
                                      (comptime.expr-shared-let-scope
                                        binding-name
                                        (comptime.expr-list-nth entry 1)
                                        result))]
                                  [_
                                    (comptime.comptime-error
                                      "format: internal retained capture is malformed")])]
                              [_
                                (comptime.comptime-error
                                  "format: internal retained capture is malformed")])
                            (set! capture-index (+ capture-index 1)))
                          (while (<
                            binding-index
                            (comptime.expr-list-length ordered-bindings))
                            (match (comptime.expr-list-nth
                              ordered-bindings
                              binding-index)
                              [(comptime.Expr.Begin entry)
                                (match (comptime.expr-list-nth entry 0)
                                  [(comptime.Expr.Var binding-name)
                                    (if (=
                                      (cast
                                        (string.string-ref binding-name 12)
                                        : i64)
                                      115)
                                      (set!
                                        result
                                        (comptime.expr-shared-let-scope
                                          binding-name
                                          (comptime.expr-list-nth entry 1)
                                          result))
                                      (set!
                                        result
                                        (comptime.expr-let-scope
                                          binding-name
                                          (comptime.expr-list-nth entry 1)
                                          result)))]
                                  [_
                                    (comptime.comptime-error
                                      "format: internal retained binding is malformed")])]
                              [_
                                (comptime.comptime-error
                                  "format: internal retained binding is malformed")])
                            (set! binding-index (+ binding-index 1)))
                          result))]
                    [_
                      (comptime.comptime-error
                        "format: internal retained binding carrier is malformed")])]
                [_
                  (comptime.comptime-error
                    "format: internal retained named variable carrier is malformed")])]
            [_
              (comptime.comptime-error
                "format: internal retained named argument carrier is malformed")])]
        [_
          (comptime.comptime-error
            "format: internal retained positional carrier is malformed")])]
    [_ (comptime.comptime-error "format: internal retained plan is malformed")]))

;: Invoke the renderer with a checked borrow of the package's anchor tuple.
(defmacro (format-arguments-render-at-resolved!
  [arguments-type : type]
  [borrowed-expr : comptime.Expr]
  [arguments : comptime.Expr]
  [formatter : comptime.Expr]) : i64
  (match borrowed-expr
    [(comptime.Expr.Int borrowed)
      (let
        [name : String
          (comptime.syntax-name-fresh "__tl_format_replay_arguments")]
        [package : comptime.Expr (comptime.expr-var name)]
        (if (!= (tuple-element-count arguments-type) 2)
          (comptime.comptime-error
            "format: malformed retained Arguments package")
          unit)
        (let
          [anchors-type : comptime.Expr (tuple-element-type arguments-type 1)]
          [anchor-reference : comptime.Expr
            (comptime.expr-call
              (comptime.expr-var "&")
              (comptime.expr-list-cons
                (comptime.type-expr anchors-type)
                (comptime.expr-list-empty)))]
          [renderer-type : comptime.Expr
            (comptime.expr-call
              (comptime.expr-var "->")
              (comptime.expr-list-cons
                `stdlib.format.Formatter
                (comptime.expr-list-cons
                  anchor-reference
                  (comptime.expr-list-cons
                    `stdlib.format.Formatter
                    (comptime.expr-list-empty)))))]
          [call : comptime.Expr
            `(let
              [renderer : ,renderer-type (tuple-ref ,package 0)]
              [sink (stdlib.format.formatter-borrow ,formatter)]
              [updated
                (renderer
                  (stdlib.format.Formatter
                    sink.write-raw
                    sink.context
                    sink.status)
                  (& (tuple-ref ,package 1)))]
              (stdlib.format.formatter-resume! sink updated))]
          (if (= borrowed 1)
            (comptime.expr-let-scope name arguments call)
            (comptime.expr-shared-let-scope name arguments call))))]
    [_
      (comptime.comptime-error
        "format: internal Arguments borrow marker is malformed")]))

;: Resolve an Arguments package shape and replay it into an existing formatter.
(defmacro (format-arguments-render-at!
  [arguments : comptime.Expr]
  [stream-formatter : comptime.Expr]) : i64
  (match (type-kind (comptime.expr-type arguments))
    ["ref"
      `(stdlib.format.format-arguments-render-at-resolved!
        ,(comptime.reference-element-type (comptime.expr-type arguments))
        1
        ,arguments
        ,stream-formatter)]
    ["mut-ref"
      `(stdlib.format.format-arguments-render-at-resolved!
        ,(comptime.reference-element-type (comptime.expr-type arguments))
        1
        ,arguments
        ,stream-formatter)]
    [_
      `(stdlib.format.format-arguments-render-at-resolved!
        ,(comptime.expr-type arguments)
        0
        ,arguments
        ,stream-formatter)]))

;: Materialize retained Arguments into one fresh active-arena String.
(defmacro (format-arguments-materialize [arguments : comptime.Expr]) : String
  (let
    [name : String (comptime.syntax-name-fresh "__tl_format_arguments_value")]
    [value : comptime.Expr (comptime.expr-var name)]
    [body : comptime.Expr
      `(let
        [__tl_format_arguments_sink
          (stdlib.format.ArgumentsStringSink (__tl_make-array u8 64) 0)]
        [__tl_format_arguments_sink_cell (array __tl_format_arguments_sink)]
        [__tl_format_arguments_sink_address : i64
          (unsafe
            (cast
              (ptr->int
                (ptr-cast
                  (__tl_array-data __tl_format_arguments_sink_cell)
                  : (Ptr u8)))
              : i64))]
        [__tl_format_arguments_sink_token : i64
          (unsafe
            (stdlib.format_writer_core.format-writer-register
              __tl_format_arguments_sink_address
              (stdlib.format_writer_core.format-writer-key
                stdlib.format.ArgumentsStringSink)))]
        [__tl_format_arguments_formatter
          (stdlib.format.formatter-writer
            __tl_format_arguments_sink_token
            stdlib.format.arguments-string-write-capability)]
        [__tl_format_arguments_sink_ref (&mut __tl_format_arguments_formatter)]
        [__tl_format_arguments_status : i64
          (stdlib.format.format-arguments-render-at!
            ,value
            __tl_format_arguments_sink_ref)]
        [__tl_format_arguments_unregistered : unit
          (unsafe
            (stdlib.format_writer_core.format-writer-unregister
              __tl_format_arguments_sink_token))]
        [__tl_format_arguments_finished
          (array-ref __tl_format_arguments_sink_cell 0)]
        (if (!= __tl_format_arguments_status 0)
          (stdlib.format.format-runtime-abort-string
            "format: internal Arguments String sink failed")
          (if (= __tl_format_arguments_finished.len 0)
            ""
            (unsafe
              (string-from-bytes
                (ptr-cast
                  (__tl_array-data __tl_format_arguments_finished.slots)
                  : (Ptr u8))
                __tl_format_arguments_finished.len)))))]
    (comptime.expr-shared-let-scope name arguments body)))

;: Choose the direct writer for a literal with no fields or escapes.
(defmacro (format-select-plain-template
  [template : comptime.Expr]
  [plain : comptime.Expr]
  [fallback : comptime.Expr]) : comptime.Expr
  (let
    [text : String (comptime.expr-string-value template)]
    [length : i64 (string.string-length text)]
    [index : i64 0]
    [plain? : bool true]
    (while (if plain?
      (< index length)
      false)
      (let
        [byte : i64 (cast (string.string-ref text index) : i64)]
        (set!
          plain?
          (if (= byte 123)
            false
            (!= byte 125)))
        (set! index (+ index 1))))
    (if plain?
      plain
      fallback)))

;: Stream retained Arguments or a literal template through a Formatter.
;: A synchronous sink can supply a borrowed piece writer for the prefix of a
;: literal plan. After a hook or Arguments renderer receives the Formatter,
;: later pieces use its live callback and context. Zero selects the owned path.
(defmacro (format-write-callback-dispatch
  [template : comptime.Expr]
  [argument-carrier : comptime.Expr]
  [context : comptime.Expr]
  [write-raw : comptime.Expr]
  [newline : comptime.Expr]) : FormatResult
  `(stdlib.format.format-dispatch-with-piece-writer
    ,template
    ,argument-carrier
    ,context
    ,write-raw
    ,newline
    0))

;: Dispatch like `format-write-callback-dispatch` with an explicit borrowed piece
;: writer for the literal prefix. Zero selects the owned path.
(defmacro (format-dispatch-with-piece-writer
  [template : comptime.Expr]
  [argument-carrier : comptime.Expr]
  [context : comptime.Expr]
  [write-raw : comptime.Expr]
  [newline : comptime.Expr]
  [write-piece : comptime.Expr]) : FormatResult
  (match argument-carrier
    [(comptime.Expr.Call _ values)
      (let
        [template-type : comptime.Expr (comptime.expr-type template)]
        [retained? : bool
          (if (= (comptime.expr-list-length values) 0)
            (if (string.eq (type-kind template-type) "tuple")
              (if (= (tuple-element-count template-type) 2)
                (if (string.eq
                  (type-kind (tuple-element-type template-type 0))
                  "function")
                  (string.eq
                    (type-kind (tuple-element-type template-type 1))
                    "tuple")
                  false)
                false)
              false)
            false)]
        (if retained?
          (let
            [name : String
              (comptime.syntax-name-fresh "__tl_format_stream_arguments")]
            [arguments : comptime.Expr (comptime.expr-var name)]
            [body : comptime.Expr
              `(let
                [__tl_format_stream_formatter
                  (stdlib.format.formatter-writer ,context ,write-raw)]
                [__tl_format_stream_status : i64
                  (stdlib.format.format-arguments-render-at!
                    ,arguments
                    (&mut __tl_format_stream_formatter))]
                (when
                  (and (!= ,newline 0) (= __tl_format_stream_status 0))
                  (stdlib.format.formatter-write-string!
                    (&mut __tl_format_stream_formatter)
                    "\n"))
                (stdlib.format.formatter-result
                  (& __tl_format_stream_formatter)))]
            (comptime.expr-shared-let-scope name template body))
          (match write-piece
            [(comptime.Expr.Int _)
              `(stdlib.format.format-write-literal-callback
                ,template
                ,argument-carrier
                ,context
                ,write-raw
                ,newline)]
            [_
              `(stdlib.format.format-write-literal-pieces
                ,template
                ,argument-carrier
                ,context
                ,write-raw
                ,write-piece
                ,newline)])))]
    [_
      (comptime.comptime-error
        "format: internal writer argument carrier is malformed")]))

;: Retain one literal plan and shared borrows of its values without building
;: the final String. The concrete structural package type is inferred.
(defmacro (args [template : comptime.Expr] [values : comptime.Expr ...]) : comptime.Expr
  `(stdlib.format.format-parse
    ,template
    (__tl_format_arguments ,@values)
    __tl_format_retained_sink))

;: Format a literal template and values into one freshly allocated String.
(defmacro (format [template : comptime.Expr] [values : comptime.Expr ...]) : String
  (if (= (comptime.expr-list-length values) 0)
    (let
      [template-type : comptime.Expr (comptime.expr-type template)]
      [retained? : bool
        (if (string.eq (type-kind template-type) "tuple")
          (if (= (tuple-element-count template-type) 2)
            (if (string.eq
              (type-kind (tuple-element-type template-type 0))
              "function")
              (string.eq
                (type-kind (tuple-element-type template-type 1))
                "tuple")
              false)
            false)
          false)]
      (if retained?
        `(stdlib.format.format-arguments-materialize ,template)
        `(stdlib.format.format-parse
          ,template
          (__tl_format_arguments)
          __tl_format_string_sink)))
    `(stdlib.format.format-parse
      ,template
      (__tl_format_arguments ,@values)
      __tl_format_string_sink)))

;: Stream a literal plan immediately while its generated shared borrows live.
;:
;: The fused path keeps nominal captures inside the plan's binding scopes and
;: preserves caller ownership.
(defmacro (format-write-literal-callback
  [template : comptime.Expr]
  [argument-carrier : comptime.Expr]
  [context : comptime.Expr]
  [write-raw : comptime.Expr]
  [newline : comptime.Expr]) : FormatResult
  `(let
    [__tl_format_stream_formatter
      (stdlib.format.formatter-writer ,context ,write-raw)]
    [__tl_format_stream_sink (&mut __tl_format_stream_formatter)]
    [__tl_format_stream_status : i64
      (stdlib.format.format-parse
        ,template
        ,argument-carrier
        __tl_format_stream_sink)]
    (when
      (and (!= ,newline 0) (= __tl_format_stream_status 0))
      (stdlib.format.formatter-write-string! __tl_format_stream_sink "\n"))
    (stdlib.format.formatter-result __tl_format_stream_sink)))

;: Stream with the selected writer for the borrowed prefix.
;:
;: `write-piece` is evaluated once, before the Formatter, and every piece
;: calls that one value.
(defmacro (format-write-literal-pieces
  [template : comptime.Expr]
  [argument-carrier : comptime.Expr]
  [context : comptime.Expr]
  [write-raw : comptime.Expr]
  [write-piece : comptime.Expr]
  [newline : comptime.Expr]) : FormatResult
  (let
    [arguments : comptime.ExprList (comptime.expr-call-args argument-carrier)]
    `(let
      [__tl_format_stream_write_piece ,write-piece]
      [__tl_format_stream_formatter
        (stdlib.format.formatter-writer ,context ,write-raw)]
      [__tl_format_stream_sink (&mut __tl_format_stream_formatter)]
      [__tl_format_stream_status : i64
        (stdlib.format.format-parse
          ,template
          (__tl_format_writer_pair ,@arguments)
          (__tl_format_writer_pair
            __tl_format_stream_sink
            __tl_format_stream_write_piece))]
      (when
        (and (!= ,newline 0) (= __tl_format_stream_status 0))
        (stdlib.format.formatter-write-string! __tl_format_stream_sink "\n"))
      (stdlib.format.formatter-result __tl_format_stream_sink))))

;: Resolve one concrete writer's canonical raw Formatter adapter.
(defmacro (format-write-expand
  [writer : comptime.Expr]
  [template : comptime.Expr]
  [argument-carrier : comptime.Expr]
  [newline : comptime.Expr]) : FormatResult
  (let
    [writer-type : comptime.Expr (comptime.expr-type writer)]
    [writer-kind : String (type-kind writer-type)]
    [nominal? : bool
      (match writer-kind
        ["struct" true]
        ["enum" true]
        ["region" true]
        [_ false])]
    (if nominal?
      (let
        [owner : String (type-nominal-module writer-type)]
        [nominal-name : String (type-nominal-name writer-type)]
        [plain-name : String "format-write-raw"]
        [qualified-name : String
          (comptime.string-append "format-write-raw-" nominal-name)]
        [plain-present? : bool (comptime.module-value? owner plain-name)]
        [qualified-present? : bool
          (comptime.module-value? owner qualified-name)]
        [expected-signature : comptime.Expr
          (comptime.module-value-type
            "stdlib.format"
            "formatter-unreachable-write-raw")]
        [plain-matches? : bool
          (if plain-present?
            (string.eq
              (type-key (comptime.module-value-type owner plain-name))
              (type-key expected-signature))
            false)]
        [qualified-matches? : bool
          (if qualified-present?
            (string.eq
              (type-key (comptime.module-value-type owner qualified-name))
              (type-key expected-signature))
            false)]
        [dispatch : i64
          (+
            (if plain-matches?
              1
              0)
            (if qualified-matches?
              2
              0))]
        [present? : bool
          (if plain-present?
            true
            qualified-present?)]
        [cell-name : String
          (if (= dispatch 2)
            (comptime.string-append "format-writer-cell-" nominal-name)
            "format-writer-cell")]
        [register-name : String
          (if (= dispatch 2)
            (comptime.string-append "format-writer-register-" nominal-name)
            "format-writer-register")]
        [register-present? : bool (comptime.module-value? owner register-name)]
        [capability-name : String
          (if (= dispatch 2)
            (comptime.string-append "format-write-capability-" nominal-name)
            "format-write-capability")]
        [capability-present? : bool
          (comptime.module-value? owner capability-name)]
        [capability-matches? : bool
          (if capability-present?
            (string.eq
              (type-key (comptime.module-value-type owner capability-name))
              (type-key expected-signature))
            false)]
        [writer-key : String
          (comptime.string-append
            (comptime.string-append owner "/")
            nominal-name)]
        [writer-key-expr : comptime.Expr (comptime.expr-string writer-key)]
        [hook : comptime.Expr
          (match dispatch
            [1 (comptime.module-value-expr owner plain-name)]
            [2 (comptime.module-value-expr owner qualified-name)]
            [3
              (comptime.comptime-error
                (comptime.string-append
                  "format: ambiguous writer adapters in canonical module "
                  owner))]
            [_
              (if present?
                (comptime.comptime-error
                  (comptime.string-append
                    "format: writer adapter has wrong signature in canonical module "
                    owner))
                (comptime.comptime-error
                  (comptime.string-append
                    "format: unsupported writer type from canonical module "
                    owner)))])]
        (if register-present?
          (let
            [register-hook : comptime.Expr
              (comptime.module-value-expr owner register-name)]
            ;; An unsafe register hook borrows the writer and returns the
            ;; formatter registry token it registered for this call; the
            ;; token is unregistered before returning. The writer is borrowed
            ;; in safe code so only the hook runs unsafe.
            `(let
              [__tl_format_writer_borrow (& ,writer)]
              [__tl_format_writer_registered : i64
                (unsafe
                  (,register-hook __tl_format_writer_borrow))]
              [__tl_format_writer_result
                (stdlib.format.format-write-callback-dispatch
                  ,template
                  ,argument-carrier
                  __tl_format_writer_registered
                  ,hook
                  ,newline)]
              [__tl_format_writer_unregistered : unit
                (unsafe
                  (stdlib.format_writer_core.format-writer-unregister
                    __tl_format_writer_registered))]
              __tl_format_writer_result))
          (let
            [cell-present? : bool (comptime.module-value? owner cell-name)]
            [cell-hook : comptime.Expr
              (if cell-present?
                (comptime.module-value-expr owner cell-name)
                (comptime.comptime-error
                  (comptime.string-append
                    "format: writer cell adapter is missing from canonical module "
                    owner)))]
            [capability-hook : comptime.Expr
              (if capability-matches?
                (comptime.module-value-expr owner capability-name)
                (if capability-present?
                  (comptime.comptime-error
                    (comptime.string-append
                      "format: writer capability adapter has wrong signature in canonical module "
                      owner))
                  (comptime.comptime-error
                    (comptime.string-append
                      "format: writer capability adapter is missing from canonical module "
                      owner))))]
            `(let
              [__tl_format_writer_cell (,cell-hook ,writer)]
              [__tl_format_writer_address : i64
                (unsafe
                  (cast
                    (ptr->int
                      (ptr-cast
                        (__tl_array-data __tl_format_writer_cell)
                        : (Ptr u8)))
                    : i64))]
              [__tl_format_writer_token : i64
                (unsafe
                  (stdlib.format_writer_core.format-writer-register
                    __tl_format_writer_address
                    ,writer-key-expr))]
              [__tl_format_writer_result
                (stdlib.format.format-write-callback-dispatch
                  ,template
                  ,argument-carrier
                  __tl_format_writer_token
                  ,capability-hook
                  ,newline)]
              [__tl_format_writer_unregistered : unit
                (unsafe
                  (stdlib.format_writer_core.format-writer-unregister
                    __tl_format_writer_token))]
              (set! ,writer (array-ref __tl_format_writer_cell 0))
              __tl_format_writer_result))))
      (comptime.comptime-error
        "format: write destination must be a nominal mutable writer"))))

;: Stream a literal template directly into a mutable writer.
(defmacro (write!
  [writer : comptime.Expr]
  [template : comptime.Expr]
  [values : comptime.Expr ...]) : FormatResult
  `(stdlib.format.format-write-expand
    ,writer
    ,template
    (__tl_format_arguments ,@values)
    0))

;: Stream formatted bytes into a mutable writer and append exactly one newline.
;:
;: The operands after the writer are an optional literal template followed by
;: its values. `(writeln! writer)` writes exactly one LF byte through the same
;: writer adapter and returns its `FormatResult`.
(defmacro (writeln! [writer : comptime.Expr] [operands : comptime.Expr ...]) : FormatResult
  (let
    [empty? : bool (= (comptime.expr-list-length operands) 0)]
    [template : comptime.Expr
      (if empty?
        `""
        (comptime.expr-list-nth operands 0))]
    [index : i64 (comptime.expr-list-length operands)]
    [values : comptime.ExprList (comptime.expr-list-empty)]
    ;; The values are every operand after the template, in source order.
    (while (> index 1)
      (set! index (- index 1))
      (set!
        values
        (comptime.expr-list-cons (comptime.expr-list-nth operands index) values)))
    `(stdlib.format.format-write-expand
      ,writer
      ,template
      (__tl_format_arguments ,@values)
      1)))

;: Count decimal digits in an unsigned 64-bit value.
(define (format-u64-digit-count [value : u64]) : i64
  (let
    [cursor : u64 value]
    [digits : i64 1]
    (while (>= cursor (cast 10 : u64))
      (set! cursor (/ cursor (cast 10 : u64)))
      (set! digits (+ digits 1)))
    digits))

;: Render the complete unsigned 64-bit range as decimal Display text.
(define (format-u64-core [value : u64]) : String
  (let
    [digits : i64 (format-u64-digit-count value)]
    [dst : (MutPtr u8) (string.string-runtime-alloc digits)]
    [cursor : u64 value]
    [index : i64 (- digits 1)]
    (while (>= index 0)
      (let
        [next : u64 (/ cursor (cast 10 : u64))]
        [digit : u64 (- cursor (* next (cast 10 : u64)))]
        (unsafe
          (ptr-write!
            (ptr-offset dst index)
            (cast (+ digit (cast 48 : u64)) : u8)))
        (set! cursor next)
        (set! index (- index 1))))
    (unsafe
      (string-from-bytes (ptr-cast dst : (Ptr u8)) digits))))

;: Count the minimal digits needed for one power-of-two radix value.
;:
;: `shift` is one for binary, three for octal, or four for hexadecimal. Zero
;: retains one digit; every other value loses one base digit per shift.
(define (format-u64-radix-digit-count [value : u64] [shift : i64]) : i64
  (let
    [cursor : u64 value]
    [digits : i64 1]
    (set! cursor (shr cursor shift))
    (while (!= cursor (cast 0 : u64))
      (set! cursor (shr cursor shift))
      (set! digits (+ digits 1)))
    digits))

;: Render one unsigned bit pattern in binary, octal, or hexadecimal.
;:
;: Signed callers cast through their same-width unsigned twin before widening,
;: so this one converter preserves the selected integer type's exact 8/16/32/
;: 64-bit two's-complement width. The renderer allocates one exact-size String;
;: prefix/sign/width composition remains in `format-apply-options`.
(define (format-u64-radix-core
  [value : u64]
  [shift : i64]
  [uppercase? : bool]
  [alternate? : bool]) : String
  (let
    [digits : i64 (format-u64-radix-digit-count value shift)]
    [prefix-len : i64
      (if alternate?
        2
        0)]
    [output-len : i64 (+ prefix-len digits)]
    [dst : (MutPtr u8) (string.string-runtime-alloc output-len)]
    [remaining : u64 value]
    [mask : u64 (- (shl (cast 1 : u64) shift) (cast 1 : u64))]
    [index : i64 (- output-len 1)]
    (if alternate?
      (unsafe
        (ptr-write! dst (cast 48 : u8))
        (ptr-write!
          (ptr-offset dst 1)
          (cast
            (match shift
              [1 98]
              [3 111]
              [_ 120])
            : u8)))
      unit)
    (while (>= index prefix-len)
      (let
        [digit : u64 (bit-and remaining mask)]
        [code : u64
          (if (< digit (cast 10 : u64))
            (+ digit (cast 48 : u64))
            (+
              (- digit (cast 10 : u64))
              (cast
                (if uppercase?
                  65
                  97)
                : u64)))]
        (unsafe
          (ptr-write! (ptr-offset dst index) (cast code : u8)))
        (set! remaining (shr remaining shift))
        (set! index (- index 1))))
    (unsafe
      (string-from-bytes (ptr-cast dst : (Ptr u8)) output-len))))

;: Render normalized decimal digits with Rust exponent layout.
;:
;: `digits` is an exact or already-shortest positive decimal coefficient and
;: `decimal-exponent` is the exponent of its leading digit. A present
;: precision selects digits after the point. Exact coefficients are rounded
;: half to even; omitted precision drops insignificant trailing zeroes.
;: Positive exponents have no sign or leading zeroes. This formatter-private
;: normalization seam is also reusable by Debug's general-float policy.
(define (format-exponent-layout
  [neg : bool]
  [digits : (& digits str)]
  [decimal-exponent : i64]
  [precision-present : bool]
  [precision : i64]
  [uppercase : bool]) : String
  (let
    [source-len : i64 (string.string-length digits)]
    [significant-len : i64 source-len]
    (if precision-present
      unit
      (while (if (> significant-len 1)
        (= (cast (string.string-ref digits (- significant-len 1)) : i64) 48)
        false)
        (set! significant-len (- significant-len 1))))
    (when
      (and precision-present (= precision 9223372036854775807))
      (format-runtime-abort-string "format: exponent output length overflow"))
    (let
      [output-significant-len : i64
        (if precision-present
          (+ precision 1)
          significant-len)]
      [round-up? : bool false]
      (when
        (and precision-present (> source-len output-significant-len))
        (let
          [first-discarded : i64
            (cast (string.string-ref digits output-significant-len) : i64)]
          (cond
            [(> first-discarded 53) (set! round-up? true)]
            [(= first-discarded 53)
              (let
                [scan : i64 (+ output-significant-len 1)]
                [tail-nonzero? : bool false]
                (while (and (not tail-nonzero?) (< scan source-len))
                  (when
                    (!= (cast (string.string-ref digits scan) : i64) 48)
                    (set! tail-nonzero? true))
                  (set! scan (+ scan 1)))
                (if tail-nonzero?
                  (set! round-up? true)
                  (when
                    (!=
                      (%
                        (cast
                          (string.string-ref
                            digits
                            (- output-significant-len 1))
                          : i64)
                        2)
                      0)
                    (set! round-up? true))))]
            [else unit])))
      (let
        [carry-past-leading? : bool false]
        (when
          round-up?
          (let
            [scan : i64 0]
            [all-nine? : bool true]
            (while (and all-nine? (< scan output-significant-len))
              (when
                (!= (cast (string.string-ref digits scan) : i64) 57)
                (set! all-nine? false))
              (set! scan (+ scan 1)))
            (set! carry-past-leading? all-nine?)))
        (let
          [rendered-exponent : i64
            (+
              decimal-exponent
              (if carry-past-leading?
                1
                0))]
          [negative-exponent? : bool (< rendered-exponent 0)]
          [exponent-magnitude : u64
            (cast
              (if negative-exponent?
                (- 0 rendered-exponent)
                rendered-exponent)
              : u64)]
          [exponent-digits : i64 (format-u64-digit-count exponent-magnitude)]
          [fraction-digits : i64
            (if precision-present
              precision
              (- significant-len 1))]
          [fixed-output-len : i64
            (+
              (+
                (+
                  (if neg
                    1
                    0)
                  1)
                1)
              (+
                (if negative-exponent?
                  1
                  0)
                exponent-digits))]
          [output-len : i64
            (if (> fraction-digits 0)
              (if (>
                fraction-digits
                (- 9223372036854775807 (+ fixed-output-len 1)))
                (format-runtime-abort-string
                  "format: exponent output length overflow")
                (+ fixed-output-len (+ 1 fraction-digits)))
              fixed-output-len)]
          [dst : (MutPtr u8) (string.string-runtime-alloc output-len)]
          [cursor : i64 0]
          [digit-index : i64 0]
          [digit-start : i64
            (if neg
              1
              0)]
          (when
            neg
            (begin
              (unsafe
                (ptr-write! dst (cast '-' : u8)))
              (set! cursor 1)))
          (while (< digit-index output-significant-len)
            (when
              (and (= digit-index 1) (> fraction-digits 0))
              (begin
                (unsafe
                  (ptr-write! (ptr-offset dst cursor) (cast '.' : u8)))
                (set! cursor (+ cursor 1))))
            (unsafe
              (ptr-write!
                (ptr-offset dst cursor)
                (if (< digit-index source-len)
                  (cast (string.string-ref digits digit-index) : u8)
                  (cast '0' : u8))))
            (set! cursor (+ cursor 1))
            (set! digit-index (+ digit-index 1)))
          (when
            round-up?
            (if carry-past-leading?
              (let
                [reset-index : i64 0]
                (while (< reset-index output-significant-len)
                  (let
                    [destination : i64
                      (+
                        digit-start
                        (+
                          reset-index
                          (if (and (> reset-index 0) (> fraction-digits 0))
                            1
                            0)))]
                    (unsafe
                      (ptr-write!
                        (ptr-offset dst destination)
                        (cast
                          (if (= reset-index 0)
                            '1'
                            '0')
                          : u8)))
                    (set! reset-index (+ reset-index 1)))))
              (let
                [carry? : bool true]
                [round-index : i64 (- output-significant-len 1)]
                (while (and carry? (>= round-index 0))
                  (let
                    [destination : i64
                      (+
                        digit-start
                        (+
                          round-index
                          (if (and (> round-index 0) (> fraction-digits 0))
                            1
                            0)))]
                    [digit : u8
                      (unsafe
                        (ptr-read
                          (ptr-offset (ptr-cast dst : (Ptr u8)) destination)))]
                    (if (< (cast digit : i64) 57)
                      (begin
                        (unsafe
                          (ptr-write!
                            (ptr-offset dst destination)
                            (cast (+ (cast digit : i64) 1) : u8)))
                        (set! carry? false))
                      (begin
                        (unsafe
                          (ptr-write!
                            (ptr-offset dst destination)
                            (cast '0' : u8)))
                        (set! round-index (- round-index 1)))))))))
          (unsafe
            (ptr-write!
              (ptr-offset dst cursor)
              (cast
                (if uppercase
                  'E'
                  'e')
                : u8)))
          (set! cursor (+ cursor 1))
          (when
            negative-exponent?
            (begin
              (unsafe
                (ptr-write! (ptr-offset dst cursor) (cast '-' : u8)))
              (set! cursor (+ cursor 1))))
          (let
            [remaining : u64 exponent-magnitude]
            [write-index : i64 (- output-len 1)]
            (while (>= write-index cursor)
              (let
                [next : u64 (/ remaining (cast 10 : u64))]
                [digit : u64 (- remaining (* next (cast 10 : u64)))]
                (unsafe
                  (ptr-write!
                    (ptr-offset dst write-index)
                    (cast (+ digit (cast 48 : u64)) : u8)))
                (set! remaining next)
                (set! write-index (- write-index 1)))))
          (unsafe
            (string-from-bytes (ptr-cast dst : (Ptr u8)) output-len)))))))

;: Render one signed integer through the shared exponent layout.
(define (format-i64-exponent-core
  [value : i64]
  [precision-present : bool]
  [precision : i64]
  [uppercase : bool]) : String
  (let
    [neg : bool (< value 0)]
    [magnitude : u64
      (if neg
        (+ (cast (- 0 (+ value 1)) : u64) (cast 1 : u64))
        (cast value : u64))]
    [decimal : String (format-u64-core magnitude)]
    [decimal-len : i64 (string.string-length (& decimal))]
    (format-exponent-layout
      neg
      (& decimal)
      (- decimal-len 1)
      precision-present
      precision
      uppercase)))

;: Render one unsigned integer through the shared exponent layout.
(define (format-u64-exponent-core
  [value : u64]
  [precision-present : bool]
  [precision : i64]
  [uppercase : bool]) : String
  (let
    [decimal : String (format-u64-core value)]
    [decimal-len : i64 (string.string-length (& decimal))]
    (format-exponent-layout
      false
      (& decimal)
      (- decimal-len 1)
      precision-present
      precision
      uppercase)))

;: Render one raw-pointer address as minimal lowercase hexadecimal text.
;:
;: The formatter macro performs the unsafe pointer-to-integer conversion at
;: the caller's expansion site. This runtime helper receives only that integer
;: representation, never dereferences or otherwise uses pointer provenance,
;: and reuses the shared lowercase hexadecimal converter.
(define (format-pointer-core [address : u64]) : String
  (format-u64-radix-core address 4 false true))

;: Fixed-capacity base-2^32 bignum backing the pure-TL float formatter.
(defstruct BigNum
  (limbs (__tl_dyn-array u64))
  (len i64))

;: Limb capacity of formatter bignum scratch buffers.
(define ftoa-cap : i64
  40)

;: Limb capacity for exact fixed-precision f64 decimal coefficients.
;:
;: The largest coefficient is a 53-bit significand multiplied by `5^1074`,
;: which needs fewer than 81 base-2^32 limbs. Shortest Display keeps the
;: smaller `ftoa-cap` buffers so omitted precision does not regress.
(define ftoa-fixed-cap : i64
  84)

;: Decimal scratch bytes covering every value representable by 84 limbs.
(define ftoa-fixed-decimal-cap : i64
  820)

;: Low 32-bit mask isolating a base-2^32 limb.
(define ftoa-mask32 : u64
  0xffffffff)

;: A zero-valued formatter BigNum with caller-selected scratch capacity.
(define (bn-zero-cap [capacity : i64]) : BigNum
  (BigNum (__tl_make-array u64 capacity) 0))

;: A zero-valued shortest-formatter BigNum.
(define (bn-zero) : BigNum
  (bn-zero-cap stdlib.format.ftoa-cap))

;: BigNum holding the u64 value x with caller-selected scratch capacity.
(define (bn-from-u64-cap [x : u64] [capacity : i64]) : BigNum
  (let
    [r : BigNum (bn-zero-cap capacity)]
    [lo : u64 (bit-and x stdlib.format.ftoa-mask32)]
    [hi : u64 (shr x 32)]
    (set! (array-ref r.limbs 0) lo)
    (set! (array-ref r.limbs 1) hi)
    (if (> hi (cast 0 : u64))
      (BigNum r.limbs 2)
      (if (> lo (cast 0 : u64))
        (BigNum r.limbs 1)
        (BigNum r.limbs 0)))))

;: BigNum holding the u64 value x for shortest formatting.
(define (bn-from-u64 [x : u64]) : BigNum
  (bn-from-u64-cap x stdlib.format.ftoa-cap))

;: Compare BigNums a and b; -1 if a<b, 0 if equal, 1 if a>b.
(define (bn-cmp [a : (& a BigNum)] [b : (& b BigNum)]) : i64
  (let
    [la : i64 a.len]
    [lb : i64 b.len]
    (if (> la lb)
      1
      (if (< la lb)
        -1
        (let
          [i : i64 (- la 1)]
          [res : i64 0]
          [done : bool false]
          (while (and (not done) (>= i 0))
            (let
              [av : u64 (array-ref a.limbs i)]
              [bv : u64 (array-ref b.limbs i)]
              (if (> av bv)
                (begin
                  (set! res 1)
                  (set! done true))
                (when (< av bv) (set! res -1) (set! done true)))
              (set! i (- i 1))))
          res)))))

;: Limb count of arr with high zero limbs trimmed, starting from hint.
(define (bn-norm-len [arr : (& arr (__tl_dyn-array u64))] [hint : i64]) : i64
  (let
    [i : i64 hint]
    (while (and (> i 0) (= (array-ref arr (- i 1)) (cast 0 : u64)))
      (set! i (- i 1)))
    i))

;: Sum of BigNums a and b.
(define (bn-add [a : (& a BigNum)] [b : (& b BigNum)]) : BigNum
  (let
    [a-cap : i64 (array-length a.limbs)]
    [b-cap : i64 (array-length b.limbs)]
    [capacity : i64
      (if (> a-cap b-cap)
        a-cap
        b-cap)]
    [r : (__tl_dyn-array u64) (__tl_make-array u64 capacity)]
    [la : i64 a.len]
    [lb : i64 b.len]
    [n : i64
      (if (> la lb)
        la
        lb)]
    [carry : u64 (cast 0 : u64)]
    [i : i64 0]
    (while (< i n)
      (let
        [av : u64
          (if (< i la)
            (array-ref a.limbs i)
            (cast 0 : u64))]
        [bv : u64
          (if (< i lb)
            (array-ref b.limbs i)
            (cast 0 : u64))]
        [s : u64 (+ (+ av bv) carry)]
        (set! (array-ref r i) (bit-and s stdlib.format.ftoa-mask32))
        (set! carry (shr s 32))
        (set! i (+ i 1))))
    (when
      (> carry (cast 0 : u64))
      (set! (array-ref r i) carry)
      (set! n (+ n 1)))
    (let
      [norm : i64 (bn-norm-len (& r) n)]
      (BigNum r norm))))

;: Product of BigNum a and a value m that fits in 32 bits.
(define (bn-mul-u32 [a : (& a BigNum)] [m : u64]) : BigNum
  (let
    [r : (__tl_dyn-array u64) (__tl_make-array u64 (array-length a.limbs))]
    [la : i64 a.len]
    [carry : u64 (cast 0 : u64)]
    [i : i64 0]
    (while (< i la)
      (let
        [p : u64 (+ (* (array-ref a.limbs i) m) carry)]
        (set! (array-ref r i) (bit-and p stdlib.format.ftoa-mask32))
        (set! carry (shr p 32))
        (set! i (+ i 1))))
    (while (> carry (cast 0 : u64))
      (set! (array-ref r i) (bit-and carry stdlib.format.ftoa-mask32))
      (set! carry (shr carry 32))
      (set! i (+ i 1)))
    (let
      [norm : i64 (bn-norm-len (& r) i)]
      (BigNum r norm))))

;: Compare a with b multiplied by a 32-bit value without borrowing a temporary.
(define (bn-cmp-mul-u32 [a : (& a BigNum)] [b : (& b BigNum)] [m : u64]) : i64
  (let
    [product : BigNum (bn-mul-u32 b m)]
    (bn-cmp a (& product))))

;: BigNum a shifted left by n bits.
(define (bn-shl-bits [a : BigNum] [n : i64]) : BigNum
  (if (= a.len 0)
    a
    (let
      [limb-shift : i64 (/ n 32)]
      [bit-shift : i64 (% n 32)]
      [r : (__tl_dyn-array u64) (__tl_make-array u64 (array-length a.limbs))]
      [la : i64 a.len]
      [carry : u64 (cast 0 : u64)]
      [i : i64 0]
      (if (= bit-shift 0)
        (while (< i la)
          (set! (array-ref r (+ i limb-shift)) (array-ref a.limbs i))
          (set! i (+ i 1)))
        (while (< i la)
          (let
            [v : u64 (array-ref a.limbs i)]
            [shifted : u64
              (bit-or
                (bit-and (shl v bit-shift) stdlib.format.ftoa-mask32)
                carry)]
            (set! (array-ref r (+ i limb-shift)) shifted)
            (set! carry (shr v (- 32 bit-shift)))
            (set! i (+ i 1)))))
      (when
        (and (not (= bit-shift 0)) (> carry (cast 0 : u64)))
        (set! (array-ref r (+ la limb-shift)) carry))
      (let
        [norm : i64 (bn-norm-len (& r) (+ la (+ limb-shift 1)))]
        (BigNum r norm)))))

;: BigNum a multiplied by ten raised to p.
(define (bn-mul-pow10 [a : BigNum] [p : i64]) : BigNum
  (let
    [r : BigNum a]
    [remaining : i64 p]
    (while (>= remaining 9)
      (set! r (bn-mul-u32 (& r) (cast 1000000000 : u64)))
      (set! remaining (- remaining 9)))
    (while (> remaining 0)
      (set! r (bn-mul-u32 (& r) (cast 10 : u64)))
      (set! remaining (- remaining 1)))
    r))

;: BigNum a multiplied by five raised to p.
(define (bn-mul-pow5 [a : BigNum] [p : i64]) : BigNum
  (let
    [r : BigNum a]
    [remaining : i64 p]
    (while (>= remaining 13)
      (set! r (bn-mul-u32 r (cast 1220703125 : u64)))
      (set! remaining (- remaining 13)))
    (while (> remaining 0)
      (set! r (bn-mul-u32 r (cast 5 : u64)))
      (set! remaining (- remaining 1)))
    r))

;: Difference of BigNums a and b, assuming a >= b.
(define (bn-sub [a : (& a BigNum)] [b : (& b BigNum)]) : BigNum
  (let
    [r : (__tl_dyn-array u64) (__tl_make-array u64 (array-length a.limbs))]
    [borrow : u64 (cast 0 : u64)]
    [i : i64 0]
    (while (< i a.len)
      (let
        [av : u64 (array-ref a.limbs i)]
        [bv : u64
          (if (< i b.len)
            (array-ref b.limbs i)
            (cast 0 : u64))]
        [subtrahend : u64 (+ bv borrow)]
        ;; Unsigned subtraction wraps, and masking its low limb is exactly
        ;; subtraction modulo 2^32. This avoids carrying a hoistable 2^32
        ;; literal across the allocation calls above: the O2 backend may
        ;; place such a rematerializable literal in a caller-saved register.
        (set!
          (array-ref r i)
          (bit-and (- av subtrahend) stdlib.format.ftoa-mask32))
        (if (>= av subtrahend)
          (set! borrow (cast 0 : u64))
          (set! borrow (cast 1 : u64)))
        (set! i (+ i 1))))
    (let
      [norm : i64 (bn-norm-len (& r) a.len)]
      (BigNum r norm))))

;: BigNum a shifted right by n bits.
(define (bn-shr-bits [a : (& a BigNum)] [n : i64]) : BigNum
  (if (or (= a.len 0) (<= n 0))
    (BigNum (clone.deep a.limbs) a.len)
    (let
      [limb-shift : i64 (/ n 32)]
      [bit-shift : i64 (% n 32)]
      [capacity : i64 (array-length a.limbs)]
      [r : (__tl_dyn-array u64) (__tl_make-array u64 capacity)]
      [out-len : i64
        (if (>= limb-shift a.len)
          0
          (- a.len limb-shift))]
      [i : i64 0]
      (while (< i out-len)
        (let
          [source-index : i64 (+ i limb-shift)]
          [low : u64 (shr (array-ref a.limbs source-index) bit-shift)]
          [high : u64
            (if (if (= bit-shift 0)
              false
              (< (+ source-index 1) a.len))
              (bit-and
                (shl (array-ref a.limbs (+ source-index 1)) (- 32 bit-shift))
                stdlib.format.ftoa-mask32)
              (cast 0 : u64))]
          (set!
            (array-ref r i)
            (bit-and (bit-or low high) stdlib.format.ftoa-mask32))
          (set! i (+ i 1))))
      (let
        [norm : i64 (bn-norm-len (& r) out-len)]
        (BigNum r norm)))))

;: Whether one zero-based bit is set in a BigNum.
(define (bn-bit-set? [a : (& a BigNum)] [index : i64]) : bool
  (if (< index 0)
    false
    (let
      [limb-index : i64 (/ index 32)]
      [bit-index : i64 (% index 32)]
      (if (>= limb-index a.len)
        false
        (!=
          (bit-and
            (shr (array-ref a.limbs limb-index) bit-index)
            (cast 1 : u64))
          (cast 0 : u64))))))

;: Whether any of the lowest `count` bits are nonzero.
(define (bn-low-bits-nonzero? [a : (& a BigNum)] [count : i64]) : bool
  (if (<= count 0)
    false
    (let
      [full-limbs : i64 (/ count 32)]
      [partial-bits : i64 (% count 32)]
      [i : i64 0]
      [found : bool false]
      (while (and (not found) (< i full-limbs) (< i a.len))
        (when (!= (array-ref a.limbs i) (cast 0 : u64)) (set! found true))
        (set! i (+ i 1)))
      (if (if found
        false
        (if (= partial-bits 0)
          false
          (< full-limbs a.len)))
        (let
          [mask : u64 (- (shl (cast 1 : u64) partial-bits) (cast 1 : u64))]
          (!= (bit-and (array-ref a.limbs full-limbs) mask) (cast 0 : u64)))
        found))))

;: Divide by 2^shift and round an exact midpoint to an even quotient.
(define (bn-round-shr-even [a : BigNum] [shift : i64]) : BigNum
  (if (<= shift 0)
    a
    (let
      [quotient : BigNum (bn-shr-bits (& a) shift)]
      [half? : bool (bn-bit-set? (& a) (- shift 1))]
      [lower? : bool (bn-low-bits-nonzero? (& a) (- shift 1))]
      [odd? : bool
        (if (= quotient.len 0)
          false
          (!=
            (bit-and (array-ref quotient.limbs 0) (cast 1 : u64))
            (cast 0 : u64)))]
      (if (and half? (or lower? odd?))
        (let
          [one : BigNum (bn-from-u64-cap (cast 1 : u64) (array-length a.limbs))]
          (bn-add quotient one))
        quotient))))

;: One base-2^32 long-division step by a u32-sized divisor.
(defstruct BigDivU32Step
  (quotient BigNum)
  (remainder u64))

;: Divide a BigNum by one nonzero value that fits in 32 bits.
(define (bn-div-u32 [a : (& a BigNum)] [divisor : u64]) : BigDivU32Step
  (let
    [r : (__tl_dyn-array u64) (__tl_make-array u64 (array-length a.limbs))]
    [remainder : u64 (cast 0 : u64)]
    [i : i64 (- a.len 1)]
    (while (>= i 0)
      (let
        [current : u64 (bit-or (shl remainder 32) (array-ref a.limbs i))]
        [digit : u64 (/ current divisor)]
        (set! (array-ref r i) digit)
        (set! remainder (- current (* digit divisor)))
        (set! i (- i 1))))
    (let
      [norm : i64 (bn-norm-len (& r) a.len)]
      (BigDivU32Step (BigNum r norm) remainder))))

;: One base-10 long-division digit and its exact remainder.
(defstruct BigDigitStep
  (digit i64)
  (remainder BigNum))

;: Divide num by den when the quotient is one decimal digit.
(define (bn-div-digit [num : (& num BigNum)] [den : (& den BigNum)]) : BigDigitStep
  (let
    [digit : i64 0]
    (while (>= (bn-cmp-mul-u32 num den (cast (+ digit 1) : u64)) 0)
      (set! digit (+ digit 1)))
    (let
      [product : BigNum (bn-mul-u32 den (cast digit : u64))]
      [remainder : BigNum (bn-sub num (& product))]
      (BigDigitStep digit remainder))))

;: floor(a / b) for b > 0 (TL `/` truncates toward zero).
(define (ftoa-floor-div [a : i64] [b : i64]) : i64
  (if (>= a 0)
    (/ a b)
    (- 0 (/ (+ (- 0 a) (- b 1)) b))))

;: Index of the highest set bit of m.
(define (ftoa-msb-index [m : u64]) : i64
  (let
    [i : i64 0]
    [v : u64 m]
    (while (> v (cast 1 : u64))
      (set! v (shr v 1))
      (set! i (+ i 1)))
    i))

;: Significant-digit string of d with trailing zeros removed (>= 1 digit).
(define (ftoa-strip-zeros [d : i64]) : String
  (let
    [dd : i64 d]
    (while (and (> dd 9) (= (% dd 10) 0))
      (set! dd (/ dd 10)))
    (string.int->string dd)))

;: Expose an array's backing bytes without taking ownership.
(define (format-array-const-ptr [buf : (__tl_dyn-array u8)]) : (Ptr u8)
  (unsafe
    (ptr-cast (__tl_array-data buf) : (Ptr u8))))

;: Render one nonnegative BigNum as decimal digits.
(define (bn-decimal-string [value : BigNum]) : String
  (if (= value.len 0)
    "0"
    (let
      [out : (__tl_dyn-array u8)
        (__tl_make-array u8 stdlib.format.ftoa-fixed-decimal-cap)]
      [cursor : i64 stdlib.format.ftoa-fixed-decimal-cap]
      [current : BigNum value]
      (while (> current.len 0)
        (let
          [step : BigDivU32Step (bn-div-u32 current (cast 1000000000 : u64))]
          [chunk : u64 step.remainder]
          [digit-count : i64
            (if (> step.quotient.len 0)
              9
              (format-u64-digit-count chunk))]
          [i : i64 0]
          (while (< i digit-count)
            (let
              [next : u64 (/ chunk (cast 10 : u64))]
              [digit : u64 (- chunk (* next (cast 10 : u64)))]
              (set! cursor (- cursor 1))
              (set!
                (array-ref out cursor)
                (cast (+ digit (cast 48 : u64)) : u8))
              (set! chunk next)
              (set! i (+ i 1))))
          (set! current step.quotient)))
      (unsafe
        (string-from-bytes
          (ptr-offset (format-array-const-ptr out) cursor)
          (- stdlib.format.ftoa-fixed-decimal-cap cursor))))))

;: A string of n zero characters.
(define (ftoa-zeros [n : i64]) : String
  (let
    [out : (__tl_dyn-array u8) (__tl_make-array u8 n)]
    [i : i64 0]
    (while (< i n)
      (set! (array-ref out i) (cast '0' : u8))
      (set! i (+ i 1)))
    (unsafe
      (string-from-bytes (format-array-const-ptr out) n))))

;: Format significant digits whose leading digit has decimal exponent k.
;: Rust Display always uses decimal notation, including very small/large values.
(define (ftoa-render [neg : bool] [s : String] [k : i64]) : String
  (let
    [body : String ""]
    [ndig : i64 (string-length s)]
    (cond
      [(< k 0)
        (set!
          body
          (str_cat.str-cat "0." (stdlib.format.ftoa-zeros (- (- 0 k) 1)) s))]
      [(>= (+ k 1) ndig)
        (set!
          body
          (str_cat.str-cat s (stdlib.format.ftoa-zeros (- (+ k 1) ndig)) ""))]
      [else
        (set!
          body
          (str_cat.str-cat
            (string.substring s 0 (+ k 1))
            "."
            (string.substring s (+ k 1) (- ndig (+ k 1)))))])
    (if neg
      (str_cat.str-cat "-" body "")
      body)))

;: Normalize shortest decimal Display text into exponent notation.
;:
;: This keeps shortest-digit selection in the established source-width float
;: renderer and exposes exponent normalization as a separate reusable seam.
(define (format-exponent-normalize [rendered : String] [uppercase : bool]) : String
  (let
    [rendered-len : i64 (string.string-length (& rendered))]
    [neg : bool
      (and
        (> rendered-len 0)
        (= (cast (string.string-ref (& rendered) 0) : i64) 45))]
    [start : i64
      (if neg
        1
        0)]
    [decimal-point : i64 rendered-len]
    [scan : i64 start]
    (while (< scan rendered-len)
      (when
        (= (cast (string.string-ref (& rendered) scan) : i64) 46)
        (set! decimal-point scan))
      (set! scan (+ scan 1)))
    (let
      [first-significant : i64 start]
      (when
        (and
          (< decimal-point rendered-len)
          (= decimal-point (+ start 1))
          (= (cast (string.string-ref (& rendered) start) : i64) 48))
        (set! first-significant (+ decimal-point 1))
        (while (if (< first-significant rendered-len)
          (= (cast (string.string-ref (& rendered) first-significant) : i64) 48)
          false)
          (set! first-significant (+ first-significant 1))))
      (let
        [decimal-exponent : i64
          (if (= first-significant start)
            (-
              (if (= decimal-point rendered-len)
                rendered-len
                decimal-point)
              (+ start 1))
            (- 0 (- first-significant decimal-point)))]
        [coefficient-len : i64
          (-
            (- rendered-len first-significant)
            (if (and
              (< decimal-point rendered-len)
              (> decimal-point first-significant))
              1
              0))]
        [digits : String
          (if (and
            (< decimal-point rendered-len)
            (> decimal-point first-significant))
            (str_cat.str-cat
              (string.substring
                rendered
                first-significant
                (- decimal-point first-significant))
              (string.substring
                rendered
                (+ decimal-point 1)
                (- rendered-len (+ decimal-point 1)))
              "")
            (string.substring rendered first-significant coefficient-len))]
        (format-exponent-layout
          neg
          (& digits)
          decimal-exponent
          false
          0
          uppercase)))))

;: Checked output byte length for fixed float Display.
(define (ftoa-fixed-output-length
  [neg : bool]
  [integer-digits : i64]
  [precision : i64]) : i64
  (let
    [base : i64
      (+
        integer-digits
        (if neg
          1
          0))]
    (if (= precision 0)
      base
      (if (> precision (- 9223372036854775807 (+ base 1)))
        (format-runtime-abort-string
          "format: fixed float output length overflow")
        (+ base (+ 1 precision))))))

;: Render exact decimal digits at `scale`, extending to requested precision.
;:
;: Digits must be nonempty and `precision >= scale`. Rounding has already
;: happened when precision is below the source value's exact decimal scale.
(define (ftoa-render-fixed
  [neg : bool]
  [digits : String]
  [scale : i64]
  [precision : i64]) : String
  ;; This helper is callable directly; establish its documented shape before
  ;; deriving any raw destination ranges from scale or precision.
  (when
    (or (< scale 0) (< precision scale))
    (format-runtime-abort-string
      "format: invalid fixed float scale or precision"))
  (when
    (= (string.string-length (& digits)) 0)
    (format-runtime-abort-string "format: fixed float digits must not be empty"))
  (let
    [digits-len : i64 (string.string-length (& digits))]
    [decimal-position : i64 (- digits-len scale)]
    [integer-digits : i64
      (if (> decimal-position 0)
        decimal-position
        1)]
    [output-len : i64 (ftoa-fixed-output-length neg integer-digits precision)]
    [dst : (MutPtr u8) (string.string-runtime-alloc output-len)]
    [cursor : i64 0]
    (when
      neg
      (begin
        (unsafe
          (ptr-write! dst (cast '-' : u8)))
        (set! cursor 1)))
    (if (= precision 0)
      (unsafe
        (format-copy-rendered-range! (& digits) 0 dst cursor digits-len))
      (if (<= decimal-position 0)
        (begin
          (unsafe
            (ptr-write! (ptr-offset dst cursor) (cast '0' : u8)))
          (set! cursor (+ cursor 1))
          (unsafe
            (ptr-write! (ptr-offset dst cursor) (cast '.' : u8)))
          (set! cursor (+ cursor 1))
          (unsafe
            (format-write-fill! dst cursor (- 0 decimal-position) '0'))
          (set! cursor (+ cursor (- 0 decimal-position)))
          (unsafe
            (format-copy-rendered-range! (& digits) 0 dst cursor digits-len))
          (set! cursor (+ cursor digits-len))
          (unsafe
            (format-write-fill! dst cursor (- precision scale) '0')))
        (begin
          (unsafe
            (format-copy-rendered-range!
              (& digits)
              0
              dst
              cursor
              decimal-position))
          (set! cursor (+ cursor decimal-position))
          (unsafe
            (ptr-write! (ptr-offset dst cursor) (cast '.' : u8)))
          (set! cursor (+ cursor 1))
          (unsafe
            (format-copy-rendered-range!
              (& digits)
              decimal-position
              dst
              cursor
              (- digits-len decimal-position)))
          (set! cursor (+ cursor (- digits-len decimal-position)))
          (unsafe
            (format-write-fill! dst cursor (- precision scale) '0')))))
    (unsafe
      (string-from-bytes (ptr-cast dst : (Ptr u8)) output-len))))

;: Ten raised to n for n <= 17.
(define (ftoa-pow10-u64 [n : i64]) : u64
  (let
    [result : u64 (cast 1 : u64)]
    [i : i64 0]
    (while (< i n)
      (set! result (* result (cast 10 : u64)))
      (set! i (+ i 1)))
    result))

;: Dragon-style shortest-decimal generation using exact interval boundaries.
(define (ftoa-shortest
  [neg : bool]
  [m : u64]
  [e2 : i64]
  [lower-close : bool]
  [max-digits : i64]) : String
  (let
    [mv : u64 (* m (cast 4 : u64))]
    [mp : u64 (+ mv (cast 2 : u64))]
    [mm : u64
      (-
        (- mv (cast 1 : u64))
        (if lower-close
          (cast 0 : u64)
          (cast 1 : u64)))]
    [boundary-e2 : i64 (- e2 2)]
    [r : BigNum (bn-from-u64 mv)]
    [s : BigNum (bn-from-u64 (cast 1 : u64))]
    [mminus : BigNum (bn-from-u64 (- mv mm))]
    [mplus : BigNum (bn-from-u64 (- mp mv))]
    [accept-bounds : bool (= (bit-and m (cast 1 : u64)) (cast 0 : u64))]
    [msb : i64 (ftoa-msb-index m)]
    [k : i64 (ftoa-floor-div (* (+ msb e2) 30103) 100000)]
    [prefix : u64 (cast 0 : u64)]
    [digits : i64 0]
    [done : bool false]
    (if (>= boundary-e2 0)
      (begin
        (set! r (bn-shl-bits r boundary-e2))
        (set! mminus (bn-shl-bits mminus boundary-e2))
        (set! mplus (bn-shl-bits mplus boundary-e2)))
      (set! s (bn-shl-bits s (- 0 boundary-e2))))
    (if (>= k 0)
      (set! s (bn-mul-pow10 s k))
      (begin
        (set! r (bn-mul-pow10 r (- 0 k)))
        (set! mminus (bn-mul-pow10 mminus (- 0 k)))
        (set! mplus (bn-mul-pow10 mplus (- 0 k)))))
    (while (>= (bn-cmp-mul-u32 (& r) (& s) (cast 10 : u64)) 0)
      (set! s (bn-mul-u32 s (cast 10 : u64)))
      (set! k (+ k 1)))
    (while (< (bn-cmp r s) 0)
      (set! r (bn-mul-u32 r (cast 10 : u64)))
      (set! mminus (bn-mul-u32 mminus (cast 10 : u64)))
      (set! mplus (bn-mul-u32 mplus (cast 10 : u64)))
      (set! k (- k 1)))
    (while (not done)
      (let
        [step : BigDigitStep (bn-div-digit (& r) (& s))]
        [remainder : BigNum step.remainder]
        [low-cmp : i64 (bn-cmp (& remainder) (& mminus))]
        [high-sum : BigNum (bn-add (& remainder) (& mplus))]
        [high-cmp : i64 (bn-cmp (& high-sum) (& s))]
        [low : bool (or (< low-cmp 0) (and accept-bounds (= low-cmp 0)))]
        [high : bool (or (> high-cmp 0) (and accept-bounds (= high-cmp 0)))]
        (set! prefix (+ (* prefix (cast 10 : u64)) (cast step.digit : u64)))
        (set! digits (+ digits 1))
        (if (or low high (>= digits max-digits))
          (let
            [round-up : bool false]
            (cond
              [(and high (not low)) (set! round-up true)]
              [(and low (not high)) unit]
              [else
                (let
                  [twice-remainder : BigNum (bn-shl-bits remainder 1)]
                  [half-cmp : i64 (bn-cmp (& twice-remainder) (& s))]
                  (if (> half-cmp 0)
                    (set! round-up true)
                    (if (= half-cmp 0)
                      ;; Rust shortest Display breaks an exact decimal
                      ;; midpoint toward the larger magnitude.
                      (set! round-up true)
                      unit)))])
            (when round-up (set! prefix (+ prefix (cast 1 : u64))))
            (when (>= prefix (ftoa-pow10-u64 digits)) (set! k (+ k 1)))
            (set! done true))
          (begin
            (set! r (bn-mul-u32 (& remainder) (cast 10 : u64)))
            (set! mminus (bn-mul-u32 (& mminus) (cast 10 : u64)))
            (set! mplus (bn-mul-u32 (& mplus) (cast 10 : u64)))))))
    (ftoa-render neg (ftoa-strip-zeros (cast prefix : i64)) k)))

;: Shared IEEE-754 Display implementation for f64 and f32 bit layouts.
(define (format-float-parts
  [neg : bool]
  [expf : u64]
  [frac : u64]
  [exp-max : u64]
  [mantissa-bits : i64]
  [bias : i64]
  [max-digits : i64]) : String
  (when
    (= expf exp-max)
    (return
      (if (= frac (cast 0 : u64))
        (if neg
          "-inf"
          "inf")
        "NaN")))
  (when
    (and (= expf (cast 0 : u64)) (= frac (cast 0 : u64)))
    (return
      (if neg
        "-0"
        "0")))
  (let
    [m : u64
      (if (= expf (cast 0 : u64))
        frac
        (bit-or frac (shl (cast 1 : u64) mantissa-bits)))]
    [e2 : i64
      (if (= expf (cast 0 : u64))
        (- (- 1 bias) mantissa-bits)
        (- (- (cast expf : i64) bias) mantissa-bits))]
    [lower-close : bool (and (= frac (cast 0 : u64)) (> expf (cast 1 : u64)))]
    (ftoa-shortest neg m e2 lower-close max-digits)))

;: Shared exact fixed-precision implementation for f64 and f32 bit layouts.
(define (format-float-fixed-parts
  [neg : bool]
  [expf : u64]
  [frac : u64]
  [exp-max : u64]
  [mantissa-bits : i64]
  [bias : i64]
  [precision : i64]) : String
  (when
    (= expf exp-max)
    (return
      (if (= frac (cast 0 : u64))
        (if neg
          "-inf"
          "inf")
        "NaN")))
  (when
    (and (= expf (cast 0 : u64)) (= frac (cast 0 : u64)))
    (return (ftoa-render-fixed neg "0" 0 precision)))
  (let
    [m : u64
      (if (= expf (cast 0 : u64))
        frac
        (bit-or frac (shl (cast 1 : u64) mantissa-bits)))]
    [e2 : i64
      (if (= expf (cast 0 : u64))
        (- (- 1 bias) mantissa-bits)
        (- (- (cast expf : i64) bias) mantissa-bits))]
    [base : BigNum (bn-from-u64-cap m stdlib.format.ftoa-fixed-cap)]
    (if (>= e2 0)
      (ftoa-render-fixed
        neg
        (bn-decimal-string (bn-shl-bits base e2))
        0
        precision)
      (let
        [exact-scale : i64 (- 0 e2)]
        (if (< precision exact-scale)
          (let
            [scaled : BigNum (bn-mul-pow5 base precision)]
            [rounded : BigNum
              (bn-round-shr-even scaled (- exact-scale precision))]
            (ftoa-render-fixed
              neg
              (bn-decimal-string rounded)
              precision
              precision))
          (let
            [coefficient : BigNum (bn-mul-pow5 base exact-scale)]
            (ftoa-render-fixed
              neg
              (bn-decimal-string coefficient)
              exact-scale
              precision)))))))

;: Render one decoded finite nonzero float at exact exponent precision.
;:
;: The terminating decimal coefficient reuses fixed formatting's wide bignum
;: capacity and feeds the common half-even significant-digit layout.
(define (format-float-exponent-exact
  [neg : bool]
  [m : u64]
  [e2 : i64]
  [precision : i64]
  [uppercase : bool]) : String
  (let
    [base : BigNum (bn-from-u64-cap m stdlib.format.ftoa-fixed-cap)]
    (if (>= e2 0)
      (let
        [digits : String (bn-decimal-string (bn-shl-bits base e2))]
        [digits-len : i64 (string.string-length (& digits))]
        (format-exponent-layout
          neg
          (& digits)
          (- digits-len 1)
          true
          precision
          uppercase))
      (let
        [exact-scale : i64 (- 0 e2)]
        [coefficient : BigNum (bn-mul-pow5 base exact-scale)]
        [digits : String (bn-decimal-string coefficient)]
        [digits-len : i64 (string.string-length (& digits))]
        (format-exponent-layout
          neg
          (& digits)
          (- (- digits-len exact-scale) 1)
          true
          precision
          uppercase)))))

;: Render an f64 with Rust Display-compatible shortest decimal semantics.
(define (format-float-core [value : f64]) : String
  (let
    [bits : u64 (__tl_float_to_bits value)]
    [neg : bool (= (bit-and (shr bits 63) (cast 1 : u64)) (cast 1 : u64))]
    [expf : u64 (bit-and (shr bits 52) (cast 0x7ff : u64))]
    [frac : u64 (bit-and bits 0xfffffffffffff)]
    (format-float-parts neg expf frac (cast 0x7ff : u64) 52 1023 17)))

;: Render an f32 at source width (without widening through f64).
(define (format-f32-core [value : f32]) : String
  (let
    [bits32 : u32 (__tl_float_to_bits value)]
    [bits : u64 (cast bits32 : u64)]
    [neg : bool (= (bit-and (shr bits 31) (cast 1 : u64)) (cast 1 : u64))]
    [expf : u64 (bit-and (shr bits 23) (cast 0xff : u64))]
    [frac : u64 (bit-and bits (cast 0x7fffff : u64))]
    (format-float-parts neg expf frac (cast 0xff : u64) 23 127 9)))

;: Render f64 with Rust-compatible general Debug thresholds.
;:
;: Debug keeps shortest source-width digits, switches finite nonzero magnitudes
;: below 1e-4 or at least 1e16 to lowercase exponent form, and gives integral
;: fixed-form values one fractional digit. Explicit precision is handled by the
;: existing exact fixed renderer before this helper is selected.
(define (format-float-debug-core [value : f64]) : String
  (let
    [bits : u64 (__tl_float_to_bits value)]
    [expf : u64 (bit-and (shr bits 52) (cast 0x7ff : u64))]
    [frac : u64 (bit-and bits 0xfffffffffffff)]
    [negative? : bool (= (bit-and (shr bits 63) (cast 1 : u64)) (cast 1 : u64))]
    [rendered : String (format-float-core value)]
    (if (= expf (cast 0x7ff : u64))
      rendered
      (if (and (= expf (cast 0 : u64)) (= frac (cast 0 : u64)))
        (if negative?
          "-0.0"
          "0.0")
        (let
          [magnitude-bits : u64 (bit-and bits 0x7fffffffffffffff)]
          [magnitude : f64 (__tl_float_from_bits magnitude-bits)]
          (if (or
            (< magnitude (cast 0.0001 : f64))
            (>= magnitude (cast 10000000000000000.0 : f64)))
            (format-exponent-normalize rendered false)
            (if (string.contains-char (& rendered) '.')
              rendered
              (str_cat.str-cat rendered ".0" ""))))))))

;: Render f32 at source width with the same general Debug policy.
(define (format-f32-debug-core [value : f32]) : String
  (let
    [bits32 : u32 (__tl_float_to_bits value)]
    [bits : u64 (cast bits32 : u64)]
    [expf : u64 (bit-and (shr bits 23) (cast 0xff : u64))]
    [frac : u64 (bit-and bits (cast 0x7fffff : u64))]
    [negative? : bool (= (bit-and (shr bits 31) (cast 1 : u64)) (cast 1 : u64))]
    [rendered : String (format-f32-core value)]
    (if (= expf (cast 0xff : u64))
      rendered
      (if (and (= expf (cast 0 : u64)) (= frac (cast 0 : u64)))
        (if negative?
          "-0.0"
          "0.0")
        (let
          [magnitude-bits : u32 (bit-and bits32 (cast 0x7fffffff : u32))]
          [magnitude : f32 (__tl_float_from_bits magnitude-bits)]
          (if (or
            (< magnitude (cast 0.0001 : f32))
            (>= magnitude (cast 10000000000000000.0 : f32)))
            (format-exponent-normalize rendered false)
            (if (string.contains-char (& rendered) '.')
              rendered
              (str_cat.str-cat rendered ".0" ""))))))))

;: Render an f64 with exact fixed precision and round-half-to-even.
(define (format-float-fixed-core [value : f64] [precision : i64]) : String
  (let
    [bits : u64 (__tl_float_to_bits value)]
    [neg : bool (= (bit-and (shr bits 63) (cast 1 : u64)) (cast 1 : u64))]
    [expf : u64 (bit-and (shr bits 52) (cast 0x7ff : u64))]
    [frac : u64 (bit-and bits 0xfffffffffffff)]
    (format-float-fixed-parts
      neg
      expf
      frac
      (cast 0x7ff : u64)
      52
      1023
      precision)))

;: Render an f32 at source width with exact fixed precision.
(define (format-f32-fixed-core [value : f32] [precision : i64]) : String
  (let
    [bits32 : u32 (__tl_float_to_bits value)]
    [bits : u64 (cast bits32 : u64)]
    [neg : bool (= (bit-and (shr bits 31) (cast 1 : u64)) (cast 1 : u64))]
    [expf : u64 (bit-and (shr bits 23) (cast 0xff : u64))]
    [frac : u64 (bit-and bits (cast 0x7fffff : u64))]
    (format-float-fixed-parts neg expf frac (cast 0xff : u64) 23 127 precision)))

;: Render an f64 with Rust LowerExp/UpperExp semantics.
(define (format-float-exponent-core
  [value : f64]
  [precision-present : bool]
  [precision : i64]
  [uppercase : bool]) : String
  (let
    [bits : u64 (__tl_float_to_bits value)]
    [neg : bool (= (bit-and (shr bits 63) (cast 1 : u64)) (cast 1 : u64))]
    [expf : u64 (bit-and (shr bits 52) (cast 0x7ff : u64))]
    [frac : u64 (bit-and bits 0xfffffffffffff)]
    (when
      (= expf (cast 0x7ff : u64))
      (return
        (if (= frac (cast 0 : u64))
          (if neg
            "-inf"
            "inf")
          "NaN")))
    (when
      (and (= expf (cast 0 : u64)) (= frac (cast 0 : u64)))
      (let
        [zero : String "0"]
        (return
          (format-exponent-layout
            neg
            (& zero)
            0
            precision-present
            precision
            uppercase))))
    (if precision-present
      (let
        [m : u64
          (if (= expf (cast 0 : u64))
            frac
            (bit-or frac (shl (cast 1 : u64) 52)))]
        [e2 : i64
          (if (= expf (cast 0 : u64))
            -1074
            (- (- (cast expf : i64) 1023) 52))]
        (format-float-exponent-exact neg m e2 precision uppercase))
      (format-exponent-normalize (format-float-core value) uppercase))))

;: Render an f32 at source width with Rust LowerExp/UpperExp semantics.
(define (format-f32-exponent-core
  [value : f32]
  [precision-present : bool]
  [precision : i64]
  [uppercase : bool]) : String
  (let
    [bits32 : u32 (__tl_float_to_bits value)]
    [bits : u64 (cast bits32 : u64)]
    [neg : bool (= (bit-and (shr bits 31) (cast 1 : u64)) (cast 1 : u64))]
    [expf : u64 (bit-and (shr bits 23) (cast 0xff : u64))]
    [frac : u64 (bit-and bits (cast 0x7fffff : u64))]
    (when
      (= expf (cast 0xff : u64))
      (return
        (if (= frac (cast 0 : u64))
          (if neg
            "-inf"
            "inf")
          "NaN")))
    (when
      (and (= expf (cast 0 : u64)) (= frac (cast 0 : u64)))
      (let
        [zero : String "0"]
        (return
          (format-exponent-layout
            neg
            (& zero)
            0
            precision-present
            precision
            uppercase))))
    (if precision-present
      (let
        [m : u64
          (if (= expf (cast 0 : u64))
            frac
            (bit-or frac (shl (cast 1 : u64) 23)))]
        [e2 : i64
          (if (= expf (cast 0 : u64))
            -149
            (- (- (cast expf : i64) 127) 23))]
        (format-float-exponent-exact neg m e2 precision uppercase))
      (format-exponent-normalize (format-f32-core value) uppercase))))