;; Cross-route contract for conditional branches, including malformed records.
(import compiler_object_windows_sections as coff_sections)
(import compiler_object_linux_sections as elf_sections)
(import stdlib.iterator)
(import stdlib.byte_buf_core as buf)
(import compiler_object as cobj)
(import compiler_object_asm as asm)
(import compiler_object_elf as elf)
(import compiler_object_coff as coff)
(import compiler_object_layout as layout)
(import compiler_tlci_native_image as native)
(import compiler_owned_view as owned_view)
(import stdlib.string)
(import stdlib.str_cat_runtime as str_cat)
(import stdlib.test)

(define (branch-native-layout [image : cobj.CompilerObjectImage]) : native.ResultCompilerTlciNativeLayout
  (let
    [text
      (match (asm.compiler-object-asm-render image)
        [(Ok text) text]
        [(Err message) (return (Err message))])]
    [assembly (try (native.compiler-tlci-native-assemble (& text) false))]
    (native.compiler-tlci-native-layout-image
      (&mut assembly.image)
      (&mut assembly.values))))

(define (branch-i64! [actual : i64] [expected : i64]) : unit
  (test.assert-i64-eq actual expected "branch encoding and relocation"))

(define (branch-image [coff? : bool] [cc : i64] [target : String]) : cobj.CompilerObjectImage
  (let
    [nop (buf.byte-buf-builder-new)]
    [text (cobj.compiler-object-instr-builder-with-capacity 5)]
    [symbols (cobj.compiler-object-symbol-builder-with-capacity 2)]
    [relocations (cobj.compiler-object-relocation-builder-with-capacity 2)]
    [data (cobj.compiler-object-data-record-builder-with-capacity 0)]
    (layout.compiler-object-layout-push-hex! (&mut nop) "90")
    (for [index (iterator.range 0 2)]
      (let
        [label : String
          (if (= index 0)
            "begin"
            "end")]
        [destination : String
          (if (= index 0)
            (string.copy (& target))
            "begin")]
        (set!
          symbols
          (cobj.compiler-object-symbol-builder-push
            symbols
            (Symbol
              (string.copy (& label))
              (Local)
              (Function)
              (Some cobj.text-id))))
        (set!
          relocations
          (cobj.compiler-object-relocation-builder-push
            relocations
            (Relocation
              cobj.text-id
              (string.copy (& label))
              (Branch)
              (string.copy (& destination)))))
        (set! text (cobj.compiler-object-instr-builder-push text (Label label)))
        (set!
          text
          (cobj.compiler-object-instr-builder-push text (Jcc cc destination)))
        (when
          (= index 0)
          (set!
            text
            (cobj.compiler-object-instr-builder-push
              text
              (Bytes (buf.byte-buf-builder-finish-string (& nop))))))))
    (cobj.CompilerObjectImage
      (cobj.compiler-object-section-builder-finish
        (cobj.compiler-object-section-builder-push
          (cobj.compiler-object-section-builder-with-capacity 1)
          (if coff?
            (coff_sections.windows-base-section
              (Text)
              (cobj.compiler-object-data-record-builder-finish data)
              (cobj.compiler-object-instr-builder-finish text))
            (elf_sections.linux-base-section
              (Text)
              (cobj.compiler-object-data-record-builder-finish data)
              (cobj.compiler-object-instr-builder-finish text)))))
      (cobj.compiler-object-symbol-builder-finish symbols)
      (cobj.compiler-object-relocation-builder-finish relocations))))

(define (branch-bytes! [bytes : (& bytes str)] [offset : i64] [cc : i64]) : unit
  (branch-i64! (layout.compiler-object-layout-u8-at bytes offset) 0x0f)
  (branch-i64!
    (layout.compiler-object-layout-u8-at bytes (+ offset 1))
    (+ 0x80 cc))
  (branch-i64! (layout.compiler-object-layout-u32-at bytes (+ offset 2)) 0))

(test
  conditional-branch-encodings
  (let
    [mnemonics : (__tl_dyn-array String)
      (__tl_make-array
        "jo"
        "jno"
        "jb"
        "jae"
        "je"
        "jne"
        "jbe"
        "ja"
        "js"
        "jns"
        "jp"
        "jnp"
        "jl"
        "jge"
        "jle"
        "jg")]
    (for [cc (iterator.range 0 16)]
      (let
        [image : cobj.CompilerObjectImage (branch-image false cc "end")]
        (match (asm.compiler-object-asm-render
          (owned_view.compiler-owned-shared-view image))
          [(Err message) (test.assert-true false message)]
          [(Ok text)
            (test.assert-true
              (string.eq
                text
                (str_cat.str-cat
                  "\n.text\n    .balign 16\nbegin:\n    "
                  (str_cat.str-cat
                    (string.copy (array-ref mnemonics cc))
                    (str_cat.str-cat
                      " end\n    .byte 0x90\nend:\n    "
                      (str_cat.str-cat
                        (string.copy (array-ref mnemonics cc))
                        " begin\n\n")))))
              "all condition mnemonics preserve both targets")])
        (match (elf.compiler-object-elf-render image)
          [(Err message) (test.assert-true false message)]
          [(Ok bytes)
            (let
              [text : i64 (elf.compiler-object-elf-section-field bytes 1 24)]
              [relocs : i64
                (elf.compiler-object-elf-section-field
                  bytes
                  (+ image.sections.len 1)
                  24)]
              (for [index (iterator.range 0 2)]
                (branch-bytes! bytes (+ text (* index 7)) cc)
                (branch-i64!
                  (elf.compiler-object-elf-rela-target-offset-at
                    bytes
                    relocs
                    index)
                  (+ 2 (* index 7)))
                (branch-i64!
                  (elf.compiler-object-elf-rela-type-at bytes relocs index)
                  2)
                (branch-i64!
                  (layout.compiler-object-layout-u32-at
                    bytes
                    (+ relocs (+ (* index 24) 12)))
                  (elf.compiler-object-elf-symbol-index
                    image
                    (&
                      (if (= index 0)
                        "end"
                        "begin"))))
                (test.assert-true
                  (elf.compiler-object-elf-rela-addend-rel32?
                    bytes
                    relocs
                    index)
                  "ELF branch addend is -4")))])
        (match (coff.compiler-object-coff-render
          (& (branch-image true cc "end")))
          [(Err message) (test.assert-true false message)]
          [(Ok bytes)
            (let
              [text : i64 (layout.compiler-object-layout-u32-at bytes 40)]
              [relocs : i64 (layout.compiler-object-layout-u32-at bytes 44)]
              (for [index (iterator.range 0 2)]
                (let
                  [record : i64 (+ relocs (* index 10))]
                  (branch-bytes! bytes (+ text (* index 7)) cc)
                  (branch-i64!
                    (layout.compiler-object-layout-u32-at bytes record)
                    (+ 2 (* index 7)))
                  (branch-i64!
                    (layout.compiler-object-layout-u32-at bytes (+ record 4))
                    (coff.compiler-object-coff-symbol-index
                      image
                      (&
                        (if (= index 0)
                          "end"
                          "begin"))))
                  (branch-i64!
                    (layout.compiler-object-layout-u16-at bytes (+ record 8))
                    4))))])
        (match (branch-native-layout image)
          [(Err message) (test.assert-true false message)]
          [(Ok image-layout)
            (branch-i64!
              (cast (array-ref image-layout.bytes 0) : i64)
              (+ 0x70 cc))
            (branch-i64! (cast (array-ref image-layout.bytes 1) : i64) 1)
            (branch-i64!
              (cast (array-ref image-layout.bytes 3) : i64)
              (+ 0x70 cc))
            (branch-i64! (cast (array-ref image-layout.bytes 4) : i64) 0xfb)])))))

(test
  conditional-branch-rejections
  (let
    [codes : (__tl_dyn-array i64)
      (__tl_make-array -1 16 256 9223372036854775807 4)]
    (for [index (iterator.range 0 5)]
      (let
        [image : cobj.CompilerObjectImage
          (branch-image
            false
            (array-ref codes index)
            (if (= index 4)
              "missing"
              "end"))]
        (if (< index 4)
          (test.assert-true
            (match (asm.compiler-object-asm-render
              (owned_view.compiler-owned-shared-view image))
              [(Err _) true]
              [_ false])
            "assembly rejects invalid condition codes")
          unit)
        (test.assert-true
          (match (elf.compiler-object-elf-render image)
            [(Err _) true]
            [_ false])
          "ELF rejects invalid codes and missing symbols")
        (test.assert-true
          (match (coff.compiler-object-coff-render
            (&
              (branch-image
                true
                (array-ref codes index)
                (if (= index 4)
                  "missing"
                  "end"))))
            [(Err _) true]
            [_ false])
          "COFF rejects invalid codes and missing symbols")
        (test.assert-true
          (match (branch-native-layout image)
            [(Err _) true]
            [_ false])
          "TLCI rejects invalid codes and missing symbols")))))