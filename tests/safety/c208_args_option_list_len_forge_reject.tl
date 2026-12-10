;; #10957: `args.ArgsOptionList.len` is opaque. `option-list-push` moves `len`
;; occurrences out of the old backing through raw pointers when it grows, so a
;; forged `len` would read past the array.
(import stdlib.args)

(define (main) : i64
  (let
    [items : args.ArgsOptionList
      (args.option-list-push
        (args.option-list-empty)
        (args.ArgsOption "a" "" false))]
    (set! items.len 4)
    (let
      [grown : args.ArgsOptionList
        (args.option-list-push items (args.ArgsOption "b" "" false))]
      (args.option-list-count (& grown) "b"))))