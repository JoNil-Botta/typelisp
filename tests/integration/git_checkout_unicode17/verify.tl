(import emit)
(import pins)
(import vectors)
(import stdlib.byte_buf)
(import stdlib.fs)
(import stdlib.io)
(import stdlib.profile)
(import stdlib.string)
(import stdlib.str_cat)
(import stdlib.test)

(define (require-fs [result : io.ResultIoUnit] [operation : (& operation str)]) : unit
  (match result
    [(io.OkIoUnit) unit]
    [(io.ErrIoUnit _) (io.panic operation)]))

(define (regenerate [inputs : (& inputs str)] [path : (& path str)]) : unit
  (let
    [output : byte_buf.ByteBuf (emit.generate inputs)]
    (io.write-file (string.copy path) (byte_buf.as-bytes (& output)))))

(define (replay) : unit
  (require-fs
    (fs.try-mkdir-if-missing "target/exp")
    "create Unicode verification work root")
  (let
    [inputs : String "tests/fixtures/git-checkout-unicode17/inputs"]
    [work : String
      (match (fs.try-create-temp-dir-in "target/exp" "git-checkout-unicode17")
        [(io.OkIoString value) value]
        [(io.ErrIoString _) (io.panic "create Unicode verification directory")])]
    [first-path : String (str_cat.str-cat (string.copy (& work)) "/first.tl")]
    [second-path : String (str_cat.str-cat (string.copy (& work)) "/second.tl")]
    [index : i64 0]
    (while (< index 5)
      (let
        [pin : pins.Pin (pins.pin index)]
        [name : String (string.copy (& pin.name))]
        [contents : byte_buf.ByteBuf
          (io.read-file
            (str_cat.str-cat
              (string.copy (& inputs))
              "/"
              (string.copy (& name))))]
        (io.write-file
          (str_cat.str-cat (string.copy (& work)) "/" name)
          (byte_buf.as-bytes (& contents))))
      (set! index (+ index 1)))
    (regenerate (& inputs) (& first-path))
    (regenerate
      (str_cat.str-cat "./" (string.copy (& work)) "/.")
      (& second-path))
    (let
      [first : String
        (byte_buf.to-string (io.read-file (string.copy (& first-path))))]
      [second : String
        (byte_buf.to-string (io.read-file (string.copy (& second-path))))]
      [checked-in : String
        (byte_buf.to-string
          (io.read-file "stdlib/git_checkout_unicode17_data.tl"))]
      (test.assert-true
        (string.eq (& first) (& second))
        "regeneration changed with input directory")
      (test.assert-true
        (string.eq (& first) (& checked-in))
        "stale Unicode 17 tables"))
    (require-fs
      (fs.try-remove-file (& first-path))
      "remove first Unicode regeneration")
    (require-fs
      (fs.try-remove-file (& second-path))
      "remove second Unicode regeneration")
    (set! index 0)
    (while (< index 5)
      (let
        [pin : pins.Pin (pins.pin index)]
        [path : String (str_cat.str-cat (string.copy (& work)) "/" pin.name)]
        (require-fs (fs.try-remove-file (& path)) "remove copied Unicode input"))
      (set! index (+ index 1)))
    (require-fs
      (fs.try-remove-dir (& work))
      "remove Unicode verification directory")))

(define (main) : i64
  (replay)
  (let
    [allocated : i64 (profile.alloc-total)]
    (test.assert-true (> allocated 0) "allocation counters are active")
    (vectors.check)
    (test.assert-i64-eq
      (profile.alloc-total)
      allocated
      "scalar lookups allocate no memory"))
  42)