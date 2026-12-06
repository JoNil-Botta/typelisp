(import stdlib.string)

(defstruct Holder
  (:lifetimes a)
  (value (& a str)))

(define (save! [holder : (&mut (Holder text))] [value : (& text str)]) : unit
  (set! holder.value value))

(define (word) : String
  "#x")

(define (main) : i64
  (let
    [source : String "s"]
    [holder (Holder (& source))]
    [string-length save!]
    (string-length (&mut holder) (& (word)))
    (string.string-length holder.value)))