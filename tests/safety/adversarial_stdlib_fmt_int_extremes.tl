;; #7063 adversarial stdlib: i64-min through every integer selector.
(import stdlib.io)
(import stdlib.format)
(import stdlib.string)

(define (main) : i64
  (let
    [m : i64 -9223372036854775808]
    [s : String
      (format.format
        "{} {:x} {:#b} {:o} {:e} {:+} {:020} {:<5}|"
        m
        m
        m
        m
        m
        m
        m
        m)]
    (io.println "{}" s)
    (if (string.contains (& s) "-9223372036854775808")
      42
      1)))