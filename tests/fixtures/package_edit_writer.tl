;; Exercise the edit API without adding a public package mutation command.
(import compiler_load as load)
(import package_lock_core as edit)
(import package_lock_controls_core as controls)
(import stdlib.byte_buf)
(import stdlib.fs)
(import stdlib.io)
(import stdlib.string)

(define (main) : i64
  (let
    [lock : String (fs.path-join (& (io.arg 1)) "typelisp.lock")]
    [manifest : String (byte_buf.to-string (io.read-file (io.arg 2)))]
    [lock-input : String (io.arg 3)]
    [present : bool (not (string.eq (& lock-input) "-"))]
    [text : String
      (if present
        (byte_buf.to-string (io.read-file lock-input))
        "")]
    (match (edit.package-lock-transaction-read lock)
      [(Err message)
        (io.print-error message)
        1]
      [(Ok snapshot)
        (match (edit.package-edit-commit
          (& (controls.capture (& (fs.current-dir))))
          (& snapshot)
          manifest
          text
          present
          load.compiler-load-validate-package-edit
          edit.package-lock-validate-source)
          [(Err message)
            (io.print-error message)
            1]
          [(Ok _) 0])])))