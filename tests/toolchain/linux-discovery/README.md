# Recorded Linux driver transcripts

Inputs for `src/tests/toolchain_profile_linux_discovery_import_tests.tl`.
Each `*.transcript` is the exact command row a driver printed for one
fixed-matrix probe (`-###` per output mode with the probe object, or
`-print-search-dirs`), recorded with `env -i LC_ALL=C`:

- `gcc16-*`: Arch Linux GCC 16.2.1 (`-fno-use-linker-plugin`, collect2).
- `clang23-*`: Arch Linux Clang 23.1.5 (`--no-default-config`).
- `ubuntu24-gcc13-*`: Ubuntu 24.04 GCC 13.3.0 (`-fno-use-linker-plugin`,
  collect2 in /usr/libexec, `-z now -z relro`, multiarch
  /usr/lib/x86_64-linux-gnu), recorded in an `ubuntu:24.04` container.

Every absolute path was rewritten to start at `@ROOT@` and the private probe
directory to `@PROBE@`; the tests substitute a fake host tree and probe
directory. `real_host_import.tl` is the `toolchain-discovery-real-host` gate:
it imports the runner's own installed drivers end to end.
