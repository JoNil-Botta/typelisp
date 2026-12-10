(import stdlib.string)

(define (sink
  [a : i64]
  [b : i64]
  [c : i64]
  [d : i64]
  [e : i64]
  [f : i64]
  [g : String]
  [h : i64]
  [i : i64]) : String
  (if (= (+ (+ (+ a b) (+ c d)) (+ (+ e f) (+ h i))) 0)
    (string.copy "%zero")
    g))

(define (dispatch
  [a : i64]
  [b : i64]
  [c : i64]
  [d : i64]
  [e : i64]
  [f : i64]
  [h : i64]
  [i : i64]) : String
  (cond
    [(= a -999) (sink a b c d e f "%alt" h i)]
    [(= a -998) (sink a b c d e f "%a01" h i)]
    [(= a -997) (sink a b c d e f "%a02" h i)]
    [(= a -996) (sink a b c d e f "%a03" h i)]
    [(= a -995) (sink a b c d e f "%a04" h i)]
    [(= a -994) (sink a b c d e f "%a05" h i)]
    [(= a -993) (sink a b c d e f "%a06" h i)]
    [(= a -992) (sink a b c d e f "%a07" h i)]
    [(= a -991) (sink a b c d e f "%a08" h i)]
    [(= a -990) (sink a b c d e f "%a09" h i)]
    [(= a -989) (sink a b c d e f "%a10" h i)]
    [(= a -988) (sink a b c d e f "%a11" h i)]
    [(= a -987) (sink a b c d e f "%a12" h i)]
    [(= a -986) (sink a b c d e f "%a13" h i)]
    [(= a -985) (sink a b c d e f "%a14" h i)]
    [(= a -984) (sink a b c d e f "%a15" h i)]
    [(= a -983) (sink a b c d e f "%a16" h i)]
    [(= a -982) (sink a b c d e f "%a17" h i)]
    [(= a -981) (sink a b c d e f "%a18" h i)]
    [(= a -980) (sink a b c d e f "%a19" h i)]
    [(= a -979) (sink a b c d e f "%a20" h i)]
    [(= a -978) (sink a b c d e f "%a21" h i)]
    [(= a -977) (sink a b c d e f "%a22" h i)]
    [(= a -976) (sink a b c d e f "%a23" h i)]
    [(= a -975) (sink a b c d e f "%a24" h i)]
    [(= a -974) (sink a b c d e f "%a25" h i)]
    [(= a -973) (sink a b c d e f "%a26" h i)]
    [(= a -972) (sink a b c d e f "%a27" h i)]
    [(= a -971) (sink a b c d e f "%a28" h i)]
    [(= a -970) (sink a b c d e f "%a29" h i)]
    [else (sink (+ a 1) (+ b 2) (+ c 3) (+ d 4) (+ e 5) (+ f 6) "%ok!" h i)]))

(define (main) : i64
  (let
    [s1 (dispatch -999 2 3 4 5 6 7 8)]
    [s2 (dispatch 1 2 3 4 5 6 7 8)]
    (if (and (string.eq (& s1) "%alt") (string.eq (& s2) "%ok!"))
      0
      1)))