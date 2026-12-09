;; reduce - the case reducer behind `soundness-fuzz --reduce`: the failure
;; oracle of scripts/run-soundness-fuzz.sh run through stdlib process, the
;; failure class a reduction preserves, the mutations it applies to a recorded
;; draw sequence, and the files it writes.
(import stdlib.byte_buf)
(import stdlib.fs)
(import gen)
(import stdlib.io)
(import stdlib.process)
(import stdlib.str_cat)
(import stdlib.string)
(import stdlib.text_buf)
(import stdlib.time)
(import stdlib.vector)
(import (vector.vector String) as svec)
(import (vector.vector i64) as ivec)

;; Every compiler and program run is stopped after 20 s, like the driver's
;; `timeout 20s`; a stopped run reports status 124.
(define run-timeout-ms : i64
  20000)

(defstruct Run
  (status i64)
  (out String)
  (err String))

(defstruct Oracle
  (compiler String)
  (stdlib String)
  (work String))

;; Reduction state. `best` is the shortlex-smallest draw sequence seen whose
;; failing side still has class `target`, and the search continues from it;
;; `smallest` is the case of that class with the fewest failing-side lines
;; (the original until a candidate beats it), which the reducer returns, so
;; a result is never larger than the original even when the budget stops it.
;; `seen` holds the pair texts of rejected candidates.
(defstruct Reduction
  (seed i64)
  (valid-side bool)
  (target String)
  (best gen.Case)
  (smallest gen.Case)
  (seen svec.Vec)
  (tried i64)
  (max-tried i64)
  (deadline i64)
  (exhausted bool))

(define (now-ms) : i64
  (time.ms-or (time.monotonic-ms) 0))

(define (run-argv [exe : (& exe str)] [args : (& args svec.Vec)]) : Run
  (match (process.start
    (process.command (string.copy exe) (process.args-from-string-vec args)))
    [(process.OkProcessChild child)
      (with
        ([live child process.cleanup-process-child])
        (match (process.wait-for (&mut live) run-timeout-ms)
          [(process.ProcessWaitReady output)
            (Run
              (process.output-status (& output))
              (process.output-stdout (& output))
              (process.output-stderr (& output)))]
          [(process.ProcessWaitTimeout late)
            (with
              ([stuck late process.cleanup-process-child])
              (match (process.terminate-and-wait (&mut stuck))
                [(process.OkProcessOutput output)
                  (Run
                    124
                    (process.output-stdout (& output))
                    (process.output-stderr (& output)))]
                [(process.ErrProcessOutput error)
                  (Run 124 "" (process.error-message error))]))]
          [(process.ProcessWaitErr error)
            (Run 125 "" (process.error-message error))]))]
    [(process.ErrProcessChild error) (Run 127 "" (process.error-message error))]))

(define (work-path [o : (& o Oracle)] [name : (& name str)]) : String
  (str_cat.str-cat (string.copy (& o.work)) "/" (string.copy name)))

(define (exe-suffix) : String
  (cfg windows ".exe" ""))

;; `<compiler> <verb> <file> [--opt-level O] --stdlib-root R [-o OUT]`;
;; `opt` and `out` are skipped when empty.
(define (compiler-run
  [o : (& o Oracle)]
  [verb : (& verb str)]
  [file : (& file str)]
  [opt : (& opt str)]
  [out : (& out str)]
  [verify : bool]) : Run
  (let
    [args : svec.Vec (svec.new)]
    (svec.push-ref! (&mut args) (string.copy verb))
    (svec.push-ref! (&mut args) (string.copy file))
    (when verify (svec.push-ref! (&mut args) "--verify-ir"))
    (when
      (> (string.string-length opt) 0)
      (svec.push-ref! (&mut args) "--opt-level")
      (svec.push-ref! (&mut args) (string.copy opt)))
    (svec.push-ref! (&mut args) "--stdlib-root")
    (svec.push-ref! (&mut args) (string.copy (& o.stdlib)))
    (when
      (> (string.string-length out) 0)
      (svec.push-ref! (&mut args) "-o")
      (svec.push-ref! (&mut args) (string.copy out)))
    (run-argv (& o.compiler) (& args))))

(define (write-text [path : (& path str)] [text : (& text str)]) : unit
  (io.write-file path (byte_buf.str-as-bytes text)))

(define (newline-byte) : u8
  (cast 10 : u8))

(define (split-lines [text : (& text str)]) : svec.Vec
  (let
    [lines : svec.Vec (svec.new)]
    [n : i64 (string.string-length text)]
    [start : i64 0]
    (while (< start n)
      (let
        [nl : i64 (string.index-of-byte text start (newline-byte))]
        [end : i64
          (if (< nl 0)
            n
            nl)]
        (svec.push-ref!
          (&mut lines)
          (string.substring text start (- end start)))
        (set! start (+ end 1))))
    lines))

(define (prefix? [text : (& text str)] [prefix : (& prefix str)]) : bool
  (let
    [n : i64 (string.string-length prefix)]
    (and
      (<= n (string.string-length text))
      (string.eq (string.slice-view text 0 n) prefix))))

;; Index of the first `needle` in `text`, or -1.
(define (find [text : (& text str)] [needle : (& needle str)]) : i64
  (let
    [n : i64 (string.string-length needle)]
    [last : i64 (- (string.string-length text) n)]
    [i : i64 0]
    [found : i64 -1]
    (while (and (< found 0) (<= i last))
      (when (string.eq (string.slice-view text i n) needle) (set! found i))
      (+= i 1))
    found))

(define (digit? [c : char]) : bool
  (let
    [b : i64 (cast c : i64)]
    (and (>= b 48) (<= b 57))))

;; The code of the first `error[E...]` in `err` (`E0205`), or "".
(define (first-code [err : (& err str)]) : String
  (let
    [at : i64 (find err "error[E")]
    (if (< at 0)
      ""
      (let
        [start : i64 (+ at 6)]
        [end : i64 (+ at 7)]
        (while (and
          (< end (string.string-length err))
          (digit? (string.string-ref err end)))
          (+= end 1))
        (if (and
          (< end (string.string-length err))
          (= (cast (string.string-ref err end) : i64) 93))
          (string.substring err start (- end start))
          "")))))

;; The line of the first `--> path:line:col` after the first line starting
;; with `error[E`, as text, or "none".
(define (first-error-line [err : (& err str)]) : String
  (let
    [lines : svec.Vec (split-lines err)]
    [n : i64 (svec.len (& lines))]
    [i : i64 0]
    [in-error : bool false]
    [result : String "none"]
    [done : bool false]
    (while (and (not done) (< i n))
      (let
        [line : String (svec.get (& lines) i "")]
        [trimmed : String (string.trim-left (& line))]
        (cond
          [(prefix? (& line) "error[E") (set! in-error true)]
          [(and in-error (prefix? (& trimmed) "--> "))
            (let
              [len : i64 (string.string-length (& trimmed))]
              [end : i64 len]
              [colon : i64 -1]
              [seen : i64 0]
              [j : i64 (- len 1)]
              (while (and (>= j 0) (< seen 2))
                (when
                  (= (cast (string.string-ref (& trimmed) j) : i64) 58)
                  (+= seen 1)
                  (if (= seen 1)
                    (set! end j)
                    (set! colon j)))
                (-= j 1))
              (when
                (and (= seen 2) (> end (+ colon 1)))
                (set!
                  result
                  (string.substring (& trimmed) (+ colon 1) (- end (+ colon 1)))))
              (set! done true))]
          [else unit])
        (+= i 1)))
    result))

;; First 1-based line where `bad` differs from `good`, or 0.
(define (first-diff-line [good : (& good str)] [bad : (& bad str)]) : i64
  (let
    [a : svec.Vec (split-lines good)]
    [b : svec.Vec (split-lines bad)]
    [i : i64 0]
    [found : i64 0]
    (while (and (= found 0) (< i (svec.len (& b))))
      (let
        [left : String (svec.get (& a) i "")]
        [right : String (svec.get (& b) i "")]
        (unless (string.eq (& left) (& right)) (set! found (+ i 1))))
      (+= i 1))
    found))

(define (line-count [text : (& text str)]) : i64
  (let
    [n : i64 0]
    [at : i64 (string.index-of-byte text 0 (newline-byte))]
    (while (>= at 0)
      (+= n 1)
      (set! at (string.index-of-byte text (+ at 1) (newline-byte))))
    n))

(define (num [v : i64]) : String
  (string.int->string v))

(define (crashed? [status : i64]) : bool
  (>= status 124))

;; The driver's verdict on the invalid twin: "rejected" or a failure.
(define (invalid-verdict [o : (& o Oracle)] [c : (& c gen.Case)]) : String
  (let
    [file : String (work-path o "case_bad.tl")]
    (write-text (& file) (& c.bad))
    (let
      [check : Run (compiler-run o "check" (& file) "" "" false)]
      [code : String (first-code (& check.err))]
      [bad-line : i64 (first-diff-line (& c.good) (& c.bad))]
      [err-line : String (first-error-line (& check.err))]
      [good-lines : i64 (line-count (& c.good))]
      [bad-lines : i64 (line-count (& c.bad))]
      (cond
        [(crashed? check.status)
          (str_cat.str-cat "invalid-check-crash:rc=" (num check.status))]
        [(= check.status 0) "ACCEPTED-VIOLATION"]
        [(!= check.status 1)
          (str_cat.str-cat "invalid-check-rc:rc=" (num check.status))]
        [(= (string.string-length (& code)) 0) "invalid-no-diagnostic"]
        [(or (!= bad-lines (+ good-lines 1)) (= bad-line 0))
          (str_cat.str-cat
            "twin-not-one-line:good="
            (num good-lines)
            ",bad="
            (num bad-lines))]
        [(not (string.eq (& code) (& c.code)))
          (str_cat.str-cat
            "reject-wrong-reason:want="
            (string.copy (& c.code))
            "@"
            (num bad-line)
            ",got="
            code
            "@"
            err-line)]
        [else
          (let
            [bin : String (str_cat.str-cat (work-path o "bad") (exe-suffix))]
            [build : Run (compiler-run o "build" (& file) "0" (& bin) false)]
            (cond
              [(crashed? build.status)
                (str_cat.str-cat "invalid-build-crash:rc=" (num build.status))]
              [(!= build.status 1)
                (str_cat.str-cat
                  "invalid-check-build-mismatch:build="
                  (num build.status))]
              [(not (string.eq (& err-line) (& (num bad-line))))
                (str_cat.str-cat
                  "reject-wrong-span:want=@"
                  (num bad-line)
                  ",got=@"
                  err-line)]
              [else "rejected"]))]))))

(define (underscored [text : (& text str)]) : String
  (let
    [buf : text_buf.TextBuf (text_buf.empty)]
    [i : i64 0]
    (while (< i (string.string-length text))
      (let
        [b : i64 (cast (string.string-ref text i) : i64)]
        (text_buf.append!
          buf
          (if (or (= b 32) (= b 9) (= b 10))
            "_"
            (string.substring text i 1))))
      (+= i 1))
    (text_buf.render buf)))

;; The driver's verdict on the valid program: "pass" or a failure.
(define (valid-verdict [o : (& o Oracle)] [c : (& c gen.Case)]) : String
  (let
    [file : String (work-path o "case.tl")]
    (write-text (& file) (& c.good))
    (let
      [check : Run (compiler-run o "check" (& file) "" "" false)]
      [verdict : String "pass"]
      (cond
        [(crashed? check.status)
          (set!
            verdict
            (str_cat.str-cat "valid-check-crash:rc=" (num check.status)))]
        [(!= check.status 0)
          (let
            [code : String (first-code (& check.err))]
            (set!
              verdict
              (str_cat.str-cat
                "VALID-REJECTED:"
                (if (= (string.string-length (& code)) 0)
                  "none"
                  code))))]
        [else unit])
      (let
        [opts : svec.Vec (svec.new)]
        (svec.push-ref! (&mut opts) "0")
        (svec.push-ref! (&mut opts) "2")
        (let
          [k : i64 0]
          (while (and (string.eq (& verdict) "pass") (< k 2))
            (let
              [opt : String (svec.get (& opts) k "")]
              [asm : String
                (work-path
                  o
                  (& (str_cat.str-cat "v" (string.copy (& opt)) ".s")))]
              [ir : Run
                (compiler-run o "compile" (& file) (& opt) (& asm) true)]
              (when
                (!= ir.status 0)
                (set!
                  verdict
                  (str_cat.str-cat
                    "verify-ir-fail:opt="
                    opt
                    ",rc="
                    (num ir.status)))))
            (+= k 1))))
      (let
        [opts : svec.Vec (svec.new)]
        [want : String (str_cat.str-cat (string.copy (& c.expect)) "\n")]
        (svec.push-ref! (&mut opts) "0")
        (svec.push-ref! (&mut opts) "1")
        (svec.push-ref! (&mut opts) "2")
        (svec.push-ref! (&mut opts) "s")
        (let
          [k : i64 0]
          (while (and (string.eq (& verdict) "pass") (< k 4))
            (let
              [opt : String (svec.get (& opts) k "")]
              [bin : String
                (str_cat.str-cat
                  (work-path
                    o
                    (& (str_cat.str-cat "bin" (string.copy (& opt)))))
                  (exe-suffix))]
              [build : Run
                (compiler-run o "build" (& file) (& opt) (& bin) false)]
              (if (!= build.status 0)
                (set!
                  verdict
                  (str_cat.str-cat
                    "build-fail:opt="
                    opt
                    ",rc="
                    (num build.status)))
                (let
                  [run : Run (run-argv (& bin) (& (svec.new)))]
                  (cond
                    [(!= run.status 0)
                      (set!
                        verdict
                        (str_cat.str-cat
                          "runtime-fail:opt="
                          opt
                          ",rc="
                          (num run.status)))]
                    [(not (string.eq (& run.out) (& want)))
                      (set!
                        verdict
                        (str_cat.str-cat
                          "wrong-result:opt="
                          opt
                          ",got="
                          (underscored (& run.out))))]
                    [else unit]))))
            (+= k 1))))
      verdict)))

;; `verdict` without the parts a reduction may change: line numbers and the
;; observed wrong output.
(define (verdict-key [verdict : (& verdict str)]) : String
  (cond
    [(prefix? verdict "reject-wrong-span") "reject-wrong-span"]
    [(prefix? verdict "twin-not-one-line") "twin-not-one-line"]
    [(prefix? verdict "wrong-result")
      (string.substring verdict 0 (find verdict ","))]
    [else
      (let
        [buf : text_buf.TextBuf (text_buf.empty)]
        [i : i64 0]
        [skip : bool false]
        (while (< i (string.string-length verdict))
          (let
            [b : i64 (cast (string.string-ref verdict i) : i64)]
            (cond
              [(= b 64) (set! skip true)]
              [(= b 44) (set! skip false)]
              [else unit])
            (unless skip (text_buf.append! buf (string.substring verdict i 1))))
          (+= i 1))
        (text_buf.render buf))]))

;; The failure class a reduction keeps: the failing side, its verdict key
;; and, for the invalid twin, the injected violation class.
(define (class-key
  [valid-side : bool]
  [verdict : (& verdict str)]
  [c : (& c gen.Case)]) : String
  (if valid-side
    (str_cat.str-cat "valid " (verdict-key verdict))
    (str_cat.str-cat
      "invalid "
      (verdict-key verdict)
      " class="
      (string.copy (& c.class)))))

(define (side-verdict
  [o : (& o Oracle)]
  [valid-side : bool]
  [c : (& c gen.Case)]) : String
  (if valid-side
    (valid-verdict o c)
    (invalid-verdict o c)))

;; Two cases with the same pair text and expectation classify alike.
(define (pair-text [c : (& c gen.Case)]) : String
  (str_cat.str-cat
    (string.copy (& c.expect))
    "\n"
    (string.copy (& c.good))
    (string.copy (& c.bad))))

(define (seen? [r : (& r Reduction)] [text : (& text str)]) : bool
  (let
    [i : i64 0]
    [hit : bool false]
    (while (and (not hit) (< i (svec.len (& r.seen))))
      (set! hit (string.eq (& (svec.get (& r.seen) i "")) text))
      (+= i 1))
    hit))

;; Shortlex order on draw sequences: shorter, then lexicographically smaller.
;; Every accepted candidate is strictly smaller, so a reduction terminates.
(define (shortlex-less? [a : (& a ivec.Vec)] [b : (& b ivec.Vec)]) : bool
  (if (!= (ivec.len a) (ivec.len b))
    (< (ivec.len a) (ivec.len b))
    (let
      [i : i64 0]
      [order : i64 0]
      (while (and (= order 0) (< i (ivec.len a)))
        (let
          [x : i64 (ivec.get a i 0)]
          [y : i64 (ivec.get b i 0)]
          (cond [(< x y) (set! order -1)] [(> x y) (set! order 1)] [else unit]))
        (+= i 1))
      (< order 0))))

;; Mutation passes over the draw sequence.
(define pass-delete : i64
  0)
(define pass-zero : i64
  1)
(define pass-halve : i64
  2)
(define pass-decrement : i64
  3)
(define pass-count : i64
  4)

;; Would `mutate` change the draws [i, i + size)?
(define (applicable?
  [cur : (& cur ivec.Vec)]
  [pass : i64]
  [i : i64]
  [size : i64]) : bool
  (if (or (< i 0) (> (+ i size) (ivec.len cur)))
    false
    (let
      [v : i64 (ivec.get cur i 0)]
      (cond
        [(= pass pass-delete) true]
        [(= pass pass-zero)
          (let
            [j : i64 i]
            [nonzero : bool false]
            (while (< j (+ i size))
              (when (!= (ivec.get cur j 0) 0) (set! nonzero true))
              (+= j 1))
            nonzero)]
        [(= pass pass-halve) (> v 1)]
        [else (> v 0)]))))

;; Delete the draws [i, i + size), zero them, or halve or decrement draw i.
(define (mutate [cur : (& cur ivec.Vec)] [pass : i64] [i : i64] [size : i64]) : ivec.Vec
  (let
    [out : ivec.Vec (ivec.new)]
    [j : i64 0]
    (while (< j (ivec.len cur))
      (let
        [v : i64 (ivec.get cur j 0)]
        [inside : bool (and (>= j i) (< j (+ i size)))]
        (cond
          [(not inside) (ivec.push-ref! (&mut out) v)]
          [(= pass pass-delete) unit]
          [(= pass pass-zero) (ivec.push-ref! (&mut out) 0)]
          [(= pass pass-halve) (ivec.push-ref! (&mut out) (/ v 2))]
          [else (ivec.push-ref! (&mut out) (- v 1))]))
      (+= j 1))
    out))

;; Lines of the failing side of `c`.
(define (side-lines [valid-side : bool] [c : (& c gen.Case)]) : i64
  (line-count
    (if valid-side
      (& c.good)
      (& c.bad))))

;; `c` has the target class: it becomes `best`, and `smallest` when it has
;; fewer failing-side lines, or as many and a shortlex-smaller sequence.
(define (keep! [r : (&mut r Reduction)] [c : gen.Case]) : unit
  (let
    [lines : i64 (side-lines r.valid-side (& c))]
    [least : i64 (side-lines r.valid-side (& r.smallest))]
    (when
      (or
        (< lines least)
        (and
          (= lines least)
          (shortlex-less? (& c.choices) (& r.smallest.choices))))
      (set! r.smallest (copy-case (& c))))
    (set! r.best c)))

(define (copy-case [c : (& c gen.Case)]) : gen.Case
  (gen.Case
    (string.copy (& c.good))
    (string.copy (& c.bad))
    (string.copy (& c.class))
    (string.copy (& c.wrap))
    (string.copy (& c.code))
    (string.copy (& c.expect))
    (gen.copy-choices (& c.choices))))

;; Offer a generated candidate. It is kept when its draws are shortlex
;; smaller than the best case's and its failing side has the target class.
(define (offer! [r : (&mut r Reduction)] [o : (& o Oracle)] [c : gen.Case]) : bool
  (let
    [text : String (pair-text (& c))]
    (cond
      [(not (shortlex-less? (& c.choices) (& r.best.choices))) false]
      [(string.eq (& text) (& (pair-text (& r.best))))
        (keep! r c)
        true]
      [(seen? r (& text)) false]
      [(or (>= r.tried r.max-tried) (>= (now-ms) r.deadline))
        (set! r.exhausted true)
        false]
      [else
        (+= r.tried 1)
        (let
          [verdict : String (side-verdict o r.valid-side (& c))]
          [key : String (class-key r.valid-side (& verdict) (& c))]
          (if (string.eq (& key) (& r.target))
            (begin
              (keep! r c)
              true)
            (begin
              (svec.push-ref! (&mut r.seen) text)
              false)))])))

(define (choices-text [seed : i64] [choices : (& choices ivec.Vec)]) : String
  (let
    [buf : text_buf.TextBuf (text_buf.empty)]
    [i : i64 0]
    (text_buf.append! buf (str_cat.str-cat "seed " (num seed) "\n"))
    (while (< i (ivec.len choices))
      (text_buf.append!
        buf
        (str_cat.str-cat
          (num (ivec.get choices i 0))
          (if (= (% (+ i 1) 20) 0)
            "\n"
            " ")))
      (+= i 1))
    (text_buf.append! buf "\n")
    (text_buf.render buf)))

;; A choices file: the seed, then the draws, as decimal numbers separated by
;; anything else. Returns the numbers in order.
(define (parse-numbers [text : (& text str)]) : ivec.Vec
  (let
    [out : ivec.Vec (ivec.new)]
    [n : i64 (string.string-length text)]
    [i : i64 0]
    [value : i64 0]
    [in-number : bool false]
    (while (<= i n)
      (if (and (< i n) (digit? (string.string-ref text i)))
        (begin
          (set!
            value
            (+ (* value 10) (- (cast (string.string-ref text i) : i64) 48)))
          (set! in-number true))
        (when
          in-number
          (ivec.push-ref! (&mut out) value)
          (set! value 0)
          (set! in-number false)))
      (+= i 1))
    out))

(define (read-text [path : String]) : String
  (byte_buf.to-string (io.read-file path)))

;; The 1-based column of the first non-blank character of line `line`.
(define (line-column [text : (& text str)] [line : i64]) : i64
  (let
    [lines : svec.Vec (split-lines text)]
    [l : String (svec.get (& lines) (- line 1) "")]
    (+
      1
      (-
        (string.string-length (& l))
        (string.string-length (& (string.trim-left (& l))))))))

(define (slug [text : (& text str)]) : String
  (let
    [buf : text_buf.TextBuf (text_buf.empty)]
    [i : i64 0]
    (while (< i (string.string-length text))
      (let
        [b : i64 (cast (string.string-ref text i) : i64)]
        (text_buf.append!
          buf
          (if (= b 45)
            "_"
            (string.substring text i 1))))
      (+= i 1))
    (text_buf.render buf)))

;; The tests/safety/manifest.d row for the reduced case. The invalid twin
;; becomes a check-fail row located at the injected line; a valid program
;; the checker rejects becomes check-ok, any other valid failure run-exit 0.
(define (manifest-row [r : (& r Reduction)] [verdict : (& verdict str)]) : String
  (let
    [c : (& r gen.Case) (& r.smallest)]
    [id : String
      (str_cat.str-cat
        "fuzz_seed"
        (num r.seed)
        "_"
        (slug (& c.class))
        (if r.valid-side
          "_ok"
          "_reject"))]
    [source : String
      (str_cat.str-cat "tests/safety/" (string.copy (& id)) ".tl")]
    (cond
      [(not r.valid-side)
        (let
          [line : i64 (first-diff-line (& c.good) (& c.bad))]
          (str_cat.str-cat
            id
            "|check-fail|"
            (string.copy (& source))
            "|"
            source
            ":"
            (num line)
            ":"
            (num (line-column (& c.bad) line))
            "|error["
            (string.copy (& c.code))
            "]\n"))]
      [(prefix? verdict "VALID-REJECTED")
        (str_cat.str-cat id "|check-ok|" source "|-|-\n")]
      [else (str_cat.str-cat id "|run-exit|" source "|0|-\n")])))

;; Writes reduced.tl (the failing program), twin.tl (the other program of the
;; pair), choices.txt (replayable with --replay-choices), class.txt and
;; manifest.txt into `out-dir`.
(define (write-outputs
  [r : (& r Reduction)]
  [out-dir : (& out-dir str)]
  [verdict : (& verdict str)]
  [summary : (& summary str)]) : unit
  (let
    [dir : String (string.copy out-dir)]
    [c : (& r gen.Case) (& r.smallest)]
    (write-text
      (& (str_cat.str-cat (string.copy (& dir)) "/reduced.tl"))
      (if r.valid-side
        (& c.good)
        (& c.bad)))
    (write-text
      (& (str_cat.str-cat (string.copy (& dir)) "/twin.tl"))
      (if r.valid-side
        (& c.bad)
        (& c.good)))
    (write-text
      (& (str_cat.str-cat (string.copy (& dir)) "/choices.txt"))
      (& (choices-text r.seed (& c.choices))))
    (write-text
      (& (str_cat.str-cat (string.copy (& dir)) "/class.txt"))
      summary)
    (write-text
      (& (str_cat.str-cat (string.copy (& dir)) "/manifest.txt"))
      (& (manifest-row r verdict)))))

;; Creates `path`; an existing directory is fine, and any other failure shows
;; up when the first file is written.
(define (ensure-dir [path : (& path str)]) : unit
  (fs.mkdir-status path)
  unit)