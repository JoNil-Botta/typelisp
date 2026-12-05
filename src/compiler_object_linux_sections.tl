(import compiler_object as cobj)

(define (base-name [role : cobj.CompilerObjectSectionKind]) : String
  (match role
    [(Text) ".text"]
    [(Data) ".data"]
    [(Rodata) ".rodata"]
    [(Bss) ".bss"]))

(define (base-format [role : cobj.CompilerObjectSectionKind]) : cobj.CompilerObjectSectionFormat
  (match role
    [(Text) (Elf 1 6)]
    [(Data) (Elf 1 3)]
    [(Rodata) (Elf 1 2)]
    [(Bss) (Elf 8 3)]))