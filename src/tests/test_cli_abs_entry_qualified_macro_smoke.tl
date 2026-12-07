;; test_cli_abs_entry_qualified_macro_smoke.tl - Runnable smoke for #9233:
;; an entry under a stdlib root names one module whatever its path spelling.
(import test_cli_core_tests as tltest_tests)
(import stdlib.io)

(test
  test-cli-entry-identity-is-spelling-independent
  (unless
    (tltest_tests.tltest-entry-identity-self-test?)
    (io.panic "test CLI entry module identity depends on the entry spelling")))