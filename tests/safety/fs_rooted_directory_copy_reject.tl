(import stdlib.fs_rooted as rooted)

(define (main) : i64
  (with
    ([directory
        (rooted.open-root "." rooted.never-cancelled)
        rooted.drop-directory])
    (with ([_copy directory rooted.drop-directory]) 42)))