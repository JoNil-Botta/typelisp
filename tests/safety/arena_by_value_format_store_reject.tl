;; #8475 control: printing arena text is admitted, but a formatted value stored
;; into a longer-lived place from inside the arena is still rejected.
(import stdlib.format)

(define (main) : i64
  (let
    [kept : String ""]
    (with-arena r (set! kept (format.format "v={}" 17)))
    (string-length (& kept))))