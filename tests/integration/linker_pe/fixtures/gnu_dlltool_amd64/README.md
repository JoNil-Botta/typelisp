# GNU dlltool-topology AMD64 import library

GNU binutils `dlltool` is not available on the project's toolchains, so these
fixtures rebuild its x86-64 output shape (#11108). They are checked-in data:
no test or CI gate runs the recipe below. Objects, archives and assembly carry
a `.in` suffix so the repository's `*.o`, `*.a` and `*.s` ignore rules do not
shadow them; the commands write the unsuffixed names.

`libexample.a.in` imports three exports of `example.dll`: `Func` (code, by
name, hint 3), `Data` (data, by name, hint 2) and `Ord` (code, ordinal 7).

- `gnuex_s00001.o.in`, `gnuex_s00002.o.in`, `gnuex_s00003.o.in`: one
  per-symbol member each, written byte for byte by the generator below. It
  follows `make_one_lib_file` in binutils `binutils/dlltool.c` for
  `pe-x86-64`: sections `.text .data .bss .idata$7 .idata$5 .idata$4
  .idata$6`; seven aux-free `C_STAT` section symbols, then the public thunk
  symbol (code only), `__imp_<name>` in `.idata$5` and the undefined head
  symbol; a `.text` `jmp *0(%rip)` thunk with an `IMAGE_REL_AMD64_REL32`
  against `.idata$5`; an `.idata$7` `ADDR32NB` to the head symbol; and
  `.idata$5`/`.idata$4` slots that are `ADDR32NB` to `.idata$6` (a u16 hint,
  the name, NUL, even padding) or hold the ordinal with bit 63 set.
- `gnuex_h.o.in`, `gnuex_t.o.in`: dlltool assembles its head and tail from
  text (`make_head`, `make_tail`); `src/gnuex_h.s.in` and `src/gnuex_t.s.in`
  are that text for this library, assembled with LLVM 23.1.5:
  `llvm-mc -triple x86_64-w64-windows-gnu -filetype=obj gnuex_h.s -o gnuex_h.o`
  (and likewise for `gnuex_t`).
- `libexample.a.in`: `llvm-ar --format=gnu rcsD libexample.a gnuex_h.o
  gnuex_s00001.o gnuex_s00002.o gnuex_s00003.o gnuex_t.o` (one `/` index, as
  dlltool writes).
- `gnu-start.bin`: `clang --target=x86_64-pc-windows-msvc -c gnu-start.s -o
  gnu-start.bin` from `src/gnu-start.s.in`; it calls `Func` and `Ord` and
  loads `__imp_Data`.

`lld-link /entry:_tl_start /subsystem:console /nodefaultlib gnu-start.bin
libexample.a` links these inputs, and `llvm-readobj --coff-imports` on the
image lists `example.dll` with `Func (3)`, `Data (2)` and ordinal `(7)`.

Generator (`python3 -I gen.py` writes the three `gnuex_s*.o`):

```python
# Per-symbol import members as binutils dlltool's make_one_lib_file writes them
# for pe-x86-64: seven sections, aux-free C_STAT section symbols, then the
# public thunk symbol (code only), __imp_<name> and the undefined head symbol.
import struct, sys

def member(public, import_name, hint, ordinal, code, head):
    secs = []  # name, data, relocs [(offset, symbol, type)], flags
    text = bytes([0xff, 0x25, 0, 0, 0, 0, 0x90, 0x90]) if code else b""
    secs.append([".text", text, [(2, 4, 4)] if code else [], 0x60300020])
    secs.append([".data", b"", [], 0xc0300040])
    secs.append([".bss", b"", [], 0xc0300080])
    secs.append([".idata$7", bytes(4), [(0, 9 if code else 8, 3)], 0xc0300040])
    if ordinal:
        slot = struct.pack("<Q", ordinal | (1 << 63))
        secs.append([".idata$5", slot, [], 0xc0400040])
        secs.append([".idata$4", slot, [], 0xc0400040])
        secs.append([".idata$6", b"", [], 0xc0200040])
    else:
        secs.append([".idata$5", bytes(8), [(0, 6, 3)], 0xc0400040])
        secs.append([".idata$4", bytes(8), [(0, 6, 3)], 0xc0400040])
        name = struct.pack("<H", hint) + import_name.encode() + b"\0"
        if len(name) % 2: name += b"\0"
        secs.append([".idata$6", name, [], 0xc0200040])
    syms = [(s[0], i + 1, 3) for i, s in enumerate(secs)]
    if code: syms.append((public, 1, 2))
    syms += [("__imp_" + public, 5, 2), (head, 0, 2)]
    strtab = b""
    def sym_name(n):
        nonlocal strtab
        b = n.encode()
        if len(b) <= 8: return b.ljust(8, b"\0")
        off = 4 + len(strtab); strtab += b + b"\0"
        return struct.pack("<II", 0, off)
    pos = 20 + 40 * len(secs)
    for s in secs:
        s.append(pos if s[1] else 0); pos += len(s[1])
    for s in secs:
        s.append(pos if s[2] else 0); pos += 10 * len(s[2])
    out = struct.pack("<HHIIIHH", 0x8664, len(secs), 0, pos, len(syms), 0, 0)
    for name, data, relocs, flags, raw, rel in secs:
        out += name.encode().ljust(8, b"\0") + struct.pack("<IIIIIIHHI", 0, 0, len(data), raw, rel, 0, len(relocs), 0, flags)
    for s in secs: out += s[1]
    for s in secs:
        for off, sym, kind in s[2]: out += struct.pack("<IIH", off, sym, kind)
    for name, sec, storage in syms:
        out += sym_name(name) + struct.pack("<IhHBB", 0, sec, 0, storage, 0)
    return out + struct.pack("<I", 4 + len(strtab)) + strtab

head = "_head_libexample_a"
for path, args in [("gnuex_s00001.o", ("Func", "Func", 3, 0, True)),
                   ("gnuex_s00002.o", ("Data", "Data", 2, 0, False)),
                   ("gnuex_s00003.o", ("Ord", "", 0, 7, True))]:
    open(path, "wb").write(member(*args, head))
```

| Artifact | SHA-256 |
| --- | --- |
| gnuex_h.o.in | `9d700804fa052624ecb89184deb70d9e562ebe4ac4711fc3191b069e9e47323d` |
| gnuex_s00001.o.in | `d6e109b65d19c5d26c73509a8df93f97ce86750a62969c6f9499ddc21df036db` |
| gnuex_s00002.o.in | `051104db7230e841ade2098e7ed818d362022747a6ea98cd0bf7c7d1d4b87bb2` |
| gnuex_s00003.o.in | `8fe81b530e5eaa62d70f16feaa4d1b3714a9e310e982c42e4ed4e17ef2906391` |
| gnuex_t.o.in | `1bcf14bbcbfcfc957132f5885e006e63f495a4d57427caca49c09f3c3831c560` |
| libexample.a.in | `ed72ab9769437040a042f29ec588eacf5792c3c9db043ae4d8cae5bb22117afe` |
| gnu-start.bin | `caec2ba67e15fe2e3d478144ef4f38a87cbfa645aee23635b65356cac864f01c` |
