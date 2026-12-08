# ELF partial-link fixtures

`a.in` and `b.in` are the inputs of `src/linker_elf_partial_tests.tl`,
assembled from `a.s.in` and `b.s.in` with GNU as 2.47:

    as -mx86-used-note=no a.s.in -o a.in
    as -mx86-used-note=no b.s.in -o b.in

`dup-group.in`, `dup-plain.in` and `dup-other.in` define one strong `foo` in
a group signed `foo`, in no group, and in a group signed `bar`; they are
assembled the same way from their `.s.in` sources.
