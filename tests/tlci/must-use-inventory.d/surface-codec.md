## Surface and embedded codec (#7460)

Mark 18 more declarations. This completes #7460: all 40 original
declarations are marked, removed, or replaced by a marked carrier.

| Module | Count | Declarations | Rationale |
| --- | ---: | --- | --- |
| `compiler_surface_ast` | 3 | `ResultSurfaceAstBytes`, `ResultSelectedSurfaceAstBytes`, `ResultSurfaceAstHydration` | Preserve encoding, limit and hydration errors. |
| `compiler_surface_facts` | 3 | `ResultSurfaceTypecheckFactBytes`, `ResultSurfaceTypecheckFacts`, `ResultSurfaceTypecheckFactsBuilder` | Preserve fact encoding, decoding and build errors. |
| `compiler_surface_hydrate` | 2 | `ResultCompilerSurfaceKey`, `ResultCompilerSurfaceHydration` | `Missing` and `KeyMismatch` are handled outcomes, not permission to discard the value. |
| `compiler_surface_identity` | 3 | `ResultSurfaceIdentityBytes`, `ResultSurfaceIdentityPayload`, `ResultSurfaceIdentityHydration` | Preserve identity encoding and mismatch errors. |
| `compiler_embedded_stdlib_tlci_codec` | 1 | `ResultCompilerEmbeddedStdlibTlciCodecModel` | Preserve malformed model errors. |
| `compiler_embedded_stdlib_tlci_frames` | 3 | `ResultCompilerEmbeddedStdlibTlciFrames`, `ResultCompilerEmbeddedStdlibTlciFramesImages`, `ResultCompilerEmbeddedStdlibTlciFramesGroup` | Preserve truncation and corruption errors. |
| `compiler_embedded_stdlib_tlci_frames_encoder` | 1 | `ResultCompilerEmbeddedStdlibTlciFramesBuild` | Preserve encoder errors. |
| `tools/embedded-stdlib-tlci/prelude_surface_producer.tl` | 2 | `ResultPreludeSurface`, `ResultPreludeSurfaceFacts` | Preserve producer errors. |

The four byte-codec carriers are handwritten declarations, so they are marked
here. Generated Result declaration templates belong to #7361.

Exclude `ResultCompilerSurfaceHydrateTestPayloads` in
`src/compiler_surface_tests.tl` because only tests use it.
