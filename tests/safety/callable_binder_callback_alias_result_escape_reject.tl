;; #9098: as callable_binder_callback_result_escape_reject, through a let alias
;; of the callback.
(define (use-cb [cb : (-> (& outer i64) (& program i64))]) : (& program i64)
  (let
    [alias cb]
    [x : i64 7]
    (alias (& x))))

(define (main) : i64
  0)