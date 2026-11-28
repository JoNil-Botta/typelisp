(import read as reader)
(import stdlib.byte_buf.*)
(import stdlib.io)

(define (count-forms [forms : (& (Slice reader.SpannedSexpr))]) : i64
  (length forms))

(define (count-forms-mut [forms : (&mut (Slice reader.SpannedSexpr))]) : i64
  (let
    [count (length forms)]
    (+ count 1)))

(define (count-locally [items : (& (Slice i64))]) : i64
  (let
    [length : (-> i64 bool)
      (lambda ([value : i64]) : bool
        (= value 1))]
    (if (length 1)
      (+ 1 (length items))
      -1)))

(define (main) : i64
  (io.println "{}" "borrowed slice length")
  (match (reader.data-result "7")
    [(Err _) 100]
    [(Ok form)
      (let
        [forms : (Array reader.SpannedSexpr 2)
          (make-array reader.SpannedSexpr 2)]
        [items : (Array i64 3) (array 1 2 3)]
        [buf : ByteBuf (push (new) (cast 7 : u8))]
        (set! (array-ref forms 0) form)
        (cond
          [(not (= (count-forms (slice-view forms 0 1)) 1)) 1]
          [(not (= (count-forms-mut (slice-mut-view forms 0 2)) 3)) 2]
          [(not (= (array-length (slice-view forms 1 1)) 1)) 3]
          [(not (= (count-locally (& items)) 4)) 4]
          [(not (= (length (& items)) 3)) 5]
          [(not (= (length (& buf)) 1)) 6]
          [else 42]))]))