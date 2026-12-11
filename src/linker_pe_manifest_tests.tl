;; Application manifest requests: the default and supplied `.res` forms, their
;; ID policy, bounded validation, and the duplicate rule against an input
;; RT_MANIFEST.
(import linker_gc_core as gc)
(import linker_pe_manifest as mf)
(import linker_pe_resources as resources)
(import linker_static_graph as graph)
(import stdlib.byte_buf as buf)
(import stdlib.iterator)
(import stdlib.string)
(import stdlib.str_cat_runtime as cat)
(import stdlib.test)
(import stdlib.vector)
(import (vector.vector resources.Leaf core) as leaves)

;; The (type, name, language, size) of the request's one resource, or -1s.
(define (leaf [r : mf.Request] [dll? : bool]) : (Array i64 4)
  (let
    [bytes (mf.res (& r) dll?)]
    [ls (leaves.new)]
    [work : i64 0]
    (match (resources.res! (& bytes) (&mut ls) (&mut work) 1)
      [(Ok) unit]
      [(Err f) (test.assert-true false (string.copy (& f.why)))])
    (if (= ls.len 1)
      (let
        [l (& (array-ref ls.slots 0))]
        (array l.type.number l.name.number l.language l.size))
      (array -1 -1 -1 -1))))

(define (with-id [r : mf.Request] [id : i64]) : mf.Request
  (set! r.id id)
  r)

(test
  pe-manifest-res
  (let
    [n (string.string-length (& mf.default-text))]
    [exe (leaf (mf.default) false)]
    [dll (leaf (mf.default) true)]
    [named (leaf (with-id (mf.default) 7) true)]
    [text (mf.supplied "<assembly/>" "app.manifest")]
    [supplied (leaf text false)]
    (test.assert-true
      (and
        (= (array-ref exe 0) 24)
        (= (array-ref exe 1) 1)
        (= (array-ref exe 2) 1033)
        (= (array-ref exe 3) n))
      "executable default")
    (test.assert-true (= (array-ref dll 1) 2) "DLL default ID")
    (test.assert-true (= (array-ref named 1) 7) "explicit ID")
    (test.assert-true (= (array-ref supplied 3) 11) "supplied bytes")
    (test.assert-true
      (= (array-length (mf.res (& (mf.none)) false)) 0)
      "no manifest")
    (test.assert-true
      (and
        (string.contains (& mf.default-text) "level=\"asInvoker\"")
        (string.contains (& mf.default-text) ">UTF-8</activeCodePage>"))
      "default policy")))

;; "<assembly>" with a lone 0xFF byte inside.
(define (invalid-utf8) : String
  (let
    [raw (__tl_make-array u8 11)]
    (for [i (iterator.range 0 10)]
      (set! (array-ref raw i) (cast (string.string-ref "<assembly>" i) : u8)))
    (set! (array-ref raw 10) (cast 0xff : u8))
    (buf.to-string (buf.from-array raw))))

(define (fault [bytes : String]) : String
  (mf.fault (& (mf.supplied bytes "x.manifest"))))

(test
  pe-manifest-validation
  (let
    [big : String "<assembly>"]
    (while (<= (string.string-length (& big)) mf.max-bytes)
      (set! big (cat.str-cat (string.copy (& big)) big)))
    (test.assert-string-eq
      (fault (string.copy "<?xml version=\"1.0\"?><assembly/>"))
      ""
      "valid")
    (test.assert-string-eq
      (mf.fault (& (with-id (mf.default) 0x10000)))
      "manifest ID out of range"
      "ID range")
    (test.assert-string-eq
      (mf.fault (& (with-id (mf.default) -1)))
      "manifest ID out of range"
      "negative ID")
    (test.assert-string-eq
      (fault (string.copy ""))
      "supplied manifest size out of range"
      "empty")
    (test.assert-string-eq
      (fault big)
      "supplied manifest size out of range"
      "oversize")
    (test.assert-string-eq
      (fault (invalid-utf8))
      "supplied manifest is not UTF-8"
      "invalid UTF-8")
    (test.assert-string-eq
      (fault (string.copy "<!doctype assembly SYSTEM \"x.dtd\"><assembly/>"))
      "supplied manifest declares a document type or entity"
      "document type")
    (test.assert-string-eq
      (fault (string.copy "<assembly><!ENTITY e SYSTEM \"x\"></assembly>"))
      "supplied manifest declares a document type or entity"
      "entity")
    (test.assert-string-eq
      (fault (string.copy "<?xml version=\"1.0\"?>"))
      "supplied manifest has no assembly"
      "no assembly")))

;; A default manifest and an input RT_MANIFEST 1 in language 1033 conflict,
;; naming both; the input alone embeds the same bytes.
(test
  pe-manifest-conflict
  (let
    [g (graph.new)]
    (graph.add-section!
      (&mut g)
      (graph.LinkSection "" 0 1 0 (__tl_make-array u8 0) -1 -1 0))
    (graph.discard! (&mut g) 0 (gc.NotAllocated))
    (resources.admit-res!
      (&mut g)
      "dir/input.res"
      (mf.res (& (mf.default)) false))
    (match (mf.add! (&mut g) (& (mf.default)) false)
      [(Ok) unit]
      [(Err why) (test.assert-true false why)])
    (match (graph.mark! (&mut g))
      [(Ok) unit]
      [(Err why) (test.assert-true false why)])
    (test.assert-string-eq
      (match (resources.merge! (&mut g))
        [(Ok) ""]
        [(Err why) (string.copy (& why))])
      "duplicate resource 24/1/1033 in input.res: \".res\" at +0x20; default manifest: \".res\" at +0x20"
      "default against an input manifest")
    (test.assert-string-eq
      (match (mf.add!
        (&mut g)
        (&
          (mf.supplied
            (string.copy "<!DOCTYPE a>")
            (string.copy "dir/bad.manifest")))
        false)
        [(Ok) ""]
        [(Err why) (string.copy (& why))])
      "\"bad.manifest\": supplied manifest declares a document type or entity"
      "rejected supplied manifest")))