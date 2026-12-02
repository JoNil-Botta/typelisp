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

GDB can inspect integer, Boolean and character formals with a proven scalar
stack home while the frame holds that value. This covers arguments delivered
in registers and then saved to the frame, as well as arguments delivered on
the stack. An instruction breakpoint at the machine entry can precede
parameter initialization. Use a function or source breakpoint to stop after
the prologue. A parameter with an unproven home, an unsupported type, or a
value materialized into separate storage can appear unavailable. Compiler
ABI parameters carry the DWARF artificial flag.

Local variables, lexical scopes and aggregate layouts are future work
tracked in [#8238](https://github.com/JoNil-Botta/typelisp/issues/8238).
Optimized debug builds retain line stepping and unwind data. Scalar
parameter locations are available at opt-level 0.

For reproducible source identities, build with
`TYPELISP_REMAP_PATH_PREFIX=/home/me/project=/source` and use
`set substitute-path /source /home/me/project` in GDB. The mapping applies
to the compilation unit, line files and declaration paths.

Run `scripts/verify-debugger-gdb.sh` with `TYPELISP_BIN` pointing to a
bootstrapped compiler. The gate logs its GDB version and checks a linked
executable with GDB, readelf, llvm-dwarfdump and the TypeLisp DWARF scanner.
