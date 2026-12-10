;; #10957: lists emitted by `dense_list.compiler-dense-list-operations` are
;; declared by the caller, so `len` can be a public field. The generated `get`
;; and `append-from` bound their raw reads by the backing capacity too, so a
;; forged `len` yields the fallback instead of reading past the array.
(import stdlib.dense_list)

(defstruct C208DenseList
  (slots (__tl_dyn-array i64))
  (len i64))

(dense_list.compiler-dense-list-operations
  i64
  C208DenseList
  c208-dense-list
  caller-provided-fallback
  zero-capacity
  c208-dense-list-unused-shared-zero-storage
  len
  append-from)

(define (main) : i64
  (let
    [small : C208DenseList (c208-dense-list-with-capacity 1)]
    [neighbour : C208DenseList (c208-dense-list-with-capacity 1)]
    [out : C208DenseList (c208-dense-list-new)]
    (c208-dense-list-push (&mut small) 19)
    (c208-dense-list-push (&mut neighbour) 13)
    (set! small.len 4)
    (c208-dense-list-append-from (&mut out) (& small) 0)
    (if (and
      (= (c208-dense-list-get (& small) 0 0) 19)
      (= (c208-dense-list-get (& small) 1 23) 23)
      (= (c208-dense-list-get (& small) 3 23) 23)
      (= (c208-dense-list-len (& out)) 1)
      (= (c208-dense-list-get (& out) 0 0) 19))
      42
      1)))