(import compiler_coff_asm_codeview as cv)
(import compiler_coff_asm_object as object)
(import compiler_coff_asm_unwind as unwind)
(import compiler_linux_asm_reader as reader)
(import compiler_linux_asm_layout as asm)
(import compiler_linux_asm_resolve as resolve)
(import compiler_asm_abort_rows as rows)
(import compiler_object_coff as coff)
(import compiler_object_archive as archive)
(import stdlib.byte_buf_core as buf)
(import stdlib.iterator)

(define (assemble-windows-image
  [image : (&mut img asm.Image)]
  [unwind-state : (& unwind.Unwind)]
  [codeview-state : (& cv.Debug)]
  [archive? : bool]) : archive.ResultObject
  (when
    (and archive? (> image.table.entries.len archive.max-symbols))
    (return (Err "archive assembly exceeds symbol row limit")))
  (let
    [n image.items.len]
    [raw (__tl_make-array buf.ByteBufBuilder n)]
    [size : i64 (+ 20 (* n 40))]
    (for [i (iterator.range 0 n)]
      (let
        [s (&mut (array-ref image.items.slots i))]
        (try (asm.relax! s i (& image.table)))
        (unless (= s.ty 8) (+= size s.size))
        (when
          (> size coff.compiler-object-coff-max-output-size)
          (return (Err "COFF object exceeds size limit"))))
      (when (= i 0) (rows.after-text! image archive?)))
    (let
      [values (try (resolve.resolve-all image))]
      (for [i (iterator.range 0 n)]
        (set!
          (array-ref raw i)
          (asm.materialize!
            (&mut (array-ref image.items.slots i))
            i
            (& image.table)))
        (try
          (resolve.apply-fields! image i (&mut values) (&mut (array-ref raw i)))))
      (try (unwind.generate! unwind-state image (&mut raw)))
      (try (cv.generate! codeview-state image (& values) (&mut raw)))
      (object.serialize image (& values) raw archive?))))

(define (assemble-windows-x64-object [final-text : (& str)] [archive? : bool]) : archive.ResultObject
  (let
    [parser (reader.new-windows-reader)]
    (try (reader.parse-final! (&mut parser) final-text))
    (assemble-windows-image
      (&mut parser.image)
      (& parser.unwind)
      (& parser.codeview)
      archive?)))

(define (assemble-windows-x64 [final-text : (& str)]) : coff.ResultCompilerObjectCoff
  (let
    [object (try (assemble-windows-x64-object final-text false))]
    (Ok object.bytes)))