;; coff-import-lib <exports.def> <out.lib>: write a deterministic Microsoft
;; AMD64 import library (linker_coff_import_library, #7127) for a `.def` file
;; read by linker_pe_def_reader (#7223) and normalized by
;; linker_pe_export_policy (#7125): its LIBRARY statement names the DLL, and an
;; export without an ordinal takes the policy's lowest unused one.
(import linker_coff_import_library as implib)
(import linker_pe_export_policy as policy)
(import stdlib.byte_buf)
(import stdlib.io)
(import stdlib.str_cat_runtime as cat)

(define (main) : i64
  (when
    (!= (io.arg-count) 3)
    (io.print-error "usage: coff-import-lib <exports.def> <out.lib>")
    (return 2))
  (match (policy.def-table
    (& (io.arg 1))
    (& (byte_buf.to-array (io.read-file (io.arg 1)))))
    [(Err why)
      (io.print-error (cat.str-cat "coff-import-lib: " why))
      2]
    [(Ok table)
      (match (implib.write (& table.dll) (& (policy.rows (& table))))
        [(Err why)
          (io.print-error (cat.str-cat "coff-import-lib: " why))
          2]
        [(Ok bytes)
          (io.write-file (& (io.arg 2)) (byte_buf.str-as-bytes (& bytes)))
          0])]))