;; Real-driver discovery: import the host's /usr/bin/gcc and /usr/bin/clang,
;; each only when installed, through the bounded probe runner, twice each,
;; and check the discovered request is complete, glibc-consistent and
;; byte-identical across runs.
(import toolchain_profile_probe as probe)
(import toolchain_profile_linux_discovery as discovery)
(import toolchain_profile_linux_discovery_types as d)
(import stdlib.byte_buf)
(import stdlib.env)
(import stdlib.fs)
(import stdlib.io)
(import stdlib.iterator)
(import stdlib.process)
(import stdlib.string)
(import stdlib.str_cat)
(import stdlib.test)
(import stdlib.vector)
(import (vector.vector String) as svec)

(define (self-path) : String
  (let
    [arg : String (io.arg 0)]
    (if (fs.path-absolute? (& arg))
      arg
      (fs.path-join (& (fs.current-dir)) (& arg)))))

(define (scratch-dir) : String
  (str_cat.str-cat (self-path) ".discovery-scratch"))

(define (run
  [authority : probe.ProbeAuthority]
  [driver : (& str)]
  [dialect : d.LinuxDriverDialect]) : discovery.ResultLinuxDiscovery
  (discovery.discover
    authority
    driver
    dialect
    (& (scratch-dir))
    (svec.new)
    (svec.new)))

(define (resolved? [tool : (& d.DiscoveredTool)]) : bool
  (match tool
    [(ToolResolved file) (= (string.string-length (& file.digest)) 64)]
    [(ToolUnsupported _) false]))

(define (plan-roles-ok? [plan : (& d.DiscoveredLinkPlan)]) : bool
  (let
    [objects : i64 0]
    [outputs : i64 0]
    (for [k (iterator.range 0 (array-length plan.args))]
      (match (& (array-ref plan.args k))
        [(LinkCallerObjects) (+= objects 1)]
        [(LinkCallerOutput) (+= outputs 1)]
        [(LinkLiteral _) unit]))
    (and (= objects 1) (= outputs 1))))

(define (check-request
  [request : (& d.LinuxDiscoveredImportRequest)]
  [label : (& str)]) : unit
  (test.assert-true
    (string.is-string-prefix-at (& request.target-triple) "x86_64-" 0)
    (str_cat.str-cat label ": x86-64 target"))
  (test.assert-true
    (match (& request.runtime)
      [(RuntimeGlibc) true]
      [_ false])
    (str_cat.str-cat label ": consistent glibc evidence"))
  (test.assert-true
    (> (string.string-length (& request.loader)) 0)
    (str_cat.str-cat label ": loader"))
  (test.assert-true
    (resolved? (& request.linker))
    (str_cat.str-cat label ": linker resolved"))
  (test.assert-true
    (resolved? (& request.assembler))
    (str_cat.str-cat label ": assembler resolved"))
  (test.assert-true
    (resolved? (& request.archiver))
    (str_cat.str-cat label ": archiver resolved"))
  (test.assert-true
    (> (array-length request.program-dirs) 0)
    (str_cat.str-cat label ": program dirs"))
  (test.assert-true
    (> (array-length request.library-dirs) 0)
    (str_cat.str-cat label ": library dirs"))
  (test.assert-true
    (= (array-length request.plans) 6)
    (str_cat.str-cat label ": six modes"))
  (for [i (iterator.range 0 6)]
    (check-plan (& (array-ref request.plans i)) i label)))

(define (check-plan
  [plan : (& d.DiscoveredLinkPlan)]
  [i : i64]
  [label : (& str)]) : unit
  (let
    [name : String (d.mode-name (& plan.mode))]
    (if plan.supported
      (test.assert-true
        (plan-roles-ok? plan)
        (str_cat.str-cat label ": roles of " name))
      (test.assert-true
        (> (string.string-length (& plan.reason)) 0)
        (str_cat.str-cat label ": reason for " name)))
    (when
      (or (= i 1) (= i 2) (= i 5))
      (test.assert-true
        plan.supported
        (str_cat.str-cat label ": dynamic mode " name)))))

(define (check-driver
  [driver : (& str)]
  [dialect : d.LinuxDriverDialect]
  [label : (& str)]) : unit
  (let
    [first : String
      (match (run (probe.setup-discovery-authority) driver dialect)
        [(OkLinuxDiscovery request)
          (check-request (& request) label)
          (discovery.render (& request))]
        [(ErrLinuxDiscovery message)
          (io.panic (& (str_cat.str-cat label ": " message)))])]
    [second : String
      (match (run (probe.setup-discovery-authority) driver dialect)
        [(OkLinuxDiscovery request) (discovery.render (& request))]
        [(ErrLinuxDiscovery message)
          (io.panic (& (str_cat.str-cat label ": " message)))])]
    (test.assert-true
      (string.eq (& first) (& second))
      (str_cat.str-cat label ": deterministic request"))
    (test.assert-true
      (match (run (probe.no-discovery-authority) driver dialect)
        [(OkLinuxDiscovery _) false]
        [(ErrLinuxDiscovery _) true])
      (str_cat.str-cat label ": discovery disabled outside setup"))))

;; ---- fake GCC driver --------------------------------------------------------
;; TYPELISP_PROBE_FIXTURE=fake-gcc:<root> or fake-gcc-mutate:<root>.
(define (out [text : (& str)]) : unit
  (io.stdout-write (byte_buf.str-as-bytes text)))

(define (err [text : (& str)]) : unit
  (io.stderr-write (byte_buf.str-as-bytes text)))

(define (has-arg? [value : (& str)]) : bool
  (let
    [found : bool false]
    (for [i (iterator.range 1 (io.arg-count))]
      (when (string.eq (& (io.arg i)) value) (set! found true)))
    found))

(define (object-arg) : String
  (let
    [found : String ""]
    (for [i (iterator.range 1 (io.arg-count))]
      (when
        (string.eq (& (fs.basename (& (io.arg i)))) "typelisp-probe.o")
        (set! found (io.arg i))))
    found))

(define (link-line [root : (& str)] [mode : (& str)] [extra : (& str)]) : String
  (str_cat.str-cat
    " "
    root
    "/bin1/collect2 --build-id \"--hash-style=gnu\" -m elf_x86_64 -dynamic-linker"
    " /lib64/ld-linux-x86-64.so.2 "
    mode
    " -o "
    (fs.path-join (& (fs.dirname (& (object-arg)))) "typelisp-probe.out")
    " "
    root
    "/lib/Scrt1.o "
    (object-arg)
    extra
    " -lc\n"))

(define (fake-gcc [root : (& str)] [mutate : bool]) : i64
  (cond
    [(has-arg? "-dumpmachine") (out "x86_64-pc-linux-gnu\n")]
    [(has-arg? "-dumpfullversion") (out "99.1.0\n")]
    [(has-arg? "-print-sysroot") unit]
    [(has-arg? "-print-search-dirs")
      (out
        (&
          (str_cat.str-cat
            "install: "
            root
            "/\nprograms: ="
            root
            "/bin1/:"
            root
            "/bin2/\nlibraries: ="
            root
            "/lib/\n")))]
    [(has-arg? "-print-prog-name=as") (out "as\n")]
    [(has-arg? "-print-prog-name=ld")
      (out (& (str_cat.str-cat root "/tools/ld\n")))]
    [(has-arg? "-print-prog-name=ar") (out "ar\n")]
    [(has-arg? "-print-file-name=libc_nonshared.a")
      (out (& (str_cat.str-cat root "/lib/libc_nonshared.a\n")))]
    [(has-arg? "-r")
      (when
        mutate
        (io.write-file (& (object-arg)) (byte_buf.str-as-bytes "changed")))
      (err (& (link-line root "-r" "")))]
    [(has-arg? "-no-pie") (return 1)]
    [(has-arg? "-pie") (err (& (link-line root "-pie" "")))]
    [(has-arg? "-static")
      (err (& (link-line root "-static" " /tmp/ccRand0m.o")))]
    [(has-arg? "-static-pie")
      (err
        (& (link-line root "-static-pie" " -plugin-opt=-fresolution=/x/y.res")))]
    [(has-arg? "-shared")
      (err
        (&
          (str_cat.str-cat
            " "
            root
            "/libexec/as -o x.o\n"
            (link-line root "-shared" ""))))]
    [else (return 2)])
  0)

;; ELF64 stub files stand in for the auxiliary tools; they are pinned, never run.
(define (write-stub [path : (& str)] [tag : i64]) : unit
  (let
    [buf : byte_buf.ByteBuf (byte_buf.new)]
    [header : (Array i64 6) (array 127 69 76 70 2 1)]
    (for [i (iterator.range 0 6)]
      (set! buf (byte_buf.push buf (cast (array-ref header i) : u8))))
    (set! buf (byte_buf.push buf (cast tag : u8)))
    (io.write-file path (byte_buf.as-bytes (& buf)))))

(define (fake-root) : String
  (str_cat.str-cat (self-path) ".fake-root"))

(define (make-fake-root) : unit
  (let
    [root : String (fake-root)]
    (fs.mkdir-status (& root))
    (for [i (iterator.range 0 5)]
      (let
        [names : (Array String 5) (array "bin1" "bin2" "tools" "lib" "libexec")]
        (fs.mkdir-status (& (fs.path-join (& root) (& (array-ref names i)))))))
    (write-stub (& (str_cat.str-cat root "/bin2/as")) 1)
    (write-stub (& (str_cat.str-cat root "/tools/ld")) 2)
    (write-stub (& (str_cat.str-cat root "/bin1/ar")) 3)
    (write-stub (& (str_cat.str-cat root "/bin2/ar")) 4)))

(define (remove-fake-root) : unit
  (let
    [root : String (fake-root)]
    [files : (Array String 4)
      (array "/bin2/as" "/tools/ld" "/bin1/ar" "/bin2/ar")]
    [dirs : (Array String 5) (array "/bin1" "/bin2" "/tools" "/lib" "/libexec")]
    (for [i (iterator.range 0 4)]
      (fs.remove-file-status (& (str_cat.str-cat root (& (array-ref files i))))))
    (for [i (iterator.range 0 5)]
      (fs.remove-dir-status (& (str_cat.str-cat root (& (array-ref dirs i))))))
    (fs.remove-dir-status (& root))
    unit))

(define (fake-run [mode : (& str)]) : discovery.ResultLinuxDiscovery
  (fake-run-in mode (& (scratch-dir))))

(define (fake-run-in [mode : (& str)] [scratch : (& str)]) : discovery.ResultLinuxDiscovery
  (let
    [names : svec.Vec (svec.new)]
    [values : svec.Vec (svec.new)]
    (svec.push-ref! (&mut names) "TYPELISP_PROBE_FIXTURE")
    (svec.push-ref! (&mut values) (str_cat.str-cat mode ":" (fake-root)))
    (discovery.discover
      (probe.setup-discovery-authority)
      (& (self-path))
      (d.DialectGcc)
      scratch
      names
      values)))

(define (plan-supported?
  [request : (& d.LinuxDiscoveredImportRequest)]
  [i : i64]) : bool
  (array-ref request.plans i).supported)

(define (check-fake-gcc) : unit
  (make-fake-root)
  (match (fake-run "fake-gcc")
    [(ErrLinuxDiscovery message)
      (io.panic (& (str_cat.str-cat "fake gcc: " message)))]
    [(OkLinuxDiscovery request)
      (test.assert-true
        (match (& request.assembler)
          [(ToolResolved file)
            (string.eq
              (& file.path)
              (& (str_cat.str-cat (fake-root) "/bin2/as")))]
          [(ToolUnsupported _) false])
        "a bare tool resolves through the driver program directories")
      (test.assert-true
        (resolved? (& request.linker))
        "an absolute tool is pinned directly")
      (test.assert-true
        (match (& request.archiver)
          [(ToolResolved _) false]
          [(ToolUnsupported _) true])
        "two distinct files for one bare name are ambiguous")
      (test.assert-true (plan-supported? (& request) 0) "relocatable plan")
      (test.assert-true (not (plan-supported? (& request) 1)) "rejected mode")
      (test.assert-true (plan-supported? (& request) 2) "collect2 pie plan")
      (test.assert-true (not (plan-supported? (& request) 3)) "temporary row")
      (test.assert-true (not (plan-supported? (& request) 4)) "plugin row")
      (test.assert-true (not (plan-supported? (& request) 5)) "extra command")
      (test.assert-true
        (match (& request.runtime)
          [(RuntimeUnknown _) true]
          [_ false])
        "a missing libc_nonshared.a file never classifies by name alone")])
  (test.assert-true
    (match (fake-run "fake-gcc-reject")
      [(OkLinuxDiscovery _) false]
      [(ErrLinuxDiscovery message)
        (string.is-string-prefix-at (& message) "target: " 0)])
    "a rejected identity query stops discovery")
  (test.assert-true
    (match (fake-run "fake-gcc-mutate")
      [(OkLinuxDiscovery _) false]
      [(ErrLinuxDiscovery _) true])
    "a changed probe object stops discovery")
  (remove-fake-root))

;; Fixture setup runs a fixed system tool; a failure aborts the smoke. An
;; empty `c` is left out.
(define (run-tool! [tool : (& str)] [a : (& str)] [b : (& str)] [c : (& str)]) : unit
  (match (process.output
    (process.command
      (string.copy tool)
      (process.args-cons
        (string.copy a)
        (process.args-cons
          (string.copy b)
          (if (= (string.string-length c) 0)
            (process.args-empty)
            (process.args-cons (string.copy c) (process.args-empty)))))))
    [(OkProcessOutput output)
      (test.assert-true (= output.status 0) (string.copy tool))]
    [(ErrProcessOutput _) (io.panic tool)]))

(define (read-text [path : (& str)]) : String
  (match (io.try-read-file path)
    [(OkIoBytes bytes) (byte_buf.to-string bytes)]
    [(ErrIoBytes _) ""]))

(define (dir-entries [path : (& str)]) : i64
  (match (fs.try-read-dir path)
    [(OkIoStringVector entries) (svec.len (& entries.items))]
    [(ErrIoStringVector _) -1]))

(define (discovered? [result : discovery.ResultLinuxDiscovery]) : bool
  (match result
    [(OkLinuxDiscovery _) true]
    [(ErrLinuxDiscovery message)
      (io.panic (& (str_cat.str-cat "fake gcc: " message)))]))

;; Discovery owns only a private directory inside scratch: a user file named
;; like the probe object survives untouched, a symlink there is never
;; followed, and an unwritable scratch is a typed error, not an abort.
(define (check-scratch-safety) : unit
  (make-fake-root)
  (let
    [scratch : String (scratch-dir)]
    [planted : String
      (fs.path-join (& scratch) (& discovery.probe-object-name))]
    [victim : String (str_cat.str-cat (self-path) ".victim")]
    (io.write-file (& planted) (byte_buf.str-as-bytes "user bytes"))
    (test.assert-true (discovered? (fake-run "fake-gcc")) "planted file run")
    (test.assert-true
      (string.eq (& (read-text (& planted))) "user bytes")
      "a pre-existing probe-object name in scratch survives untouched")
    (test.assert-true
      (= (dir-entries (& scratch)) 1)
      "the private probe directory is removed")
    (fs.remove-file-status (& planted))
    (io.write-file (& victim) (byte_buf.str-as-bytes "victim bytes"))
    (run-tool! "/bin/ln" "-s" (& victim) (& planted))
    (test.assert-true (discovered? (fake-run "fake-gcc")) "symlink run")
    (test.assert-true
      (string.eq (& (read-text (& victim))) "victim bytes")
      "a symlink in scratch is never followed")
    (test.assert-true
      (string.eq (& (read-text (& planted))) "victim bytes")
      "the symlink itself is left in place")
    (fs.remove-file-status (& planted))
    (fs.remove-file-status (& victim))
    (test.assert-true
      (= (dir-entries (& scratch)) 0)
      "scratch is left as it was found"))
  (let
    [locked : String (str_cat.str-cat (self-path) ".locked-scratch")]
    [canary : String
      (fs.path-join
        (& (str_cat.str-cat (self-path) ".locked-scratch"))
        "canary")]
    (fs.mkdir-status (& locked))
    (run-tool! "/bin/chmod" "555" (& locked) "")
    (if (= (fs.mkdir-status (& canary)) 0)
      ;; Privileged users ignore directory modes; nothing to observe.
      (begin
        (fs.remove-dir-status (& canary))
        (out "skip: unwritable scratch needs an unprivileged user\n"))
      (test.assert-true
        (match (fake-run-in "fake-gcc" (& locked))
          [(OkLinuxDiscovery _) false]
          [(ErrLinuxDiscovery message)
            (string.eq
              (& message)
              "a private probe directory could not be created in scratch")])
        "an unwritable scratch is a typed discovery error"))
    (run-tool! "/bin/chmod" "755" (& locked) "")
    (fs.remove-dir-status (& locked)))
  (remove-fake-root))

(define (installed? [path : (& str)]) : bool
  (= (fs.file-kind-status path) fs.fs-file-kind-regular-code))

(define (main) : i64
  (when
    (env.var-exists? "TYPELISP_PROBE_FIXTURE")
    (let
      [value : String (env.var-value "TYPELISP_PROBE_FIXTURE")]
      [colon : i64 (string.index-of-byte (& value) 0 (cast 58 : u8))]
      [mode : String (string.substring (& value) 0 colon)]
      [root : String
        (string.substring
          (& value)
          (+ colon 1)
          (- (string.string-length (& value)) (+ colon 1)))]
      (when (string.eq (& mode) "fake-gcc-reject") (return 1))
      (return (fake-gcc (& root) (string.eq (& mode) "fake-gcc-mutate")))))
  (let
    [scratch : String (scratch-dir)]
    (fs.mkdir-status (& scratch))
    (check-fake-gcc)
    (check-scratch-safety)
    ;; Real drivers are opt-in: each runs only when the host installs it.
    (when
      (installed? "/usr/bin/gcc")
      (check-driver "/usr/bin/gcc" (d.DialectGcc) "gcc"))
    (when
      (installed? "/usr/bin/clang")
      (check-driver "/usr/bin/clang" (d.DialectClang) "clang"))
    (test.assert-true
      (= (dir-entries (& scratch)) 0)
      "discovery leaves scratch empty")
    (fs.remove-dir-status (& scratch))
    42))