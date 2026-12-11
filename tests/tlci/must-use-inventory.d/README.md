# CTFE and TLCI must-use inventory

The semantic lint requires callers to consume a marked value or acknowledge it
with an underscore-prefixed binding. The decisions below cover handwritten
carriers in the owned CTFE and TLCI modules at `c0c01648b`. Each module
section is its own `<slug>.md` file in this directory; add a new file for a
new module rather than extending another.

## Verification

The `compiler-ctfe-must-use-lint` inline test checks a discarded result, an
explicit acknowledgement and the excluded pattern observation through the
typed lint collector.

The `stage2-must-use-metadata-and-abi-codegen` CI gate runs the dedicated lint
transcript. To run it directly, use
`TYPELISP_BIN=target/bootstrap-fixpoint/stage3 scripts/verify-codegen-cases.sh tests/tlci/must-use.cases`.
It exercises actual imported carriers, including a fallible optional lookup,
through source imports and hydrated interfaces. A second lint job verifies an
acknowledgement, a match and an excluded CTFE observation. The TLCI format
corpus separately verifies exact wire bytes and
diagnostics. The existing loader fault matrix covers first-error and
secondary-release handling and revocation of stale copied handles.
