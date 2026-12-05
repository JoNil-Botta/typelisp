(import stdlib.byte_buf)
(import stdlib.iterator)
(import stdlib.process)
(import stdlib.str_cat_runtime as str_cat)
(import stdlib.string)

;; Run a fresh copy of the compiler driving this fixture. The inner REPL's
;; final expression measures that REPL's peak after the source transitions.
(define (source-storage-bounded? [pending? : bool]) : bool
  (let
    [compiler : String
      (str_cat.str-cat
        "/proc/"
        (string.int->string
          (unsafe
            (syscall 110)))
        "/exe")]
    [input : byte_buf.ByteBuf (byte_buf.new)]
    [padding : String "x"]
    (for [_
      (iterator.range
        0
        (if pending?
          10
          13))]
      (set! padding (str_cat.str-cat-scoped padding padding)))
    (set! input (byte_buf.append-string input "(define kept : i64 42)\n"))
    (when pending? (set! input (byte_buf.append-string input "(\n")))
    (for [n
      (iterator.range
        0
        (if pending?
          800
          256))]
      (unless
        pending?
        (set!
          input
          (byte_buf.append-string
            input
            (str_cat.str-cat
              "(define value-"
              (string.int->string n)
              " : i64 kept)"))))
      (set! input (byte_buf.append-string input ";"))
      (set! input (byte_buf.append-string input (string.copy (& padding))))
      (set! input (byte_buf.append-string input "\n")))
    (set!
      input
      (byte_buf.append-string
        input
        "\n.load tests/public-tools/repl/parent-rss.linux.tl\n(and (= kept 42) (repl-rss-bounded?))\n.exit\n"))
    (match (process.output
      (process.command-with-stdin
        (process.command compiler (process.args-single "repl"))
        (byte_buf.to-string input)))
      [(OkProcessOutput output)
        (and
          (process.success? (& output))
          (string.eq output.stderr "")
          (string.contains (& output.stdout) "tl> true\n"))]
      [(ErrProcessOutput _) false])))