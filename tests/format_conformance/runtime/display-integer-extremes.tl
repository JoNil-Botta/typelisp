(import stdlib.byte_buf)
(import stdlib.format)
(import stdlib.io)

(define (emit [value : (& str)]) : unit
  (io.stdout-write (byte_buf.str-as-bytes value)))

(define (main) : unit
  (let
    [i8-min : i8 -128]
    [i16-min : i16 -32768]
    [i32-min : i32 -2147483648]
    [i64-min : i64 -9223372036854775808]
    [i64-max : i64 9223372036854775807]
    [u8-max : u8 255]
    [u16-max : u16 65535]
    [u32-max : u32 4294967295]
    [u64-max : u64 18446744073709551615]
    (emit
      (&
        (format.format
          "{}|{}|{}|{}|{}|{}|{}|{}|{}\n"
          i8-min
          i16-min
          i32-min
          i64-min
          i64-max
          u8-max
          u16-max
          u32-max
          u64-max)))))