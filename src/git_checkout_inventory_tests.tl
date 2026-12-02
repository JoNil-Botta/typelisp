;; Shared inventory-v1 goldens. Each literal is the complete binary stream
;; rendered in hex. The synthetic IDs increment by byte, including embedded NUL.
(import git_checkout_inventory_core as inv)
(import git_object_core as git)
(import stdlib.byte_buf_core as buffer)
(import stdlib.io)
(import stdlib.iterator)
(import stdlib.string)
(import stdlib.str_cat_runtime as str_cat)

(define git-inventory-sha1-empty : String
  "1f000000747970656c6973702d6769742d636865636b6f75742d696e76656e746f72790100000001140000000102030405060708090a0b0c0d0e0f10111213202122232425262728292a2b2c2d2e2f3031323300000000000000000000000000000000")
(define git-inventory-sha1-mixed : String
  "1f000000747970656c6973702d6769742d636865636b6f75742d696e76656e746f72790100000001140000000102030405060708090a0b0c0d0e0f10111213202122232425262728292a2b2c2d2e2f30313233030000000000000006010000000000000103000000646972404142434445464748494a4b4c4d4e4f5051525302090000006469722f706c61696e606162636465666768696a6b6c6d6e6f707172730201000000000000030300000072756e808182838485868788898a8b8c8d8e8f909192930400000000000000")
(define git-inventory-sha256-empty : String
  "1f000000747970656c6973702d6769742d636865636b6f75742d696e76656e746f72790100000002200000000102030405060708090a0b0c0d0e0f101112131415161718191a1b1c1d1e1f202122232425262728292a2b2c2d2e2f303132333435363738393a3b3c3d3e3f00000000000000000000000000000000")
(define git-inventory-sha256-mixed : String
  "1f000000747970656c6973702d6769742d636865636b6f75742d696e76656e746f72790100000002200000000102030405060708090a0b0c0d0e0f101112131415161718191a1b1c1d1e1f202122232425262728292a2b2c2d2e2f303132333435363738393a3b3c3d3e3f030000000000000006010000000000000103000000646972404142434445464748494a4b4c4d4e4f505152535455565758595a5b5c5d5e5f02090000006469722f706c61696e606162636465666768696a6b6c6d6e6f707172737475767778797a7b7c7d7e7f0201000000000000030300000072756e808182838485868788898a8b8c8d8e8f909192939495969798999a9b9c9d9e9f0400000000000000")

(define (git-inventory-test-from-hex [hex : (& str)]) : String
  (let
    [count : i64 (/ (string.string-length hex) 2)]
    [out : buffer.ByteBufBuilder (buffer.byte-buf-builder-with-capacity count)]
    (for [i (iterator.range 0 count)]
      (let
        [high : i64
          (git.git-object-hex-digit (git.git-object-byte hex (* i 2)))]
        [low : i64
          (git.git-object-hex-digit (git.git-object-byte hex (+ (* i 2) 1)))]
        (buffer.byte-buf-builder-push
          (&mut out)
          (cast (+ (* high 16) low) : u8))))
    (buffer.byte-buf-builder-finish-string (& out))))

(define (git-inventory-test-round-trip?
  [hex : (& str)]
  [format : i64]
  [count : i64]) : bool
  (let
    [binary : String (git-inventory-test-from-hex hex)]
    (match (inv.git-inventory-decode (& binary))
      [(Err _) false]
      [(Ok decoded)
        (and
          (= (inv.git-inventory-format-tag (& decoded.format)) format)
          (= (array-length decoded.entries) count)
          (=
            (not
              (string.eq (inv.git-inventory-file-id (& decoded) "dir/plain") ""))
            (> count 0))
          (=
            (not (string.eq (inv.git-inventory-file-id (& decoded) "run") ""))
            (> count 0))
          (string.eq (inv.git-inventory-file-id (& decoded) "dir") "")
          (string.eq (inv.git-inventory-file-id (& decoded) "Dir/plain") "")
          (string.eq
            (inv.git-inventory-file-id (& decoded) "target/extra.tl")
            "")
          (match (inv.git-inventory-encode (& decoded))
            [(Err _) false]
            [(Ok encoded) (string.eq (& encoded) (& binary))]))])))

(define (git-inventory-test-invalid? [text : (& str)]) : bool
  (match (inv.git-inventory-decode text)
    [(Err _) true]
    [_ false]))

(define (git-inventory-test-change
  [binary : (& str)]
  [offset : i64]
  [replacement : (& str)]) : String
  (str_cat.str-cat
    (string.substring binary 0 offset)
    (string.copy replacement)
    (string.substring
      binary
      (+ offset 1)
      (- (string.string-length binary) (+ offset 1)))))

(define (git-inventory-test-malformed?) : bool
  (let
    [binary : String (git-inventory-test-from-hex (& git-inventory-sha1-mixed))]
    (and
      (git-inventory-test-invalid?
        (& (git-inventory-test-change (& binary) 39 "X")))
      (git-inventory-test-invalid?
        (& (git-inventory-test-change (& binary) 40 "X")))
      (git-inventory-test-invalid?
        (& (git-inventory-test-change (& binary) 41 "X")))
      (git-inventory-test-invalid?
        (& (git-inventory-test-change (& binary) 99 "X")))
      (git-inventory-test-invalid?
        (& (git-inventory-test-change (& binary) 104 "/")))
      (git-inventory-test-invalid?
        (& (git-inventory-test-change (& binary) 91 "X")))
      (git-inventory-test-invalid? (& (string.substring (& binary) 0 100)))
      (git-inventory-test-invalid? (& (str_cat.str-cat-scoped binary "X"))))))

(define (git-inventory-test-all) : i64
  (if (and
    (git-inventory-test-round-trip? (& git-inventory-sha1-empty) 1 0)
    (git-inventory-test-round-trip? (& git-inventory-sha1-mixed) 1 3)
    (git-inventory-test-round-trip? (& git-inventory-sha256-empty) 2 0)
    (git-inventory-test-round-trip? (& git-inventory-sha256-mixed) 2 3)
    (git-inventory-test-malformed?))
    42
    (io.panic "inventory v1 golden or malformed record mismatch")))

(test
  git-inventory-v1-goldens
  (if (= (git-inventory-test-all) 42)
    unit
    (io.panic "inventory v1 goldens failed")))