;# Fail-closed vswhere locator contract for Windows discovery (#7513).
;#
;# The fixed argument list asks for every product (so Build Tools is
;# included), JSON with packages, and exactly the compiler-owned component
;# IDs. The parser admits a capped schema only: duplicate keys, instances,
;# paths or packages, wrong types, malformed paths or versions and cap
;# overflow all reject the whole document. Selection never picks the newest:
;# zero candidates and several unnamed candidates are both errors.
(import toolchain_profile_windows_import_types as t)
(import toolchain_profile_windows_import_core as wi)
(import stdlib.iterator)
(import stdlib.json)
(import stdlib.sort)
(import stdlib.string)
(import stdlib.str_cat)
(import stdlib.vector)
(import (vector.vector String) as svec)
(import (sort.vec String) as id_sort)

(define max-document-bytes : i64
  8388608)
(define max-depth : i64
  6)
(define max-instances : i64
  32)
(define max-packages : i64
  8192)
(define max-text-bytes : i64
  1024)
(define vc-tools-component : String
  "Microsoft.VisualStudio.Component.VC.Tools.x86.x64")
(define vc-llvm-component : String
  "Microsoft.VisualStudio.Component.VC.Llvm.Clang")

;: One complete, launchable installation that has the required components.
(defstruct VsInstance
  (id String)
  (path String)
  (version String)
  (product String)
  (prerelease bool))

(defenum ResultVsInstances
  (OkVsInstances (__tl_dyn-array VsInstance))
  (ErrVsInstances String))

(defenum ResultVsInstance
  (OkVsInstance VsInstance)
  (ErrVsInstance String))

(define (copy-instance [row : (& VsInstance)]) : VsInstance
  (VsInstance
    (string.copy (& row.id))
    (string.copy (& row.path))
    (string.copy (& row.version))
    (string.copy (& row.product))
    row.prerelease))

(define (llvm? [family : (& f t.WindowsToolFamily)]) : bool
  (match family
    [(t.FamilyLlvm) true]
    [_ false]))

;: The fixed vswhere argv after `argv[0]`. Nothing caller-provided is added.
(define (vswhere-argv [family : (& f t.WindowsToolFamily)] [prerelease : bool]) : svec.Vec
  (let
    [argv : svec.Vec (svec.new)]
    [fixed : (Array String 10)
      (array
        "-products"
        "*"
        "-format"
        "json"
        "-utf8"
        "-nologo"
        "-nocolor"
        "-include"
        "packages"
        "-requires")]
    (for [item (& fixed)]
      (svec.push-ref! (&mut argv) (string.copy item)))
    (svec.push-ref! (&mut argv) (string.copy (& vc-tools-component)))
    (when
      (llvm? family)
      (svec.push-ref! (&mut argv) "-requires")
      (svec.push-ref! (&mut argv) (string.copy (& vc-llvm-component))))
    (when prerelease (svec.push-ref! (&mut argv) "-prerelease"))
    argv))

;; Nesting depth outside strings; -1 when unbalanced.
(define (depth [text : (& s str)]) : i64
  (let
    [deepest : i64 0]
    [current : i64 0]
    [in-string : bool false]
    [escaped : bool false]
    (for [i (iterator.range 0 (string.string-length text))]
      (let
        [c : i64 (cast (string.string-ref text i) : i64)]
        (cond
          [in-string
            (cond
              [escaped (set! escaped false)]
              [(= c 92) (set! escaped true)]
              [(= c 34) (set! in-string false)]
              [else unit])]
          [(= c 34) (set! in-string true)]
          [(or (= c 91) (= c 123))
            (set! current (+ current 1))
            (when (> current deepest) (set! deepest current))]
          [(or (= c 93) (= c 125))
            (set! current (- current 1))
            (when (< current 0) (return -1))]
          [else unit])))
    deepest))

;: Whether `path` is a normalized drive-absolute Windows path: `X:\` then
;: nonempty `\`-separated components, none `.` or `..`, no reserved bytes.
(define (windows-path? [path : (& s str)]) : bool
  (let
    [length : i64 (string.string-length path)]
    [start : i64 3]
    (when (or (< length 4) (> length max-text-bytes)) (return false))
    (let
      [d : i64 (cast (string.string-ref path 0) : i64)]
      (when
        (not
          (and
            (or (and (>= d 65) (<= d 90)) (and (>= d 97) (<= d 122)))
            (= (cast (string.string-ref path 1) : i64) 58)
            (= (cast (string.string-ref path 2) : i64) 92)))
        (return false)))
    (for [i (iterator.range 3 (+ length 1))]
      (let
        [c : i64
          (if (= i length)
            92
            (cast (string.string-ref path i) : i64))]
        (when
          (or
            (< c 32)
            (= c 47)
            (= c 58)
            (= c 42)
            (= c 63)
            (= c 34)
            (= c 60)
            (= c 62)
            (= c 124))
          (return false))
        (when
          (= c 92)
          (let
            [n : i64 (- i start)]
            (when (= n 0) (return false))
            (when
              (and
                (<= n 2)
                (= (cast (string.string-ref path start) : i64) 46)
                (or
                  (= n 1)
                  (= (cast (string.string-ref path (+ start 1)) : i64) 46)))
              (return false))
            (set! start (+ i 1))))))
    true))

(define (instance-id? [text : (& s str)]) : bool
  (let
    [length : i64 (string.string-length text)]
    (when (or (= length 0) (> length 64)) (return false))
    (for [i (iterator.range 0 length)]
      (let
        [c : i64 (cast (string.string-ref text i) : i64)]
        (when
          (not
            (or
              (and (>= c 48) (<= c 57))
              (and (>= c 65) (<= c 90))
              (and (>= c 97) (<= c 122))))
          (return false))))
    true))

;; The index of `key` in `members`, -1 when absent, -2 when duplicated.
(define (member [members : (& m json.JsonMemberSeq)] [key : (& str)]) : i64
  (let
    [found : i64 -1]
    (for [i (iterator.range 0 members.len)]
      (when
        (string.eq (& (array-ref members.slots i).key) key)
        (when (>= found 0) (return -2))
        (set! found i)))
    found))

(define (unique-keys? [members : (& m json.JsonMemberSeq)]) : bool
  (for [i (iterator.range 0 members.len)]
    (when
      (< (member members (& (array-ref members.slots i).key)) 0)
      (return false)))
  true)

;; A bounded string member, or the empty string when absent/mistyped.
(define (text-of [members : (& m json.JsonMemberSeq)] [key : (& str)]) : String
  (let
    [at : i64 (member members key)]
    (if (< at 0)
      ""
      (match (& (array-ref members.slots at).value)
        [(json.JsonString value)
          (if (> (string.string-length value) max-text-bytes)
            ""
            (string.copy value))]
        [_ ""]))))

;; 1 true, 0 false, -1 absent or mistyped.
(define (flag-of [members : (& m json.JsonMemberSeq)] [key : (& str)]) : i64
  (let
    [at : i64 (member members key)]
    (if (< at 0)
      -1
      (match (& (array-ref members.slots at).value)
        [(json.JsonBool value)
          (if value
            1
            0)]
        [_ -1]))))

(define (fail [text : String]) : ResultVsInstances
  (ErrVsInstances (str_cat.str-cat "vswhere: " text)))

;; Every package id once; returns whether each required component is present
;; in `found`, or an error text.
(define (check-packages
  [members : (& m json.JsonMemberSeq)]
  [required : (& r (Array String 2))]
  [found : (&mut f (Array bool 2))]) : String
  (let
    [at : i64 (member members "packages")]
    (when (< at 0) (return "instance lacks a unique packages array"))
    (match (& (array-ref members.slots at).value)
      [(json.JsonArray packages)
        (when
          (> packages.len max-packages)
          (return "packages exceed their cap"))
        (let
          [ids : svec.Vec (svec.new)]
          (for [i (iterator.range 0 packages.len)]
            (match (& (array-ref packages.slots i))
              [(json.JsonObject package)
                (when
                  (not (unique-keys? package))
                  (return "package has duplicate keys"))
                (let
                  [id : String (text-of package "id")]
                  (when
                    (= (string.string-length (& id)) 0)
                    (return "package lacks a string id"))
                  (for [k (iterator.range 0 2)]
                    (when
                      (string.eq (& id) (& (array-ref required k)))
                      (set! (array-ref (deref found) k) true)))
                  (svec.push-ref! (&mut ids) id))]
              [_ (return "package is not an object")]))
          (id_sort.sort! (&mut ids) sort.string-less?)
          (for [i (iterator.range 1 (svec.len (& ids)))]
            (when
              (string.eq
                (& (svec.get (& ids) (- i 1) ""))
                (& (svec.get (& ids) i "")))
              (return
                (str_cat.str-cat
                  "duplicate package id "
                  (svec.get (& ids) i "")))))
          "")]
      [_ "packages is not an array"])))

;: Parse vswhere JSON into the admitted candidates for `family`. Incomplete,
;: unlaunchable, reboot-pending, component-lacking and (without opt-in)
;: prerelease instances are dropped; any schema violation rejects all.
(define (parse-instances
  [text : (& s str)]
  [family : (& f t.WindowsToolFamily)]
  [allow-prerelease : bool]) : ResultVsInstances
  (when
    (> (string.string-length text) max-document-bytes)
    (return (fail "document exceeds its byte cap")))
  (let
    [nesting : i64 (depth text)]
    (when
      (or (< nesting 0) (> nesting max-depth))
      (return (fail "document nesting is unbalanced or exceeds its cap"))))
  (match (json.parse text)
    [(ErrJson message) (fail message)]
    [(OkJson document)
      (match (& document)
        [(json.JsonArray items)
          (when
            (> items.len max-instances)
            (return (fail "instances exceed their cap")))
          (let
            [required : (Array String 2)
              (array
                (string.copy (& vc-tools-component))
                (if (llvm? family)
                  (string.copy (& vc-llvm-component))
                  (string.copy (& vc-tools-component))))]
            [all-ids : (__tl_dyn-array String)
              (__tl_make-array String items.len)]
            [all-paths : (__tl_dyn-array String)
              (__tl_make-array String items.len)]
            [kept : (__tl_dyn-array VsInstance)
              (__tl_make-array VsInstance items.len)]
            [count : i64 0]
            (for [i (iterator.range 0 items.len)]
              (match (& (array-ref items.slots i))
                [(json.JsonObject members)
                  (when
                    (not (unique-keys? members))
                    (return (fail "instance has duplicate keys")))
                  (let
                    [id : String (text-of members "instanceId")]
                    [path : String (text-of members "installationPath")]
                    [version : String (text-of members "installationVersion")]
                    [product : String (text-of members "productId")]
                    [complete : i64 (flag-of members "isComplete")]
                    [launchable : i64 (flag-of members "isLaunchable")]
                    [prerelease : i64 (flag-of members "isPrerelease")]
                    [reboot : i64 (flag-of members "isRebootRequired")]
                    [found : (Array bool 2) (make-array bool 2)]
                    [fields : (Array i64 4) (make-array i64 4)]
                    (when
                      (not (instance-id? (& id)))
                      (return (fail "instanceId is missing or malformed")))
                    (when
                      (not (windows-path? (& path)))
                      (return
                        (fail
                          (str_cat.str-cat
                            "installationPath is not a normalized absolute path: "
                            id))))
                    (when
                      (< (wi.parse-version (& version) (&mut fields)) 3)
                      (return
                        (fail
                          (str_cat.str-cat
                            "installationVersion is malformed: "
                            id))))
                    (when
                      (or
                        (= (string.string-length (& product)) 0)
                        (< complete 0)
                        (< launchable 0)
                        (< prerelease 0)
                        (and
                          (< reboot 0)
                          (>= (member members "isRebootRequired") 0)))
                      (return
                        (fail
                          (str_cat.str-cat
                            "instance state fields are missing or mistyped: "
                            id))))
                    (let
                      [problem : String
                        (check-packages members (& required) (&mut found))]
                      (when
                        (> (string.string-length (& problem)) 0)
                        (return (fail (str_cat.str-cat problem ": " id)))))
                    (let
                      [folded : String (wi.lower (& path))]
                      (for [j (iterator.range 0 i)]
                        (when
                          (or
                            (string.eq (& (array-ref all-ids j)) (& id))
                            (string.eq (& (array-ref all-paths j)) (& folded)))
                          (return
                            (fail
                              (str_cat.str-cat
                                "duplicate instance id or path: "
                                id)))))
                      (set! (array-ref all-ids i) (string.copy (& id)))
                      (set! (array-ref all-paths i) folded))
                    (when
                      (and
                        (= complete 1)
                        (= launchable 1)
                        (!= reboot 1)
                        (array-ref found 0)
                        (array-ref found 1)
                        (or allow-prerelease (= prerelease 0)))
                      (set!
                        (array-ref kept count)
                        (VsInstance id path version product (= prerelease 1)))
                      (set! count (+ count 1))))]
                [_ (return (fail "instance is not an object"))]))
            (let
              [out : (__tl_dyn-array VsInstance)
                (__tl_make-array VsInstance count)]
              (for [i (iterator.range 0 count)]
                (set! (array-ref out i) (copy-instance (& (array-ref kept i)))))
              (OkVsInstances out)))]
        [_ (fail "document is not an array")])]))

(define (before? [a : (& str)] [b : (& str)]) : bool
  (let
    [la : i64 (string.string-length a)]
    [lb : i64 (string.string-length b)]
    (for [i
      (iterator.range
        0
        (if (< la lb)
          la
          lb))]
      (let
        [x : i64 (cast (string.string-ref a i) : i64)]
        [y : i64 (cast (string.string-ref b i) : i64)]
        (when (!= x y) (return (< x y)))))
    (< la lb)))

;: Select the one admitted instance, or the one `wanted` names by instance
;: ID or (case-insensitively) by installation path. Never the newest.
(define (select-instance
  [instances : (& i (__tl_dyn-array VsInstance))]
  [wanted : (& str)]) : ResultVsInstance
  (let
    [count : i64 (array-length instances)]
    (when
      (> (string.string-length wanted) 0)
      (for [k (iterator.range 0 count)]
        (let
          [row : (& i VsInstance) (& (array-ref instances k))]
          (when
            (or
              (string.eq (& row.id) wanted)
              (string.eq (& (wi.lower (& row.path))) (& (wi.lower wanted))))
            (return (OkVsInstance (copy-instance row))))))
      (return
        (ErrVsInstance
          "vswhere: the named instance is not an admitted candidate")))
    (when
      (= count 0)
      (return
        (ErrVsInstance
          "vswhere: no complete, launchable instance has the required components")))
    (when
      (= count 1)
      (let
        [row : (& i VsInstance) (& (array-ref instances 0))]
        (return (OkVsInstance (copy-instance row)))))
    (let
      [order : (__tl_dyn-array i64) (__tl_make-array i64 count)]
      [text : String
        "vswhere: several instances qualify; name one with --instance:"]
      (for [k (iterator.range 0 count)]
        (set! (array-ref order k) k))
      (for [k (iterator.range 1 count)]
        (let
          [j : i64 k]
          (while (and
            (> j 0)
            (before?
              (& (array-ref instances (array-ref order j)).id)
              (& (array-ref instances (array-ref order (- j 1))).id)))
            (let
              [held : i64 (array-ref order j)]
              (set! (array-ref order j) (array-ref order (- j 1)))
              (set! (array-ref order (- j 1)) held)
              (set! j (- j 1))))))
      (for [k (iterator.range 0 count)]
        (let
          [row : (& i VsInstance) (& (array-ref instances (array-ref order k)))]
          (set!
            text
            (str_cat.str-cat
              text
              " "
              (string.copy (& row.id))
              " ("
              (string.copy (& row.path))
              ")"))))
      (ErrVsInstance text))))