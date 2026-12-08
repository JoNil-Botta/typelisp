;; doc_local_site.tl - Reusable package-local static documentation site.
;;
;; This composes the generic HTML renderer and search artifact without pulling
;; in the TypeLisp language-guide/bookshelf layer from tools/doc-site.
(import stdlib.text_buf)
(import stdlib.iterator)
(import stdlib.str_cat_runtime as str_cat)
(import stdlib.string)
(import stdlib.vector)
(import stdlib.byte_buf)
(import stdlib.io)
(import stdlib.crypto_sha256 as sha256)
(import doc_html)
(import doc_render)
(import doc_site_search_asset as search_asset)
(import (vector.vector doc_render.DocModule core) as doc_module_vec)
(import (vector.vector String) as doc_alias_vec)

(define (doc-local-site-package-identity
  [package-name : (& str)]
  [package-version : (& str)])
  (:cold) : String
  (string.concat3-borrowed package-name "@" package-version))

(define (doc-local-site-dependency-identity
  [package-name : (& str)]
  [package-version : (& str)]
  [source : (& str)])
  (:cold) : String
  (str_cat.str-cat
    (doc-local-site-package-identity package-name package-version)
    " "
    (string.copy source)))

;; A dependency site directory under the root site, named by the exact package
;; identity so that same-named packages from other sources never share one.
(define (doc-local-site-dependency-dir
  [package-name : (& str)]
  [package-version : (& str)]
  [identity : (& str)])
  (:cold) : String
  (match (sha256.digest (byte_buf.str-as-bytes identity))
    [(Sha256FinalizeOk digest)
      (str_cat.str-cat
        "deps/"
        (string.concat3-borrowed package-name "-" package-version)
        "-"
        (string.substring (& (sha256.to-hex (& digest))) 0 16))]
    [_ (io.panic "doc: could not hash a package identity")]))

(define (doc-local-site-dependency-records
  [sites : (& sites (__tl_dyn-array doc_html.DocDepSite))])
  (:cold) : String
  (let
    [out : text_buf.TextBuf (text_buf.empty)]
    [first? : bool true]
    (for [site sites]
      (for [i (iterator.range 0 (doc_alias_vec.len (& site.aliases)))]
        (unless first? (text_buf.append! out ","))
        (set! first? false)
        (text_buf.append!
          out
          (str_cat.str-cat
            "{\"alias\":"
            (doc_html.doc-html-json-string
              (& (doc_alias_vec.get (& site.aliases) i "")))
            ",\"packageIdentity\":"
            (doc_html.doc-html-json-string (& site.identity))
            ",\"href\":"
            (if (= (string.string-length (& site.href)) 0)
              "null"
              (doc_html.doc-html-json-string (& site.href)))
            "}"))))
    (text_buf.render out)))

(define (doc-local-site-dependency-nav
  [sites : (& sites (__tl_dyn-array doc_html.DocDepSite))])
  (:cold) : String
  (when (= (array-length sites) 0) (return ""))
  (let
    [out : text_buf.TextBuf (text_buf.empty)]
    (text_buf.append!
      out
      "<nav class=\"tl-doc-module-nav\" aria-label=\"Dependencies\">\n<h2>Dependencies</h2>\n<ul>\n")
    (for [site sites]
      (for [i (iterator.range 0 (doc_alias_vec.len (& site.aliases)))]
        (let
          [alias : String
            (doc_html.doc-html-escape
              (& (doc_alias_vec.get (& site.aliases) i "")))]
          (text_buf.append!
            out
            (str_cat.str-cat
              "<li data-dependency-alias=\""
              (string.copy (& alias))
              "\" data-package-identity=\""
              (doc_html.doc-html-escape (& site.identity))
              "\">"
              (if (= (string.string-length (& site.href)) 0)
                (str_cat.str-cat "<code>" alias "</code> (site not generated)")
                (str_cat.str-cat
                  "<a href=\""
                  (doc_html.doc-html-escape (& site.href))
                  "\"><code>"
                  alias
                  "</code></a> <code>"
                  (doc_html.doc-html-escape (& site.identity))
                  "</code>"))
              "</li>\n")))))
    (text_buf.append! out "</ul>\n</nav>\n")
    (text_buf.render out)))

(define (doc-local-site-source-identity [source-digest : i64])
  (:cold) : String
  (str_cat.str-cat "package-source-v1:" (string.int->string source-digest) ""))

(define (doc-local-site-css)
  (:cold) : String
  ":root { color-scheme: light dark; --bg: #f8fafc; --panel: #ffffff; --text: #172033; --muted: #5e6b82; --line: #d7deea; --link: #245fbd; --code: #eef3fb; --accent: #7257d8; }\n@media (prefers-color-scheme: dark) { :root { --bg: #111522; --panel: #181e2d; --text: #edf1f8; --muted: #aab4c7; --line: #343e54; --link: #8dbbff; --code: #20283a; --accent: #b5a2ff; } }\n* { box-sizing: border-box; }\nhtml { scroll-behavior: smooth; }\nbody { margin: 0; color: var(--text); background: var(--bg); font: 16px/1.55 system-ui, sans-serif; }\na { color: var(--link); }\ncode, pre { font-family: ui-monospace, SFMono-Regular, Consolas, monospace; }\ncode { overflow-wrap: anywhere; }\npre { overflow-x: auto; padding: 1rem; border: 1px solid var(--line); border-radius: .5rem; background: var(--code); }\n.tl-doc-header { padding: 2rem max(1rem, calc((100% - 72rem) / 2)); color: white; background: linear-gradient(120deg, #334c86, #6748b8); }\n.tl-doc-header h1 { margin: 0; }\n.tl-doc-header p { margin: .35rem 0 0; }\n.tl-doc-build-identity, .tl-doc-search, .tl-doc-module-nav, main { width: min(72rem, calc(100% - 2rem)); margin-inline: auto; }\n.tl-doc-build-identity { color: var(--muted); font-size: .9rem; }\n.tl-doc-search { position: relative; margin-block: 1rem; padding: 1rem; border: 1px solid var(--line); border-radius: .6rem; background: var(--panel); }\n.tl-doc-search label { display: block; font-weight: 650; }\n.tl-doc-search input { width: 100%; margin-top: .5rem; padding: .65rem .75rem; border: 1px solid var(--line); border-radius: .4rem; color: var(--text); background: var(--bg); font: inherit; }\n.tl-doc-search-status { min-height: 1.5rem; margin: .35rem 0 0; color: var(--muted); }\n.tl-doc-search-results { position: absolute; z-index: 2; left: 1rem; right: 1rem; max-height: 24rem; overflow-y: auto; margin: 0; padding: .25rem; border: 1px solid var(--line); border-radius: .4rem; list-style: none; background: var(--panel); box-shadow: 0 .5rem 1.5rem #0003; }\n.tl-doc-search-results a { display: flex; justify-content: space-between; gap: 1rem; padding: .55rem; text-decoration: none; }\n.tl-doc-search-results a:hover, .tl-doc-search-results a:focus { background: var(--code); outline: none; }\n.tl-doc-search-results span { color: var(--muted); font-size: .9rem; text-align: right; }\n.tl-doc-module-nav { margin-block: 1rem; padding: 1rem; border: 1px solid var(--line); border-radius: .6rem; background: var(--panel); }\n.tl-doc-module-nav h2 { margin-top: 0; }\n.tl-doc-module-nav ul, .tl-doc-item-nav ul { columns: 2 18rem; padding-left: 1.25rem; }\nmain { padding-bottom: 4rem; }\n.tl-doc-module { margin-top: 1.25rem; padding: 1.25rem; border: 1px solid var(--line); border-radius: .6rem; background: var(--panel); }\n.tl-doc-module > h2 { margin-top: 0; border-bottom: 1px solid var(--line); padding-bottom: .5rem; }\n.tl-doc-item { margin-top: 1rem; padding-top: 1rem; border-top: 1px solid var(--line); }\n.tl-doc-item h3 { margin-bottom: .35rem; }\n.tl-doc-kind, .tl-doc-source, .tl-doc-empty { color: var(--muted); }\n.tl-doc-meta { display: grid; grid-template-columns: max-content 1fr; gap: .25rem .75rem; }\n.tl-doc-meta dt { font-weight: 650; }\n.tl-doc-meta dd { margin: 0; }\n.tl-syn-comment, .tl-syn-doc-comment { color: #718096; }\n.tl-syn-string { color: #18825b; }\n.tl-syn-number { color: #b44d14; }\n.tl-syn-keyword { color: var(--accent); font-weight: 650; }\n@media (max-width: 40rem) { .tl-doc-search-results a { display: block; } .tl-doc-search-results span { display: block; text-align: left; } }\n")

(define (doc-local-site-search-client)
  (:cold) : String
  (search_asset.doc-site-search-client))

(define (doc-local-site-search-records
  [modules : (& modules doc_module_vec.Vec)])
  (:cold) : String
  (let
    [count : i64 (doc_module_vec.len modules)]
    [out : text_buf.TextBuf (text_buf.empty)]
    (for [index (iterator.range 0 count)]
      (when (> index 0) (text_buf.append! out ","))
      (text_buf.append!
        out
        (doc_html.doc-html-search-records-for-module
          "index.html"
          (doc_render.doc-module-list-ref modules index))))
    (text_buf.render out)))

(define (doc-local-site-search-index
  [compiler-identity : (& compiler-identity str)]
  [source-identity : (& source-identity str)]
  [package-identity : (& package-identity str)]
  [modules : (& modules doc_module_vec.Vec)]
  [sites : (& sites (__tl_dyn-array doc_html.DocDepSite))])
  (:cold) : String
  (str_cat.str-cat
    "globalThis.TYPELISP_DOC_SEARCH=Object.freeze({\"schema\":1,\"compilerIdentity\":"
    (doc_html.doc-html-json-string compiler-identity)
    ",\"sourceIdentity\":"
    (doc_html.doc-html-json-string source-identity)
    ",\"packageIdentity\":"
    (doc_html.doc-html-json-string package-identity)
    ",\"dependencies\":Object.freeze(["
    (doc-local-site-dependency-records sites)
    "]),\"records\":Object.freeze(["
    (doc-local-site-search-records modules)
    "])});\n"))

(define (doc-local-site-render-index
  [package-name : (& str)]
  [compiler-identity : String]
  [source-identity : String]
  [package-identity : String]
  [modules : (& modules doc_module_vec.Vec)]
  [sites : (& sites (__tl_dyn-array doc_html.DocDepSite))])
  (:cold) : String
  (let
    [title : String (string.concat3-borrowed package-name " API" "")]
    (str_cat.str-cat
      (doc_html.doc-html-page-open-with-metadata
        (string.copy (& title))
        (string.copy (& compiler-identity))
        (string.copy (& source-identity))
        (string.copy (& package-identity)))
      (doc_html.doc-html-header title "package documentation")
      "<p class=\"tl-doc-build-identity\">Package <code>"
      (doc_html.doc-html-escape package-identity)
      "</code> · compiler <code>"
      (doc_html.doc-html-escape compiler-identity)
      "</code> · source <code>"
      (doc_html.doc-html-escape source-identity)
      "</code></p>\n"
      "<div class=\"tl-doc-search\" role=\"search\">\n<label for=\"tl-doc-search-input\">Search documentation <small>(press /)</small></label>\n<input id=\"tl-doc-search-input\" data-doc-search-input type=\"search\" autocomplete=\"off\" aria-controls=\"tl-doc-search-results\" aria-describedby=\"tl-doc-search-status\">\n<p id=\"tl-doc-search-status\" class=\"tl-doc-search-status\" data-doc-search-status aria-live=\"polite\"></p>\n<ul id=\"tl-doc-search-results\" class=\"tl-doc-search-results\" data-doc-search-results hidden></ul>\n</div>\n"
      (doc-local-site-dependency-nav sites)
      (doc_html.doc-html-module-nav modules)
      "<main>\n"
      (doc_html.doc-html-module-sections modules sites)
      "</main>\n"
      (doc_html.doc-html-page-close))))