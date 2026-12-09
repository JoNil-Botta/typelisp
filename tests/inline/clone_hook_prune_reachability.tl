;; Inline-test pruning keeps an imported owner's `clone-<name>` hooks that a
;; generated-module import or a top-level `gen-clone` resolves after pruning,
;; including when the stdlib comes from the prebuilt image (#10555).
(import stdlib.test)
(import clone_hook_prune_owner_lib as owner)

(test
  owner-clone-hooks-survive-pruning
  (test.assert-i64-eq (owner.payload-count) 3 "owner clone hooks kept"))