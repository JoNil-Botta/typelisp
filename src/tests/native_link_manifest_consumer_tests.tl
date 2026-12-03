(import native_link_manifest_types as n)
(import native_link_manifest_profiles as profiles)
(import native_link_manifest_windows_imports as windows_imports)
(import native_link_manifest_core as manifest)
(import linker_elf_static as elf)
(import linker_pe_imports as pe)
(import linker_static_graph as graph)
(import stdlib.test)
(import stdlib.string)
(import stdlib.iterator)

(test
  native-link-closed-elf-production-plan
  (let
    [profile (profiles.freestanding-profile (n.LinuxX86_64))]
    [limits (manifest.default-limits)]
    (match (elf.closed-plan
      (& profile)
      true
      (elf.compiler-link-origins)
      (& limits))
      [(Err reason) (test.assert-true false reason)]
      [(Ok plan)
        (let
          [semantic (n.NativeLinkSemanticInput plan profile)]
          [checked
            (manifest.classify
              (& semantic)
              (manifest.InternalBackend)
              (& limits))]
          (test.assert-true
            checked.validation.ok
            "production plan must be admitted")
          (test.assert-true
            (match (& (array-ref semantic.manifest.events 0).payload)
              [(n.FileInput path)
                (and
                  (string.eq (& path.relative) "program.o")
                  (match path.kind
                    [(n.ObjectFile) true]
                    [_ false]))]
              [_ false])
            "the generated object leads the link")
          (let
            [event : (& semantic n.NativeLinkEvent)
              (& (array-ref semantic.manifest.events 1))]
            (test.assert-true
              (and
                (match event.provenance
                  [(n.CompilerRuntimeOrigin role _)
                    (string.eq (& role) "typelisp.hydrated-stdlib")]
                  [_ false])
                (match event.payload
                  [(n.FileInput path)
                    (and
                      (string.eq (& path.relative) "archive.a")
                      (match path.kind
                        [(n.StaticArchiveFile) true]
                        [_ false]))]
                  [_ false]))
              "the optional hydrated archive follows with runtime provenance"))
          (test.assert-true
            (match (& (array-ref semantic.manifest.events 7).payload)
              [(n.Control (n.DebugControl debug))
                (match debug.build-id
                  [(n.ContentBuildId) true]
                  [_ false])]
              [_ false])
            "the existing ELF content build ID is explicit"))])))

(test
  native-link-closed-plan-rejects-mutated-reserved-profile
  (let
    [profile (profiles.freestanding-profile (n.LinuxX86_64))]
    [limits (manifest.default-limits)]
    (set! profile.debug.build-id (n.NoBuildId))
    (match (elf.closed-plan
      (& profile)
      false
      (elf.compiler-link-origins)
      (& limits))
      [(Err reason) (test.assert-true false reason)]
      [(Ok plan)
        (let
          [semantic (n.NativeLinkSemanticInput plan profile)]
          [checked (manifest.validate (& semantic) (& limits))]
          (test.assert-true
            (and
              (not checked.ok)
              (= checked.count 2)
              (string.eq
                (& (array-ref checked.diagnostics 0).field)
                "manifest.profile.content")
              (string.eq
                (& (array-ref checked.diagnostics 1).field)
                "profile.builtin"))
            "admission verifies the supplied profile against both reserved bindings"))])))

(test
  native-link-pe-providers-are-live-demand-only
  (let
    [state (pe.new)]
    [g (graph.new)]
    (test.assert-i64-eq state.rows.len 0 "availability does not emit imports")
    (test.assert-i64-eq state.dlls.len 0 "availability does not emit DLLs")
    (test.assert-true
      (match (pe.builtin! (&mut g) (&mut state) "GetFileInformationByHandle")
        [(Ok) true]
        [_ false])
      "locked checkout verification resolves its file identity import from kernel32")
    (test.assert-true
      (match (pe.builtin! (&mut g) (&mut state) "GetConsoleCP")
        [(Ok) true]
        [_ false])
      "publication cancellation resolves the console code page")
    (test.assert-true
      (match (pe.builtin! (&mut g) (&mut state) "__imp_SetConsoleCtrlHandler")
        [(Ok) true]
        [_ false])
      "publication cancellation resolves the console handler")
    (test.assert-true
      (match (pe.builtin! (&mut g) (&mut state) "__imp_NtCreateFile")
        [(Ok) true]
        [_ false])
      "the ntdll ABI fixture binding survives")
    (test.assert-true
      (match (pe.builtin!
        (&mut g)
        (&mut state)
        "intentionally_missing_pe_symbol")
        [(Err _) state.needs-host]
        [_ false])
      "unknown symbols still require the host")
    (test.assert-i64-eq
      state.rows.len
      4
      "only the four demanded imports were emitted")
    (test.assert-i64-eq state.dlls.len 2 "both demanded DLLs were emitted")
    (test.assert-true
      (and
        (string.eq (& (array-ref state.dlls.slots 0)) "kernel32.dll")
        (string.eq (& (array-ref state.dlls.slots 1)) "ntdll.dll")
        (= (array-ref state.rows.slots 0).dll 0)
        (= (array-ref state.rows.slots 1).dll 0)
        (= (array-ref state.rows.slots 2).dll 0)
        (= (array-ref state.rows.slots 3).dll 1))
      "named imports use their exact DLL providers")))

(test
  native-link-pe-unknown-providers-are-unresolved
  (let
    [imports
      (windows_imports.windows-system-imports-from-bindings
        "windows-x86_64\tKernelProbe\tfunction\tkernel32.lib\talways
windows-x86_64\tNtProbe\tfunction\tntdll.lib\talways
windows-x86_64\tUnknownProbe\tfunction\tadvapi32.lib\talways
windows-x86_64\tEmptyProbe\tfunction\t\talways
")]
    [filtered (pe.new-with-providers (& imports))]
    [untrusted (__tl_make-array n.SystemImport 2)]
    [g (graph.new)]
    (test.assert-i64-eq
      (array-length imports)
      (+
        (array-length (windows_imports.windows-system-imports-from-bindings ""))
        2)
      "only exact Windows library providers enter the profile")
    (test.assert-true
      (and
        (string.eq (& (array-ref imports 0).dll) "kernel32.dll")
        (string.eq (& (array-ref imports 1).dll) "ntdll.dll"))
      "both supported provider names remain exact")
    (for [i (iterator.range 0 2)]
      (let
        [name : String
          (if (= i 0)
            "UnknownProbe"
            "EmptyProbe")]
        (test.assert-true
          (match (pe.builtin! (&mut g) (&mut filtered) (& name))
            [(Err _) filtered.needs-host]
            [_ false])
          "unsupported runtime libraries stay unresolved")))
    (set!
      (array-ref untrusted 0)
      (n.SystemImport "UnknownProbe" "advapi32.dll"))
    (set! (array-ref untrusted 1) (n.SystemImport "EmptyProbe" ""))
    (let
      [state (pe.new-with-providers (& untrusted))]
      (for [i (iterator.range 0 2)]
        (test.assert-true
          (match (pe.builtin!
            (&mut g)
            (&mut state)
            (& (array-ref untrusted i).symbol))
            [(Err _) state.needs-host]
            [_ false])
          "the PE provider map rejects unrecognized or empty DLL names"))
      (test.assert-true
        (and (= state.rows.len 0) (= state.dlls.len 0) (= filtered.rows.len 0))
        "unresolved providers emit no imports"))))