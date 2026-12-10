;# Pure, bounded parsers for GCC/Clang probe transcripts.
;#
;# Driver output is data. These functions never execute emitted commands,
;# expand `@response` files, evaluate shell quoting or substitution, or follow
;# driver hooks. Unknown or malformed rows fail closed with a fixed reason that
;# quotes no transcript bytes.
(import toolchain_profile_linux_discovery_types as d)
(import stdlib.fs)
(import stdlib.iterator)
(import stdlib.string)
(import stdlib.str_cat)
(import stdlib.vector)
(import (vector.vector String) as svec)

;: Largest accepted transcript in bytes.
(define parse-max-transcript-bytes : i64
  1048576)

;: Largest accepted token count of one command.
(define parse-max-tokens : i64
  4096)

;: Largest accepted search-directory list.
(define parse-max-dirs : i64
  256)

;: Text or the fixed reason it was rejected.
(defenum TextResult
  (TextOk String)
  (TextErr String))

;: Tokens or the fixed reason they were rejected.
(defenum TokensResult
  (TokensOk svec.Vec)
  (TokensErr String))

;: Typed link arguments or the fixed reason they were rejected.
(defenum LinkArgsResult
  (LinkArgsOk (__tl_dyn-array d.LinkArg))
  (LinkArgsErr String))

(define (byte-at [text : (& str)] [index : i64]) : i64
  (cast (string.string-ref text index) : i64))

;: Admit transcript bytes: bounded, printable ASCII plus tab and newline.
;: NUL, other controls and non-ASCII bytes fail closed. Empty means admitted.
(define (transcript-error [text : (& str)]) : String
  (let
    [n : i64 (string.string-length text)]
    (when
      (> n parse-max-transcript-bytes)
      (return "transcript exceeds its byte limit"))
    (for [i (iterator.range 0 n)]
      (let
        [c : i64 (byte-at text i)]
        (when
          (not (or (= c 9) (= c 10) (and (>= c 32) (< c 127))))
          (return "transcript contains a control or non-ASCII byte"))))
    ""))

;: Split admitted text into lines without their newline.
(define (lines [text : (& str)]) : svec.Vec
  (let
    [out : svec.Vec (svec.new)]
    [n : i64 (string.string-length text)]
    [start : i64 0]
    (for [i (iterator.range 0 n)]
      (when
        (= (byte-at text i) 10)
        (svec.push-ref! (&mut out) (string.substring text start (- i start)))
        (set! start (+ i 1))))
    (when
      (< start n)
      (svec.push-ref! (&mut out) (string.substring text start (- n start))))
    out))

;: The single nonempty line a print/dump query returns.
(define (single-line [text : (& str)]) : TextResult
  (let
    [error : String (transcript-error text)]
    (if (> (string.string-length (& error)) 0)
      (TextErr error)
      (let
        [rows : svec.Vec (lines text)]
        (if (!= (svec.len (& rows)) 1)
          (TextErr "expected exactly one output line")
          (let
            [row : String (svec.get (& rows) 0 "")]
            (if (or
              (= (string.string-length (& row)) 0)
              (string.contains-char (& row) ' ')
              (string.contains-char (& row) (cast 9 : char)))
              (TextErr "output line is empty or contains whitespace")
              (TextOk row))))))))

;: The optional single line (`-print-sysroot` may print nothing).
(define (optional-line [text : (& str)]) : TextResult
  (if (= (string.string-length text) 0)
    (TextOk "")
    (single-line text)))

(define (has-prefix? [text : (& str)] [prefix : (& str)]) : bool
  (string.is-string-prefix-at text prefix 0))

;: Directories of one `-print-search-dirs` row (`programs: =` or
;: `libraries: =`), in order, each absolute. A missing row yields none.
(define (search-dirs [text : (& str)] [label : (& str)]) : TokensResult
  (let
    [error : String (transcript-error text)]
    [out : svec.Vec (svec.new)]
    [prefix : String (str_cat.str-cat label ": =")]
    [seen : i64 0]
    (when (> (string.string-length (& error)) 0) (return (TokensErr error)))
    (let
      [rows : svec.Vec (lines text)]
      (for [r (iterator.range 0 (svec.len (& rows)))]
        (let
          [row : String (svec.get (& rows) r "")]
          (when
            (has-prefix? (& row) (& prefix))
            (+= seen 1)
            (let
              [plen : i64 (string.string-length (& prefix))]
              [n : i64 (string.string-length (& row))]
              [start : i64 plen]
              (for [i (iterator.range plen (+ n 1))]
                (when
                  (or (= i n) (= (byte-at (& row) i) 58))
                  (let
                    [dir : String (string.substring (& row) start (- i start))]
                    (when
                      (> (string.string-length (& dir)) 0)
                      (when
                        (not (has-prefix? (& dir) "/"))
                        (return (TokensErr "search directory is not absolute")))
                      (svec.push-ref! (&mut out) dir)))
                  (set! start (+ i 1))))))))
      (cond
        [(> seen 1) (TokensErr "search directory row is repeated")]
        [(> (svec.len (& out)) parse-max-dirs)
          (TokensErr "too many search directories")]
        [else (TokensOk out)]))))

;: Bytes a bare token may not contain: quoting, escapes, substitution and
;: shell control characters.
(define (bare-byte-ok? [c : i64]) : bool
  (not
    (or
      (= c 34)
      (= c 39)
      (= c 92)
      (= c 36)
      (= c 96)
      (= c 59)
      (= c 124)
      (= c 38)
      (= c 60)
      (= c 62)
      (= c 42)
      (= c 63)
      (= c 40)
      (= c 41)
      (= c 123)
      (= c 125)
      (= c 9))))

;: Tokenize one dry-run command row. Tokens are separated by spaces and are
;: either bare or double-quoted with only `\"`, `\\`, `\$` and `` \` ``
;: escapes. An unescaped `$` or backquote inside quotes is rejected.
(define (tokenize [row : (& str)]) : TokensResult
  (let
    [out : svec.Vec (svec.new)]
    [n : i64 (string.string-length row)]
    [i : i64 0]
    (while (< i n)
      (let
        [c : i64 (byte-at row i)]
        (cond
          [(= c 32) (+= i 1)]
          [(= c 34)
            (let
              [token : String ""]
              [closed : bool false]
              [j : i64 (+ i 1)]
              [start : i64 (+ i 1)]
              (while (and (not closed) (< j n))
                (let
                  [q : i64 (byte-at row j)]
                  (cond
                    [(= q 34)
                      (set!
                        token
                        (str_cat.str-cat
                          token
                          (string.substring row start (- j start))))
                      (set! closed true)
                      (+= j 1)]
                    [(= q 92)
                      (when
                        (>= (+ j 1) n)
                        (return (TokensErr "dangling escape in a quoted token")))
                      (let
                        [e : i64 (byte-at row (+ j 1))]
                        (when
                          (not (or (= e 34) (= e 92) (= e 36) (= e 96)))
                          (return
                            (TokensErr "unsupported escape in a quoted token")))
                        (set!
                          token
                          (str_cat.str-cat
                            token
                            (string.substring row start (- j start))
                            (string.substring row (+ j 1) 1)))
                        (+= j 2)
                        (set! start j))]
                    [(or (= q 36) (= q 96))
                      (return
                        (TokensErr "substitution character in a quoted token"))]
                    [else (+= j 1)])))
              (when
                (not closed)
                (return (TokensErr "unterminated quoted token")))
              (when
                (and (< j n) (!= (byte-at row j) 32))
                (return
                  (TokensErr "quoted token is not followed by a separator")))
              (svec.push-ref! (&mut out) token)
              (set! i j))]
          [else
            (let
              [j : i64 i]
              (while (and (< j n) (!= (byte-at row j) 32))
                (when
                  (not (bare-byte-ok? (byte-at row j)))
                  (return (TokensErr "shell metacharacter in a bare token")))
                (+= j 1))
              (svec.push-ref! (&mut out) (string.substring row i (- j i)))
              (set! i j))]))
      (when
        (> (svec.len (& out)) parse-max-tokens)
        (return (TokensErr "too many command tokens"))))
    (TokensOk out)))

;: The tokens of the exactly one command a dry-run transcript emits.
;: Command rows start with a space; other rows are driver banners.
(define (single-command [text : (& str)]) : TokensResult
  (let
    [error : String (transcript-error text)]
    (when (> (string.string-length (& error)) 0) (return (TokensErr error)))
    (let
      [rows : svec.Vec (lines text)]
      [found : i64 0]
      [command : String ""]
      (for [r (iterator.range 0 (svec.len (& rows)))]
        (let
          [row : String (svec.get (& rows) r "")]
          (when (has-prefix? (& row) " ") (+= found 1) (set! command row))))
      (if (!= found 1)
        (TokensErr "expected exactly one dry-run command")
        (match (tokenize (& command))
          [(TokensErr reason) (TokensErr reason)]
          [(TokensOk tokens)
            (if (= (svec.len (& tokens)) 0)
              (TokensErr "dry-run command is empty")
              (TokensOk tokens))])))))

(define (has-suffix? [text : (& str)] [suffix : (& str)]) : bool
  (let
    [n : i64 (string.string-length text)]
    [m : i64 (string.string-length suffix)]
    (and (>= n m) (string.is-string-prefix-at text suffix (- n m)))))

(define (unresolved-file-name? [token : (& str)]) : bool
  (and
    (not (string.contains-char token '/'))
    (or
      (has-suffix? token ".o")
      (has-suffix? token ".a")
      (has-suffix? token ".so")
      (string.contains token ".so."))))

;: Translate the linker arguments after `argv[0]` into typed rows. The exact
;: probe object becomes the caller-objects role and `-o <probe output>` the
;: caller-output role, each exactly once. Response files, plugin and LTO
;: rows, other scratch or temporary paths, relative paths and unresolved
;: library or object names are rejected.
(define (link-args
  [tokens : (& svec.Vec)]
  [object-path : (& str)]
  [output-path : (& str)]
  [scratch : (& str)]) : LinkArgsResult
  (let
    [n : i64 (svec.len tokens)]
    [rows : (__tl_dyn-array d.LinkArg) (__tl_make-array d.LinkArg n)]
    [count : i64 0]
    [objects : i64 0]
    [outputs : i64 0]
    [i : i64 1]
    (while (< i n)
      (let
        [token : String (svec.get tokens i "")]
        (cond
          [(string.eq (& token) object-path)
            (+= objects 1)
            (set! (array-ref rows count) (d.LinkCallerObjects))
            (+= count 1)
            (+= i 1)]
          [(string.eq (& token) "-o")
            (when
              (not (string.eq (& (svec.get tokens (+ i 1) "")) output-path))
              (return (LinkArgsErr "output operand is not the probe output")))
            (+= outputs 1)
            (set! (array-ref rows count) (d.LinkLiteral "-o"))
            (set! (array-ref rows (+ count 1)) (d.LinkCallerOutput))
            (+= count 2)
            (+= i 2)]
          [(has-prefix? (& token) "@")
            (return (LinkArgsErr "response-file operand"))]
          [(or
              (has-prefix? (& token) "-plugin")
              (has-prefix? (& token) "--plugin")
              (has-prefix? (& token) "-fresolution")
              (has-prefix? (& token) "-flto")
              (has-prefix? (& token) "--lto"))
            (return (LinkArgsErr "linker plugin or LTO row"))]
          [(string.contains (& token) scratch)
            (return (LinkArgsErr "unexpected probe-owned path"))]
          [(string.contains (& token) "/tmp/")
            (return (LinkArgsErr "temporary path"))]
          [(and
              (not (has-prefix? (& token) "-"))
              (not (has-prefix? (& token) "/"))
              (string.contains-char (& token) '/'))
            (return (LinkArgsErr "relative path operand"))]
          [(unresolved-file-name? (& token))
            (return (LinkArgsErr "unresolved object or library name"))]
          [else
            (set! (array-ref rows count) (d.LinkLiteral token))
            (+= count 1)
            (+= i 1)])))
    (cond
      [(!= objects 1) (LinkArgsErr "probe object must appear exactly once")]
      [(!= outputs 1) (LinkArgsErr "probe output must appear exactly once")]
      [else
        (let
          [exact : (__tl_dyn-array d.LinkArg) (__tl_make-array d.LinkArg count)]
          (for [k (iterator.range 0 count)]
            (set!
              (array-ref exact k)
              (replace! (array-ref rows k) (d.LinkCallerObjects))))
          (LinkArgsOk exact))])))

;: Admit the emitted program as this dialect's linker. GCC emits its
;: `collect2` wrapper: it must live in one of the driver-reported program
;: directories, and with the plugin disabled and no wrapper-only rows it
;: forwards the same argv to the separately resolved linker, whose admitted
;: rows the importer translation checks one by one. Clang must name the
;: resolved linker path itself. Empty means admitted.
(define (wrapper-error
  [dialect : (& d.LinuxDriverDialect)]
  [program : (& str)]
  [linker-path : (& str)]
  [programs : (& svec.Vec)]) : String
  (cond
    [(not (has-prefix? program "/")) "link program is not an absolute path"]
    [(= (string.string-length linker-path) 0) "linker is unresolved"]
    [else
      (match dialect
        [(DialectGcc)
          (cond
            [(not (string.eq (& (fs.basename program)) "collect2"))
              "GCC link program is not the collect2 wrapper"]
            [(not (program-dir? (& (fs.dirname program)) programs))
              "collect2 is outside the driver program directories"]
            [else ""])]
        [(DialectClang)
          (if (string.eq program linker-path)
            ""
            "Clang link program is not the resolved linker")])]))

;: Whether `dir` is, after lexical normalization, one of `programs`.
(define (program-dir? [dir : (& str)] [programs : (& svec.Vec)]) : bool
  (let
    [wanted : String (fs.path-normalize dir)]
    (any? [i (iterator.range 0 (svec.len programs))]
      (string.eq
        (& wanted)
        (& (fs.path-normalize (& (svec.get programs i ""))))))))

;: The `-dynamic-linker` operand of a link command, or empty.
(define (dynamic-loader [tokens : (& svec.Vec)]) : String
  (let
    [found : String ""]
    (for [i (iterator.range 0 (svec.len tokens))]
      (when
        (string.eq (& (svec.get tokens i "")) "-dynamic-linker")
        (set! found (svec.get tokens (+ i 1) ""))))
    found))

;: Decide glibc versus musl from three independent facts that must agree:
;: the target triple, the dynamic loader of a dynamic link plan, and whether
;: the driver can find glibc's `libc_nonshared.a`.
(define (classify-runtime
  [triple : (& str)]
  [loader : (& str)]
  [nonshared : (& str)]) : d.LinuxRuntimeFamily
  (let
    [loader-name : String (fs.basename loader)]
    [glibc-triple : bool (has-suffix? triple "-gnu")]
    [musl-triple : bool (has-suffix? triple "-musl")]
    [glibc-loader : bool (string.eq (& loader-name) "ld-linux-x86-64.so.2")]
    [musl-loader : bool (string.eq (& loader-name) "ld-musl-x86_64.so.1")]
    [nonshared-found : bool (has-prefix? nonshared "/")]
    (cond
      [(= (string.string-length loader) 0)
        (d.RuntimeUnknown "no dynamic loader was reported")]
      [(and glibc-triple glibc-loader nonshared-found) (d.RuntimeGlibc)]
      [(and musl-triple musl-loader (not nonshared-found)) (d.RuntimeMusl)]
      [else (d.RuntimeUnknown "runtime evidence is inconsistent")])))