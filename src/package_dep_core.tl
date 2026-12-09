;; package_dep_core.tl - Typed package dependency declarations: source identity
;; and activation by dependency context and TypeLisp target.
;;
;; The manifest loader parses activation qualifiers here, the build layer
;; reads typed sources here, and every command selects its active view with
;; `package-dep-active?`. Lock projection reuses the same identity.
(import stdlib.clone as clone_gen)
(import stdlib.string)
(import stdlib.str_cat_runtime as str_cat)
(import compiler_intern as ci)
(import read as reader)

;: The dependency context a command phase compiles in. Production emission
;: and public analysis use `NormalContext`; test material (inline tests,
;: doctests, repository test roots) uses `TestContext`.
(defenum PackageDepContext
  (NormalContext)
  (TestContext))

(clone_gen.gen-clone PackageDepContext)

;: The TypeLisp targets a declaration applies to.
(defenum PackageDepTargets
  (AllTargets)
  (LinuxTarget)
  (WindowsTarget))

(clone_gen.gen-clone PackageDepTargets)

;: A declaration's activation: `test-only` declarations join only the test
;: view; target-specific declarations join only views for that target.
(defstruct PackageDepActivation
  (test-only bool)
  (targets PackageDepTargets))

(clone_gen.gen-clone PackageDepActivation)

(defenum ResultPackageDepActivation
  (:must-use)
  (Ok PackageDepActivation)
  (Err String))

(defenum ResultPackageDepContext
  (:must-use)
  (Ok PackageDepContext)
  (Err String))

;: Exact Git source identity: normalized remote URL plus its pin.
(defstruct PackageDepGitSource
  (remote String)
  (pin-kind String)
  (pin-value String))

(clone_gen.gen-clone PackageDepGitSource)

;: A declaration's source: a package-relative path or an exact Git source.
(defenum PackageDepSource
  (PackageDepPath String)
  (PackageDepGit PackageDepGitSource))

(clone_gen.gen-clone PackageDepSource)

(defenum ResultPackageDepSource
  (:must-use)
  (Ok PackageDepSource)
  (Err String))

(define package-dep-github-prefix : String
  "https://github.com/")
(define package-dep-linux-target : String
  "linux-x86_64")
(define package-dep-windows-target : String
  "windows-x86_64")

;: The canonical default: a normal dependency for every target.
(define (package-dep-activation-default) : PackageDepActivation
  (PackageDepActivation false (AllTargets)))

(define (package-dep-context-name [context : PackageDepContext]) : String
  (match context
    [(NormalContext) "normal"]
    [(TestContext) "test"]))

(define (package-dep-context-parse [name : (& str)]) : ResultPackageDepContext
  (cond
    [(string.eq name "normal") (Ok (NormalContext))]
    [(string.eq name "test") (Ok (TestContext))]
    [else
      (Err
        (str_cat.str-cat
          "unknown dependency context `"
          (string.copy name)
          "`; expected normal or test"))]))

(define (package-dep-targets-include?
  [targets : (& PackageDepTargets)]
  [target : (& str)]) : bool
  (match targets
    [(AllTargets) true]
    [(LinuxTarget) (string.eq target package-dep-linux-target)]
    [(WindowsTarget) (string.eq target package-dep-windows-target)]))

;: Whether two declarations have the same activation, as a lock row records it.
(define (package-dep-activation-eq?
  [left : (& PackageDepActivation)]
  [right : (& PackageDepActivation)]) : bool
  (and
    (= left.test-only right.test-only)
    (string.eq
      (& (package-dep-targets-name (& left.targets)))
      (& (package-dep-targets-name (& right.targets))))))

;: Pure activation selection: why a declaration is inactive for one context
;: and requested TypeLisp target, or "" when it is active. A normal
;: declaration is active in both contexts; a test-only declaration only in
;: `TestContext`. Targets compare against the requested TypeLisp target name,
;: never the host. Each failed condition is named, joined by "; ".
(define (package-dep-inactive-reason
  [activation : (& PackageDepActivation)]
  [context : (& PackageDepContext)]
  [target : (& str)]) : String
  (let
    [test-only : bool
      (and
        activation.test-only
        (match context
          [(NormalContext) true]
          [(TestContext) false]))]
    [context-reason : String
      (if test-only
        "test-only, inactive in dependency context normal"
        "")]
    (if (package-dep-targets-include? (& activation.targets) target)
      context-reason
      (str_cat.str-cat
        (if test-only
          (str_cat.str-cat context-reason "; ")
          "")
        "targets "
        (package-dep-targets-name (& activation.targets))
        ", inactive for "
        (string.copy target)))))

(define (package-dep-active?
  [activation : (& PackageDepActivation)]
  [context : PackageDepContext]
  [target : (& str)]) : bool
  (string.eq (& (package-dep-inactive-reason activation (& context) target)) ""))

(define (package-dep-qualifier-error [alias : (& str)] [message : (& str)]) : String
  (str_cat.str-cat
    "manifest dependency `"
    (string.copy alias)
    "` "
    (string.copy message)))

(define (package-dep-symbol-text [name-id : ci.InternSyntaxId]) : String
  (reader.symbol-text-for-syntax-id name-id))

(define (package-dep-parse-context
  [alias : (& str)]
  [tail : (& program (Slice reader.SpannedSexpr))]) : ResultPackageDepActivation
  (match tail
    [(slice (Sym name-id _))
      (let
        [name : String (package-dep-symbol-text name-id)]
        (cond
          [(string.eq name "test")
            (Ok (PackageDepActivation true (AllTargets)))]
          [(string.eq name "normal")
            (Err
              (package-dep-qualifier-error
                alias
                "spells the default `(context normal)`; omit the qualifier"))]
          [else
            (Err
              (package-dep-qualifier-error
                alias
                (&
                  (str_cat.str-cat
                    "has unknown context `"
                    name
                    "`; the only qualifier context is `test`"))))]))]
    [_
      (Err
        (package-dep-qualifier-error
          alias
          "qualifier `context` takes one symbol: `(context test)`"))]))

(define (package-dep-parse-targets
  [alias : (& str)]
  [tail : (& program (Slice reader.SpannedSexpr))]
  [linux : bool]
  [windows : bool]) : ResultPackageDepActivation
  (match tail
    [(slice)
      (cond
        [(and linux windows)
          (Err
            (package-dep-qualifier-error
              alias
              "lists every target; omit `targets` to select all targets"))]
        [linux (Ok (PackageDepActivation false (LinuxTarget)))]
        [windows (Ok (PackageDepActivation false (WindowsTarget)))]
        [else
          (Err
            (package-dep-qualifier-error
              alias
              "qualifier `targets` must name at least one target"))])]
    [(slice (Sym name-id _) & rest)
      (let
        [name : String (package-dep-symbol-text name-id)]
        (cond
          [(string.eq name package-dep-linux-target)
            (if linux
              (Err
                (package-dep-qualifier-error
                  alias
                  "repeats target `linux-x86_64`"))
              (package-dep-parse-targets alias rest true windows))]
          [(string.eq name package-dep-windows-target)
            (if windows
              (Err
                (package-dep-qualifier-error
                  alias
                  "repeats target `windows-x86_64`"))
              (package-dep-parse-targets alias rest linux true))]
          [else
            (Err
              (package-dep-qualifier-error
                alias
                (&
                  (str_cat.str-cat
                    "has unknown target `"
                    name
                    "`; expected linux-x86_64 or windows-x86_64"))))]))]
    [(slice _ & _)
      (Err
        (package-dep-qualifier-error
          alias
          "qualifier `targets` takes target symbols"))]))

(define (package-dep-parse-qualifiers-from
  [alias : (& str)]
  [qualifiers : (& program (Slice reader.SpannedSexpr))]
  [out : PackageDepActivation]
  [has-context : bool]
  [has-targets : bool]) : ResultPackageDepActivation
  (match qualifiers
    [(slice) (Ok out)]
    [(slice head & rest)
      (match (reader.sexpr-view head)
        [(List (slice (Sym kind-id _) & tail))
          (let
            [kind : String (package-dep-symbol-text kind-id)]
            (cond
              [(string.eq kind "context")
                (when
                  has-context
                  (return
                    (Err
                      (package-dep-qualifier-error
                        alias
                        "repeats qualifier `context`"))))
                (match (package-dep-parse-context alias tail)
                  [(Err message) (Err message)]
                  [(Ok parsed)
                    (package-dep-parse-qualifiers-from
                      alias
                      rest
                      (PackageDepActivation parsed.test-only out.targets)
                      true
                      has-targets)])]
              [(string.eq kind "targets")
                (when
                  has-targets
                  (return
                    (Err
                      (package-dep-qualifier-error
                        alias
                        "repeats qualifier `targets`"))))
                (match (package-dep-parse-targets alias tail false false)
                  [(Err message) (Err message)]
                  [(Ok parsed)
                    (package-dep-parse-qualifiers-from
                      alias
                      rest
                      (PackageDepActivation out.test-only parsed.targets)
                      has-context
                      true)])]
              [else
                (Err
                  (package-dep-qualifier-error
                    alias
                    (&
                      (str_cat.str-cat
                        "has unknown qualifier `"
                        kind
                        "`; expected `(context test)` or `(targets ...)`"))))]))]
        [_
          (Err
            (package-dep-qualifier-error
              alias
              "qualifiers after the source must be `(context test)` or `(targets ...)`"))])]))

;: Parse the optional qualifiers that follow a dependency's source. Omitted
;: qualifiers are the canonical normal, all-target default; spelling that
;: default explicitly is rejected as non-canonical.
(define (package-dep-parse-activation
  [alias : (& str)]
  [qualifiers : (& program (Slice reader.SpannedSexpr))]) : ResultPackageDepActivation
  (package-dep-parse-qualifiers-from
    alias
    qualifiers
    (package-dep-activation-default)
    false
    false))

;: The single interpretation of a manifest dependency location. The loader
;: normalizes GitHub sources to `<remote>#<pin-kind>=<pin-value>`; every
;: other location is a package-relative path.
(define (package-dep-source-from-location [location : (& str)]) : ResultPackageDepSource
  (unless
    (string.is-string-prefix-at location package-dep-github-prefix 0)
    (return (Ok (PackageDepPath (string.copy location)))))
  (let
    [n : i64 (string.string-length location)]
    [hash : i64 (string.index-of-byte location 0 (cast '#' : u8))]
    (when (<= hash 0) (return (Err "has invalid normalized path")))
    (let
      [pin : String (string.substring location (+ hash 1) (- n (+ hash 1)))]
      [pin-len : i64 (string.string-length pin)]
      [eq : i64 (string.index-of-byte (& pin) 0 (cast '=' : u8))]
      (cond
        [(<= eq 0) (Err "has invalid pin")]
        [(= eq (- pin-len 1)) (Err "has empty pin")]
        [else
          (Ok
            (PackageDepGit
              (PackageDepGitSource
                (string.substring location 0 hash)
                (string.substring (& pin) 0 eq)
                (string.substring (& pin) (+ eq 1) (- pin-len (+ eq 1))))))]))))

(define (package-dep-targets-name [targets : (& PackageDepTargets)]) : String
  (match targets
    [(AllTargets) "all"]
    [(LinuxTarget) (string.copy package-dep-linux-target)]
    [(WindowsTarget) (string.copy package-dep-windows-target)]))

;: Rebuild an activation from its worker-handoff spelling: a context name and
;: `all` or one target name.
(define (package-dep-activation-from-names
  [context : (& str)]
  [targets : (& str)]) : ResultPackageDepActivation
  (let
    [test-only : bool
      (match (package-dep-context-parse context)
        [(Ok (NormalContext)) false]
        [(Ok (TestContext)) true]
        [(Err message) (return (Err message))])]
    (cond
      [(string.eq targets "all")
        (Ok (PackageDepActivation test-only (AllTargets)))]
      [(string.eq targets package-dep-linux-target)
        (Ok (PackageDepActivation test-only (LinuxTarget)))]
      [(string.eq targets package-dep-windows-target)
        (Ok (PackageDepActivation test-only (WindowsTarget)))]
      [else
        (Err
          (str_cat.str-cat
            "unknown dependency targets `"
            (string.copy targets)
            "`"))])))