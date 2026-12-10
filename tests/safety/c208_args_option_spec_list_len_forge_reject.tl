;; #10957: `args.ArgsOptionSpecList.len` is opaque. `option-spec-cons` moves
;; `len` specs out of `rest` through raw pointers, so a forged `len` would read
;; past the array.
(import stdlib.args)

(define (main) : i64
  (let
    [specs : args.ArgsOptionSpecList
      (args.option-spec-cons
        (args.flag-option "a" "a" "")
        (args.option-spec-empty))]
    (set! specs.len 4)
    (match (args.parse-argv
      (args.option-spec-cons (args.flag-option "b" "b" "") specs)
      1)
      [(args.OkArgsParsed _) 0]
      [(args.ErrArgsParsed _) 1])))