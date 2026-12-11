;; Application manifest policy for a PE link. A request embeds no manifest,
;; the built-in default, or supplied bytes, as one RT_MANIFEST resource in
;; language 1033. It enters the resource graph (linker_pe_resources) as a
;; compiled `.res` input, so a same-key input resource is a duplicate like any
;; other and no second tree exists. `res` is the same `.res` file, which the
;; host linker route passes on. No manifest tool runs.
(import linker_static_graph as graph)
(import linker_explain as explain)
(import linker_pe_resources as resources)
(import stdlib.byte_le as le)
(import stdlib.fs)
(import stdlib.iterator)
(import stdlib.string)
(import stdlib.string_utf8 as utf8)
(import stdlib.str_cat_runtime as cat)

(defenum Mode
  (None)
  (Default)
  (Supplied))

;; `id` 0 names the manifest by output kind: 1 for an executable, 2 for a
;; DLL. `bytes` are the supplied manifest's; `origin` labels the request in
;; diagnostics.
(defstruct Request
  (mode Mode)
  (id i64)
  (bytes String)
  (origin String))

(define (none) : Request
  (Request (None) 0 "" ""))

(define (default) : Request
  (Request (Default) 0 "" "default manifest"))

;; Supplied bytes are embedded exactly as admitted.
(define (supplied [bytes : String] [origin : String]) : Request
  (Request (Supplied) 0 bytes origin))

(define max-bytes : i64
  65536)

;; The built-in executable manifest: run as the invoking user, with UTF-8 as
;; the process code page. It names no path, time, SDK or environment value.
(define default-text : String
  "<?xml version=\"1.0\" encoding=\"UTF-8\" standalone=\"yes\"?>\r\n<assembly xmlns=\"urn:schemas-microsoft-com:asm.v1\" manifestVersion=\"1.0\">\r\n  <trustInfo xmlns=\"urn:schemas-microsoft-com:asm.v3\">\r\n    <security>\r\n      <requestedPrivileges>\r\n        <requestedExecutionLevel level=\"asInvoker\" uiAccess=\"false\"/>\r\n      </requestedPrivileges>\r\n    </security>\r\n  </trustInfo>\r\n  <application xmlns=\"urn:schemas-microsoft-com:asm.v3\">\r\n    <windowsSettings>\r\n      <activeCodePage xmlns=\"http://schemas.microsoft.com/SMI/2019/WindowsSettings\">UTF-8</activeCodePage>\r\n    </windowsSettings>\r\n  </application>\r\n</assembly>\r\n")

;; Whether `text` holds `word` (upper case ASCII), ignoring ASCII case.
(define (declares? [text : (& str)] [word : (& str)]) : bool
  (let
    [n (string.string-length text)]
    [m (string.string-length word)]
    (any? [i (iterator.range 0 (+ (- n m) 1))]
      (all? [j (iterator.range 0 m)]
        (let
          [c (cast (string.string-ref text (+ i j)) : i64)]
          (=
            (if (and (>= c 97) (<= c 122))
              (- c 32)
              c)
            (cast (string.string-ref word j) : i64)))))))

;; Why `r` cannot be embedded, or "". Supplied bytes are checked only as far
;; as the contract needs: bounded, UTF-8, an assembly, and no document type
;; or entity declaration, so nothing external is ever resolved.
(define (fault [r : (& Request)]) : String
  (cond
    [(or (< r.id 0) (> r.id 0xffff)) (string.copy "manifest ID out of range")]
    [(not
        (match r.mode
          [(Supplied) true]
          [_ false]))
      (string.copy "")]
    [(or
        (= (string.string-length (& r.bytes)) 0)
        (> (string.string-length (& r.bytes)) max-bytes))
      (string.copy "supplied manifest size out of range")]
    [(match (utf8.validate (& r.bytes))
        [(Valid) false]
        [(Invalid _) true])
      (string.copy "supplied manifest is not UTF-8")]
    [(or (declares? (& r.bytes) "<!DOCTYPE") (declares? (& r.bytes) "<!ENTITY"))
      (string.copy "supplied manifest declares a document type or entity")]
    [(not (declares? (& r.bytes) "<ASSEMBLY"))
      (string.copy "supplied manifest has no assembly")]
    [else (string.copy "")]))

;; The request as a compiled `.res` file: the empty header, then RT_MANIFEST
;; with its ID in language 1033; empty for no manifest.
(define (res [r : (& Request)] [dll? : bool]) : (__tl_dyn-array u8)
  (let
    [text : String
      (match r.mode
        [(Supplied) (string.copy (& r.bytes))]
        [_ (string.copy (& default-text))])]
    [n (string.string-length (& text))]
    [out
      (__tl_make-array
        u8
        (match r.mode
          [(None) 0]
          [_ (+ 64 (bit-and (+ n 3) -4))]))]
    (when (= (array-length out) 0) (return out))
    (le.set-u32! (&mut out) 4 32)
    (le.set-u32! (&mut out) 8 0xffff)
    (le.set-u32! (&mut out) 12 0xffff)
    (le.set-u32! (&mut out) 32 n)
    (le.set-u32! (&mut out) 36 32)
    (le.set-u32! (&mut out) 40 0x0018ffff)
    (le.set-u16! (&mut out) 44 0xffff)
    (le.set-u16! (&mut out) 46 (cond [(> r.id 0) r.id] [dll? 2] [else 1]))
    (le.set-u16! (&mut out) 54 1033)
    (for [i (iterator.range 0 n)]
      (set! (array-ref out (+ 64 i)) (cast (string.string-ref (& text) i) : u8)))
    out))

;; Admit `r` into the link as its own resource input, named, like an archive,
;; by its origin's file name.
(define (add! [g : (&mut graph.Graph)] [r : (& Request)] [dll? : bool]) : graph.Status
  (let
    [why (fault r)]
    (unless
      (string.eq (& why) "")
      (return
        (Err
          (cat.str-cat
            (explain.quoted (& (fs.basename (& r.origin))))
            ": "
            (string.copy why)))))
    (match r.mode
      [(None) unit]
      [_ (resources.admit-res! g (& r.origin) (res r dll?))])
    (Ok)))