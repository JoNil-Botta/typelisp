;; #11264: a run of `__tl_array-push!` calls costs amortized O(1) arena bytes
;; per push, and `fs.read-dir` on a large directory allocates O(entries).
;; Before the fix every push copied the whole buffer into a fresh arena
;; allocation, so 256Ki byte pushes allocated ~32 GiB and a 20k-entry
;; directory listing peaked in GBs. The byte budgets below are exact arena
;; allocation totals, so they hold on every host and opt level.
(import stdlib.byte_buf_core)
(import stdlib.fs)
(import stdlib.io)
(import stdlib.profile)
(import stdlib.str_cat)
(import stdlib.string)

(defstruct Triple
  (a i64)
  (b i64)
  (c u8))

(define push-count : i64
  262144)
(define dir-entry-count : i64
  20000)

(define (push-byte! [out : (&mut out (__tl_dyn-array u8))] [value : u8]) : unit
  (__tl_array-push! out value))

;; A local array grows in place while nothing else allocates.
(define (local-pushes-ok?) : bool
  (let
    [before : i64 (profile.alloc-total)]
    [a : (__tl_dyn-array u8) (__tl_make-array u8 0)]
    [i : i64 0]
    (while (< i push-count)
      (__tl_array-push! a (cast (bit-and i 255) : u8))
      (set! i (+ i 1)))
    (let
      [spent : i64 (- (profile.alloc-total) before)]
      [ok : bool true]
      [j : i64 0]
      (while (< j push-count)
        (unless
          (= (cast (array-ref a j) : i64) (bit-and j 255))
          (set! ok false))
        (set! j (+ j 1)))
      (and ok (= (array-length a) push-count) (< spent (* 4 1048576))))))

;; The issue's second shape: a builder's slots pushed through `&mut`.
(define (field-pushes-ok?) : bool
  (let
    [before : i64 (profile.alloc-total)]
    [out : byte_buf_core.ByteBufBuilder
      (byte_buf_core.ByteBufBuilder (__tl_make-array u8 0) 0)]
    [i : i64 0]
    (while (< i push-count)
      (push-byte! (&mut out.slots) (cast 65 : u8))
      (set! i (+ i 1)))
    (and
      (= (array-length out.slots) push-count)
      (= (cast (array-ref out.slots (- push-count 1)) : i64) 65)
      (< (- (profile.alloc-total) before) (* 4 1048576)))))

;; Interleaved pushes take the copy path; values and old elements survive.
(define (interleaved-pushes-ok?) : bool
  (let
    [xs : (__tl_dyn-array i64) (__tl_make-array 7 8 9)]
    [ys : (__tl_dyn-array Triple) (__tl_make-array Triple 0)]
    [i : i64 0]
    (while (< i 600)
      (__tl_array-push! xs (* i 3))
      (__tl_array-push! ys (Triple i (- 0 i) (cast (bit-and i 127) : u8)))
      (set! i (+ i 1)))
    (let
      [ok : bool
        (and
          (= (array-length xs) 603)
          (= (array-length ys) 600)
          (= (array-ref xs 0) 7)
          (= (array-ref xs 2) 9))]
      [j : i64 0]
      (while (< j 600)
        (let
          [t : Triple (array-ref ys j)]
          (unless
            (and
              (= (array-ref xs (+ j 3)) (* j 3))
              (= t.a j)
              (= t.b (- 0 j))
              (= (cast t.c : i64) (bit-and j 127)))
            (set! ok false)))
        (set! j (+ j 1)))
      ok)))

(define (entry-name [root : (& root str)] [index : i64]) : String
  (str_cat.str-cat root "/e" (string.int->string index)))

(define (newline-count [text : (& text str)]) : i64
  (let
    [count : i64 0]
    [start : i64 0]
    [done : bool false]
    (while (not done)
      (let
        [at : i64 (string.index-of-byte text start (cast '\n' : u8))]
        (if (< at 0)
          (set! done true)
          (begin
            (set! count (+ count 1))
            (set! start (+ at 1))))))
    count))

;; List a directory this test populates with `dir-entry-count` entries.
(define (read-dir-ok?) : bool
  (let
    [cwd : String (fs.current-dir)]
    [root : String
      (match (fs.try-create-temp-dir-in (& cwd) "array-push-amortized")
        [(OkIoString dir) dir]
        [(ErrIoString _) (io.panic "array_push_amortized: temporary directory")])]
    [i : i64 0]
    (while (< i dir-entry-count)
      (unless
        (= (fs.mkdir-status (& (entry-name (& root) i))) 0)
        (io.panic "array_push_amortized: mkdir"))
      (set! i (+ i 1)))
    (let
      [before : i64 (profile.alloc-total)]
      [listing : String (fs.read-dir (string.copy root))]
      [spent : i64 (- (profile.alloc-total) before)]
      [k : i64 0]
      [removed : i64 0]
      (while (< k dir-entry-count)
        (when
          (= (fs.remove-dir-status (& (entry-name (& root) k))) 0)
          (set! removed (+ removed 1)))
        (set! k (+ k 1)))
      (and
        (= removed dir-entry-count)
        (= (fs.remove-dir-status (& root)) 0)
        (= (newline-count (& listing)) dir-entry-count)
        (< spent (* 32 1048576))))))

(define (main) : i64
  (cond
    [(not (local-pushes-ok?)) 1]
    [(not (field-pushes-ok?)) 2]
    [(not (interleaved-pushes-ok?)) 3]
    [(not (read-dir-ok?)) 4]
    [else 42]))