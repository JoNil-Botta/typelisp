;; Real-driver discovery: import the host's /usr/bin/gcc and /usr/bin/clang
;; through the bounded probe runner, twice each, and check the discovered
;; request is complete, glibc-consistent and byte-identical across runs.
(import toolchain_profile_probe as probe)
(import toolchain_profile_linux_discovery as discovery)
(import toolchain_profile_linux_discovery_types as d)
(import stdlib.fs)
(import stdlib.io)
(import stdlib.iterator)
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

(define (main) : i64
  (let
    [scratch : String (scratch-dir)]
    (fs.mkdir-status (& scratch))
    (check-driver "/usr/bin/gcc" (d.DialectGcc) "gcc")
    (check-driver "/usr/bin/clang" (d.DialectClang) "clang")
    (fs.remove-file-status
      (& (fs.path-join (& scratch) (& discovery.probe-object-name))))
    (fs.remove-dir-status (& scratch))
    42))