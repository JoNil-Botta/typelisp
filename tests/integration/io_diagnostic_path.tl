(import stdlib.io)
(import stdlib.string)

(define (missing [text : (& text str)]) : String
  (match (io.error-from-status text 2)
    [(IoNotFound path) path]
    [_ "unexpected tag"]))

(define (system-path [text : (& text str)]) : String
  (match (io.error-from-status text 717)
    [(IoSystemCode code path)
      (if (= code 717)
        path
        "unexpected code")]
    [_ "unexpected tag"]))

(define (invalid [text : (& text str)]) : String
  (match (io.invalid-path-error text)
    [(IoInvalidPath path) path]
    [_ "unexpected tag"]))

(define (different-storage? [a : (& a str)] [b : (& b str)]) : bool
  (unsafe
    (!= (ptr->int (string-data a)) (ptr->int (string-data b)))))

(define (main) : i64
  (let
    [source : String "left/Mixed Name/right"]
    [part (string.substring-view (& source) 5 10)]
    [end (string.substring-view (& source) 21 0)]
    [copied (io.copy-path part)]
    [empty (io.copy-path end)]
    [found (missing part)]
    [other (system-path end)]
    [bad (invalid part)]
    [bad-empty (invalid end)]
    (unless (string.eq (& copied) "Mixed Name") (return 1))
    (unless (= (string-length (& empty)) 0) (return 2))
    (unless (string.eq (& found) "Mixed Name") (return 3))
    (unless (= (string-length (& other)) 0) (return 4))
    (unless (string.eq (& bad) "Mixed Name") (return 5))
    (unless (= (string-length (& bad-empty)) 0) (return 6))
    (unless (different-storage? part (& copied)) (return 7))
    (unless (different-storage? part (& found)) (return 8))
    (unless (different-storage? part (& bad)) (return 9))
    (let
      [second-copy (io.copy-path part)]
      [second-invalid (invalid part)]
      (unless (different-storage? (& copied) (& second-copy)) (return 10))
      (unless (different-storage? (& bad) (& second-invalid)) (return 11)))
    42))