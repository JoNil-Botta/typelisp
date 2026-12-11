## TLCI (#7460)

Mark 30 declarations across the five owned files.

| Module | Count | Declarations | Rationale |
| --- | ---: | --- | --- |
| `tlci_core` codecs and aux sections | 12 | `ResultTlciString`, `ResultTlciI64`, `ResultTlciSpmdSpecialization`, `ResultTlciSpmdCallable`, `ResultTlciSpmdCallables`, `ResultTlciMetadata`, `ResultTlciImage`, `ResultTlciBytes`, `ResultTlciAuxDirectory`, `ResultTlciAuxCheckedDirectory`, `ResultTlciAuxBytes`, `ResultTlciAuxLookup` | Preserve encoding and validation errors. The aux outcomes distinguish missing data from malformed data. |
| `tlci_core` admission and source binding | 5 | `ResultTlciHostAbi`, `TlciImageHostAdmission`, `TlciProducerIdentityAdmission`, `TlciPackageSourceBindingRead`, `TlciPackageSourceBindingAdmission` | Callers must distinguish rejection, mismatch and malformed data from supported legacy or accepted images. |
| `tlci_pages` | 2 | `ResultTlciPageRegion`, `ResultTlciPageUnit` | Preserve allocation, protection and release failures. |
| `tlci_loader` | 6 | `ResultTlciLoadedImage`, `ResultTlciLoaderUnit`, `ResultTlciLoaderI64`, `ResultTlciMacroEntry`, `TlciMacroEntryLookup`, `ResultTlciMacroDispatch` | Preserve loader and release failures, distinguish lookup errors from missing entries and report failed dispatch. |
| `compiler_tlci_native_image` | 4 | `ResultCompilerTlciNativeAssembly`, `ResultCompilerTlciNativeLayout`, `ResultCompilerTlciNativeBytes`, `ResultCompilerTlciNativeImports` | Preserve assembly, layout, serialization and import errors. |
| `compiler_tlci_native_producer` | 1 | `ResultProducerBytes` | Preserve native metadata emission errors. |

Exclude `TlciImageClassification`, a classification of validated image data.
Exclude `EmbeddedNativePayloadResult`, `EmbeddedNativeScrutineeProbe` and
`EmbeddedNativeLengthProbe`, which describe normal template eligibility and
select the existing fallback.

The owned declarations include 23 survivors from the original 40 and seven
additional live carriers. `ResultPackageSurfacePayloads` was removed in
`f7397adb2`. The two in-compiler prelude producer carriers were removed in
`334d8625f`. The five original embedded Huffman and encoder Result carriers
were retired with the codec changes starting at `a39db1f08`.
