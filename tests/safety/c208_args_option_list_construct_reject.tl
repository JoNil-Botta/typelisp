;; #10957: `args.ArgsOptionList` cannot be built outside its module family with
;; a `len` larger than its backing array.
(import stdlib.args)

(define (main) : i64
  (let
    [items : args.ArgsOptionList
      (args.ArgsOptionList (__tl_make-array args.ArgsOption 1) 4)]
    (args.option-list-count (& items) "a")))