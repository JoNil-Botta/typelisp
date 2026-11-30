(import native_link_manifest_types as n)
(import native_link_manifest_profiles as profiles)
(import native_link_manifest_core as manifest)
(import linker_elf_static as elf)
(import linker_pe_imports as pe)
(import linker_static_graph as graph)
(import stdlib.test)
(import stdlib.string)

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
  native-link-pe-providers-are-live-demand-only
  (let
    [state (pe.new)]
    [g (graph.new)]
    (test.assert-i64-eq state.rows.len 0 "availability does not emit imports")
    (test.assert-i64-eq state.dlls.len 0 "availability does not emit DLLs")
    (test.assert-true
      (match (pe.builtin! (&mut g) (&mut state) "GetCurrentProcessId")
        [(Ok) true]
        [_ false])
      "a stdlib-only function resolves from kernel32")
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
      2
      "only the two demanded imports were emitted")
    (test.assert-i64-eq state.dlls.len 2 "both demanded DLLs were emitted")
    (test.assert-true
      (and
        (string.eq (& (array-ref state.dlls.slots 0)) "kernel32.dll")
        (string.eq (& (array-ref state.dlls.slots 1)) "ntdll.dll")
        (= (array-ref state.rows.slots 0).dll 0)
        (= (array-ref state.rows.slots 1).dll 1))
      "named imports use their exact DLL providers")))