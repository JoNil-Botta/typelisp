# Compiled Windows resources

Data fixtures for `src/linker_pe_resources_tests.tl`, which reads and merges
them in memory with TypeLisp's PE linker and needs no LLVM tool. Files carry a
`.in` suffix so the repository's `*.obj` ignore rule does not shadow them.

`pe_resource_inputs` in `scripts/lib-pe-resources.sh` writes the resource
scripts and payloads and compiles them with llvm-rc (LLVM 23.1.5). The
`stage2-static-pe-link` gate links the same inputs and compares the result
with lld-link's and, on Windows, through the Win32 resource APIs.

- `app.res.in`: `app.res`. Eight resources: icon and group icon, version data,
  a string table, RCDATA 7 in languages 1033 and 1031, and the type
  `CUSTOM` with the names `BLOB` and 300.
- `tree.res.in`: `tree.res`. The type `ASM` with name 5, and the UTF-8
  code-page `RT_MANIFEST` 1.
- `tree.obj.in`: `llvm-cvtres -machine:x64 -timestamp:0 -out:tree.obj
  tree.res`, the same two resources as a compiled `.rsrc$01` tree whose data
  entries relocate into `.rsrc$02`.

To regenerate, from the repository root:

```sh
mkdir -p target/exp/pe-resources
. scripts/lib-pe-resources.sh
pe_resource_inputs target/exp/pe-resources
llvm-cvtres -machine:x64 -timestamp:0 -out:target/exp/pe-resources/tree.obj target/exp/pe-resources/tree.res
for f in app.res tree.res tree.obj; do
    cp "target/exp/pe-resources/$f" "tests/fixtures/pe-resources/$f.in"
done
```
