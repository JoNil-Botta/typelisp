;; #10616, #8475: an active-arena value passes by value to a plain parameter
;; whose callee keeps it inside the arena. ByteBuf builds inside `with-arena`
;; and `in-arena`; `str-cat`, `format.format` and the print macros take
;; arena-owned operands.
(import stdlib.arena)
(import stdlib.byte_buf)
(import stdlib.format)
(import stdlib.io)
(import stdlib.str_cat)
(import stdlib.string)

;; The former #10788 controls: a non-storing callee takes an arena `String`
;; and a struct holding one by value.
(defstruct Named
  (name String)
  (a i64)
  (b i64))

(define (take [s : String]) : i64
  (string.string-length (& s)))

(define (use [n : Named]) : i64
  n.a)

(define (owned-rows) : i64
  (+
    (with-arena scratch (take (string.copy "abc")))
    (with-arena scratch (use (Named (string.copy "abc") 1 2)))))

(define (buf-in-with-arena) : i64
  (with-arena
    r
    (let
      [buf : byte_buf.ByteBuf
        (byte_buf.push
          (byte_buf.push (byte_buf.new) (cast 65 : u8))
          (cast 66 : u8))]
      [size : i64 (byte_buf.len (& buf))]
      (io.println "{}" (byte_buf.to-string buf))
      size)))

(define (buf-in-arena) : i64
  (let
    [owner : arena.Arena (arena.make)]
    [size : i64
      (in-arena
        owner
        (let
          [buf : byte_buf.ByteBuf (byte_buf.append-string (byte_buf.new) "cd")]
          [size : i64 (byte_buf.len (& buf))]
          (io.println "{}" (byte_buf.to-string buf))
          size))]
    (arena.destroy-safe! owner)
    size))

(define (print-rows [x : i64]) : i64
  (with-arena
    r
    (let
      [s : String (string.int->string 42)]
      [t : (in r String) (string.int->string 43)]
      (io.print-format "x")
      (io.print-format "{}" x)
      (io.print-format "{}" 1)
      (io.println "{}" s)
      (io.print-format "{}" s)
      (io.print-format "{}" (string.int->string 42))
      (io.print-format "{}" t)
      (io.print-format "{}" (& s))
      (io.print-format "{}\n" (string.int->string 42))
      (io.print "[{}]" s)
      (io.println "value={}" 17)
      0)))

(define (format-rows) : i64
  (with-arena
    r
    (let
      [a : String (string.int->string 1)]
      [plain : String (format.format "v={}" 17)]
      [t1 : String (str_cat.str-cat a "x")]
      [t2 : String (str_cat.str-cat (string.int->string 1) "x")]
      (io.println "{}/{}/{}" (& plain) (& t1) (& t2))
      (let
        [line : String (str_cat.str-cat a ":" t1 ":" t2 ": e: " plain "\n")]
        (io.print "{}" (& line))
        (string.string-length (& line))))))

(define (main) : i64
  (+
    (buf-in-with-arena)
    (buf-in-arena)
    (print-rows 5)
    (format-rows)
    (owned-rows)))