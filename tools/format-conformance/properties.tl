;; Generate source and independent byte oracles from the same grammar choices.
(import stdlib.byte_buf)
(import stdlib.io)
(import stdlib.random)
(import stdlib.str_cat)
(import stdlib.string)
(import stdlib.text_buf)
(import stdlib.vector)
(import (vector.vector String) as strings)

(defstruct Program
  (source strings.Vec)
  (expected strings.Vec)
  (coverage strings.Vec))

(defstruct Literal
  (spelling String)
  (bytes String))

(define (draw! [state : (&mut random.RandomState)] [bound : i64]) : i64
  (let
    [draw (random.next (deref state))]
    (set! (deref state) (random.draw-state draw))
    (% (random.draw-value draw) bound)))

(define (literal! [state : (&mut random.RandomState)]) : Literal
  (match (draw! state 5)
    [0 (Literal "alpha " "alpha ")]
    [1 (Literal "-09_" "-09_")]
    [2 (Literal "\\\"quoted\\\"" "\"quoted\"")]
    [3 (Literal "\\\\path" "\\path")]
    [_ (Literal "\\tZ" "\tZ")]))

(define (render [chunks : (& strings.Vec)]) : String
  (let
    [buf (text_buf.empty)]
    [i : i64 0]
    (while (< i (strings.len chunks))
      (text_buf.append! buf (strings.get chunks i ""))
      (+= i 1))
    (text_buf.render buf)))

(define (write-text [path : String] [contents : String]) : unit
  (io.write-file (& path) (byte_buf.str-as-bytes (& contents))))

(define (positive!
  [program : (&mut Program)]
  [seed : (& str)]
  [id : String]
  [template : String]
  [arguments : (& str)]
  [capture : i64]
  [expected : String]) : unit
  (let
    [label (str_cat.str-cat (string.copy seed) "/" (string.copy (& id)))]
    (strings.push-ref!
      (&mut program.source)
      (str_cat.str-cat
        "  (emit \""
        (string.copy (& label))
        "\\n\")\n"
        "  (let [capture "
        (string.int->string capture)
        "]\n"
        "    (emit (& (format.format \""
        template
        "\""
        (string.copy arguments)
        "))))\n  (emit \"\\n\")\n"))
    (strings.push-ref!
      (&mut program.expected)
      (str_cat.str-cat label "\n" expected "\n"))
    (strings.push-ref!
      (&mut program.coverage)
      (str_cat.str-cat "runtime-success\t" id "\n"))))

(define (negative!
  [program : (&mut Program)]
  [dir : (& str)]
  [id : String]
  [template : String]
  [arguments : (& str)]) : unit
  ;; Keep the call at the same source location as the checked diagnostic
  ;; fixture with this basename so its entire semantic oracle is reusable.
  (write-text
    (str_cat.str-cat (string.copy dir) "/" (string.copy (& id)) ".tl")
    (str_cat.str-cat
      "(import stdlib.format)\n\n(define (main) : i64\n"
      "  (format.format \""
      template
      "\""
      (string.copy arguments)
      ")\n  0)\n"))
  (strings.push-ref!
    (&mut program.coverage)
    (str_cat.str-cat "compile-fail\t" id "\n")))

(define (selector [style : i64]) : String
  (match style
    [0 ""]
    [1 ":?"]
    [2 ":b"]
    [3 ":o"]
    [4 ":x"]
    [_ ":X"]))

;; Small unsigned integer model using positional digits. Decimal and integer
;; Debug share decimal digits here. No macro under test computes an oracle.
(define (digits [value : i64] [base : i64] [alphabet : (& str)]) : String
  (let
    [digit (string.slice alphabet (% value base) 1)]
    (if (< value base)
      digit
      (str_cat.str-cat (digits (/ value base) base alphabet) digit))))

(define (integer-text [style : i64] [value : i64]) : String
  (let
    [base : i64
      (match style
        [2 2]
        [3 8]
        [4 16]
        [5 16]
        [_ 10])]
    [alphabet
      (if (= style 5)
        "0123456789ABCDEF"
        "0123456789abcdef")]
    (digits value base (& alphabet))))

(define (field [name : String] [style : i64]) : String
  (str_cat.str-cat "{" name (selector style) "}"))

(define (generate-seed!
  [program : (&mut Program)]
  [out : (& str)]
  [seed : (& str)]) : unit
  (let
    [dir (str_cat.str-cat (string.copy out) "/" (string.copy seed))]
    [state (random.seed (string.>int seed))]
    [left (literal! (&mut state))]
    [right (literal! (&mut state))]
    [first (+ 16 (draw! (&mut state) 16))]
    [second (+ 32 (draw! (&mut state) 16))]
    [named (+ 48 (draw! (&mut state) 16))]
    [capture (+ 64 (draw! (&mut state) 16))]
    [rotation (draw! (&mut state) 6)]
    [arguments
      (str_cat.str-cat
        " "
        (string.int->string first)
        " "
        (string.int->string second)
        " (format.named named "
        (string.int->string named)
        ")")]
    (set! program.coverage (strings.new))
    (positive! program seed "literal-empty" "" "" 0 "")
    (positive!
      program
      seed
      "literal-text"
      (str_cat.str-cat
        (string.copy (& left.spelling))
        (string.copy (& right.spelling)))
      ""
      0
      (str_cat.str-cat
        (string.copy (& left.bytes))
        (string.copy (& right.bytes))))
    (positive!
      program
      seed
      "escaped-braces"
      (str_cat.str-cat
        (string.copy (& left.spelling))
        "{{"
        (string.copy (& right.spelling))
        "}}{{}}")
      ""
      0
      (str_cat.str-cat
        (string.copy (& left.bytes))
        "{"
        (string.copy (& right.bytes))
        "}{}"))
    ;; Rotate presentations through all six argument positions. In particular,
    ;; the indexed fields must leave the two implicit fields at arguments 0 and 1.
    (let
      [i : i64 0]
      (while (< i 6)
        (let
          [a (% (+ i rotation) 6)]
          [b (% (+ a 1) 6)]
          [c (% (+ a 2) 6)]
          [d (% (+ a 3) 6)]
          [e (% (+ a 4) 6)]
          [f (% (+ a 5) 6)]
          [prefix (literal! (&mut state))]
          (positive!
            program
            seed
            (str_cat.str-cat "selection-" (string.int->string i))
            (str_cat.str-cat
              prefix.spelling
              "{{"
              (field "1" a)
              "}}/"
              (field "" b)
              "/"
              (field "0" c)
              "/"
              (field "" d)
              "/"
              (field "named" e)
              "/"
              (field "capture" f))
            (& arguments)
            capture
            (str_cat.str-cat
              prefix.bytes
              "{"
              (integer-text a second)
              "}/"
              (integer-text b first)
              "/"
              (integer-text c first)
              "/"
              (integer-text d second)
              "/"
              (integer-text e named)
              "/"
              (integer-text f capture))))
        (+= i 1)))
    (let
      [prefix
        (str_cat.str-cat
          (string.copy (& left.spelling))
          "{{"
          (string.copy (& right.spelling))
          "}}")]
      [unknown
        (if (= (draw! (&mut state) 2) 0)
          "q"
          "z")]
      [width (string.int->string (+ 1 (draw! (&mut state) 8)))]
      (negative!
        program
        (& dir)
        "unmatched-open"
        (str_cat.str-cat (string.copy (& prefix)) "{")
        "")
      (negative!
        program
        (& dir)
        "unmatched-close"
        (str_cat.str-cat
          (string.copy (& prefix))
          " }"
          (string.copy (& right.spelling)))
        "")
      (negative!
        program
        (& dir)
        "selector-unknown"
        (str_cat.str-cat (string.copy (& prefix)) "{:" unknown "}")
        " 7")
      (negative!
        program
        (& dir)
        "option-order"
        (str_cat.str-cat
          (string.copy (& prefix))
          "{:"
          (string.copy (& width))
          "+}")
        " 7")
      (negative!
        program
        (& dir)
        "precision-missing"
        (str_cat.str-cat (string.copy (& prefix)) "{:" width ".}")
        " 7")
      (negative!
        program
        (& dir)
        "whitespace-interior"
        (str_cat.str-cat (string.copy (& prefix)) "{name here}")
        ""))
    (write-text
      (str_cat.str-cat dir "/coverage.tsv")
      (render (& program.coverage)))))

(define (main) : i64
  ;; The harness validates seed spellings and creates each seed directory.
  (let
    [count (- (io.arg-count) 2)]
    [out (io.arg 1)]
    [program (Program (strings.new) (strings.new) (strings.new))]
    [i : i64 0]
    (unless (and (>= count 1) (<= count 16)) (io.platform-exit 2))
    (strings.push-ref!
      (&mut program.source)
      "(import stdlib.byte_buf)\n(import stdlib.format)\n(import stdlib.io)\n\n(define (emit [value : (& str)]) : unit\n  (io.stdout-write (byte_buf.str-as-bytes value)))\n\n(define (main) : i64\n")
    (while (< i count)
      (generate-seed! (&mut program) (& out) (& (io.arg (+ i 2))))
      (+= i 1))
    (strings.push-ref! (&mut program.source) "  0)\n")
    (write-text
      (str_cat.str-cat (string.copy (& out)) "/valid.tl")
      (render (& program.source)))
    (write-text
      (str_cat.str-cat out "/valid.expected")
      (render (& program.expected)))
    0))