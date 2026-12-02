(import stdlib.git_checkout_unicode17 as unicode)
(import stdlib.test)

(define (assigned? [cp : i64]) : bool
  (match (unicode.status cp)
    [(unicode.Assigned) true]
    [_ false]))

(define (noncharacter? [cp : i64]) : bool
  (match (unicode.status cp)
    [(unicode.Noncharacter) true]
    [_ false]))

(define (unassigned? [cp : i64]) : bool
  (match (unicode.status cp)
    [(unicode.Unassigned) true]
    [_ false]))

(define (span [mapping : unicode.ScalarMapping]) : unicode.ScalarSpan
  (match mapping
    [(unicode.Mapped result) result]
    [_
      (test.assert-true false "expected mapped scalar")
      (unicode.ScalarSpan 0 0)]))

(define (identity? [mapping : unicode.ScalarMapping]) : bool
  (match mapping
    [(unicode.Identity) true]
    [_ false]))

(define (empty? [mapping : unicode.ScalarMapping]) : bool
  (match mapping
    [(unicode.Empty) true]
    [_ false]))

(define (spectrum) : unit
  (test.assert-true
    (and
      (assigned? 0)
      (assigned? 0x377)
      (unassigned? 0x378)
      (unassigned? 0x379)
      (assigned? 0x37a))
    "first Age range and following gap")
  (test.assert-true
    (and
      (assigned? 0xe000)
      (assigned? 0xf8ff)
      (assigned? 0xf0000)
      (assigned? 0xffffd)
      (assigned? 0x100000)
      (assigned? 0x10fffd)
      (unassigned? 0xefffd))
    "private use and supplementary gap")
  (test.assert-true
    (and (assigned? 0x31350) (assigned? 0x33479) (unassigned? 0x3347a))
    "Unicode 17 CJK extension boundary")
  (let
    [cp : i64 0xfdd0]
    (while (<= cp 0xfdef)
      (test.assert-true (noncharacter? cp) "BMP noncharacter block")
      (set! cp (+ cp 1))))
  (test.assert-true
    (and (not (noncharacter? 0xfdcf)) (not (noncharacter? 0xfdf0)))
    "BMP noncharacter edges")
  (let
    [plane : i64 0]
    (while (<= plane 16)
      (let
        [base : i64 (* plane 0x10000)]
        (test.assert-true
          (and
            (not (noncharacter? (+ base 0xfffd)))
            (noncharacter? (+ base 0xfffe))
            (noncharacter? (+ base 0xffff)))
          "noncharacters at each plane end"))
      (set! plane (+ plane 1)))))

(define (folds) : unit
  (test.assert-true
    (and
      (identity? (unicode.nfkc-casefold 0x40))
      (identity? (unicode.nfkc-casefold 0x5b)))
    "boundary of ASCII capital mapping")
  (test.assert-i64-eq
    (unicode.span-at (span (unicode.nfkc-casefold 0x41)) 0)
    0x61
    "first ASCII capital")
  (test.assert-i64-eq
    (unicode.span-at (span (unicode.nfkc-casefold 0x5a)) 0)
    0x7a
    "last ASCII capital")
  (test.assert-true
    (empty? (unicode.nfkc-casefold 0xad))
    "explicit empty soft hyphen")
  (test.assert-true
    (and
      (empty? (unicode.nfkc-casefold 0xe0000))
      (empty? (unicode.nfkc-casefold 0xe0fff))
      (identity? (unicode.nfkc-casefold 0xe1000)))
    "supplementary empty range boundaries")
  (test.assert-i64-eq
    (unicode.span-at (span (unicode.nfkc-casefold 0x10400)) 0)
    0x10428
    "Deseret fold")
  (let
    [result : unicode.ScalarSpan (span (unicode.nfkc-casefold 0xfdfa))]
    [expected : (Array i64 18)
      (array
        0x635
        0x644
        0x649
        0x20
        0x627
        0x644
        0x644
        0x647
        0x20
        0x639
        0x644
        0x64a
        0x647
        0x20
        0x648
        0x633
        0x644
        0x645)]
    [index : i64 0]
    (test.assert-i64-eq (cast result.length : i64) 18 "maximum fold length")
    (while (< index 18)
      (test.assert-i64-eq
        (unicode.span-at result index)
        (array-ref expected index)
        "maximum fold scalar")
      (set! index (+ index 1)))
    (test.assert-i64-eq (unicode.span-at result -1) -1 "negative span index")
    (test.assert-i64-eq (unicode.span-at result 18) -1 "past end of span"))
  (test.assert-i64-eq
    (unicode.span-at (unicode.ScalarSpan 0xffffffff 1) 0)
    -1
    "out-of-pool span"))

(define (canonical) : unit
  (test.assert-i64-eq (unicode.combining-class 0x2ff) 0 "CCC default")
  (test.assert-i64-eq
    (unicode.combining-class 0x300)
    230
    "first CCC range start")
  (test.assert-i64-eq (unicode.combining-class 0x314) 230 "first CCC range end")
  (test.assert-i64-eq (unicode.combining-class 0x315) 232 "next CCC range")
  (test.assert-i64-eq (unicode.combining-class 0x1d16d) 226 "supplementary CCC")
  (let
    [result : unicode.ScalarSpan (span (unicode.decomposition 0xc0))]
    (test.assert-i64-eq
      (cast result.length : i64)
      2
      "first canonical decomposition length")
    (test.assert-i64-eq
      (unicode.span-at result 0)
      0x41
      "first decomposition starter")
    (test.assert-i64-eq
      (unicode.span-at result 1)
      0x300
      "first decomposition mark"))
  (test.assert-true
    (identity? (unicode.decomposition 0xbf))
    "before first canonical decomposition")
  (test.assert-i64-eq
    (unicode.span-at (span (unicode.decomposition 0x2fa1d)) 0)
    0x2a600
    "last canonical decomposition")
  (test.assert-true
    (identity? (unicode.decomposition 0x2fa1e))
    "after last canonical decomposition")
  (test.assert-i64-eq
    (unicode.composition 0x3c 0x338)
    0x226e
    "first composition pair")
  (test.assert-i64-eq
    (unicode.composition 0x41 0x300)
    0xc0
    "included composition")
  (test.assert-i64-eq
    (unicode.composition 0x915 0x93c)
    0
    "excluded U+0958 composition")
  (test.assert-i64-eq
    (unicode.span-at (span (unicode.decomposition 0x958)) 1)
    0x93c
    "excluded composite still decomposes")
  (test.assert-i64-eq
    (unicode.composition 0x16d69 0x16d67)
    0x16d6a
    "last composition pair")
  (test.assert-i64-eq
    (unicode.composition 0x16d69 0x16d68)
    0
    "after last composition pair"))

(define (invalid [cp : i64]) : unit
  (match (unicode.status cp)
    [(unicode.InvalidScalar) unit]
    [_ (test.assert-true false "invalid scalar classification")])
  (match (unicode.nfkc-casefold cp)
    [(unicode.InvalidMapping) unit]
    [_ (test.assert-true false "invalid casefold input")])
  (match (unicode.decomposition cp)
    [(unicode.InvalidMapping) unit]
    [_ (test.assert-true false "invalid decomposition input")])
  (test.assert-i64-eq (unicode.combining-class cp) -1 "invalid CCC input")
  (test.assert-i64-eq
    (unicode.composition cp 0x300)
    -1
    "invalid composition first operand")
  (test.assert-i64-eq
    (unicode.composition 0x41 cp)
    -1
    "invalid composition second operand"))

(define (hangul) : unit
  (test.assert-true
    (and
      (= unicode.hangul-l-base 0x1100)
      (= unicode.hangul-v-base 0x1161)
      (= unicode.hangul-t-base 0x11a7)
      (= unicode.hangul-s-base 0xac00)
      (= unicode.hangul-l-count 19)
      (= unicode.hangul-v-count 21)
      (= unicode.hangul-t-count 28)
      (= unicode.hangul-n-count 588)
      (= unicode.hangul-s-count 11172))
    "all Hangul constants")
  (test.assert-true
    (and
      (unassigned? 0xabff)
      (assigned? 0xac00)
      (assigned? 0xd7a3)
      (unassigned? 0xd7a4))
    "Hangul syllable boundaries")
  (let
    [cp : i64 unicode.hangul-s-base]
    (while (< cp (+ unicode.hangul-s-base unicode.hangul-s-count))
      (test.assert-true
        (identity? (unicode.decomposition cp))
        "algorithmic Hangul has no decomposition row")
      (set! cp (+ cp 1))))
  (test.assert-i64-eq
    (unicode.composition 0x1100 0x1161)
    0
    "algorithmic initial LV")
  (test.assert-i64-eq
    (unicode.composition 0xac00 0x11a8)
    0
    "algorithmic initial LVT")
  (test.assert-i64-eq
    (unicode.composition 0x1112 0x1175)
    0
    "algorithmic final LV")
  (test.assert-i64-eq
    (unicode.composition 0xd788 0x11c2)
    0
    "algorithmic final LVT"))

(define (check) : unit
  (spectrum)
  (folds)
  (canonical)
  (invalid -1)
  (invalid 0xd800)
  (invalid 0xdfff)
  (invalid 0x110000)
  (invalid 0x7fffffffffffffff)
  (hangul))