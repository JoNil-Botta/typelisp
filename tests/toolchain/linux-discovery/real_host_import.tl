;; The `toolchain-discovery-real-host` gate: run `typelisp toolchain
;; discover-linux` end to end against the host's installed /usr/bin/gcc and
;; /usr/bin/clang (each only if present, and at least one must be; PATH is
;; never searched). Each driver is discovered and imported twice. Both runs
;; must exit 0 with
;; byte-identical reports naming all six output modes, leave the scratch
;; directory empty, seal at least the dynamic PIE profile, and write one
;; frame per sealed profile. Then, with discovery off, every written frame is
;; re-loaded (decoded and re-encoded to the same bytes) and its files and
;; tools are revalidated beneath the report's machine-local root bindings
;; through `toolchain_profile_revalidate`, default search directories
;; included. The driver versions and each run's metrics line (probes, bytes,
;; peak RSS, allocation) are printed.
;;
;; Usage: real_host_import.tl -- <typelisp compiler> <absolute work dir>
(import native_link_manifest_types as n)
(import native_link_manifest_core as core)
(import native_link_manifest_codec as codec)
(import native_link_manifest_wire as wire)
(import native_link_manifest_binary as binary)
(import native_link_manifest_binary_reader as reader)
(import toolchain_profile_revalidate as rv)
(import stdlib.byte_buf)
(import stdlib.serialize)
(import (serialize.serialize wire n.NativeToolchainProfile) as profile_schema)
(import stdlib.fs)
(import stdlib.io)
(import stdlib.iterator)
(import stdlib.process)
(import stdlib.string)
(import stdlib.str_cat)
(import stdlib.vector)
(import (vector.vector String) as svec)

(define (say [text : (& str)]) : unit
  (let
    [line : String
      (str_cat.str-cat "real-host-import: " (string.copy text) "\n")]
    (io.stdout-write (byte_buf.str-as-bytes (& line)))))

(define (fail [text : (& str)]) : i64
  (io.print-error
    (& (str_cat.str-cat "real-host-import: " (string.copy text) "\n")))
  1)

(define (absolute [path : (& str)]) : String
  (if (fs.path-absolute? path)
    (string.copy path)
    (fs.path-join (& (fs.current-dir)) path)))

(define (entries [path : (& str)]) : i64
  (match (fs.try-read-dir path)
    [(OkIoStringVector items) (fs.string-vector-len (& items))]
    [(ErrIoStringVector _) -1]))

;; The rest of each line of `text` that starts with `prefix`.
(define (lines-with [text : (& str)] [prefix : (& str)]) : svec.Vec
  (let
    [out : svec.Vec (svec.new)]
    [start : i64 0]
    [n : i64 (string.string-length text)]
    (while (< start n)
      (let
        [found : i64 (string.index-of-byte text start (cast 10 : u8))]
        [stop : i64
          (if (< found 0)
            n
            found)]
        [line : String (string.substring text start (- stop start))]
        (when
          (string.is-string-prefix-at (& line) prefix 0)
          (svec.push-ref!
            (&mut out)
            (string.substring
              (& line)
              (string.string-length prefix)
              (- (string.string-length (& line)) (string.string-length prefix)))))
        (set! start (+ stop 1))))
    out))

;; Lines of `text` that start with `prefix`.
(define (count-lines [text : (& str)] [prefix : (& str)]) : i64
  (svec.len (& (lines-with text prefix))))

;; The text of a report's quoted field: `"...\"..."` without its quotes.
(define (unquoted [text : (& str)]) : String
  (let
    [out : String ""]
    [i : i64 1]
    (while (< i (- (string.string-length text) 1))
      (when (string.char-eq (string.string-ref text i) '\\') (+= i 1))
      (set! out (str_cat.str-cat out (string.substring text i 1)))
      (+= i 1))
    out))

;; The report's machine-local root bindings: `root <id> "<host>"` lines.
(define (report-roots [report : (& str)]) : (__tl_dyn-array n.NativeRootBinding)
  (let
    [lines : svec.Vec (lines-with report "root ")]
    [out : (__tl_dyn-array n.NativeRootBinding)
      (__tl_make-array n.NativeRootBinding (svec.len (& lines)))]
    (for [i (iterator.range 0 (svec.len (& lines)))]
      (let
        [line : String (svec.get (& lines) i "")]
        [space : i64 (string.index-of-byte (& line) 0 (cast 32 : u8))]
        (set!
          (array-ref out i)
          (n.NativeRootBinding
            (string.substring (& line) 0 space)
            (unquoted
              (&
                (string.substring
                  (& line)
                  (+ space 1)
                  (- (string.string-length (& line)) (+ space 1)))))))))
    out))

;; Re-load one written frame and revalidate what it names with discovery
;; off; empty, or why it fails.
(define (revalidate-frame
  [path : (& str)]
  [roots : (& (__tl_dyn-array n.NativeRootBinding))]) : String
  (let
    [limits : core.NativeLinkLimits (core.default-limits)]
    (match (io.try-read-file path)
      [(ErrIoBytes _) "the frame cannot be read"]
      [(OkIoBytes contents)
        (let
          [bytes : (__tl_dyn-array u8) (byte_buf.to-array contents)]
          (match (reader.decode
            (& bytes)
            (binary.ProfileDocument)
            (& limits.wire))
            [(reader.Decoded tree)
              (match (profile_schema.decode (ann tree : wire.Value))
                [(profile_schema.Ok profile)
                  (match (codec.encode-profile-record
                    (& profile)
                    (& limits.wire))
                    [(codec.NativeBytes again)
                      (if (not (codec.bytes-equal? (& again) (& bytes)))
                        "the decoded profile does not re-encode to its frame"
                        (match (rv.revalidate
                          (&
                            (rv.ToolchainRootBindings
                              rv.bindings-version
                              (rv.copy-roots roots)))
                          (& (rv.profile-seals (& profile)))
                          false
                          rv.max-total-bytes)
                          [(rv.InventoryAdmitted _) ""]
                          [(rv.InventoryRejected why)
                            (str_cat.str-cat
                              "revalidation rejected "
                              (rv.rejection-text (& why)))]))]
                    [_ "the decoded profile does not re-encode"])]
                [_ "the frame is not a profile"])]
            [_ "the frame does not decode"]))])))

;; Revalidate every frame run 1 wrote; the number revalidated, or -1.
(define (revalidate-frames [work : (& str)] [name : (& str)] [report : (& str)]) : i64
  (let
    [out : String
      (fs.path-join
        work
        (& (fs.path-join (& (str_cat.str-cat (string.copy name) "-1")) "out")))]
    [roots : (__tl_dyn-array n.NativeRootBinding) (report-roots report)]
    (match (fs.try-read-dir (& out))
      [(ErrIoStringVector _)
        (fail
          (& (str_cat.str-cat (string.copy name) " frames cannot be listed")))
        -1]
      [(OkIoStringVector items)
        (for [i (iterator.range 0 (fs.string-vector-len (& items)))]
          (let
            [leaf : String (fs.string-vector-get (& items) i "")]
            [why : String
              (revalidate-frame (& (fs.path-join (& out) (& leaf))) (& roots))]
            (when
              (not (string.eq (& why) ""))
              ;; `fail` reports and returns 1; -1 marks the failure.
              (return
                (-
                  0
                  (fail
                    (& (str_cat.str-cat (string.copy name) " " leaf ": " why))))))))
        (fs.string-vector-len (& items))])))

;; One discover-linux run into `<work>/<name>-<run>`; its stdout, or the
;; failure marker `!` and the reason.
(define (run-once
  [compiler : (& str)]
  [work : (& str)]
  [name : (& str)]
  [run : i64]) : String
  (let
    [dir : String
      (fs.path-join
        work
        (& (str_cat.str-cat (string.copy name) "-" (string.int->string run))))]
    [scratch : String (fs.path-join (& dir) "scratch")]
    [out : String (fs.path-join (& dir) "out")]
    [args : svec.Vec (svec.new)]
    (fs.mkdir-status (& dir))
    (fs.mkdir-status (& scratch))
    (fs.mkdir-status (& out))
    (for [i (iterator.range 0 14)]
      (let
        [values : (Array String 14)
          (array
            "toolchain"
            "discover-linux"
            "--driver"
            (str_cat.str-cat "/usr/bin/" (string.copy name))
            "--dialect"
            (string.copy name)
            "--scratch"
            (string.copy (& scratch))
            "--runtime-floor"
            "2.17"
            "--profile-id"
            (str_cat.str-cat "linux-" (string.copy name))
            "--out-dir"
            (string.copy (& out)))]
        (svec.push-ref! (&mut args) (string.copy (& (array-ref values i))))))
    (match (process.output
      (process.command
        (string.copy compiler)
        (process.args-from-string-vec (& args))))
      [(ErrProcessOutput _) "!the compiler could not be run"]
      [(OkProcessOutput output)
        (cond
          [(!= output.status 0)
            (str_cat.str-cat
              "!run "
              (string.int->string run)
              " exited "
              (string.int->string output.status)
              ":\n"
              output.stdout
              output.stderr)]
          [(!= (entries (& scratch)) 0)
            "!discovery left files in its scratch directory"]
          [else
            (let
              [profiles : i64 (count-lines (& output.stdout) "mode ")]
              [sealed : i64 0]
              (for [i (iterator.range 0 6)]
                (let
                  [keys : (Array String 6)
                    (array
                      "mode relocatable profile sha256 "
                      "mode dyn-nonpie profile sha256 "
                      "mode pie profile sha256 "
                      "mode static profile sha256 "
                      "mode static-pie profile sha256 "
                      "mode dso profile sha256 ")]
                  (+=
                    sealed
                    (count-lines (& output.stdout) (& (array-ref keys i))))))
              (cond
                [(!= profiles 6)
                  (str_cat.str-cat
                    "!reported "
                    (string.int->string profiles)
                    " of 6 modes")]
                [(=
                    (count-lines (& output.stdout) "mode pie profile sha256 ")
                    0)
                  (str_cat.str-cat
                    "!sealed no dynamic PIE profile:\n"
                    output.stdout)]
                [(!= sealed (entries (& out)))
                  (str_cat.str-cat
                    "!sealed "
                    (string.int->string sealed)
                    " profiles but wrote "
                    (string.int->string (entries (& out)))
                    " frames")]
                [(not
                    (and
                      (string.contains (& output.stderr) " peak-rss-kib ")
                      (string.contains (& output.stderr) " child-peak-rss-kib ")
                      (string.contains (& output.stderr) " alloc-bytes ")))
                  (str_cat.str-cat
                    "!printed no RSS/allocation metrics:\n"
                    output.stderr)]
                [else
                  ;; Probe count, output and hashed bytes, peak RSS (self and
                  ;; largest probe) and command-arena allocation of the run.
                  (let
                    [lines : svec.Vec
                      (lines-with (& output.stderr) "toolchain: metrics ")]
                    (for [i (iterator.range 0 (svec.len (& lines)))]
                      (say
                        (&
                          (str_cat.str-cat
                            (string.copy name)
                            " run "
                            (string.int->string run)
                            " metrics "
                            (svec.get (& lines) i ""))))))
                  output.stdout]))])])))

(define (check-driver [compiler : (& str)] [work : (& str)] [name : (& str)]) : i64
  (let
    [first : String (run-once compiler work name 1)]
    (when
      (string.is-string-prefix-at (& first) "!" 0)
      (return
        (fail
          (&
            (str_cat.str-cat
              (string.copy name)
              " "
              (string.substring
                (& first)
                1
                (- (string.string-length (& first)) 1)))))))
    (let
      [second : String (run-once compiler work name 2)]
      (when
        (string.is-string-prefix-at (& second) "!" 0)
        (return
          (fail
            (&
              (str_cat.str-cat
                (string.copy name)
                " "
                (string.substring
                  (& second)
                  1
                  (- (string.string-length (& second)) 1)))))))
      (when
        (not (string.eq (& first) (& second)))
        (return
          (fail
            (&
              (str_cat.str-cat
                (string.copy name)
                " discovery/import is not deterministic")))))
      (let
        [revalidated : i64 (revalidate-frames work name (& first))]
        (when (< revalidated 0) (return 1))
        (say
          (&
            (str_cat.str-cat
              (string.copy name)
              " "
              (svec.get (& (lines-with (& first) "version ")) 0 "\"?\"")
              ": "
              (string.int->string (count-lines (& first) "mode "))
              " modes reported, dynamic PIE sealed, both runs identical, "
              (string.int->string revalidated)
              " profiles re-loaded and revalidated with discovery off"))))
      0)))

(define (main) : i64
  (when
    (< (io.arg-count) 3)
    (return
      (fail
        "usage: real_host_import.tl -- <typelisp compiler> <absolute work dir>")))
  (let
    [compiler : String (absolute (& (io.arg 1)))]
    [work : String (absolute (& (io.arg 2)))]
    [ran : i64 0]
    (fs.mkdir-status (& work))
    (for [i (iterator.range 0 2)]
      (let
        [names : (Array String 2) (array "gcc" "clang")]
        [name : String (string.copy (& (array-ref names i)))]
        (if (=
          (fs.file-kind-status
            (& (str_cat.str-cat "/usr/bin/" (string.copy (& name)))))
          fs.fs-file-kind-regular-code)
          (begin
            (when
              (!= (check-driver (& compiler) (& work) (& name)) 0)
              (return 1))
            (+= ran 1))
          (say
            (&
              (str_cat.str-cat
                "/usr/bin/"
                (string.copy (& name))
                " is absent; skipped"))))))
    (when
      (= ran 0)
      (return
        (fail "no driver ran: neither /usr/bin/gcc nor /usr/bin/clang exists")))
    (say (& (str_cat.str-cat "ok (" (string.int->string ran) " drivers)")))
    0))