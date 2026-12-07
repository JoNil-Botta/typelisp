;; `str-cat` accepts borrowed `(& str)` operands mixed with `String` places,
;; `String` temporaries and literals at every arity, and operands owned by a
;; scoped arena (#9161).
(import stdlib.format)
(import stdlib.io)
(import stdlib.str_cat_runtime as str_cat)
(import stdlib.string)

(define (number [n : i64]) : String
  (string.int->string n))

(define (greet [name : (& str)]) : String
  (str_cat.str-cat "hello, " name))

(define (one [view : (& str)]) : String
  (str_cat.str-cat view))

(define (mixed [view : (& str)] [owned : String]) : String
  (let
    [two : String (str_cat.str-cat view owned)]
    [three : String (str_cat.str-cat owned "/" view)]
    [four : String (str_cat.str-cat view (number 4) owned "/")]
    [five : String (str_cat.str-cat "<" view (number 5) owned ">")]
    [six : String (str_cat.str-cat view "," (& owned) "," (number 6) view)]
    [seven : String (str_cat.str-cat "[" view (& owned) (number 7) view "" "]")]
    (str_cat.str-cat
      two
      " "
      three
      " "
      four
      " "
      five
      " "
      six
      " "
      seven
      " "
      owned)))

;; Every operand of a borrowed-path call stays usable afterwards.
(define (reused [view : (& str)]) : String
  (let
    [owned : String (number 9)]
    [first : String (str_cat.str-cat view owned view)]
    (str_cat.str-cat first ":" owned ":" view)))

;; Arena-owned operands reach the borrowed helpers; the result is measured
;; inside the arena and never leaves it.
(define (arena-lengths [view : (& str)]) : i64
  (with-arena
    scratch
    (let
      [local : String (number 12345)]
      [two : String (str_cat.str-cat local view)]
      [five : String (str_cat.str-cat local "-" (number 6) "-" view)]
      [seven : String
        (str_cat.str-cat (& local) "-" (number 6) "-" view "-" (& local))]
      [formatted : String (format.format "{}-{}" 1 2)]
      (+
        (* 1000000 (string.string-length two))
        (+
          (* 10000 (string.string-length five))
          (+
            (* 100 (string.string-length seven))
            (string.string-length formatted)))))))

(define (main) : i64
  (let
    [name : String "world"]
    (io.println "{}" (greet (& name)))
    (io.println "{}" (one (& name)))
    (io.println "{}" (mixed (& name) (number 3)))
    (io.println "{}" (reused (& name)))
    (io.println "{}" (arena-lengths (& name)))
    42))