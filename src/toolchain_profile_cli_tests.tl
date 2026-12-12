;; A valid record digest and canonical frame do not establish that the entry
;; belongs to the explicit import store.
(import native_link_manifest_types as n)
(import native_link_manifest_profiles as profiles)
(import native_link_manifest_core as core)
(import native_link_manifest_codec as codec)
(import toolchain_profile_store as store)
(import toolchain_profile_cli as cli)
(import toolchain_profile_revalidate as rv)
(import stdlib.fs)
(import stdlib.io)
(import stdlib.string)
(import stdlib.test)

(define (check-entry [id : String] [mode : String] [expected : String]) : unit
  (let
    [dir
      (match (fs.try-create-temp-dir "typelisp-show")
        [(OkIoString path) path]
        [(ErrIoString why) (io.panic (io.error-message why))])]
    [path (store.entry-path (& dir) (& id) (& mode))]
    [key (store.import-key (& id) (& mode))]
    [profile (profiles.freestanding-profile (n.LinuxX86_64))]
    [limits (core.default-limits)]
    [bindings
      (rv.ToolchainRootBindings
        rv.bindings-version
        (__tl_make-array n.NativeRootBinding 0))]
    (set! profile.id id)
    (set! profile.outputs (__tl_make-array (n.PieExecutable)))
    (match (codec.encode-profile-record (& profile) (& limits.wire))
      [(NativeBytes frame)
        (test.assert-true
          (match (store.save! (& path) (& key) (& frame) (& bindings))
            [(Saved) true]
            [_ false])
          "publish checksummed fixture")]
      [_ (io.panic "cannot encode fixture")])
    (let
      [actual
        (match (cli.show-record (& dir) (& path) true false)
          [(ShowError why) why]
          [(ShowProfile _ _) "listed"])]
      (test.assert-true
        (io.result-unit-ok? (fs.try-remove-file (& path)))
        "remove record")
      (test.assert-true
        (io.result-unit-ok? (fs.try-remove-dir (& dir)))
        "remove directory")
      (test.assert-true (string.eq (& actual) (& expected)) expected))))

(test
  toolchain-show-checks-mode-and-import-key
  (check-entry "linux.pie" "pie" "listed")
  (check-entry "linux.unknown" "unknown" "unknown profile mode")
  (check-entry "linux.static" "static" "unknown profile mode")
  (check-entry "linux.pie" "static" "import key differs")
  (check-entry "linux.pie" "pie.extra" "import key differs"))