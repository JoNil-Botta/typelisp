;; One final DLL export: the row the PE export policy (linker_pe_exports)
;; produces and the import-library writer (linker_coff_import_library) reads.
;; `emitted-name` is the PE export-name-table spelling, "" for NONAME. kind:
;; code=0, data=1, const=2. PRIVATE exports stay in the DLL contract (and its
;; name table) but get no import member.
(defstruct CoffExport
  (public-name String)
  (emitted-name String)
  (ordinal i64)
  (kind i64)
  (private bool))
