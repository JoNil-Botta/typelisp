# Debugging Linux executables

Build an executable with `typelisp build main.tl --debug --opt-level 0` and
open it with GDB. For Linux executable packages, use the package-qualified
function names listed by `info functions`. Package builds can record logical
package paths. Use `set substitute-path` to map the recorded package directory
to the source checkout when GDB needs it.

```text
(gdb) break 'helper.tl::helper/probe'
(gdb) run
(gdb) info args
(gdb) print argument
(gdb) next
```

The Linux in-process assembler emits DWARF 5 for opt-level 0. It uses
`DW_LANG_C` so GDB can evaluate expressions over TypeLisp's primitive
values. Imported functions use their qualified names, such as
`helper.tl::helper/probe`. Use `info functions` to find the full name. The
line table and function entries share the same source-file index. The first
source stop uses the recorded body span.

GDB can inspect integer, Boolean, character and floating-point parameters
with a proven stack home. This covers arguments delivered in registers and
then saved to the frame, as well as arguments delivered on the stack. Use a
function or source breakpoint to stop after the prologue. A breakpoint at the
machine entry can precede parameter initialization. Compiler ABI parameters
carry the DWARF artificial flag.

Named struct parameters use the compiler's canonical field layouts. At a
function breakpoint, use `print argument.field` for a by-value struct and
`print reference->field` for a struct reference or raw pointer. This covers
one-word structs, two-word structs with contiguous or split stack homes, and
by-value structs whose incoming pointer still addresses the source binding's
storage. Pointer fields can refer back to the same struct type. Referent
access in GDB uses the recorded memory address.

A parameter with an unproven home appears unavailable. This includes
move-only parameters, such as `(Box Pair)`, and indirect by-value
parameters copied to separate writable storage. The
location ranges end while the frame is being torn down. Struct members
can describe supported primitives, nested named structs, and pointer-like
types. Other member types are shown as unspecified types. Enum, tuple,
array, view, handle and function layouts, along with additional parameter
locations, remain open under
[#8239](https://github.com/JoNil-Botta/typelisp/issues/8239).
Local variables and lexical scopes are tracked in
[#8238](https://github.com/JoNil-Botta/typelisp/issues/8238).
Optimized debug builds retain line stepping and unwind data. Parameter
locations are available at opt-level 0.

For reproducible source identities, build with
`TYPELISP_REMAP_PATH_PREFIX=/home/me/project=/source` and use
`set substitute-path /source /home/me/project` in GDB. The mapping applies
to the compilation unit, line files and declaration paths.

Run `scripts/verify-debugger-gdb.sh` with `TYPELISP_BIN` pointing to a
bootstrapped compiler. The gate logs its GDB version and checks a linked
executable with GDB, readelf, llvm-dwarfdump and the TypeLisp DWARF scanner.
