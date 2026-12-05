;; Shell adapters only pass literal argv. Context, choices and read-only
;; manifest discovery live here, so all four hosts see the same candidates.
(import compile_cli_core as compile_cli)
(import doc_cli_core as doc_cli)
(import run_cli_core as run_cli)
(import build_cli_core as build_cli)
(import cli_schema as schema)
(import cli_option_core as cli)
(import stdlib.io)
(import stdlib.fs)
(import stdlib.string)
(import stdlib.str_cat_runtime as str_cat)
(import stdlib.sort)
(import stdlib.vector)
(import (sort.vec String) as name_sort)
(import (vector.vector String) as words)

(defstruct Choice
  (name String)
  (value String))

(import (vector.vector Choice core) as choices)

(define (word-end [text : (& str)] [start : i64] [separator : u8]) : i64
  (let
    [end : i64 (string.index-of-byte text start separator)]
    (if (< end 0)
      (string.string-length text)
      end)))

(define (add-words! [out : (&mut words.Vec)] [text : (& str)] [separator : u8]) : unit
  (let
    [start : i64 0]
    (while (< start (string.string-length text))
      (let
        [end : i64 (word-end text start separator)]
        (when
          (> end start)
          (words.push-ref! out (string.substring text start (- end start))))
        (set! start (+ end 1))))))

(define (command-names! [out : (&mut words.Vec)]) : unit
  (let
    [index : i64 0]
    (while true
      (let
        [entry : schema.CommandPage (schema.page-at index)]
        (when (string.eq (& entry.name) "") (return unit))
        (words.push-ref! out entry.name)
        (+= index 1)))))

;; Each alternative has its own operand. In particular -Os takes none.
(define (option-choices [rows : (& str)]) : choices.Vec
  (let
    [out : choices.Vec (choices.with-capacity 24)]
    [start : i64 0]
    (while (< start (string.string-length rows))
      (let
        [tab : i64 (word-end rows start 9)]
        [field : String
          (string.replace
            (string.substring rows start (- tab start))
            "|-"
            ", -")]
        [offset : i64 0]
        (while (< offset (string.string-length (& field)))
          (let
            [end : i64 (word-end (& field) offset 44)]
            [form : String
              (string.trim
                (string.substring-view (& field) offset (- end offset)))]
            [space : i64 (word-end (& form) 0 32)]
            [value : String
              (if (< space (string.string-length (& form)))
                (string.substring
                  (& form)
                  (+ space 1)
                  (- (string.string-length (& form)) (+ space 1)))
                "")]
            (choices.push-ref!
              (&mut out)
              (Choice (string.substring (& form) 0 space) value))
            (set! offset (+ end 1))))
        (set! start (+ (word-end rows tab 10) 1))))
    out))

(define (safe-directory-name? [name : (& str)]) : bool
  (and
    (> (string.string-length name) 0)
    (not
      (or (= (string.string-ref name 0) '.') (= (string.string-ref name 0) '-')))
    (let
      [index : i64 0]
      (while (< index (string.string-length name))
        (unless
          (string.contains-char
            "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-_."
            (string.string-ref name index))
          (return false))
        (+= index 1))
      true)))

(define (add-manifest! [out : (&mut words.Vec)] [path : String]) : unit
  (match (fs.try-file-kind-no-follow (& path))
    [(OkFsFileKind (FsFileRegular)) (words.push-ref! out path)]
    [_ unit]))

(define (manifest-choices! [out : (&mut words.Vec)]) : unit
  (add-manifest! out "typelisp.pkg")
  (match (fs.try-read-dir ".")
    [(OkIoStringVector entries)
      (let
        [sorted : fs.FsStringVector entries]
        (name_sort.sort! (&mut sorted.items) sort.string-less?)
        (for [name (& sorted.items)]
          (when
            (safe-directory-name? name)
            (match (fs.try-file-kind-no-follow name)
              [(OkFsFileKind (FsFileDirectory))
                (add-manifest!
                  out
                  (str_cat.str-cat-scoped name "/typelisp.pkg"))]
              [_ unit]))))]
    [_ unit]))

(define (value-choices!
  [out : (&mut words.Vec)]
  [name : (& str)]
  [value : (& str)]) : unit
  (cond
    [(string.eq name "--manifest-path") (manifest-choices! out)]
    [(string.eq value "<target>")
      (add-words! out "linux-x86_64 windows-x86_64" 32)]
    [(string.eq name "--backend-mode")
      (add-words! out "scalar sse2 avx2 avx512" 32)]
    [(string.eq value "<auto|N>") (words.push-ref! out "auto")]
    [(string.contains-char value '|')
      (if (= (string.string-ref value 0) '<')
        (add-words!
          out
          (string.substring-view value 1 (- (string.string-length value) 2))
          124)
        (add-words! out value 124))]
    [(and
        (> (string.string-length value) 0)
        (not (= (string.string-ref value 0) '<')))
      (words.push-ref! out (string.copy value))]
    [else unit]))

;; Restrict overloaded commands using the same mode tables as their parsers.
;; "*" means every option in the page is available.
(define (mode-specs [command : (& str)] [mode : (& str)]) : String
  (cond
    [(string.eq command "assemble")
      (cond
        [(string.eq mode "source") "-o"]
        [(string.eq mode "output") "--target"]
        [else ""])]
    [(and (string.eq command "explain") (string.eq mode "done")) ""]
    [(string.eq command "compile")
      (cond
        [(string.eq mode "batch") (compile_cli.compile-cli-batch-options)]
        [(string.eq mode "source") (compile_cli.compile-cli-file-options)]
        [else "--batch"])]
    [(string.eq command "doc")
      (cond
        [(string.eq mode "test") (doc_cli.doc-test-cli-options)]
        [(string.eq mode "load") "--stdlib-root"]
        [(string.eq mode "html") ""]
        [(string.eq mode "")
          (str_cat.str-cat
            "--test --load --html "
            (doc_cli.doc-default-cli-options))]
        [else (doc_cli.doc-default-cli-options)])]
    [(and
        (or (string.eq command "run") (string.eq command "build"))
        (string.eq mode "source"))
      (str_cat.str-cat
        (run_cli.run-cli-source-options)
        (if (string.eq command "build")
          " -o"
          ""))]
    [(or
        (string.eq command "run")
        (and (string.eq command "build") (string.eq mode "package")))
      (string.replace (build_cli.build-package-cli-options) "-o <exe>" "")]
    [else "*"]))

(define (excluded-options [command : (& str)] [arg : (& str)]) : String
  (cond
    [(and
        (or (string.eq command "new") (string.eq command "init"))
        (or
          (string.eq arg "--name")
          (and (string.eq command "init") (not (cli.cli-flag? arg)))))
      "--name"]
    [(and (string.eq command "config") (string.eq arg "--baseline"))
      "--baseline --generate-baseline"]
    [(and (string.eq command "config") (string.eq arg "--generate-baseline"))
      "--baseline --generate-baseline --baseline-ratchet"]
    [(and (string.eq command "config") (string.eq arg "--baseline-ratchet"))
      "--generate-baseline"]
    [(string.eq command "lint")
      (cond
        [(string.eq arg "--check")
          "--baseline --generate-baseline --baseline-ratchet --baseline-root --baseline-package --baseline-generated"]
        [(string.eq arg "--generate-baseline")
          "--check --baseline --generate-baseline --baseline-ratchet"]
        [(string.eq arg "--baseline") "--check --baseline --generate-baseline"]
        [(string.eq arg "--baseline-ratchet") "--check --generate-baseline"]
        [(or
            (string.eq arg "--baseline-root")
            (string.eq arg "--baseline-generated")
            (string.eq arg "--baseline-package"))
          "--check"]
        [(not (cli.cli-flag? arg)) "--manifest-path --profile --release"]
        [else ""])]
    [(and (string.eq command "test") (string.eq arg "--list"))
      "--list --check --combined --prefix-cache-stats --jobs"]
    [(and (string.eq command "test") (string.eq arg "--check"))
      "--list --combined --jobs"]
    [(and (string.eq command "test") (string.eq arg "--jobs"))
      "--list --check --jobs"]
    [(and (string.eq command "test") (string.eq arg "--combined"))
      "--list --check --combined --manifest-path --release --profile"]
    [(and (string.eq command "test") (string.eq arg "--prefix-cache-stats"))
      "--list --manifest-path --release --profile"]
    [(or (string.eq command "check") (string.eq command "test"))
      (cond
        [(not (cli.cli-flag? arg))
          "--manifest-path --batch --release --profile --combined --prefix-cache-stats"]
        [(string.eq arg "--batch")
          "--batch --manifest-path --release --profile"]
        [(string.eq arg "--manifest-path")
          "--manifest-path --batch --combined --prefix-cache-stats"]
        [(or (string.eq arg "--release") (string.eq arg "--profile"))
          "--batch --combined --prefix-cache-stats"]
        [else ""])]
    [(not (cli.cli-flag? arg))
      (cond
        [(string.eq command "fmt") "--manifest-path"]
        [(string.eq command "clean") "--manifest-path --experiments"]
        [(string.eq command "config")
          "--manifest-path --profile --release --deps-only --locked --update-lock"]
        [else ""])]
    [else ""]))

(define (allowed?
  [name : (& str)]
  [specs : (& str)]
  [mode : (& str)]
  [excluded : (& str)]) : bool
  (match (cli.cli-option-lookup excluded name)
    [(Found _ _) (return false)]
    [(None) unit])
  (cond
    [(string.eq name "--message-format") true]
    [(and
        (string.eq name "-o")
        (or (string.eq mode "batch") (string.eq mode "package")))
      false]
    [(and
        (string.eq mode "batch")
        (or
          (string.eq name "--pic")
          (string.eq name "--emit-tli")
          (string.eq name "--dump-ir")))
      false]
    [(and (not (string.eq mode "")) (string.eq name "--deps-only")) false]
    [(string.eq specs "*") true]
    [else
      (match (cli.cli-option-lookup specs name)
        [(Found _ _) true]
        [(None) false])]))

(define (next-mode [command : (& str)] [mode : (& str)] [arg : (& str)]) : String
  (cond
    [(string.eq arg "--message-format") (string.copy mode)]
    [(and
        (string.eq command "build")
        (or (string.eq arg "--manifest-path") (string.eq arg "--deps-only")))
      "package"]
    [(and (string.eq command "assemble") (string.eq arg "-o")) "output"]
    [(and (string.eq command "assemble") (string.eq arg "--target")) "done"]
    [(string.eq command "explain") "done"]
    [(and (string.eq command "build") (not (cli.cli-flag? arg))) "source"]
    [(and (string.eq command "build") (string.eq mode "")) "options"]
    [(not (string.eq mode "")) (string.copy mode)]
    [(and (string.eq command "compile") (string.eq arg "--batch")) "batch"]
    [(string.eq command "doc")
      (match (doc_cli.doc-command-kind (string.copy arg))
        [1 "test"]
        [2 "html"]
        [3 "load"]
        [_ "default"])]
    [(and (string.eq command "run") (cli.cli-flag? arg)) "package"]
    [(not (cli.cli-flag? arg)) "source"]
    [else ""]))

(define (add-options!
  [out : (&mut words.Vec)]
  [opts : (& opts choices.Vec)]
  [specs : (& str)]
  [mode : (& str)]
  [excluded : (& str)]) : unit
  (for [opt (choices.view opts)]
    (when
      (allowed? (& opt.name) specs mode excluded)
      (words.push-ref! out (string.copy (& opt.name))))))

(define (show-suggestion [word : (& str)] [items : (& items words.Vec)]) : unit
  (for [item (words.view items)]
    (when
      (near-spelling? word item)
      (io.print-error
        (str_cat.str-cat "\nDid you mean '" (string.copy item) "'?\n"))
      (return unit))))

(define (context-choices
  [arg-at : (-> i64 String)]
  [start : i64]
  [end : i64]
  [suggest? : bool]) : words.Vec
  (let
    [out : words.Vec (words.with-capacity 24)]
    (let
      [command : String
        (if (< start end)
          (arg-at start)
          "")]
      [entry : schema.CommandPage (schema.page (& command))]
      [opts : choices.Vec (option-choices (& entry.options))]
      [index : i64 (+ start 1)]
      [mode : String ""]
      [excluded : String ""]
      [lint-view? : bool false]
      [nested? : bool (not (string.eq (& entry.choices) ""))]
      (when
        (string.eq (& entry.name) "")
        (command-names! (&mut out))
        (add-words! (&mut out) "--help -h --version" 32)
        (when
          (< start end)
          (when suggest? (show-suggestion (& command) (& out)))
          (return (words.with-capacity 0)))
        (return out))
      (while true
        (let
          [specs : String (mode-specs (& command) (& mode))]
          [arg : String
            (if (< index end)
              (arg-at index)
              "")]
          [at-cursor? : bool (= index end)]
          [help-position? : bool
            (or
              (= index (+ start 1))
              (and
                (= index (+ start 2))
                (or
                  (string.eq (& command) "config")
                  (string.eq (& command) "cache"))))]
          ;; config accepts unordered overrides, but only advertises lint
          ;; controls once the lint view is selected.
          [offered : String
            (if (and (string.eq (& command) "config") (not lint-view?))
              (str_cat.str-cat
                (string.copy (& excluded))
                " --check --deprecated-string-concat --redundant-function-name --redundant-begin --manual-result-propagation --covered-match-arm --name-case --noncanonical-boolean-expression --identical-if-branches --generate-baseline --baseline --baseline-ratchet")
              (string.copy (& excluded)))]
          (when (and (not at-cursor?) (string.eq (& arg) "--")) (return out))
          (when
            (and at-cursor? help-position?)
            (add-words! (&mut out) "--help -h" 32))
          (cond
            [(and
              nested?
              (not
                (and
                  (string.eq (& command) "cache")
                  (string.eq (& arg) "--message-format"))))
              (add-words! (&mut out) (& entry.choices) 32)
              (when (string.eq (& command) "help") (command-names! (&mut out)))
              (when at-cursor? (return out))
              (let
                [found? : bool false]
                (for [item (& out)]
                  (when (string.eq item (& arg)) (set! found? true) (break)))
                (unless
                  found?
                  (when
                    (and
                      suggest?
                      (or
                        (not (string.eq (& command) "inspect"))
                        (cli.cli-flag? (& arg))))
                    (when help-position? (add-words! (&mut out) "--help -h" 32))
                    (show-suggestion (& arg) (& out)))
                  (return (words.with-capacity 0))))
              (set! out (words.with-capacity 24))
              (unless
                (or
                  (string.eq (& command) "cache")
                  (string.eq (& command) "config")
                  (and
                    (string.eq (& command) "inspect")
                    (string.eq (& arg) "sysroot")))
                (return out))
              (set! nested? false)]
            [at-cursor?
              (add-options! (&mut out) (& opts) (& specs) (& mode) (& offered))
              (return out)]
            [else
              (let
                [known? : bool false]
                (for [opt (& opts)]
                  (when
                    (and
                      (string.eq (& opt.name) (& arg))
                      (allowed? (& opt.name) (& specs) (& mode) (& excluded)))
                    (set! known? true)
                    (unless
                      (or
                        (string.eq (& opt.value) "")
                        (string.is-string-prefix-at (& opt.value) "[" 0))
                      (+= index 1)
                      (when
                        (and
                          (string.eq (& command) "run")
                          (not (string.eq (& mode) "source"))
                          (< index end)
                          (string.eq (arg-at index) "--"))
                        (return out))
                      (when
                        (= index end)
                        (unless
                          suggest?
                          (value-choices! (&mut out) (& opt.name) (& opt.value)))
                        (return out)))
                    (break)))
                (when
                  (and
                    (not known?)
                    (or
                      (cli.cli-flag? (& arg))
                      (and
                        (string.eq (& command) "run")
                        (string.eq (& mode) "source"))))
                  (when
                    (and
                      suggest?
                      (not
                        (and
                          (string.eq (& command) "run")
                          (string.eq (& mode) "source"))))
                    (add-options!
                      (&mut out)
                      (& opts)
                      (& specs)
                      (& mode)
                      (& offered))
                    (when help-position? (add-words! (&mut out) "--help -h" 32))
                    (show-suggestion (& arg) (& out)))
                  (return (words.with-capacity 0)))
                (let
                  [blocked : String (excluded-options (& command) (& arg))]
                  (unless
                    (string.eq (& blocked) "")
                    (set! excluded (str_cat.str-cat excluded " " blocked))))
                (when (string.eq (& arg) "--lint") (set! lint-view? true))
                (set! mode (next-mode (& command) (& mode) (& arg)))
                ;; --load consumes two paths verbatim. HTML consumes only paths.
                (when
                  (and
                    (string.eq (& command) "doc")
                    (string.eq (& mode) "html"))
                  (return out))
                (when
                  (and
                    (string.eq (& command) "doc")
                    (string.eq (& mode) "load")
                    (or (string.eq (& arg) "--load") (string.eq (& arg) "load")))
                  (+= index 2)
                  (when (>= index end) (return out))))])
          (+= index 1))))
    out))

(define (complete [count : i64]) : i64
  (when
    (or
      (< count 3)
      (not (string.is-string-prefix-at (& (io.arg 2)) "--prefix=" 0)))
    (return 1))
  (let
    [raw : String (io.arg 2)]
    [prefix : (& raw str)
      (string.substring-view (& raw) 9 (- (string.string-length (& raw)) 9))]
    [items : words.Vec (context-choices io.arg 3 count false)]
    (for [item (& items)]
      (when
        (string.is-string-prefix-at item prefix 0)
        (io.print-format "{}\n" item))))
  0)

;; Accept one insertion, deletion, substitution or adjacent transposition.
(define (near-spelling? [a : (& str)] [b : (& str)]) : bool
  (let
    [n : i64 (string.string-length a)]
    [m : i64 (string.string-length b)]
    [i : i64 0]
    (when (or (< n 2) (> n (+ m 1)) (> m (+ n 1))) (return false))
    (while (and
      (< i n)
      (< i m)
      (= (string.string-ref a i) (string.string-ref b i)))
      (+= i 1))
    (let
      [left : i64 i]
      [right : i64 i]
      (cond
        [(> n m) (+= left 1)]
        [(> m n) (+= right 1)]
        [(= i n) (return false)]
        [else
          (when
            (and
              (< (+ i 1) n)
              (= (string.string-ref a i) (string.string-ref b (+ i 1)))
              (= (string.string-ref b i) (string.string-ref a (+ i 1))))
            (+= left 1)
            (+= right 1))
          (+= left 1)
          (+= right 1)])
      (string.eq
        (string.substring-view a left (- n left))
        (string.substring-view b right (- m right))))))

(define (suggest [count : i64]) : unit
  (context-choices cli.cli-argv 1 count true)
  unit)

(define (reference [format : (& str)]) : i64
  (let
    [man? : bool (string.eq format "man")]
    [index : i64 0]
    (unless
      (or man? (string.eq format "markdown"))
      (io.print-error "reference: expected markdown or man\n")
      (return 1))
    (if man?
      (io.print-format
        ".TH TYPELISP 1\n.SH NAME\ntypelisp \\- TypeLisp toolchain\n.SH SYNOPSIS\n.nf\n{}.fi\n"
        (schema.root-help))
      (io.print-format
        "# TypeLisp command reference\n\n```text\n{}```\n"
        (schema.root-help)))
    (while true
      (let
        [entry : schema.CommandPage (schema.page-at index)]
        (when (string.eq (& entry.name) "") (break))
        (let
          [body : String (schema.render-help (& entry))]
          (if man?
            (io.print-format ".SH {}\n.nf\n{}{}" entry.name body ".fi\n")
            (io.print-format
              "\n## typelisp {}\n\n```text\n{}```\n"
              entry.name
              body)))
        (+= index 1))))
  0)

(define (shell-script [shell : (& str)]) : i64
  (let
    [script : String
      (cond
        [(string.eq shell "bash")
          "_typelisp_complete() {
    local first=$COMP_CWORD prefix=${COMP_WORDS[COMP_CWORD]} retained= candidate word
    local line=${COMP_LINE-}
    line=${line:0:${COMP_POINT:-0}}
    if [[ $COMP_WORDBREAKS == *:* && $line =~ ([^[:space:]]*:)([^[:space:]:]*)$ ]]; then
        retained=${BASH_REMATCH[1]}
        word=${BASH_REMATCH[0]}
        while (( first > 1 )) && [[ $prefix != \"$word\" && $word == *\"$prefix\" ]]; do
            ((first -= 1))
            prefix=${COMP_WORDS[first]}$prefix
        done
    fi
    COMPREPLY=()
    while IFS= read -r candidate; do
        COMPREPLY+=(\"${candidate#\"$retained\"}\")
    done < <(typelisp __complete \"--prefix=$prefix\" \"${COMP_WORDS[@]:1:first-1}\")
}
complete -F _typelisp_complete typelisp
"]
        [(string.eq shell "zsh")
          "#compdef typelisp
_typelisp() {
    local -a candidates
    candidates=(\"${(@f)$(typelisp __complete \"--prefix=$PREFIX\" \"${words[@]:1:$((CURRENT-2))}\")}\")
    [[ -n $candidates[1] ]] && compadd -- \"${candidates[@]}\"
}
compdef _typelisp typelisp
"]
        [(string.eq shell "fish")
          "function __typelisp_candidates
    set -l previous (commandline -opc)
    set -e previous[1]
    set -l current (commandline -ct)
    typelisp __complete \"--prefix=$current\" $previous
end
complete -c typelisp -f -a '(__typelisp_candidates)'
"]
        [(string.eq shell "powershell")
          "Register-ArgumentCompleter -Native -CommandName typelisp -ScriptBlock {
    param($wordToComplete, $commandAst, $cursorPosition)
    $previous = @()
    foreach ($element in ($commandAst.CommandElements | Select-Object -Skip 1)) {
        if ($element.Extent.EndOffset -ge $cursorPosition) { break }
        if ($element -is [System.Management.Automation.Language.StringConstantExpressionAst]) {
            $previous += $element.Value
        } elseif ($element -is [System.Management.Automation.Language.CommandParameterAst] -and $null -eq $element.Argument) {
            $previous += $element.Extent.Text
        } else { return }
    }
    typelisp __complete \"--prefix=$wordToComplete\" @previous | ForEach-Object {
        [System.Management.Automation.CompletionResult]::new($_, $_, 'ParameterValue', $_)
    }
}
"]
        [else
          (io.print-error
            "completions: expected bash, zsh, fish or powershell\n")
          (return 1)])]
    (io.print-format "{}" script)
    0))