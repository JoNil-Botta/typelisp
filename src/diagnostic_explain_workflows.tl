;; Worked explanations for package, source-tool and native emission diagnostics.
(define (diagnostic-explain-e0401)
  (:cold) : String
  "E0401: cannot read package manifest

Description:
    TypeLisp could not open or read the package manifest.

Setup in an empty directory (shell):
    mkdir -p src
    printf '%s\\n' '(define (main) : i64 0)' > src/main.tl
    printf '%s\\n' '(package (name \"app\") (version \"1\") (kind bin))' > typelisp.pkg

Minimal failing example:
    typelisp build --manifest-path missing.pkg

Fix:
    Point `--manifest-path` at a readable `(package ...)` file. Without that
    option, run the command below a directory containing typelisp.pkg.

Corrected example:
    typelisp build --manifest-path typelisp.pkg

See also:
    A missing dependency manifest identifies the dependency source or the
    dependency's typelisp.pkg. The application manifest declares its root.
")

(define (diagnostic-explain-e0402)
  (:cold) : String
  "E0402: malformed package manifest

Description:
    The lexer or reader could not read the manifest, or its outer form was
    not a package declaration.

Setup in an empty directory (shell):
    mkdir -p src
    printf '%s\\n' '(define (main) : i64 0)' > src/main.tl

Minimal failing example:
    printf '%s\\n' '(package (name \"app\") (version \"1\") (kind bin)' > typelisp.pkg
    typelisp build --manifest-path typelisp.pkg

Fix:
    Close the package form with `)`. Use one `(package ...)` form with
    fields such as `(name \"app\")` and `(version \"1\")`.

Corrected example:
    printf '%s\\n' '(package (name \"app\") (version \"1\") (kind bin))' > typelisp.pkg
    typelisp build --manifest-path typelisp.pkg

See also:
    The primary location is in the manifest itself. A source import may
    be shown as a secondary location when it caused the manifest to load.
")

(define (diagnostic-explain-e0403)
  (:cold) : String
  "E0403: invalid package manifest

Description:
    The package form was readable but contained a bad or duplicate field, or
    the loader could not infer an omitted setting.

Setup in an empty directory (shell):
    mkdir -p src
    printf '%s\\n' '(define (main) : i64 0)' > src/main.tl

Minimal failing example:
    printf '%s\\n' '(package (name \"app\") (version \"1\") (kind bin) (name \"again\"))' > typelisp.pkg
    typelisp build --manifest-path typelisp.pkg

Fix:
    Keep one `name` field. Use the field-specific help to correct unknown
    fields, invalid values, or an ambiguous default entry.

Corrected example:
    printf '%s\\n' '(package (name \"app\") (version \"1\") (kind bin))' > typelisp.pkg
    typelisp build --manifest-path typelisp.pkg

See also:
    The marked field belongs to the package being read, which may be a
    dependency with its own typelisp.pkg.
")

(define (diagnostic-explain-e0404)
  (:cold) : String
  "E0404: package dependency violates policy

Description:
    A dependency declaration broke a package policy. Static libraries
    cannot declare normal dependencies. A Git `rev` must be a full,
    lowercase hexadecimal object ID of 40 or 64 digits. Under `--offline`,
    a tag or branch pin needs a matching typelisp.lock entry.

Setup in an empty directory (shell):
    mkdir -p src
    printf '%s\\n' '(define (main) : i64 0)' > src/main.tl
    mkdir -p helper/src
    printf '%s\\n' '(define (answer) : i64 42)' > helper/src/lib.tl
    printf '%s\\n' '(package (name \"app\") (version \"1\") (kind bin) (dependencies (helper \"helper\")))' > typelisp.pkg

Minimal failing example:
    printf '%s\\n' '(package (name \"helper\") (version \"1\") (kind staticlib) (dependencies (core \"../core\")))' > helper/typelisp.pkg
    typelisp build --manifest-path typelisp.pkg

Fix:
    Remove the unused dependency from the static library. The application
    declares the normal dependencies it uses directly.

Corrected example:
    printf '%s\\n' '(package (name \"helper\") (version \"1\") (kind staticlib))' > helper/typelisp.pkg
    typelisp build --manifest-path typelisp.pkg

See also:
    For a library, the source span points to its kind. The consuming
    application's dependency declaration is in a different manifest.
")

(define (diagnostic-explain-e0405)
  (:cold) : String
  "E0405: invalid package dependency graph

Description:
    A resolved dependency could not enter the package graph, for example
    because an application uses a binary package as a normal dependency.

Setup in an empty directory (shell):
    mkdir -p src
    printf '%s\\n' '(define (main) : i64 0)' > src/main.tl
    mkdir -p helper/src
    printf '%s\\n' '(define (answer) : i64 42)' > helper/src/lib.tl
    printf '%s\\n' '(package (name \"app\") (version \"1\") (kind bin) (dependencies (helper \"helper\")))' > typelisp.pkg

Minimal failing example:
    printf '%s\\n' '(package (name \"helper\") (version \"1\") (kind bin))' > helper/typelisp.pkg
    typelisp build --manifest-path typelisp.pkg

Fix:
    Point `helper` at a dependency-free `staticlib` package.

Corrected example:
    printf '%s\\n' '(package (name \"helper\") (version \"1\") (kind staticlib))' > helper/typelisp.pkg
    typelisp build --manifest-path typelisp.pkg

See also:
    The diagnostic identifies the rejected dependency's manifest. Follow
    the alias back to the `dependencies` field in the application.
")

(define (diagnostic-explain-e0406)
  (:cold) : String
  "E0406: invalid package lockfile

Description:
    The lockfile could not be parsed or it contained invalid fields or pins.

Setup in an empty directory (shell):
    mkdir -p src
    printf '%s\\n' '(define (main) : i64 0)' > src/main.tl
    printf '%s\\n' '(package (name \"app\") (version \"1\") (kind bin))' > typelisp.pkg

Minimal failing example:
    printf '%s\\n' '(typelisp-lock (version \"v2\") (dependencies)' > typelisp.lock
    typelisp build --manifest-path typelisp.pkg

Fix:
    Restore a valid lockfile from version control or move the malformed
    file aside and run `typelisp build` with `--update-lock`.

Corrected example:
    printf '%s\\n' '(typelisp-lock (version \"v2\") (dependencies))' > typelisp.lock
    typelisp build --manifest-path typelisp.pkg

See also:
    The lockfile is separate from typelisp.pkg. `--update-lock` rewrites
    it from the manifest without reading the existing lockfile.
")

(define (diagnostic-explain-e0407)
  (:cold) : String
  "E0407: package lock does not match manifest

Description:
    The existing lockfile did not describe the requested graph under
    `--locked` or `--frozen`, or a required lock entry was missing.

Setup in an empty directory (shell):
    mkdir -p src
    printf '%s\\n' '(define (main) : i64 0)' > src/main.tl
    printf '%s\\n' '(package (name \"app\") (version \"1\") (kind bin))' > typelisp.pkg

Minimal failing example:
    printf '%s\\n' '(typelisp-lock (version \"v2\") (dependencies
      (dependency (alias \"old\") (url \"https://github.com/acme/lib.git\")
        (pin (tag \"v1\")) (context normal) (targets all)
        (commit \"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa\"))))' > typelisp.lock
    typelisp build --manifest-path typelisp.pkg --locked

Fix:
    Run `typelisp build` with `--update-lock` and the desired manifest. Review
    and commit the resulting typelisp.lock.

Corrected example:
    typelisp build --manifest-path typelisp.pkg --update-lock
    typelisp build --manifest-path typelisp.pkg --locked

See also:
    Compare the alias, URL and pin in typelisp.pkg and typelisp.lock.
    `--locked` and `--frozen` do not rewrite typelisp.lock.
")

(define (diagnostic-explain-e0408)
  (:cold) : String
  "E0408: package lock transaction failed

Description:
    Reading or publishing typelisp.lock failed. Publication can fail if
    the destination is unwritable or another writer changes the lock.

Setup in an empty directory (shell):
    mkdir -p src
    printf '%s\\n' '(define (main) : i64 0)' > src/main.tl
    printf '%s\\n' '(package (name \"app\") (version \"1\") (kind bin))' > typelisp.pkg

Minimal failing example:
    mkdir typelisp.lock
    typelisp build --manifest-path typelisp.pkg

Fix:
    Check the destination path and permissions. When another build is
    updating the lock, let it finish and retry against the new file.

Corrected example:
    rmdir typelisp.lock
    typelisp build --manifest-path typelisp.pkg

See also:
    The transaction identifies its lockfile path. Check the live lockfile
    alongside the manifest after any failed update.
")

(define (diagnostic-explain-e0409)
  (:cold) : String
  "E0409: cannot admit package cache entry

Description:
    A required package cache entry or artifact could not be read, built, or
    installed. Prebuilt dependency archives and interfaces are required
    on routes that consume those artifacts. `--offline` and `--frozen`
    never fetch a missing source entry; run `typelisp fetch` online first.

Setup in an empty directory (shell):
    mkdir -p src
    printf '%s\\n' '(define (main) : i64 0)' > src/main.tl
    mkdir -p helper/src
    printf '%s\\n' '(define (answer) : i64 42)' > helper/src/lib.tl
    printf '%s\\n' '(package (name \"app\") (version \"1\") (kind bin) (dependencies (helper \"helper\")))' > typelisp.pkg
    printf '%s\\n' '(package (name \"helper\") (version \"1\") (kind staticlib))' > helper/typelisp.pkg
    printf '%s\\n' \\
        '(import stdlib.test)' \\
        '(import helper.src.lib as h)' \\
        '(define (main) : i64 (h.answer))' \\
        '(test helper-value (test.assert-i64-eq 42 (h.answer) \"answer\"))' > src/main.tl
    typelisp check --manifest-path typelisp.pkg

Minimal failing example:
    mv helper/target/dev/helper.tli helper.saved
    typelisp test --list --manifest-path typelisp.pkg

Fix:
    Restore the interface from the matching build of helper and list the tests again.

Corrected example:
    mv helper.saved helper/target/dev/helper.tli
    typelisp test --list --manifest-path typelisp.pkg

See also:
    The path may refer to an archive, interface, or cache directory outside
    the consuming package.
")

(define (diagnostic-explain-e0410)
  (:cold) : String
  "E0410: package cache integrity failure

Description:
    A checkout or prebuilt package artifact failed an integrity check. An
    interface or companion may be malformed, belong to another compiler
    or target, or fail to match current sources. A fetched checkout can
    also contain an out-of-root path. `--offline` and `--frozen` report a
    corrupt source entry instead of repairing it.

Setup in an empty directory (shell):
    mkdir -p src
    printf '%s\\n' '(define (main) : i64 0)' > src/main.tl
    mkdir -p helper/src
    printf '%s\\n' '(define (answer) : i64 42)' > helper/src/lib.tl
    printf '%s\\n' '(package (name \"app\") (version \"1\") (kind bin) (dependencies (helper \"helper\")))' > typelisp.pkg
    printf '%s\\n' '(package (name \"helper\") (version \"1\") (kind staticlib))' > helper/typelisp.pkg
    printf '%s\\n' \\
        '(import stdlib.test)' \\
        '(import helper.src.lib as h)' \\
        '(define (main) : i64 (h.answer))' \\
        '(test helper-value (test.assert-i64-eq 42 (h.answer) \"answer\"))' > src/main.tl
    typelisp check --manifest-path typelisp.pkg

Minimal failing example:
    mv helper/target/dev/helper.tli helper.saved
    printf '%s\\n' 'CORRUPT' > helper/target/dev/helper.tli
    typelisp test --list --manifest-path typelisp.pkg

Fix:
    Restore the interface from the matching build of helper and list the tests again.

Corrected example:
    mv helper.saved helper/target/dev/helper.tli
    typelisp test --list --manifest-path typelisp.pkg

See also:
    The failing artifact or checkout belongs to the dependency. Check its
    manifest, source root and applicable lock entry together.
")

(define (diagnostic-explain-e0601)
  (:cold) : String
  "E0601: invalid tool options

Description:
    The arguments, options, target or execution mode cannot be used with this
    command.

Setup in an empty directory (shell):
    printf '%s\\n' '(define (main) : i64 0)' > ok.tl

Minimal failing example:
    typelisp fmt --unknown ok.tl

Fix:
    Run the command with `--help` and correct the offending option or
    combination.

Corrected example:
    typelisp fmt ok.tl

See also:
    typelisp fmt `--help`; typelisp lint `--help`; typelisp doc `--help`; typelisp
    test `--help`.
")

(define (diagnostic-explain-e0602)
  (:cold) : String
  "E0602: tool source discovery failed

Description:
    The command could not find or read the package manifest, enumerate source
    files, or prepare the package dependencies it needs.

Setup in an empty directory (shell):
    printf '%s\\n' '(package (name \"app\") (version \"1\") (kind bin))' > typelisp.pkg

Minimal failing example:
    typelisp fmt --manifest-path typelisp.pkg

Fix:
    Add the missing source under src so package discovery finds it.

Corrected example:
    mkdir -p src
    printf '%s\\n' '(define (main) : i64 0)' > src/main.tl
    typelisp fmt --manifest-path typelisp.pkg

See also:
    docs/diagnostic-codes.md; typelisp build `--help`.
")

(define (diagnostic-explain-e0603)
  (:cold) : String
  "E0603: tool input read failed

Description:
    The command could not read a source, manifest fragment or batch list it
    uses as input. Compiler loader diagnostics such as E0301 can also appear
    when the tool loads a source graph.

Setup in an empty directory (shell):
    printf '%s\\n' '(define (main) : i64 0)' > ok.tl

Minimal failing example:
    typelisp fmt missing.tl

Fix:
    Check that the path exists, is a readable file and resolves from the
    current directory.

Corrected example:
    typelisp fmt ok.tl

See also:
    E0301; typelisp doc `--help`; typelisp test `--help`.
")

(define (diagnostic-explain-e0604)
  (:cold) : String
  "E0604: tool output write failed

Description:
    A tool could not write its report to stdout, rewrite a source file, or
    create its documentation output.

Setup in an empty directory (shell):
    printf '%s\\n' '(define (main) : i64 0)' > source.tl

Minimal failing example:
    typelisp doc source.tl missing-dir/output.md

Fix:
    Check that stdout is writable and its reader is open. For file output,
    check the parent directory, write permissions and available space.

Corrected example:
    mkdir missing-dir
    typelisp doc source.tl missing-dir/output.md

See also:
    typelisp fmt `--help`; typelisp doc `--help`.
")

(define (diagnostic-explain-e0605)
  (:cold) : String
  "E0605: formatter could not read source syntax

Description:
    The formatter could not tokenize the input or build its concrete syntax
    tree. The location points at the token or delimiter that stopped
    formatting.

Setup in an empty directory (shell):
    printf '%s\\n' '(define x : i64 1' > bad.tl

Minimal failing example:
    typelisp fmt bad.tl

Fix:
    Correct the source syntax before formatting the file.

Corrected example:
    printf '%s\\n' '(define x : i64 1)' > bad.tl
    typelisp fmt bad.tl

See also:
    E0101; E0102; typelisp fmt `--help`.
")

(define (diagnostic-explain-e0606)
  (:cold) : String
  "E0606: source requires formatting

Description:
    The source differs from the formatter output. Check mode reports the
    difference and exits unsuccessfully.

Setup in an empty directory (shell):
    printf '%s\\n' '(define x : i64  1)' > unformatted.tl

Minimal failing example:
    typelisp fmt --check unformatted.tl

Fix:
    Run typelisp fmt on that file and review the resulting diff.

Corrected example:
    typelisp fmt unformatted.tl
    typelisp fmt --check unformatted.tl

See also:
    typelisp fmt `--help`.
")

(define (diagnostic-explain-e0607)
  (:cold) : String
  "E0607: lint analysis failed

Description:
    Lint could not resolve an import during package analysis, or a required
    semantic analysis failed. A nested source diagnostic identifies compiler
    errors when available.

Setup in an empty directory (shell):
    printf '%s\\n' '(import no.such.module)
    (define (main) : i64 (unsafe (module.missing)))' > main.tl

Minimal failing example:
    typelisp lint main.tl

Fix:
    Fix the import or the source problem identified in the accompanying
    message and rerun lint.

Corrected example:
    printf '%s\\n' '(define (main) : i64 0)' > main.tl
    typelisp lint main.tl

See also:
    E0303; typelisp lint `--help`.
")

(define (diagnostic-explain-e0608)
  (:cold) : String
  "E0608: documentation example failed

Description:
    A documentation fence is invalid, an example did not match its declared
    result, or a runnable example could not be built or run. Nested source
    diagnostics keep their compiler codes.

Setup in an empty directory (shell):
    printf '%s\\n' ';# ```tl expect-error
    ;# (define (answer) : i64 42)
    ;# ```' > example.tl

Minimal failing example:
    typelisp doc --test example.tl

Fix:
    Correct the fence or example. Here the fence declares `expect-error` for
    an example that type-checks; drop the option, or use the fence options
    that describe the expected result.

Corrected example:
    printf '%s\\n' ';# ```tl
    ;# (define (answer) : i64 42)
    ;# ```' > example.tl
    typelisp doc --test example.tl

See also:
    typelisp doc `--help`; docs/testing-and-bootstrap.md.
")

(define (diagnostic-explain-e0609)
  (:cold) : String
  "E0609: test harness failed

Description:
    The driver could not prepare, compile, link or run the test harness, or a
    package integration test source has no main function.

Setup in an empty directory (shell):
    printf '%s\\n' \\
        '(import stdlib.io)' \\
        '(test example (io.panic \"child crashed\"))' > test.tl

Minimal failing example:
    typelisp test test.tl

Fix:
    Correct the source or harness setup described by the message. For a child
    process failure, inspect its output and exit status.

Corrected example:
    printf '%s\\n' \\
        '(import stdlib.test)' \\
        '(test example (test.assert-i64-eq 42 42 \"answer\"))' > test.tl
    typelisp test test.tl

See also:
    typelisp test `--help`; docs/testing-and-bootstrap.md.
")

(define (diagnostic-explain-e0610)
  (:cold) : String
  "E0610: inline test failed

Description:
    A generated inline test executable finished with one or more failed tests.

Setup in an empty directory (shell):
    printf '%s\\n' \\
        '(import stdlib.test)' \\
        '(test sum (test.assert-i64-eq 3 (+ 2 2) \"sum\"))' > test.tl

Minimal failing example:
    typelisp test test.tl

Fix:
    Use the test name and its reported assertion to correct the tested
    behavior or expected result.

Corrected example:
    printf '%s\\n' \\
        '(import stdlib.test)' \\
        '(test sum (test.assert-i64-eq 4 (+ 2 2) \"sum\"))' > test.tl
    typelisp test test.tl

See also:
    E0609; typelisp test `--help`.
")

(define (diagnostic-explain-e0701)
  (:cold) : String
  "E0701: invalid specialization argument

Description:
    The specializer evaluates each comptime argument before lowering. Its value
    must have the declared type and the call must supply every parameter.

Minimal failing example:
    (define (answer [comptime n : i64]) : i64 n)
    (define (main) : i64 (answer true))

Fix:
    Pass an integer to the i64 parameter.

Corrected example:
    (define (answer [comptime n : i64]) : i64 n)
    (define (main) : i64 (answer 1))

See also:
    SPEC.md, compile-time function parameters. The rule applies on both targets.
")

(define (diagnostic-explain-e0702)
  (:cold) : String
  "E0702: compile-time value used as runtime storage

Description:
    Specialization substitutes a value into the function body. A compile-time
    parameter has no mutable slot or runtime address. Type values and syntax
    values have no runtime representation.

Minimal failing example:
    (define (bad [comptime n : i64]) : i64 (set! n 1) n)
    (define (main) : i64 (bad 3))

Fix:
    Copy the compile-time value into a local variable before assigning to it.

Corrected example:
    (define (bad [comptime n : i64]) : i64 (let [x : i64 n] (set! x 1) x))
    (define (main) : i64 (bad 3))

See also:
    SPEC.md, compile-time function parameters. Both targets specialize before
    lowering.
")

(define (diagnostic-explain-e0703)
  (:cold) : String
  "E0703: invalid generated declaration identity

Description:
    A generated item must agree with its declared identity. Multiple expansions
    of one key must yield compatible declarations in the destination module. The
    diagnostic notes identify the generator and key when available.

Setup in an empty directory (shell):
    cat > main.tl <<'EOF'
    (import stdlib.comptime)

    (defmacro (emit [value : comptime.Expr]) : Decls
      (match value
        [(comptime.Expr.Int _) `(module generated.target (define answer : i64 1))]
        [_ `(module generated.target (define answer : i64 2))]))

    (defmacro (make-one) : Module
      `(begin (module generated.one) (emit 3)))
    (defmacro (make-two) : Module
      `(begin (module generated.two) (emit (+ 1 2))))
    (import (make-one) as one)
    (import (make-two) as two)
    (define (main) : i64 42)
    EOF

Minimal failing example:
    typelisp check main.tl

Fix:
    Use the same expansion for both declarations of generated.target.answer.

Corrected example:
    sed 's/(emit (+ 1 2))/(emit 3)/' main.tl > fixed.tl
    typelisp check fixed.tl

See also:
    SPEC.md, generated declarations. Identity is shared across importing files on
    Linux and Windows.
")

(define (diagnostic-explain-e0710)
  (:cold) : String
  "E0710: unsupported reference representation

Description:
    Lowering cannot represent this reference in the selected signature or storage
    place. For example, a mutable reference to a callable parameter needs an
    unsupported representation.

Minimal failing example:
    (define (answer) : i64 42)
    (define (read [slot : (&mut slot (-> i64))]) : i64 42)
    (define (main) : i64 (let [f : (-> i64) answer] (read (&mut f))))

Fix:
    Pass the callable by value and call it directly.

Corrected example:
    (define (answer) : i64 42)
    (define (read [f : (-> i64)]) : i64 (f))
    (define (main) : i64 (read answer))

See also:
    docs/language-guide.md, expression forms and callable values. Both x86-64
    targets use this lowering.
")

(define (diagnostic-explain-e0711)
  (:cold) : String
  "E0711: unsupported SIMD lowering

Description:
    The selected vector backend cannot lower this foreach body, operation or
    imported helper shape. The message names the unsupported operation or
    required specialization.

Setup in an empty directory (shell):
    cat > main.tl <<'EOF'
    (define (fill [xs : (& r (__tl_dyn-array i32))]
                  [ys : (&mut r (__tl_dyn-array f32))] [n : i64]) : unit
      (foreach ([i : i64 0 n])
        (if (> (array-ref xs i) (cast 0 : i32))
          (set! (array-ref ys i) (cast (array-ref xs i) : f32))
          unit)))
    (define (main) : i64
      (let [xs : (__tl_dyn-array i32) (__tl_make-array i32 8)]
           [ys : (__tl_dyn-array f32) (__tl_make-array f32 8)]
        (fill (& xs) (&mut ys) 8)
        0))
    EOF

Minimal failing example:
    typelisp compile main.tl -o main.s --backend-mode avx2

Fix:
    Select the scalar backend for this masked conversion.

Corrected example:
    typelisp compile main.tl -o main.s --backend-mode scalar

See also:
    SPEC.md, SPMD foreach. The selected lane type, mask context and backend mode
    matter on both targets.
")

(define (diagnostic-explain-e0712)
  (:cold) : String
  "E0712: invalid package SIMD specialization

Description:
    :spmd-callable exports a helper specialization from a package. Its
    parameter classes, lane width, index and result must match both the
    function and the selected private ABI.

Setup in an empty directory (shell):
    cat > main.tl <<'EOF'
    (define (helper [x : i64])
      (:spmd-callable (specialization (lanes 8) (args varying)
                       (result varying) (index-param 0)))
      : i64 (+ x 1))
    (define (main) : i64 (helper 41))
    EOF

Minimal failing example:
    typelisp compile main.tl -o main.s

Fix:
    Remove the package specialization annotation from the standalone helper.

Corrected example:
    cat > main.tl <<'EOF'
    (define (helper [x : i64]) : i64 (+ x 1))
    (define (main) : i64 (helper 41))
    EOF
    typelisp compile main.tl -o main.s

See also:
    SPEC.md, :spmd-callable. Linux and Windows use the same private ABI.
")

(define (diagnostic-explain-e0713)
  (:cold) : String
  "E0713: unsupported C aggregate ABI

Description:
    The selected target cannot pass this aggregate by value across a C call.
    Classification depends on the layout of its fields, including nested fields.

Setup in an empty directory (shell):
    cat > main.tl <<'EOF'
    (defstruct Inner (value (Box u8)))
    (defstruct Outer (inner Inner))
    (extern (consume [value : Outer]) : i64)
    (define (main) : i64 (consume (Outer (Inner (box (cast 0 : u8))))))
    EOF

Minimal failing example:
    typelisp compile main.tl -o main.s --target windows-x86_64

Fix:
    If the foreign function takes a byte, declare the parameter as u8 and pass
    a byte. Keep the extern declaration and foreign signature in agreement.

Corrected example:
    cat > main.tl <<'EOF'
    (extern (consume [value : u8]) : i64)
    (define (main) : i64 (consume (cast 0 : u8)))
    EOF
    typelisp compile main.tl -o main.s --target windows-x86_64

See also:
    SPEC.md, C ABI and extern declarations.
")

(define (diagnostic-explain-e0720)
  (:cold) : String
  "E0720: invalid native symbol

Description:
    Native definitions share a symbol namespace with imports, runtime helpers and
    the entry point. An explicit export needs a valid and unique assembler
    symbol.

Setup in an empty directory (shell):
    cat > main.tl <<'EOF'
    (define (a) (:export-symbol \"same\") : i64 1)
    (define (b) (:export-symbol \"same\") : i64 2)
    (define (main) : i64 (+ (a) (b)))
    EOF

Minimal failing example:
    typelisp compile main.tl -o main.s

Fix:
    Give b a distinct export name.

Corrected example:
    cat > main.tl <<'EOF'
    (define (a) (:export-symbol \"same\") : i64 1)
    (define (b) (:export-symbol \"second\") : i64 2)
    (define (main) : i64 (+ (a) (b)))
    EOF
    typelisp compile main.tl -o main.s

See also:
    SPEC.md, extern declarations and :export-symbol. ELF and COFF both check
    native names before assembly.
")

(define (diagnostic-explain-e0721)
  (:cold) : String
  "E0721: private SIMD calling convention limit

Description:
    An AVX-512 helper call passes at most eight varying value arguments and five
    varying bool arguments. A separate mask register carries the active lanes.

Setup in an empty directory (shell):
    cat > main.tl <<'EOF'
    (define (sum9 [a : f64] [b : f64] [c : f64] [d : f64] [e : f64]
                  [f : f64] [g : f64] [h : f64] [i : f64]) : f64
      (+ (+ (+ a b) (+ c d)) (+ (+ e f) (+ g (+ h i)))))
    (define (fill [xs : (&mut r (__tl_dyn-array f64))] [n : i64]) : unit
      (foreach ([k : i64 0 n])
        (let [x : f64 (array-ref xs k)]
          (set! (array-ref xs k)
            (sum9 x (+ x 1.0) (+ x 2.0) (+ x 3.0) (+ x 4.0)
                    (+ x 5.0) (+ x 6.0) (+ x 7.0) (+ x 8.0))))))
    (define (main) : i64
      (let [xs : (__tl_dyn-array f64) (__tl_make-array f64 8)]
        (fill (&mut xs) 8)
        (cast (array-ref xs 0) : i64)))
    EOF

Minimal failing example:
    typelisp compile main.tl -o main.s --backend-mode avx512

Fix:
    Use the scalar backend for this nine-argument helper, or refactor the call
    to fit the AVX-512 register limit.

Corrected example:
    typelisp compile main.tl -o main.s --backend-mode scalar

See also:
    SPEC.md, SPMD helpers. The private AVX-512 register limits apply on Linux and
    Windows.
")

(define (diagnostic-explain-e0722)
  (:cold) : String
  "E0722: raw syscall requires Linux

Description:
    A raw syscall uses the Linux x86-64 kernel calling convention. Windows target
    assembly cannot use that interface.

Setup in an empty directory (shell):
    cat > main.tl <<'EOF'
    (define (main) : i64 (unsafe (syscall 39)))
    EOF

Minimal failing example:
    typelisp compile main.tl -o main.s --target windows-x86_64

Fix:
    Call the Windows process-ID API when targeting Windows.

Corrected example:
    cat > main.tl <<'EOF'
    (extern (pid) : u32 (:abi c) (:symbol \"GetCurrentProcessId\"))
    (define (main) : i64 (cast (pid) : i64))
    EOF
    typelisp compile main.tl -o main.s --target windows-x86_64

See also:
    SPEC.md, syscall and extern. The selected compilation target controls this
    diagnostic, including cross-compilation.
")

(define (diagnostic-explain-e0723)
  (:cold) : String
  "E0723: raw thread creation in a shared object

Description:
    The Linux shared-object runtime relies on host-created threads. A reachable
    reference to the raw tl_thread_init entry would create a thread with
    incompatible runtime state.

Setup in an empty directory (shell):
    cat > main.tl <<'EOF'
    (extern (initialize) : unit (:symbol \"tl_thread_init\"))

    (define (start) : unit
      (initialize))

    (define (main) : i64
      (start)
      0)
    EOF

Minimal failing example:
    TYPELISP_BACKEND_CODE_MODEL=shared-object typelisp compile main.tl -o main.s --target linux-x86_64

Fix:
    Compile the internal worker with --no-entry. Link it into the shared object
    with a default-visibility shim that calls work. A host-created thread can
    call the shim through the shared object's public entry point.

Corrected example:
    cat > main.tl <<'EOF'
    (define (work) (:export-symbol \"work\") : i64 42)
    EOF
    TYPELISP_BACKEND_CODE_MODEL=shared-object typelisp compile main.tl -o main.s --target linux-x86_64 --no-entry

See also:
    docs/compiler-architecture.md, Linux shared objects. This restriction belongs
    to the Linux shared-object code model.
")

(define (diagnostic-explain-e0724)
  (:cold) : String
  "E0724: executable requires main

Description:
    An executable needs an entry function. A file containing only declarations or
    library functions can produce library code.

Setup in an empty directory (shell):
    cat > main.tl <<'EOF'
    (define value : i64 7)
    EOF

Minimal failing example:
    typelisp compile main.tl -o main.s

Fix:
    Emit library assembly with --no-entry, or define main for an executable.

Corrected example:
    typelisp compile main.tl -o main.s --no-entry

See also:
    docs/language-guide.md, programs and declarations. The executable entry is
    required on Linux and Windows.
")

(define (diagnostic-explain-e0725)
  (:cold) : String
  "E0725: external symbol in relocatable PIC output

Description:
    The `--pic` fixup table describes references within a single image. It cannot
    resolve a call to a separately linked external function.

Setup in an empty directory (shell):
    cat > main.tl <<'EOF'
    (extern (foreign-call [n : i64]) : i64 (:abi c) (:symbol \"foreign_exact\"))
    (define (main) : i64 (foreign-call 1))
    EOF

Minimal failing example:
    typelisp compile main.tl -o main.s --pic

Fix:
    Define the function within the image, or compile without --pic and link
    the external provider.

Corrected example:
    cat > main.tl <<'EOF'
    (define (foreign-call [n : i64]) : i64 n)
    (define (main) : i64 (foreign-call 1))
    EOF
    typelisp compile main.tl -o main.s --pic

See also:
    The `--pic` option in compile help. Both ELF and COFF use the internal fixup
    planner.
")

(define (diagnostic-explain-e0730)
  (:cold) : String
  "E0730: assembly rejected by object encoder

Description:
    The target encoder could not turn the input assembly into an object. Its
    detailed reason accompanies the diagnostic. A failure on assembly emitted
    unmodified by the compiler should be reported with the source and target.

Setup in an empty directory (shell):
    cat > main.s <<'EOF'
    .text
        frobnicate
    EOF

Minimal failing example:
    typelisp assemble main.s -o main.o

Fix:
    Replace the unknown instruction with a valid return instruction.

Corrected example:
    cat > main.s <<'EOF'
    .text
        ret
    EOF
    typelisp assemble main.s -o main.o

See also:
    The assemble command’s `--help`. Use the same target for compile and
    assemble. Linux emits ELF and Windows emits COFF.
")

(define (diagnostic-explain-e0801)
  (:cold) : String
  "E0801: undefined native symbol

Description:
    A live relocation names a native symbol that no linked object or archive
    defines. An extern declaration only names its symbol: some linked input
    must define it. A weak reference may stay undefined.

Setup in an empty directory (shell):
    cat > main.tl <<'EOF'
    (extern (native-answer) : i64 (:symbol \"typelisp_example_missing\"))
    (define (main) : i64 (native-answer))
    EOF

Minimal failing example:
    typelisp build main.tl --target linux-x86_64 -o main

Fix:
    Link an input that defines the symbol, or define the function in TypeLisp.

Corrected example:
    cat > main.tl <<'EOF'
    (define (native-answer) : i64 0)
    (define (main) : i64 (native-answer))
    EOF
    typelisp build main.tl --target linux-x86_64 -o main

See also:
    E0804. The static ELF linker names the first undefined symbol. A static
    PE link that cannot resolve an import selects the host linker instead,
    which reports its own failure.
")

(define (diagnostic-explain-e0802)
  (:cold) : String
  "E0802: duplicate native symbol

Description:
    Two linked inputs define the same strong native symbol. An explicit
    :export-symbol name is global to the whole link, including the archives
    of package dependencies.

Setup in an empty directory (shell):
    mkdir -p src left/src right/src
    printf '%s\\n' '(define (left-tag) (:export-symbol \"shared_tag\") : i64 1)' '(define (left-value) : i64 2)' > left/src/lib.tl
    printf '%s\\n' '(package (name \"left\") (version \"1\") (kind staticlib))' > left/typelisp.pkg
    printf '%s\\n' '(package (name \"right\") (version \"1\") (kind staticlib))' > right/typelisp.pkg
    printf '%s\\n' '(package (name \"app\") (version \"1\") (kind bin) (dependencies (left \"left\") (right \"right\")))' > typelisp.pkg
    printf '%s\\n' '(import left.src.lib as left)' '(import right.src.lib as right)' '(define (main) : i64 (+ (left.left-value) (right.right-value)))' > src/main.tl

Minimal failing example:
    printf '%s\\n' '(define (right-tag) (:export-symbol \"shared_tag\") : i64 3)' '(define (right-value) : i64 4)' > right/src/lib.tl
    typelisp build --manifest-path typelisp.pkg --target windows-x86_64

Fix:
    Give each exported definition its own native name.

Corrected example:
    printf '%s\\n' '(define (right-tag) (:export-symbol \"right_tag\") : i64 3)' '(define (right-value) : i64 4)' > right/src/lib.tl
    typelisp build --manifest-path typelisp.pkg --target windows-x86_64

See also:
    E0720 rejects a collision inside one compilation. The static linkers
    report a collision between linked inputs by symbol name.
")

(define (diagnostic-explain-e0803)
  (:cold) : String
  "E0803: linked output write failed

Description:
    The link succeeded, but its image or PDB could not be written to the
    requested output path. The note gives the file system's reason. A failed
    write leaves an earlier output unchanged.

Setup in an empty directory (shell):
    cat > main.tl <<'EOF'
    (define (main) : i64 0)
    EOF

Minimal failing example:
    typelisp build main.tl --target linux-x86_64 -o missing/main

Fix:
    Create the output directory first, or choose a writable output path.

Corrected example:
    mkdir -p missing
    typelisp build main.tl --target linux-x86_64 -o missing/main

See also:
    The build command's `-o` option. An output path that names an existing
    directory is also rejected.
")

(define (diagnostic-explain-e0804)
  (:cold) : String
  "E0804: host linker failed

Description:
    A host linker ran and exited with a failure status. Native libraries,
    search directories and raw linker arguments select the host linker. Its
    own output precedes this diagnostic, and the note names the tool and its
    status.

Setup in an empty directory (shell):
    cat > main.tl <<'EOF'
    (define (main) : i64 0)
    EOF
    cat > linker.tl <<'EOF'
    (define (main) : i64 1)
    EOF
    typelisp build linker.tl -o failing-linker.exe

Minimal failing example:
    TYPELISP_LINUX_CC=./failing-linker.exe
    export TYPELISP_LINUX_CC
    typelisp build main.tl --target linux-x86_64 -o main --link-arg -s

Fix:
    Correct the host linker's input, or drop the native options so the
    in-process linker links the program.

Corrected example:
    typelisp build main.tl --target linux-x86_64 -o main

See also:
    E0805. TYPELISP_LINUX_CC, CC and TYPELISP_WINDOWS_LINK select the host
    linker. Its exact output is never part of the classification.
")

(define (diagnostic-explain-e0805)
  (:cold) : String
  "E0805: host linker could not be started

Description:
    The link needs a host linker, and the selected program could not be
    started. The note names the program and the operating system's reason.

Setup in an empty directory (shell):
    cat > main.tl <<'EOF'
    (define (main) : i64 0)
    EOF

Minimal failing example:
    TYPELISP_LINUX_CC=./missing-linker.exe
    export TYPELISP_LINUX_CC
    typelisp build main.tl --target linux-x86_64 -o main --link-arg -s

Fix:
    Install the host linker or point the selecting variable at it, or drop
    the native options so the in-process linker links the program.

Corrected example:
    typelisp build main.tl --target linux-x86_64 -o main

See also:
    E0804. TYPELISP_LINUX_CC, CC and TYPELISP_WINDOWS_LINK select the host
    linker.
")