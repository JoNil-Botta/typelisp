;; format_width_bytes.tl - width counts bytes, not Unicode scalar values
;; (an approved difference from Rust 1.98.0; see tests/FORMAT_CONFORMANCE.md).
;; Rust pads `é` (two UTF-8 bytes) to `    é` under `{:>5}`; TypeLisp pads
;; it with three spaces.
;; Exit code: 42
(import stdlib.format)
(import stdlib.string)

(define (main) : i64
  (if (and
    (string.eq (format.format "[{:>5}]" "é") "[   é]")
    (string.eq (format.format "[{:*<4}]" "é") "[é**]")
    (string.eq (format.format "[{:^6}]" "aé") "[ aé  ]")
    (string.eq (format.format "[{:>2}]" "é") "[é]"))
    42
    1))