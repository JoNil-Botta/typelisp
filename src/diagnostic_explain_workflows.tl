;; Worked explanations for package and public source-tool diagnostics.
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
    lowercase hexadecimal object ID of 40 or 64 digits.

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
    printf '%s\\n' '(typelisp-lock (version \"v1\") (dependencies)' > typelisp.lock
    typelisp build --manifest-path typelisp.pkg

Fix:
    Restore a valid lockfile from version control or move the malformed
    file aside and run `typelisp build` with `--update-lock`.

Corrected example:
    printf '%s\\n' '(typelisp-lock (version \"v1\") (dependencies))' > typelisp.lock
    typelisp build --manifest-path typelisp.pkg

See also:
    The lockfile is separate from typelisp.pkg. `--update-lock` resolves
    valid inputs and still reports a malformed existing lockfile.
")

(define (diagnostic-explain-e0407)
  (:cold) : String
  "E0407: package lock does not match manifest

Description:
    The existing lockfile did not describe the requested graph under
    `--locked`, or a required lock entry was missing.

Setup in an empty directory (shell):
    mkdir -p src
    printf '%s\\n' '(define (main) : i64 0)' > src/main.tl
    printf '%s\\n' '(package (name \"app\") (version \"1\") (kind bin))' > typelisp.pkg

Minimal failing example:
    printf '%s\\n' '(typelisp-lock (version \"v1\") (dependencies
      (dependency (alias \"old\") (url \"https://github.com/acme/lib.git\")
        (pin (tag \"v1\")) (commit \"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa\"))))' > typelisp.lock
    typelisp build --manifest-path typelisp.pkg --locked

Fix:
    Run `typelisp build` with `--update-lock` and the desired manifest. Review
    and commit the resulting typelisp.lock.

Corrected example:
    typelisp build --manifest-path typelisp.pkg --update-lock
    typelisp build --manifest-path typelisp.pkg --locked

See also:
    Compare the alias, URL and pin in typelisp.pkg and typelisp.lock.
    `--locked` does not rewrite typelisp.lock.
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
    on routes that consume those artifacts.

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
    also contain an out-of-root path.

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
    printf '%s\\n' ';# ```tl
    ;# (define (bad) : i64 true)
    ;# ```' > example.tl

Minimal failing example:
    typelisp doc --test example.tl

Fix:
    Correct the fence or example. For intentionally rejected or runnable
    examples, use the fence options that describe the expected result.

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