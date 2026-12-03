;; #7769: dense borrowed argv/env storage keeps order, duplicates, caps and
;; diagnostics; a retained copy never observes later in-place appends; lists
;; join independently scoped text under the shorter lifetime.
(import stdlib.process)
(import stdlib.process_borrowed as pb)
(import stdlib.string)

(define (push-n
  [args : (pb.ProcessBorrowedStringList text)]
  [value : (& text str)]
  [n : i64]) : (pb.ProcessBorrowedStringList text)
  (let
    [out : (pb.ProcessBorrowedStringList text) args]
    [i : i64 0]
    (while (< i n)
      (set! out (pb.args-push out value))
      (set! i (+ i 1)))
    out))

(define (cons-n
  [env : (pb.ProcessBorrowedEnvList text)]
  [name : (& text str)]
  [value : (& text str)]
  [n : i64]) : (pb.ProcessBorrowedEnvList text)
  (let
    [out : (pb.ProcessBorrowedEnvList text) env]
    [i : i64 0]
    (while (< i n)
      (set! out (pb.env-cons name value out))
      (set! i (+ i 1)))
    out))

(define (error-is [error : process.ProcessMaybeString] [expected : (& e str)]) : bool
  (match error
    [(ProcessSomeString message) (string.eq (& message) expected)]
    [(ProcessNoString) false]))

(define (no-error [error : process.ProcessMaybeString]) : bool
  (match error
    [(ProcessSomeString _) false]
    [(ProcessNoString) true]))

(define (main) : i64
  (let
    [exe : String "echo"]
    [pack : String "abcNAMEone two"]
    [a : (& pack str) (string.substring-view (& pack) 0 1)]
    [b : (& pack str) (string.substring-view (& pack) 1 1)]
    [c : (& pack str) (string.substring-view (& pack) 2 1)]
    [name : (& pack str) (string.substring-view (& pack) 3 4)]
    [one : (& pack str) (string.substring-view (& pack) 7 3)]
    [two : (& pack str) (string.substring-view (& pack) 11 3)]
    ;; Empty, single, and multiple entries keep argv order.
    [empty : (pb.ProcessBorrowedStringList pack) (pb.args-empty-like a)]
    (when (!= (pb.args-count (& empty)) 0) (return 1))
    (let
      [abc : (pb.ProcessBorrowedStringList pack)
        (pb.args-append
          (pb.args-push (pb.args-single a) b)
          (pb.args-append empty (pb.args-single c)))]
      (when (!= (pb.args-count (& abc)) 3) (return 2))
      (when (not (string.eq (pb.args-ref (& abc) 0) "a")) (return 3))
      (when (not (string.eq (pb.args-ref (& abc) 1) "b")) (return 4))
      (when (not (string.eq (pb.args-ref (& abc) 2) "c")) (return 5))
      ;; A retained copy does not observe later in-place appends or growth.
      (let
        [prefix : (pb.ProcessBorrowedStringList pack) (pb.args-clone (& abc))]
        [grown : (pb.ProcessBorrowedStringList pack)
          (push-n (pb.args-normalize abc) b 100)]
        (when (!= (pb.args-count (& prefix)) 3) (return 6))
        (when (!= (pb.args-count (& grown)) 103) (return 7))
        (when (not (string.eq (pb.args-ref (& grown) 2) "c")) (return 8))
        (when (not (string.eq (pb.args-ref (& grown) 102) "b")) (return 9))
        (when (not (string.eq (pb.args-ref (& prefix) 2) "c")) (return 10))
        ;; Independently scoped text joins under the shorter lifetime.
        (let
          [inner : String "inner"]
          [joined : (pb.ProcessBorrowedStringList inner)
            (pb.args-append
              (pb.args-clone (& prefix))
              (pb.args-single (& inner)))]
          (when (!= (pb.args-count (& joined)) 4) (return 11))
          (when
            (not (string.eq (pb.args-ref (& joined) 3) "inner"))
            (return 12))
          (when (not (string.eq (pb.args-ref (& joined) 0) "a")) (return 13)))
        (when (!= (pb.args-count (& prefix)) 3) (return 14))))
    ;; Env prepend and append keep override order and duplicate names.
    (let
      [env : (pb.ProcessBorrowedEnvList pack)
        (pb.env-append
          (pb.env-cons name one (pb.env-empty-like name))
          (pb.env-normalize (pb.env-single name two)))]
      [kept : (pb.ProcessBorrowedEnvList pack) (pb.env-clone (& env))]
      [more : (pb.ProcessBorrowedEnvList pack) (pb.env-cons name two env)]
      (when (!= (pb.env-count (& kept)) 2) (return 20))
      (when (not (string.eq (pb.env-value-ref (& kept) 0) "one")) (return 21))
      (when (not (string.eq (pb.env-value-ref (& kept) 1) "two")) (return 22))
      (when (!= (pb.env-count (& more)) 3) (return 23))
      (when (not (string.eq (pb.env-value-ref (& more) 0) "two")) (return 24))
      (when (not (string.eq (pb.env-value-ref (& more) 1) "one")) (return 25))
      (when (not (string.eq (pb.env-name-ref (& more) 2) "NAME")) (return 26))
      ;; Command builders consume and extend in place; accessors return copies.
      (let
        [cmd : (pb.ProcessBorrowedCommand exe pack exe pack exe)
          (pb.command-with-env
            (pb.command-with-env-list
              (pb.command-with-args
                (pb.command (& exe) (pb.args-single a))
                (pb.args-single b))
              more)
            name
            one)]
        [argv-copy : (pb.ProcessBorrowedStringList pack)
          (pb.command-argv (& cmd))]
        [env-copy : (pb.ProcessBorrowedEnvList pack) (pb.command-env (& cmd))]
        [owned : process.ProcessCommand (pb.command-owned (& cmd))]
        [owned-env : process.ProcessEnvList (process.command-env (& owned))]
        (when (!= (pb.args-count (& argv-copy)) 2) (return 27))
        (when (!= (pb.env-count (& env-copy)) 4) (return 28))
        (when
          (not (string.eq (pb.env-value-ref (& env-copy) 0) "one"))
          (return 29))
        (when
          (!= (process.args-count (& (process.command-argv (& owned)))) 2)
          (return 30))
        (when
          (not (string.eq (& (array-ref owned-env.values 0)) "one"))
          (return 31))
        (when
          (not (string.eq (& (array-ref owned-env.values 1)) "two"))
          (return 32))
        (when (not (pb.command-valid? (& cmd))) (return 33))))
    ;; Count caps: exactly the cap is valid, one past it is rejected.
    (let
      [at-cap : (pb.ProcessBorrowedStringList pack)
        (push-n (pb.args-empty-like a) a pb.process-borrowed-storage-max-count)]
      (when (not (no-error (pb.args-validation-error (& at-cap)))) (return 40))
      (let
        [over : (pb.ProcessBorrowedStringList pack) (pb.args-push at-cap a)]
        (when
          (not
            (error-is
              (pb.args-validation-error (& over))
              "process: argument storage limit exceeded"))
          (return 41))
        (match (pb.output (& (pb.command (& exe) over)))
          [(ErrProcessOutput (ProcessInvalidCommand message))
            (when
              (not
                (string.eq
                  (& message)
                  "process: argument storage limit exceeded"))
              (return 42))]
          [_ (return 43)])))
    (let
      [env-cap : (pb.ProcessBorrowedEnvList pack)
        (cons-n
          (pb.env-empty-like name)
          name
          one
          pb.process-borrowed-storage-max-count)]
      (when (not (no-error (pb.env-validation-error (& env-cap)))) (return 44))
      (when
        (not
          (error-is
            (pb.env-validation-error (& (pb.env-cons name one env-cap)))
            "process: environment storage limit exceeded"))
        (return 45)))
    ;; Invalid entries report the first failure in order.
    (let
      [bad : String "B=Xok"]
      [bad-name : (& bad str) (string.substring-view (& bad) 0 3)]
      [ok : (& bad str) (string.substring-view (& bad) 3 2)]
      [env : (pb.ProcessBorrowedEnvList bad)
        (pb.env-cons ok ok (pb.env-single bad-name ok))]
      (when
        (not
          (error-is
            (pb.env-validation-error (& env))
            "process: environment variable name contains '='"))
        (return 46)))
    42))