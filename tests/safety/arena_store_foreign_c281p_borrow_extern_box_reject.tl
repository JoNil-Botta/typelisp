;; C281 precision: a borrow reaches extern data through a Box dereference; the
;; borrowed place's root is extern data, so the stored function stays E0205.
(import stdlib.string)

(defstruct Hooks
  (on-step (-> i64 i64)))

(define leaked : String
  "")

(define (leak [x : i64]) : i64
  (set! leaked (string.append "leak-" "x"))
  x)

(define (go [f : (CFunc non-null (-> i32 i32))]) : i32
  (f (cast 1 : i32)))

(define (mkf) : (CFunc non-null (-> i32 i32))
  (c-fn-check (ptr-null : (CFunc nullable (-> i32 i32)))))

(defstruct Holder
  (boxed (Box Hooks)))

(extern holder (:symbol "probe_holder") : Holder)

(define (put [r : (&mut Hooks)]) : unit
  (set! r.on-step leak))

(define (main) : i64
  (put (&mut (deref holder.boxed)))
  (with-scratch (go (mkf)))
  0)