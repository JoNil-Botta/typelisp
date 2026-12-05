;; compiler_object_coff_overflow_fixture.tl - assemble the bounded extended-count
;; COFF fixture consumed by scripts/verify-coff-relocation-overflow.sh.
(import compiler_assemble_windows_x64 as asm)
(import stdlib.byte_buf)
(import stdlib.byte_buf_core as buf)
(import stdlib.io)
(import stdlib.iterator)

;; One ADDR64 relocation per `.quad`: 0xffff in .data and 0x10000 in .rdata,
;; so both sections need the extended relocation count.
(define (push-section!
  [out : (&mut buf.ByteBufBuilder)]
  [directive : String]
  [count : i64]) : unit
  (buf.byte-buf-builder-append-string out directive)
  (for [_ (iterator.range 0 count)]
    (buf.byte-buf-builder-append-string out ".quad ext\n")))

(define (main) : i64
  (if (< (io.arg-count) 2)
    (begin
      (io.print-error
        "compiler-object-coff-overflow-fixture: expected output path")
      2)
    (let
      [out (buf.byte-buf-builder-with-capacity 1400000)]
      (push-section! (&mut out) ".data\n" 0xffff)
      (push-section! (&mut out) ".section .rdata,\"dr\"\n" 0x10000)
      (let
        [text (buf.byte-buf-builder-finish-string (& out))]
        (match (asm.assemble-windows-x64 (& text))
          [(Ok bytes)
            (io.write-file (io.arg 1) (byte_buf.str-as-bytes (& bytes)))
            0]
          [(Err message)
            (io.print-error message)
            1])))))