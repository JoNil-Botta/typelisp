(import stdlib.fs_rooted as rooted)

(define (main) : i64
  (with
    ([directory
        (rooted.open-root "." rooted.never-cancelled)
        rooted.drop-directory])
    (with
      ([file
          (rooted.create-file (& directory) "file" rooted.never-cancelled)
          rooted.drop-file])
      (with ([_copy file rooted.drop-file]) 42))))