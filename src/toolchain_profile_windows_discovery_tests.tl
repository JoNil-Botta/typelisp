(import toolchain_profile_windows_import_types as t)
(import toolchain_profile_windows_vswhere as vswhere)
(import toolchain_profile_windows_discovery as discovery)
(import stdlib.iterator)
(import stdlib.string)
(import stdlib.str_cat)
(import stdlib.test)
(import stdlib.vector)
(import (vector.vector String) as svec)

(define (packages [llvm : bool]) : String
  (str_cat.str-cat
    "\"packages\":[{\"id\":\"Microsoft.VisualStudio.Component.VC.Tools.x86.x64\",\"version\":\"17.14.36301\",\"type\":\"Component\"}"
    (if llvm
      ",{\"id\":\"Microsoft.VisualStudio.Component.VC.Llvm.Clang\",\"version\":\"17.14.36301\",\"type\":\"Component\"}"
      "")
    "]"))

(define (instance
  [id : String]
  [path : String]
  [product : String]
  [prerelease : String]
  [llvm : bool]) : String
  (str_cat.str-cat
    "{\"instanceId\":\""
    id
    "\",\"installationPath\":\""
    path
    "\",\"installationVersion\":\"17.14.36301.6\",\"productId\":\""
    product
    "\",\"isComplete\":true,\"isLaunchable\":true,\"isPrerelease\":"
    prerelease
    ",\"isRebootRequired\":false,\"displayName\":\"Visual Studio\","
    (packages llvm)
    "}"))

(define (community) : String
  (instance
    "a1b2c3d4"
    "C:\\\\Program Files\\\\Microsoft Visual Studio\\\\2022\\\\Community"
    "Microsoft.VisualStudio.Product.Community"
    "false"
    true))

(define (build-tools) : String
  (instance
    "0f9e8d7c"
    "C:\\\\BuildTools"
    "Microsoft.VisualStudio.Product.BuildTools"
    "false"
    false))

(define (preview) : String
  (instance
    "77777777"
    "D:\\\\VS\\\\Preview"
    "Microsoft.VisualStudio.Product.Enterprise"
    "true"
    false))

(define (parse [text : String] [llvm : bool] [prerelease : bool]) : vswhere.ResultVsInstances
  (vswhere.parse-instances
    (& text)
    (&
      (if llvm
        (t.FamilyLlvm)
        (t.FamilyMsvc)))
    prerelease))

(define (select
  [text : String]
  [llvm : bool]
  [prerelease : bool]
  [wanted : String]) : String
  (match (parse text llvm prerelease)
    [(ErrVsInstances message) message]
    [(OkVsInstances instances)
      (match (vswhere.select-instance (& instances) (& wanted))
        [(ErrVsInstance message) message]
        [(OkVsInstance chosen) (str_cat.str-cat "selected " chosen.id)])]))

(define (expect [actual : String] [expected : String]) : unit
  (test.assert-true
    (string.eq (& actual) (& expected))
    (str_cat.str-cat
      "expected `"
      (string.copy (& expected))
      "`, got `"
      actual
      "`")))

(define (rejects [text : String] [label : String]) : unit
  (test.assert-true
    (match (parse text false false)
      [(ErrVsInstances _) true]
      [_ false])
    label))

(test
  windows-vswhere-argv-is-fixed
  (let
    [argv : svec.Vec (vswhere.vswhere-argv (& (t.FamilyLlvm)) true)]
    [text : String ""]
    (for [i (iterator.range 0 (svec.len (& argv)))]
      (set! text (str_cat.str-cat text " " (svec.get (& argv) i ""))))
    (expect
      text
      " -products * -format json -utf8 -nologo -nocolor -include packages -requires Microsoft.VisualStudio.Component.VC.Tools.x86.x64 -requires Microsoft.VisualStudio.Component.VC.Llvm.Clang -prerelease")))

(test
  windows-vswhere-selects-exactly-one-instance
  (expect
    (select (str_cat.str-cat "[" (community) "]") false false "")
    "selected a1b2c3d4")
  (expect
    (select
      (str_cat.str-cat "[" (community) "," (build-tools) "]")
      false
      false
      "")
    "vswhere: several instances qualify; name one with --instance: 0f9e8d7c (C:\\BuildTools) a1b2c3d4 (C:\\Program Files\\Microsoft Visual Studio\\2022\\Community)")
  (expect
    (select
      (str_cat.str-cat "[" (build-tools) "," (community) "]")
      false
      false
      "c:\\buildtools")
    "selected 0f9e8d7c")
  (expect
    (select
      (str_cat.str-cat "[" (build-tools) "," (community) "]")
      true
      false
      "")
    "selected a1b2c3d4")
  (expect
    (select "[]" false false "")
    "vswhere: no complete, launchable instance has the required components")
  (expect
    (select (str_cat.str-cat "[" (preview) "]") false false "")
    "vswhere: no complete, launchable instance has the required components")
  (expect
    (select (str_cat.str-cat "[" (preview) "]") false true "")
    "selected 77777777")
  (expect
    (select (str_cat.str-cat "[" (community) "]") false false "deadbeef")
    "vswhere: the named instance is not an admitted candidate"))

(test
  windows-vswhere-rejects-malformed-documents
  (rejects "{}" "not an array")
  (rejects "[" "truncated")
  (rejects
    (str_cat.str-cat "[" (community) "," (community) "]")
    "duplicate instance")
  (rejects
    (str_cat.str-cat
      "["
      (community)
      ","
      (instance
        "99999999"
        "c:\\\\program files\\\\microsoft visual studio\\\\2022\\\\community"
        "Microsoft.VisualStudio.Product.Community"
        "false"
        false)
      "]")
    "case-folded duplicate path")
  (rejects
    (str_cat.str-cat
      "["
      (instance "a1" "Program Files\\\\VS" "p" "false" false)
      "]")
    "relative path")
  (rejects
    (str_cat.str-cat
      "["
      (instance "a1" "C:\\\\VS\\\\..\\\\x" "p" "false" false)
      "]")
    "dot-dot component")
  (rejects "[{\"instanceId\":\"a1\",\"instanceId\":\"a2\"}]" "duplicate key")
  (rejects
    "[{\"instanceId\":\"a1\",\"installationPath\":\"C:\\\\VS\",\"installationVersion\":\"17.x\",\"productId\":\"p\",\"isComplete\":true,\"isLaunchable\":true,\"isPrerelease\":false,\"packages\":[]}]"
    "malformed version")
  (rejects
    "[{\"instanceId\":\"a1\",\"installationPath\":\"C:\\\\VS\",\"installationVersion\":\"17.1.2.3\",\"productId\":\"p\",\"isComplete\":\"yes\",\"isLaunchable\":true,\"isPrerelease\":false,\"packages\":[]}]"
    "mistyped state")
  (rejects
    "[{\"instanceId\":\"a1\",\"installationPath\":\"C:\\\\VS\",\"installationVersion\":\"17.1.2.3\",\"productId\":\"p\",\"isComplete\":true,\"isLaunchable\":true,\"isPrerelease\":false}]"
    "missing packages")
  (rejects
    "[{\"instanceId\":\"a1\",\"installationPath\":\"C:\\\\VS\",\"installationVersion\":\"17.1.2.3\",\"productId\":\"p\",\"isComplete\":true,\"isLaunchable\":true,\"isPrerelease\":false,\"packages\":[{\"id\":\"x\"},{\"id\":\"x\"}]}]"
    "duplicate package")
  (rejects "[[[[[[[[1]]]]]]]]" "nesting cap"))

(test
  windows-default-toolset-version-is-strict
  (expect (discovery.default-version "14.44.35207\r\n") "14.44.35207")
  (expect (discovery.default-version "14.44.35207") "14.44.35207")
  (expect (discovery.default-version "14.44\n") "")
  (expect (discovery.default-version "14.44.35207 \n") "")
  (expect (discovery.default-version "14.44.35207\n\n") ""))

;; One AMD64 object: a 20-byte header, `count` section headers, then the
;; directive bytes shared by every `.drectve` header.
(define (object [directives : String] [count : i64] [name : String]) : (__tl_dyn-array
    u8)
  (let
    [size : i64 (string.string-length (& directives))]
    [raw : i64 (+ 20 (* 40 count))]
    [data : (__tl_dyn-array u8) (__tl_make-array u8 (+ raw size))]
    (set! (array-ref data 0) (cast 0x64 : u8))
    (set! (array-ref data 1) (cast 0x86 : u8))
    (set! (array-ref data 2) (cast count : u8))
    (for [s (iterator.range 0 count)]
      (let
        [h : i64 (+ 20 (* 40 s))]
        (for [k (iterator.range 0 (string.string-length (& name)))]
          (set!
            (array-ref data (+ h k))
            (cast (string.string-ref (& name) k) : u8)))
        (set! (array-ref data (+ h 16)) (cast (bit-and size 255) : u8))
        (set! (array-ref data (+ h 17)) (cast (shr size 8) : u8))
        (set! (array-ref data (+ h 20)) (cast (bit-and raw 255) : u8))
        (set! (array-ref data (+ h 21)) (cast (shr raw 8) : u8))
        (set! (array-ref data (+ h 37)) (cast 0x0a : u8))
        (set! (array-ref data (+ h 38)) (cast 0x10 : u8))))
    (for [k (iterator.range 0 size)]
      (set!
        (array-ref data (+ raw k))
        (cast (string.string-ref (& directives) k) : u8)))
    data))

(define (evidence [data : (__tl_dyn-array u8)]) : String
  (match (discovery.object-evidence 0 (& data))
    [(ErrEvidence message) message]
    [(OkEvidence row)
      (let
        [text : String "ok"]
        (for [i (iterator.range 0 (array-length (& row.default-libs)))]
          (set!
            text
            (str_cat.str-cat
              text
              " lib:"
              (string.copy (& (array-ref row.default-libs i))))))
        (for [i (iterator.range 0 (array-length (& row.mismatches)))]
          (set!
            text
            (str_cat.str-cat
              text
              " mismatch:"
              (string.copy (& (array-ref row.mismatches i))))))
        text)]))

(test
  windows-crt-probe-object-evidence
  (expect
    (evidence
      (object
        "   /DEFAULTLIB:\"MSVCRT\" /DEFAULTLIB:\"OLDNAMES\" "
        1
        ".drectve"))
    "ok lib:MSVCRT lib:OLDNAMES")
  (expect
    (evidence
      (object
        "/FAILIFMISMATCH:\"RuntimeLibrary=MD_DynamicRelease\" /DEFAULTLIB:msvcrt"
        1
        ".drectve"))
    "ok lib:msvcrt mismatch:RuntimeLibrary=MD_DynamicRelease")
  (expect
    (evidence (object "/DEFAULTLIB:MSVCRT" 1 ".text"))
    "probe object has no .drectve section")
  (expect
    (evidence (object "/DEFAULTLIB:MSVCRT" 2 ".drectve"))
    "probe object has more than one .drectve section")
  (test.assert-true
    (string.is-string-prefix-at
      (& (evidence (object "/DEFAULTLIB:MSVCRT /EXPORT:steal" 1 ".drectve")))
      "probe object carries an unexpected directive"
      0)
    "export directive rejected")
  (test.assert-true
    (not
      (string.is-string-prefix-at
        (& (evidence (object "@resp.rsp" 1 ".drectve")))
        "ok"
        0))
    "response file rejected")
  (let
    [whole : (__tl_dyn-array u8) (object "/DEFAULTLIB:MSVCRT" 1 ".drectve")]
    [cut : (__tl_dyn-array u8) (__tl_make-array u8 30)]
    (for [k (iterator.range 0 30)]
      (set! (array-ref cut k) (array-ref whole k)))
    (test.assert-true
      (not (string.is-string-prefix-at (& (evidence cut)) "ok" 0))
      "truncated object rejected")))