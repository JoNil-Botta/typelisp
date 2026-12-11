;# Process command API surface for TypeLisp.
;#
;# Defines the canonical process command/output/error data model for selfhost
;# tools. Runtime process execution is provided by `process_runtime.tl` through
;# `tl_process_output`, `tl_process_inherit`, `tl_process_start`, and
;# `tl_process_wait`;
;# unsupported target/runtime combinations return structured errors instead of
;# routing through Rust host actions or shell-tokenized command strings.
;# A command's `ProcessEnvPolicy` selects the child environment. Under
;# `ProcessEnvInherit` (every constructor and `command-with-env*` builder) the
;# child inherits the parent environment except names provided by
;# `ProcessEnvList`, which are replaced by the override value. `ProcessEnvVec`
;# is a vector-backed companion that converts to the same runtime boundary:
;# inherited entries matching any override name are removed, overrides are
;# emitted in vector order, and duplicate override names are preserved in
;# vector order. `command-with-env-unsets` removes named inherited entries
;# before applying those overrides. Under `ProcessEnvExact` (`command-with-exact-env*`) the child
;# environment is exactly the validated rows and the parent environment is
;# never read: duplicate names are rejected (byte-equal on Linux, ASCII
;# case-insensitive on Windows), Linux passes the rows in row order and Windows
;# in the case-folded name order `CreateProcess` requires.
;# Windows captured and inherited execution encode arguments under the
;# Microsoft C argv rules, preserving empty strings, tabs, quotes and
;# backslashes. The encoded command including its NUL is capped at 32767
;# bytes; an executable path containing a quote is rejected. These failures
;# return `ProcessInvalidCommand` before creating a child. Linux keeps direct
;# `execve` argv storage and its existing limits.
;#
;# Usage: `(import stdlib.process)`
;#
(import stdlib.byte_buf)
(import stdlib.clone)
(import stdlib.string)
(import stdlib.vector)
(import stdlib.io)
(import stdlib.iterator)
(import stdlib.process_runtime)
(import stdlib.process_harness as harness)
(import (vector.vector String) as svec)

;: Immutable sequence of process argument strings in argv order. Every backing
;: array entry is live. Sequences are shared persistently, so helpers that
;: extend one copy into a right-sized array instead of mutating storage another
;: value still observes.
(defstruct ProcessStringList
  (slots (__tl_dyn-array String)))

;: Optional string value used for cwd and stdin configuration.
(defenum ProcessMaybeString
  (ProcessNoString)
  (ProcessSomeString String))

;: Immutable sequence of environment override name/value pairs.
;: `names` and `values` hold entries in override order. Their lengths must be
;: equal. Accessors use only the common in-bounds prefix and command validation
;: rejects a mismatch before conversion. Values are persistent: builders
;: allocate fresh backing arrays before extending a retained parent.
(defstruct ProcessEnvList
  (names (__tl_dyn-array String))
  (values (__tl_dyn-array String)))

;: Maximum argv or environment entry count accepted by process builders and
;: the command validation boundary.
(define process-storage-max-count : i64
  4096)

;: Maximum byte length of one C-string-bound process field. Stdin remains
;: length-delimited and is intentionally not subject to this cap.
(define process-storage-max-string-bytes : i64
  1048576)

;: Return the smaller of two nonnegative storage lengths.
(define (process-count-min [left : i64] [right : i64]) : i64
  (if (< left right)
    left
    right))

;: Reject builder growth before count arithmetic or allocation can overflow or
;: exceed the implementation cap.
(define (process-checked-count-add [left : i64] [right : i64]) : i64
  (if (or
    (< left 0)
    (< right 0)
    (> left process-storage-max-count)
    (> right (- process-storage-max-count left)))
    (io.panic "process: command storage limit exceeded")
    (+ left right)))

;: Vector-backed process environment overrides. `names` and `values` are
;: parallel generated string-vector buffers with the invariant that their live
;: lengths are equal. Converting this representation preserves vector order
;: and keeps duplicate names.
(defstruct ProcessEnvVec
  (names svec.Vec)
  (values svec.Vec))

;: Destructured view of one argument-list step for imported modules that cannot
;: pattern-match process variants directly.
(defstruct ProcessStringStep
  (present bool)
  (value String)
  (rest ProcessStringList))

;: Destructured view of one environment-list step for imported modules that
;: cannot pattern-match process variants directly.
(defstruct ProcessEnvStep
  (present bool)
  (name String)
  (value String)
  (rest ProcessEnvList))

;: Destructured optional string for imported modules that cannot pattern-match
;: process variants directly.
(defstruct ProcessMaybeStringInfo
  (present bool)
  (value String))

;: How a command's `env` rows form the child environment.
;: `ProcessEnvInherit` starts from the parent environment and applies the rows
;: as overrides. `ProcessEnvExact` gives the child exactly the rows.
(defenum ProcessEnvPolicy
  (ProcessEnvInherit)
  (ProcessEnvInheritWithout ProcessStringList)
  (ProcessEnvExact))

;: Linux `MAX_ARG_STRLEN`: bytes `execve` accepts for one argv string or one
;: `NAME=VALUE` environment string, counting its terminating NUL.
(define process-linux-exec-string-max-bytes : i64
  131072)

;: Total `NAME=VALUE` bytes, each with its terminating NUL, accepted for an
;: exact child environment.
(define process-exact-env-max-bytes : i64
  2097152)

;: Process command data: executable path, argv, cwd, environment and streams.
(defstruct ProcessCommand
  (executable String)
  (argv ProcessStringList)
  (cwd ProcessMaybeString)
  (env ProcessEnvList)
  (env-policy ProcessEnvPolicy)
  (stdin ProcessMaybeString)
  (inherit-stdout-to-stderr bool))

;: Captured process result data.
(defstruct ProcessOutput
  (status i64)
  (stdout String)
  (stderr String))

;: Cleanup adapter for a runtime-issued child authority. Fabricated or already
;: consumed tokens are rejected by the runtime registry before any OS action.
(define (process-child-authority-cleanup [authority : (Box i64)]) : unit
  (process_runtime.process-runtime-child-authority-cleanup authority))

;: Runtime-issued asynchronous process capability. The only source-visible
;: field is a boxed token. It contains no PID, fd, or HANDLE, and the runtime
;: validates both its generation and arena-stable box identity before acquiring
;: native authority. Cloning creates a different, unauthorized box identity.
;: Dropping a live child reaps it exactly once.
(defstruct ProcessChild
  (:must-use)
  (:cleanup cleanup-process-child)
  (authority (Box i64) (:cleanup process-child-authority-cleanup)))

;: Structured process failures returned instead of host-action panics.
(defenum ProcessError
  (ProcessInvalidCommand String)
  (ProcessSpawnFailed String)
  (ProcessWaitFailed String)
  (ProcessUnsupported String))

;: Action taken when either stream grows beyond its configured byte limit.
(defenum ProcessCaptureExceedAction
  (FailAndTerminate))

;: Independent stdout and stderr retained byte limits, validated at creation.
(defstruct ProcessCaptureLimits
  (stdout-bytes i64 (:opaque))
  (stderr-bytes i64 (:opaque))
  (on-exceed ProcessCaptureExceedAction (:opaque)))

;: Validated byte limits or the configuration error that rejected them.
(defenum ResultProcessCaptureLimits
  (:must-use)
  (OkProcessCaptureLimits ProcessCaptureLimits)
  (ErrProcessCaptureLimits ProcessError))

;: Validate both requested byte limits. Zero retains nothing and any output
;: on that stream exceeds its limit. The retained ceiling is per stream.
(define (capture-limits
  [stdout-bytes : i64]
  [stderr-bytes : i64]
  [on-exceed : ProcessCaptureExceedAction]) : ResultProcessCaptureLimits
  (cond
    [(not (process_runtime.capture-cap-valid? stdout-bytes))
      (ErrProcessCaptureLimits
        (ProcessInvalidCommand
          "process: stdout byte limit must be between 0 and 2147483647"))]
    [(not (process_runtime.capture-cap-valid? stderr-bytes))
      (ErrProcessCaptureLimits
        (ProcessInvalidCommand
          "process: stderr byte limit must be between 0 and 2147483647"))]
    [else
      (OkProcessCaptureLimits
        (ProcessCaptureLimits stdout-bytes stderr-bytes on-exceed))]))

(clone.gen-clone ProcessStringList)

(clone.gen-clone ProcessEnvList)

(clone.gen-clone ProcessMaybeString)

(clone.gen-clone ProcessEnvPolicy)

(clone.gen-clone ProcessCommand)

(clone.gen-clone ProcessError)

;: Result type for process execution APIs.
(defenum ResultProcessOutput
  (:must-use)
  (OkProcessOutput ProcessOutput)
  (ErrProcessOutput ProcessError))

;: Result type for asynchronous process start APIs.
(defenum ResultProcessChild
  (:must-use)
  (:cleanup cleanup-result-process-child)
  (OkProcessChild ProcessChild (:owned))
  (ErrProcessChild ProcessError))

;: Completion returns output. Timeout owns the original issued child and
;: dropping an unmatched timeout reaps that child.
(defenum ProcessWaitResult
  (:must-use)
  (:cleanup cleanup-process-wait-result)
  (ProcessWaitReady ProcessOutput)
  (ProcessWaitTimeout ProcessChild (:owned))
  (ProcessWaitErr ProcessError))

;: Bounded binary capture and the exit status of the contained leader. Each
;: stream includes its retained prefix, exact observed byte length, and flag
;: for a final length above its configured limit.
(defstruct ProcessCapturedOutput
  (status i64)
  (stdout process_runtime.ProcessCapturePrefix)
  (stderr process_runtime.ProcessCapturePrefix))

;: Failed native process operation, live size sample, or final prefix read.
;: A Windows writer exclusion or lock failure identifies the affected stream
;: and consumes the settled child without returning any capture bytes.
(defenum ProcessCaptureFailure
  (ProcessCaptureProcessFailed ProcessError)
  (ProcessCaptureObservationFailed process_runtime.ProcessCaptureStream i64)
  (ProcessCaptureReadbackFailed
    process_runtime.ProcessCaptureStream
    process_runtime.ProcessCaptureError))

;: Independent live stream lengths sampled without moving either writer's
;: file cursor. The two streams can advance between samples.
(defenum ProcessCaptureSizeResult
  (:must-use)
  (ProcessCaptureSizesReady process_runtime.ProcessCaptureSizes)
  (ProcessCaptureSizesErr ProcessCaptureFailure))

;: The timeout variant owns the same live child and its configured limits.
;: OutputLimit carries final prefixes even when a live observation prompted
;: termination before the leader's natural exit.
(defenum ProcessCaptureWaitResult
  (:must-use)
  (:cleanup cleanup-process-capture-wait-result)
  (ProcessCaptureReady ProcessCapturedOutput)
  (ProcessCaptureOutputLimit ProcessCapturedOutput)
  (ProcessCaptureTimeout ProcessChild (:owned))
  (ProcessCaptureWaitErr ProcessCaptureFailure))

;: Return a destructured step from an argv list. The tail is copied into a
;: right-sized array so the stepped-over sequence keeps its own storage.
(define (string-step [args : ProcessStringList]) : ProcessStringStep
  (let
    [n : i64 (- (array-length args.slots) 1)]
    (if (< n 0)
      (ProcessStringStep false "" (args-empty))
      (let
        [slots : (__tl_dyn-array String) (__tl_make-array String n)]
        [i : i64 0]
        (while (< i n)
          (set!
            (array-ref slots i)
            (string.copy (& (array-ref args.slots (+ i 1)))))
          (set! i (+ i 1)))
        (ProcessStringStep
          true
          (string.copy (& (array-ref args.slots 0)))
          (ProcessStringList slots))))))

;: Return whether a destructured argv step contains an item.
(define (string-step-present? [step : (& step ProcessStringStep)]) : bool
  step.present)

;: Return the argv value from a destructured step, or the empty string.
(define (string-step-value [step : (& step ProcessStringStep)]) : (& step str)
  (& step.value))

;: Return the argv tail of a destructured step, consuming the step so the tail
;: can be stepped again.
(define (string-step-rest [step : ProcessStringStep]) : ProcessStringList
  step.rest)

;: Return the environment name at `index`, or the empty string out of range.
(define (env-name-ref [env : (& env ProcessEnvList)] [index : i64]) : String
  (if (and (>= index 0) (< index (env-count env)))
    (string.copy (& (array-ref env.names index)))
    ""))

;: Return the environment value at `index`, or the empty string out of range.
(define (env-value-ref [env : (& env ProcessEnvList)] [index : i64]) : String
  (if (and (>= index 0) (< index (env-count env)))
    (string.copy (& (array-ref env.values index)))
    ""))

;: Copy a live environment range into parallel destination buffers, preserving
;: entry order.
(define (env-copy-into
  [dst-names : (&mut dst-names (__tl_dyn-array String))]
  [dst-values : (&mut dst-values (__tl_dyn-array String))]
  [env : (& env ProcessEnvList)]
  [offset : i64]
  [start : i64]) : unit
  (let
    [n : i64 (env-count env)]
    [i : i64 start]
    (while (< i n)
      (set! (array-ref dst-names (+ offset (- i start))) (env-name-ref env i))
      (set! (array-ref dst-values (+ offset (- i start))) (env-value-ref env i))
      (set! i (+ i 1)))))

;: Return a destructured step from an environment override list. The tail is
;: copied to right-sized parallel arrays so stepping does not retain a boxed
;: self-tail.
(define (env-step [env : ProcessEnvList]) : ProcessEnvStep
  (let
    [n : i64 (env-count env)]
    (if (< n 1)
      (ProcessEnvStep false "" "" (env-empty))
      (let
        [tail-n : i64 (- n 1)]
        [tail-names : (__tl_dyn-array String) (__tl_make-array String tail-n)]
        [tail-values : (__tl_dyn-array String) (__tl_make-array String tail-n)]
        [i : i64 1]
        (while (< i n)
          (set! (array-ref tail-names (- i 1)) (env-name-ref env i))
          (set! (array-ref tail-values (- i 1)) (env-value-ref env i))
          (set! i (+ i 1)))
        (ProcessEnvStep
          true
          (env-name-ref env 0)
          (env-value-ref env 0)
          (ProcessEnvList tail-names tail-values))))))

;: Return whether a destructured env step contains an item.
(define (env-step-present? [step : (& step ProcessEnvStep)]) : bool
  step.present)

;: Return the env name from a destructured step, or the empty string.
(define (env-step-name [step : (& step ProcessEnvStep)]) : (& step str)
  (& step.name))

;: Return the env value from a destructured step, or the empty string.
(define (env-step-value [step : (& step ProcessEnvStep)]) : (& step str)
  (& step.value))

;: Return the env tail of a destructured step, consuming the step so the tail
;: can be stepped again.
(define (env-step-rest [step : ProcessEnvStep]) : ProcessEnvList
  step.rest)

;: Return a destructured optional string.
(define (maybe-string-info [value : ProcessMaybeString]) : ProcessMaybeStringInfo
  (match value
    [(ProcessNoString) (ProcessMaybeStringInfo false "")]
    [(ProcessSomeString text) (ProcessMaybeStringInfo true text)]))

;: Return whether a destructured optional string is present.
(define (maybe-string-info-present? [info : (& info ProcessMaybeStringInfo)]) : bool
  info.present)

;: Return the string from a destructured optional string, or the empty string.
(define (maybe-string-info-value [info : (& info ProcessMaybeStringInfo)]) : (&
    info
    str)
  (& info.value))

;: Return an empty argument list.
(define (args-empty) : ProcessStringList
  (ProcessStringList (__tl_make-array String 0)))

;: Return the number of argv entries in `args`.
(define (args-count [args : (& args ProcessStringList)]) : i64
  (array-length args.slots))

;: Return the argv entry at `index`, or the empty string when out of range.
(define (args-ref [args : (& args ProcessStringList)] [index : i64]) : String
  (if (and (>= index 0) (< index (array-length args.slots)))
    (string.copy (& (array-ref args.slots index)))
    ""))

;: Copy every backing-array entry of `args` into `dst` starting at `offset`.
(define (args-copy-into
  [dst : (&mut dst (__tl_dyn-array String))]
  [args : (& args ProcessStringList)]
  [offset : i64]) : unit
  (let
    [n : i64 (array-length args.slots)]
    [i : i64 0]
    (while (< i n)
      (set!
        (array-ref dst (+ offset i))
        (string.copy (& (array-ref args.slots i))))
      (set! i (+ i 1)))))

;: Prepend an owned argument string to an argv list.
(define (args-cons [value : String] [rest : ProcessStringList]) : ProcessStringList
  (let
    [n : i64 (array-length rest.slots)]
    [next : i64 (process-checked-count-add n 1)]
    [slots : (__tl_dyn-array String) (__tl_make-array String next)]
    (set! (array-ref slots 0) value)
    (args-copy-into (&mut slots) rest 1)
    (ProcessStringList slots)))

;: Return a one-element argument list backed by an owned string.
(define (args-single [value : String]) : ProcessStringList
  (let
    [slots : (__tl_dyn-array String) (__tl_make-array String 1)]
    (set! (array-ref slots 0) value)
    (ProcessStringList slots)))

;: Concatenate two argument lists while preserving argv order.
(define (args-append [left : ProcessStringList] [right : ProcessStringList]) : ProcessStringList
  (let
    [ln : i64 (array-length left.slots)]
    [rn : i64 (array-length right.slots)]
    [count : i64 (process-checked-count-add ln rn)]
    [slots : (__tl_dyn-array String) (__tl_make-array String count)]
    (args-copy-into (&mut slots) left 0)
    (args-copy-into (&mut slots) right ln)
    (ProcessStringList slots)))

;: Convert a generated string-vector argv buffer to the sequence representation
;: consumed by `ProcessCommand`, preserving vector order.
(define (args-from-string-vec [args : (& args svec.Vec)]) : ProcessStringList
  (let
    [n : i64 (svec.len args)]
    (if (> n process-storage-max-count)
      (io.panic "process: command storage limit exceeded")
      (let
        [slots : (__tl_dyn-array String) (__tl_make-array String n)]
        [i : i64 0]
        (while (< i n)
          (set! (array-ref slots i) (svec.get args i ""))
          (set! i (+ i 1)))
        (ProcessStringList slots)))))

;: Return an empty environment override list.
(define (env-empty) : ProcessEnvList
  (ProcessEnvList (__tl_make-array String 0) (__tl_make-array String 0)))

;: Return the number of env overrides in `env`.
(define (env-count [env : (& env ProcessEnvList)]) : i64
  (process-count-min (array-length env.names) (array-length env.values)))

;: Return true when the parallel environment arrays have the same bounded
;: length.
(define (env-storage-valid? [env : (& env ProcessEnvList)]) : bool
  (and
    (= (array-length env.names) (array-length env.values))
    (<= (array-length env.names) process-storage-max-count)))

;: Prepend owned environment override strings to an env list. The retained
;: parent is never mutated.
(define (env-cons [name : String] [value : String] [rest : ProcessEnvList]) : ProcessEnvList
  (let
    [n : i64 (env-count rest)]
    [next : i64 (process-checked-count-add n 1)]
    [names : (__tl_dyn-array String) (__tl_make-array String next)]
    [values : (__tl_dyn-array String) (__tl_make-array String next)]
    (set! (array-ref names 0) name)
    (set! (array-ref values 0) value)
    (env-copy-into (&mut names) (&mut values) rest 1 0)
    (ProcessEnvList names values)))

;: Return true when `text` contains `needle`.
(define (string-contains-char? [text : (& text str)] [needle : char]) : bool
  (let
    [n : i64 (string-length text)]
    [i : i64 0]
    [found : bool false]
    (while (and (< i n) (not found))
      (if (= (string-ref text i) needle)
        (set! found true)
        unit)
      (set! i (+ i 1)))
    found))

;: Return the name buffer from a vector-backed env override set.
(define (env-vec-names [env : (& env ProcessEnvVec)]) : (& env svec.Vec)
  (& env.names))

;: Return the value buffer from a vector-backed env override set.
(define (env-vec-values [env : (& env ProcessEnvVec)]) : (& env svec.Vec)
  (& env.values))

;: Create an empty vector-backed env override set with at least `capacity`
;: backing slots in each parallel buffer.
(define (env-vec-with-capacity [capacity : i64]) : ProcessEnvVec
  (let
    [cap : i64
      (if (< capacity 1)
        1
        capacity)]
    (if (> cap process-storage-max-count)
      (io.panic "process: command storage limit exceeded")
      (ProcessEnvVec (svec.with-capacity cap) (svec.with-capacity cap)))))

;: Create an empty vector-backed env override set.
(define (env-vec-new) : ProcessEnvVec
  (env-vec-with-capacity 4))

;: Return the number of vector-backed env overrides. Helper-created values keep
;: this equal to the live length of both buffers; manually constructed values
;: should be checked with `env-vec-validation-error`.
(define (env-vec-count [env : (& env ProcessEnvVec)]) : i64
  (svec.len (env-vec-names env)))

;: Return true when both vector live lengths are equal, nonnegative, within
;: their backing arrays, and within the public process-storage cap.
(define (env-vec-storage-valid? [env : (& env ProcessEnvVec)]) : bool
  (let
    [names-len : i64 (svec.len (env-vec-names env))]
    [values-len : i64 (svec.len (env-vec-values env))]
    (and
      (>= names-len 0)
      (>= values-len 0)
      (= names-len values-len)
      (<= names-len (array-length (svec.slots (env-vec-names env))))
      (<= values-len (array-length (svec.slots (env-vec-values env))))
      (<= names-len process-storage-max-count))))

;: Append one owned environment override at the end of the vector-backed set.
;: Duplicate names are preserved in append order.
(define (env-vec-append!
  [env : (&mut env ProcessEnvVec)]
  [name : String]
  [value : String]) : unit
  (if (env-vec-storage-valid? env)
    (let
      [_next : i64 (process-checked-count-add (svec.len (& env.names)) 1)]
      (svec.push-ref! (&mut env.names) name)
      (svec.push-ref! (&mut env.values) value))
    (io.panic "process: environment vector storage is malformed")))

;: Fill dense public env storage from a vector-backed override set.
(define (env-vec-to-list-fill
  [env : (& env ProcessEnvVec)]
  [names : (&mut names (__tl_dyn-array String))]
  [values : (&mut values (__tl_dyn-array String))]) : unit
  (let
    [n : i64 (env-vec-count env)]
    [i : i64 0]
    (while (< i n)
      (set! (array-ref names i) (svec.get (env-vec-names env) i ""))
      (set! (array-ref values i) (svec.get (env-vec-values env) i ""))
      (set! i (+ i 1)))))

;: Convert vector-backed env overrides to the dense representation consumed by
;: `ProcessCommand` and the process runtime.
(define (env-vec-to-list [env : (& env ProcessEnvVec)]) : ProcessEnvList
  (if (env-vec-storage-valid? env)
    (let
      [n : i64 (env-vec-count env)]
      [names : (__tl_dyn-array String) (__tl_make-array String n)]
      [values : (__tl_dyn-array String) (__tl_make-array String n)]
      (env-vec-to-list-fill env (&mut names) (&mut values))
      (ProcessEnvList names values))
    (io.panic "process: environment vector storage is malformed")))

;: Return the first vector-backed env validation error, or `ProcessNoString`.
(define (env-vec-validation-error-from
  [env : (& env ProcessEnvVec)]
  [index : i64]) : ProcessMaybeString
  (if (>= index (env-vec-count env))
    (ProcessNoString)
    (let
      [name : String (svec.get (env-vec-names env) index "")]
      [value : String (svec.get (env-vec-values env) index "")]
      (cond
        [(string.eq name "")
          (ProcessSomeString "process: environment variable name is empty")]
        [(string-contains-char? (& name) '=')
          (ProcessSomeString "process: environment variable name contains '='")]
        [(> (string-length (& name)) process-storage-max-string-bytes)
          (ProcessSomeString
            "process: environment variable name exceeds storage limit")]
        [(> (string-length (& value)) process-storage-max-string-bytes)
          (ProcessSomeString
            "process: environment variable value exceeds storage limit")]
        [(string-contains-char? (& name) '\0')
          (ProcessSomeString "process: environment variable name contains NUL")]
        [(string-contains-char? (& value) '\0')
          (ProcessSomeString "process: environment variable value contains NUL")]
        [else (env-vec-validation-error-from env (+ index 1))]))))

;: Return the first vector-backed env validation error, or `ProcessNoString`.
;: The inherited environment is filtered by names that appear in the override
;: set, then override entries are emitted in vector order. Duplicate override
;: names are preserved in vector order.
(define (env-vec-validation-error [env : (& env ProcessEnvVec)]) : ProcessMaybeString
  (if (not (= (svec.len (env-vec-names env)) (svec.len (env-vec-values env))))
    (ProcessSomeString "process: environment vector name/value counts differ")
    (if (env-vec-storage-valid? env)
      (env-vec-validation-error-from env 0)
      (ProcessSomeString "process: environment vector storage is malformed"))))

;: Return true when vector-backed env overrides satisfy the public invariant and
;: all override names are valid.
(define (env-vec-valid? [env : (& env ProcessEnvVec)]) : bool
  (match (env-vec-validation-error env)
    [(ProcessNoString) true]
    [(ProcessSomeString _) false]))

;: Return a command stdin value that provides no input.
(define (no-stdin) : ProcessMaybeString
  (ProcessNoString))

;: Return a command stdin value backed by an owned string.
(define (stdin-string [value : String]) : ProcessMaybeString
  (ProcessSomeString value))

;: Return a cwd value that inherits the current working directory.
(define (no-cwd) : ProcessMaybeString
  (ProcessNoString))

;: Return a cwd value that runs the command under an owned path string.
(define (cwd [value : String]) : ProcessMaybeString
  (ProcessSomeString value))

;: Construct a process command with owned executable storage and default cwd,
;: env, and stdin settings.
(define (command [executable : String] [argv : ProcessStringList]) : ProcessCommand
  (ProcessCommand
    executable
    argv
    (ProcessNoString)
    (env-empty)
    (ProcessEnvInherit)
    (ProcessNoString)
    false))

;: Construct a process command from an executable and a vector-backed argv
;: buffer. The command keeps the dense public ABI after one conversion.
(define (command-from-argv-vec [executable : String] [argv : (& argv svec.Vec)]) : ProcessCommand
  (command executable (args-from-string-vec argv)))

;: Return a copy of `command` with `arg` appended after existing argv entries.
(define (command-with-arg [command : ProcessCommand] [arg : String]) : ProcessCommand
  (ProcessCommand
    command.executable
    (args-append command.argv (args-single arg))
    command.cwd
    command.env
    command.env-policy
    command.stdin
    command.inherit-stdout-to-stderr))

;: Return a copy of `command` with `args` appended after existing argv entries.
(define (command-with-args
  [command : ProcessCommand]
  [args : ProcessStringList]) : ProcessCommand
  (ProcessCommand
    command.executable
    (args-append command.argv args)
    command.cwd
    command.env
    command.env-policy
    command.stdin
    command.inherit-stdout-to-stderr))

;: Return a copy of `command` with the full argv list replaced by a
;: vector-backed argv buffer converted once at the compatibility boundary.
(define (command-with-argv-vec
  [command : ProcessCommand]
  [argv : (& argv svec.Vec)]) : ProcessCommand
  (ProcessCommand
    command.executable
    (args-from-string-vec argv)
    command.cwd
    command.env
    command.env-policy
    command.stdin
    command.inherit-stdout-to-stderr))

;: Return a copy of `command` with vector-backed args appended after existing
;: argv entries through one dense conversion and one append.
(define (command-with-args-vec
  [command : ProcessCommand]
  [args : (& args svec.Vec)]) : ProcessCommand
  (command-with-args command (args-from-string-vec args)))

;: Construct a process command with every owned-storage field supplied
;: explicitly; `env` overrides the inherited environment.
(define (command-full
  [executable : String]
  [argv : ProcessStringList]
  [cwd : ProcessMaybeString]
  [env : ProcessEnvList]
  [stdin : ProcessMaybeString]) : ProcessCommand
  (ProcessCommand executable argv cwd env (ProcessEnvInherit) stdin false))

;: Return a copy of `command` with cwd set to `cwd`.
(define (command-with-cwd [command : ProcessCommand] [cwd : String]) : ProcessCommand
  (ProcessCommand
    command.executable
    command.argv
    (ProcessSomeString cwd)
    command.env
    command.env-policy
    command.stdin
    command.inherit-stdout-to-stderr))

;: Return a copy of `command` with an additional env override, inheriting the
;: rest of the parent environment.
(define (command-with-env
  [command : ProcessCommand]
  [name : String]
  [value : String]) : ProcessCommand
  (ProcessCommand
    command.executable
    command.argv
    command.cwd
    (env-cons name value command.env)
    (ProcessEnvInherit)
    command.stdin
    command.inherit-stdout-to-stderr))

;: Return a copy of `command` with the full env override list replaced,
;: inheriting the rest of the parent environment.
(define (command-with-env-list
  [command : ProcessCommand]
  [env : ProcessEnvList]) : ProcessCommand
  (ProcessCommand
    command.executable
    command.argv
    command.cwd
    env
    (ProcessEnvInherit)
    command.stdin
    command.inherit-stdout-to-stderr))

;: Filter the named entries out of the inherited environment. Explicit
;: overrides still apply. An exact environment already controls inheritance.
(define (command-with-env-unsets
  [command : ProcessCommand]
  [names : ProcessStringList]) : ProcessCommand
  (unless
    (command-env-exact? (& command))
    (set! command.env-policy (ProcessEnvInheritWithout names)))
  command)

;: Return a copy of `command` whose child environment is exactly `env`; the
;: parent environment is not inherited.
(define (command-with-exact-env-list
  [command : ProcessCommand]
  [env : ProcessEnvList]) : ProcessCommand
  (ProcessCommand
    command.executable
    command.argv
    command.cwd
    env
    (ProcessEnvExact)
    command.stdin
    command.inherit-stdout-to-stderr))

;: Return a copy of `command` with one more exact-environment row in front of
;: its existing rows; the parent environment is not inherited.
(define (command-with-exact-env
  [command : ProcessCommand]
  [name : String]
  [value : String]) : ProcessCommand
  (ProcessCommand
    command.executable
    command.argv
    command.cwd
    (env-cons name value command.env)
    (ProcessEnvExact)
    command.stdin
    command.inherit-stdout-to-stderr))

;: Return a copy of `command` whose child environment is exactly the
;: vector-backed rows, converted to dense public storage.
(define (command-with-exact-env-vec
  [command : ProcessCommand]
  [env : (& env ProcessEnvVec)]) : ProcessCommand
  (command-with-exact-env-list command (env-vec-to-list env)))

;: Return a copy of `command` with env overrides replaced by vector-backed
;: storage converted to dense public storage.
(define (command-with-env-vec
  [command : ProcessCommand]
  [env : (& env ProcessEnvVec)]) : ProcessCommand
  (command-with-env-list command (env-vec-to-list env)))

;: Return a copy of `command` whose child reads the exact bytes of `stdin`
;: through a pipe. An empty string supplies immediate EOF. Without a stdin
;: setting, the child uses the caller's standard input.
(define (command-with-stdin [command : ProcessCommand] [stdin : String]) : ProcessCommand
  (ProcessCommand
    command.executable
    command.argv
    command.cwd
    command.env
    command.env-policy
    (ProcessSomeString stdin)
    command.inherit-stdout-to-stderr))

;: Route the child's stdout to the caller's stderr when using `inherit`.
;: Captured execution still returns both streams separately.
(define (command-with-stdout-to-stderr [command : ProcessCommand]) : ProcessCommand
  (set! command.inherit-stdout-to-stderr true)
  command)

;: Return the executable path from `command`.
(define (command-executable [command : (& command ProcessCommand)]) : String
  (string.copy (& command.executable)))

;: Return the argv list from `command`.
(define (command-argv [command : (& command ProcessCommand)]) : ProcessStringList
  (clone-process-string-list (& command.argv)))

;: Return the cwd setting from `command`.
(define (command-cwd [command : (& command ProcessCommand)]) : (&
    command
    ProcessMaybeString)
  (& command.cwd))

;: Return the env override list from `command`.
(define (command-env [command : (& command ProcessCommand)]) : ProcessEnvList
  (clone-process-env-list (& command.env)))

;: Return the environment policy of `command`.
(define (command-env-policy [command : (& command ProcessCommand)]) : ProcessEnvPolicy
  (clone-process-env-policy (& command.env-policy)))

;: Return true when `command` runs with exactly its env rows.
(define (command-env-exact? [command : (& command ProcessCommand)]) : bool
  (match (& command.env-policy)
    [(ProcessEnvExact) true]
    [_ false]))

;: Return the stdin setting from `command`.
(define (command-stdin [command : (& command ProcessCommand)]) : (&
    command
    ProcessMaybeString)
  (& command.stdin))

;: Return the process exit status.
;:
;: On Linux this is the small wait(2) exit status. On Windows it is the
;: child's exit DWORD zero-extended into i64: every completed child reports a
;: non-negative status in 0..0xFFFFFFFF, including high-bit NTSTATUS
;: terminations such as 0xC0000005 (reported as 3221225477). Spawn and wait
;: failures are never encoded in this field; they are `ProcessError` values.
(define (output-status [output : (& output ProcessOutput)]) : i64
  output.status)

;: Return captured stdout from `output`.
(define (output-stdout [output : (& output ProcessOutput)]) : String
  (string.copy (& output.stdout)))

;: Return captured stderr from `output`.
(define (output-stderr [output : (& output ProcessOutput)]) : String
  (string.copy (& output.stderr)))

;: Return true when the process exit status is zero.
(define (success? [output : (& output ProcessOutput)]) : bool
  (= (output-status output) 0))

;: Return `result` through the aggregate return path so stage0 can match it in
;: modules that import other modules.
(define (result-output-normalize [result : ResultProcessOutput]) : ResultProcessOutput
  result)

;: Return `result` through the aggregate return path so stage0 can match it in
;: modules that import other modules.
(define (result-child-normalize [result : ResultProcessChild]) : ResultProcessChild
  result)

;: Return true when `result` is a successful zero-exit process output.
(define (result-success? [result : ResultProcessOutput]) : bool
  (match (result-output-normalize result)
    [(OkProcessOutput output) (success? output)]
    [(ErrProcessOutput _) false]))

;: Return true when `result` is a started child handle.
(define (child-started? [result : (& result ResultProcessChild)]) : bool
  (match result
    [(OkProcessChild _) true]
    [(ErrProcessChild _) false]))

;: Return the output status, or `fallback` when `result` is an error.
(define (result-status-or [result : ResultProcessOutput] [fallback : i64]) : i64
  (match (result-output-normalize result)
    [(OkProcessOutput output) (output-status output)]
    [(ErrProcessOutput _) fallback]))

;: Return true when `result` is an `Ok` output matching all expected fields.
(define (result-output-eq?
  [result : ResultProcessOutput]
  [expected-status : i64]
  [expected-stdout : String]
  [expected-stderr : String]) : bool
  (match result
    [(OkProcessOutput output)
      (if (= (output-status output) expected-status)
        (if (string.eq (output-stdout output) expected-stdout)
          (string.eq (output-stderr output) expected-stderr)
          false)
        false)]
    [(ErrProcessOutput _) false]))

;: Return true when `result` is an `Ok` output with empty stdout and nonempty stderr.
(define (result-stderr-nonempty?
  [result : ResultProcessOutput]
  [expected-status : i64]) : bool
  (match result
    [(OkProcessOutput output)
      (if (= (output-status output) expected-status)
        (if (= (string-length (output-stdout output)) 0)
          (> (string-length (output-stderr output)) 0)
          false)
        false)]
    [(ErrProcessOutput _) false]))

;: Return true when an output result carries an invalid-command error.
(define (result-invalid-command? [result : ResultProcessOutput]) : bool
  (match (result-output-normalize result)
    [(ErrProcessOutput error) (error-invalid-command? error)]
    [(OkProcessOutput _) false]))

;: Return an output result error message, or `fallback` when it is ok.
(define (result-error-message-or
  [result : ResultProcessOutput]
  [fallback : String]) : String
  (match (result-output-normalize result)
    [(ErrProcessOutput error) (error-message error)]
    [(OkProcessOutput _) fallback]))

;: Return true when a child result carries an invalid-command error.
(define (child-result-invalid-command? [result : ResultProcessChild]) : bool
  (match (result-child-normalize result)
    [(ErrProcessChild error) (error-invalid-command? error)]
    [(OkProcessChild child)
      (cleanup-process-child child)
      false]))

;: Return a child result error message, or `fallback` when it is ok.
(define (child-result-error-message-or
  [result : ResultProcessChild]
  [fallback : String]) : String
  (match (result-child-normalize result)
    [(ErrProcessChild error) (error-message error)]
    [(OkProcessChild child)
      (cleanup-process-child child)
      fallback]))

;: Return `error` through the aggregate return path so stage0 can match it in
;: modules that import other modules.
(define (error-normalize [error : ProcessError]) : ProcessError
  error)

;: Return the diagnostic message stored in `error`.
(define (error-message [error : ProcessError]) : String
  (match (error-normalize error)
    [(ProcessInvalidCommand message) message]
    [(ProcessSpawnFailed message) message]
    [(ProcessWaitFailed message) message]
    [(ProcessUnsupported message) message]))

;: Return true when `error` is a command validation diagnostic.
(define (error-invalid-command? [error : ProcessError]) : bool
  (match (error-normalize error)
    [(ProcessInvalidCommand _) true]
    [_ false]))

;: Return true when `error` is a spawn failure diagnostic.
(define (error-spawn-failed? [error : ProcessError]) : bool
  (match (error-normalize error)
    [(ProcessSpawnFailed _) true]
    [_ false]))

;: Return true when `error` is a wait failure diagnostic.
(define (error-wait-failed? [error : ProcessError]) : bool
  (match (error-normalize error)
    [(ProcessWaitFailed _) true]
    [_ false]))

;: Return true when `error` is an unsupported runtime/platform diagnostic.
(define (error-unsupported? [error : ProcessError]) : bool
  (match (error-normalize error)
    [(ProcessUnsupported _) true]
    [_ false]))

;: Return the first argv validation error, or `ProcessNoString`.
(define (args-validation-error-from
  [args : (& args ProcessStringList)]
  [index : i64]) : ProcessMaybeString
  (if (>= index (args-count args))
    (ProcessNoString)
    (let
      [value : (& args str) (& (array-ref args.slots index))]
      (cond
        [(> (string-length value) process-storage-max-string-bytes)
          (ProcessSomeString "process: argument exceeds storage limit")]
        [(string-contains-char? value '\0')
          (ProcessSomeString "process: argument contains NUL")]
        [else (args-validation-error-from args (+ index 1))]))))

;: Return the first argv validation error, including the storage cap.
(define (args-validation-error [args : (& args ProcessStringList)]) : ProcessMaybeString
  (if (> (args-count args) process-storage-max-count)
    (ProcessSomeString "process: argument storage limit exceeded")
    (args-validation-error-from args 0)))

;: Return the first env entry validation error after storage shape is proven.
(define (env-validation-error-from [env : (& env ProcessEnvList)] [index : i64]) : ProcessMaybeString
  (if (>= index (env-count env))
    (ProcessNoString)
    (let
      [name : (& env str) (& (array-ref env.names index))]
      [value : (& env str) (& (array-ref env.values index))]
      (cond
        [(string.eq name "")
          (ProcessSomeString "process: environment variable name is empty")]
        [(string-contains-char? name '=')
          (ProcessSomeString "process: environment variable name contains '='")]
        [(> (string-length name) process-storage-max-string-bytes)
          (ProcessSomeString
            "process: environment variable name exceeds storage limit")]
        [(> (string-length value) process-storage-max-string-bytes)
          (ProcessSomeString
            "process: environment variable value exceeds storage limit")]
        [(string-contains-char? name '\0')
          (ProcessSomeString "process: environment variable name contains NUL")]
        [(string-contains-char? value '\0')
          (ProcessSomeString "process: environment variable value contains NUL")]
        [else (env-validation-error-from env (+ index 1))]))))

;: Return the first environment override validation error, or `ProcessNoString`.
(define (env-validation-error [env : (& env ProcessEnvList)]) : ProcessMaybeString
  (if (env-storage-valid? env)
    (env-validation-error-from env 0)
    (ProcessSomeString "process: environment storage is malformed")))

;: Whether two environment variable names are the same variable on the
;: target: byte-equal on Linux, equal after ASCII case folding on Windows.
(define (env-name-same? [left : (& left str)] [right : (& right str)]) : bool
  (cfg
    windows
    (= (process_runtime.env-name-fold-compare left right) 0)
    (string.eq left right)))

;: Return true when a row after `index` names the same variable as row `index`.
(define (env-name-repeated-after? [env : (& env ProcessEnvList)] [index : i64]) : bool
  (let
    [name : (& env str) (& (array-ref env.names index))]
    [other : i64 (+ index 1)]
    [found : bool false]
    (while (and (not found) (< other (env-count env)))
      (set! found (env-name-same? name (& (array-ref env.names other))))
      (set! other (+ other 1)))
    found))

;: Return the first exact-environment error in rows `index..` of `env`, whose
;: rows already passed `env-validation-error`: a repeated name, or `NAME=VALUE`
;: C strings totalling more than `process-exact-env-max-bytes`. `bytes` counts
;: the earlier rows; every field is capped, so the sum cannot overflow.
(define (env-exact-validation-error-from
  [env : (& env ProcessEnvList)]
  [index : i64]
  [bytes : i64]) : ProcessMaybeString
  (if (>= index (env-count env))
    (ProcessNoString)
    (let
      [next-bytes : i64
        (+
          bytes
          (string-length (& (array-ref env.names index)))
          (string-length (& (array-ref env.values index)))
          2)]
      (cond
        [(> next-bytes process-exact-env-max-bytes)
          (ProcessSomeString "process: exact environment exceeds storage limit")]
        [(env-name-repeated-after? env index)
          (ProcessSomeString
            "process: exact environment repeats a variable name")]
        [else (env-exact-validation-error-from env (+ index 1) next-bytes)]))))

;: Validate inherited-entry removals before materializing the child environment.
(define (env-unsets-validation-error
  [names : (& names ProcessStringList)]
  [override-count : i64]) : ProcessMaybeString
  (when
    (> (args-count names) (- process-storage-max-count override-count))
    (return (ProcessSomeString "process: environment storage limit exceeded")))
  (match (args-validation-error names)
    [(ProcessSomeString message) (return (ProcessSomeString message))]
    [_ unit])
  (for [index (iterator.range 0 (args-count names))]
    (let
      [name : (& names str) (& (array-ref names.slots index))]
      (when
        (or (string.eq name "") (string-contains-char? name '='))
        (return (ProcessSomeString "process: invalid environment removal name")))))
  (ProcessNoString))

;: Return the first validation error of a command's env rows under its policy.
(define (env-policy-validation-error [command : (& command ProcessCommand)]) : ProcessMaybeString
  (match (env-validation-error (& command.env))
    [(ProcessSomeString message) (ProcessSomeString message)]
    [(ProcessNoString)
      (match (& command.env-policy)
        [(ProcessEnvExact)
          (env-exact-validation-error-from (& command.env) 0 0)]
        [(ProcessEnvInheritWithout names)
          (env-unsets-validation-error names (env-count (& command.env)))]
        [_ (ProcessNoString)])]))

;: Whether `path` names a file without consulting any working directory.
;: Linux requires a leading `/`. Windows requires `X:\`, `X:/` or a UNC
;: `\\` prefix; root-relative and drive-relative forms depend on the cwd.
(define (executable-path-absolute? [path : (& path str)]) : bool
  (let
    [n : i64 (string-length path)]
    (cfg
      windows
      (or
        (and
          (> n 2)
          (= (string-ref path 1) ':')
          (windows-path-separator? (string-ref path 2)))
        (and
          (> n 1)
          (windows-path-separator? (string-ref path 0))
          (windows-path-separator? (string-ref path 1))))
      (and (> n 0) (= (string-ref path 0) '/')))))

;: Return true for either Windows path separator.
(define (windows-path-separator? [c : char]) : bool
  (or (= c '\\') (= c '/')))

;: Return the first argv string, counting argv[0], longer than Linux `execve`
;: accepts.
(define (linux-exec-args-error [command : (& command ProcessCommand)]) : ProcessMaybeString
  (let
    [args : (& command ProcessStringList) (& command.argv)]
    [found : bool
      (>=
        (string-length (& command.executable))
        process-linux-exec-string-max-bytes)]
    [index : i64 0]
    (while (and (not found) (< index (args-count args)))
      (set!
        found
        (>=
          (string-length (& (array-ref args.slots index)))
          process-linux-exec-string-max-bytes))
      (set! index (+ index 1)))
    (if found
      (ProcessSomeString "process: argument exceeds Linux exec string limit")
      (ProcessNoString))))

;: Return the first `NAME=VALUE` environment row longer than Linux `execve`
;: accepts.
(define (linux-exec-env-error [env : (& env ProcessEnvList)]) : ProcessMaybeString
  (let
    [found : bool false]
    [index : i64 0]
    (while (and (not found) (< index (env-count env)))
      (set!
        found
        (>
          (+
            (string-length (& (array-ref env.names index)))
            (string-length (& (array-ref env.values index)))
            2)
          process-linux-exec-string-max-bytes))
      (set! index (+ index 1)))
    (if found
      (ProcessSomeString
        "process: environment entry exceeds Linux exec string limit")
      (ProcessNoString))))

;: Validate the environment policy, then the launch rules that depend on the
;: whole command: a cwd requires an absolute executable on every target, and
;: Linux rejects strings `execve` would refuse with E2BIG.
(define (command-launch-validation-error [command : (& command ProcessCommand)]) : ProcessMaybeString
  (match (env-policy-validation-error command)
    [(ProcessSomeString message) (ProcessSomeString message)]
    [(ProcessNoString)
      (cond
        [(and
            (match (& command.cwd)
              [(ProcessSomeString _) true]
              [(ProcessNoString) false])
            (not (executable-path-absolute? (& command.executable))))
          (ProcessSomeString
            "process: executable path must be absolute when cwd is set")]
        [else
          (cfg
            windows
            (ProcessNoString)
            (match (linux-exec-args-error command)
              [(ProcessSomeString message) (ProcessSomeString message)]
              [(ProcessNoString) (linux-exec-env-error (& command.env))]))])]))

;: Return the first command validation error, or `ProcessNoString`.
(define (command-validation-error [command : (& command ProcessCommand)]) : ProcessMaybeString
  (let
    [executable : (& command str) (& command.executable)]
    (cond
      [(string.eq executable "")
        (ProcessSomeString "process: executable path is empty")]
      [(> (string-length executable) process-storage-max-string-bytes)
        (ProcessSomeString "process: executable path exceeds storage limit")]
      [(string-contains-char? executable '\0')
        (ProcessSomeString "process: executable path contains NUL")]
      [else
        (match (args-validation-error (& command.argv))
          [(ProcessSomeString message) (ProcessSomeString message)]
          [(ProcessNoString)
            (match (& command.cwd)
              [(ProcessSomeString cwd)
                (cond
                  [(string.eq cwd "")
                    (ProcessSomeString "process: cwd path is empty")]
                  [(> (string-length cwd) process-storage-max-string-bytes)
                    (ProcessSomeString
                      "process: cwd path exceeds storage limit")]
                  [(string-contains-char? cwd '\0')
                    (ProcessSomeString "process: cwd path contains NUL")]
                  [else (command-launch-validation-error command)])]
              [(ProcessNoString) (command-launch-validation-error command)])])])))

;: Return true when `command` passes stdlib validation.
(define (command-valid? [command : (& command ProcessCommand)]) : bool
  (match (command-validation-error command)
    [(ProcessNoString) true]
    [(ProcessSomeString _) false]))

;: Construct a public captured-output success result.
(define (output-ok-public [status : i64] [stdout : String] [stderr : String]) : ResultProcessOutput
  (OkProcessOutput (ProcessOutput status stdout stderr)))

;: Construct a public captured-output error result.
(define (output-error-public [error : ProcessError]) : ResultProcessOutput
  (ErrProcessOutput error))

;: Construct a public child success result from a runtime-issued authority.
(define (child-ok-public [authority : (Box i64)]) : ResultProcessChild
  (OkProcessChild (ProcessChild authority)))

;: Construct a public child error result.
(define (child-error-public [error : ProcessError]) : ResultProcessChild
  (ErrProcessChild error))

;: Convert a runtime error kind code and message to the public error enum.
(define (error-from-runtime-kind [kind : i64] [message : String]) : ProcessError
  (cond
    [(= kind 1) (ProcessSpawnFailed message)]
    [(= kind 2) (ProcessWaitFailed message)]
    [(= kind 3) (ProcessUnsupported message)]
    [else (ProcessInvalidCommand message)]))

;: Convert public argv storage to the runtime module's no-cycle representation,
;: walking backwards so the emitted list keeps argv order.
(define (runtime-args-from
  [args : (& args ProcessStringList)]
  [index : i64]
  [out : process_runtime.ProcessRuntimeStringList]) : process_runtime.ProcessRuntimeStringList
  (if (< index 0)
    out
    (runtime-args-from
      args
      (- index 1)
      (process_runtime.args-cons (args-ref args index) out))))

;: Convert public argv storage to the runtime module's no-cycle representation.
(define (runtime-args [args : (& args ProcessStringList)]) : process_runtime.ProcessRuntimeStringList
  (runtime-args-from args (- (args-count args) 1) (process_runtime.args-empty)))

;: Convert public env storage to the runtime module's no-cycle representation.
(define (runtime-env-from
  [env : (& env ProcessEnvList)]
  [index : i64]
  [out : process_runtime.ProcessRuntimeEnvList]) : process_runtime.ProcessRuntimeEnvList
  (if (< index 0)
    out
    (runtime-env-from
      env
      (- index 1)
      (process_runtime.env-cons
        (env-name-ref env index)
        (env-value-ref env index)
        out))))

;: Convert the public dense environment representation to the runtime module's no-cycle representation.
(define (runtime-env [env : (& env ProcessEnvList)]) : process_runtime.ProcessRuntimeEnvList
  (runtime-env-from env (- (env-count env) 1) (process_runtime.env-empty)))

;: Convert a public optional string to the runtime module's no-cycle representation.
(define (runtime-maybe-string [value : ProcessMaybeString]) : process_runtime.ProcessRuntimeMaybeString
  (match value
    [(ProcessNoString) (process_runtime.no-string)]
    [(ProcessSomeString text) (process_runtime.some-string text)]))

;: Combine validated overrides and removals for the runtime name filter.
(define (runtime-command-env [command : (& ProcessCommand)]) : process_runtime.ProcessRuntimeEnvList
  (let
    [rows : process_runtime.ProcessRuntimeEnvList (runtime-env (& command.env))]
    (match (& command.env-policy)
      [(ProcessEnvInheritWithout names)
        (for [index (iterator.range 0 (args-count names))]
          (set!
            rows
            (process_runtime.env-unset-cons (args-ref names index) rows)))]
      [_ unit])
    rows))

;: Convert a public command to the runtime module's no-cycle representation,
;: consuming it: the executable and optional strings move, and the argv and
;: env rows are read in place.
(define (runtime-command [command : ProcessCommand]) : process_runtime.ProcessRuntimeCommand
  (let
    [env-policy : i64
      (if (command-env-exact? (& command))
        process_runtime.process-runtime-env-exact
        process_runtime.process-runtime-env-inherit)]
    [argv : process_runtime.ProcessRuntimeStringList
      (runtime-args (& command.argv))]
    [env : process_runtime.ProcessRuntimeEnvList
      (runtime-command-env (& command))]
    [inherit-stdout-to-stderr : bool command.inherit-stdout-to-stderr]
    [runtime : process_runtime.ProcessRuntimeCommand
      (process_runtime.command-full-with-env-policy
        command.executable
        argv
        (runtime-maybe-string command.cwd)
        env
        env-policy
        (runtime-maybe-string command.stdin))]
    (set! runtime.inherit-stdout-to-stderr inherit-stdout-to-stderr)
    runtime))

;: Convert a runtime captured-output result to the public result enum.
(define (output-from-runtime
  [result : process_runtime.ResultProcessRuntimeOutput]) : ResultProcessOutput
  (let
    [info : process_runtime.ProcessRuntimeOutputInfo
      (process_runtime.result-output-info result)]
    (if info.ok
      (output-ok-public info.status info.stdout info.stderr)
      (output-error-public (error-from-runtime-kind info.kind info.message)))))

;: Convert a runtime async-start result to the public result enum.
(define (child-from-runtime
  [result : process_runtime.ResultProcessRuntimeChild]) : ResultProcessChild
  (let
    [info : process_runtime.ProcessRuntimeChildInfo
      (process_runtime.result-child-info result)]
    (if info.ok
      (child-ok-public info.authority)
      (child-error-public (error-from-runtime-kind info.kind info.message)))))

;: Capture command output, optionally masking group and other writes in the Linux child.
(define (output-with-creation-mask
  [command : ProcessCommand]
  [mask-shared-writes : bool]) : ResultProcessOutput
  (let
    [validation : ProcessMaybeString (command-validation-error command)]
    [info : ProcessMaybeStringInfo (maybe-string-info validation)]
    (if (maybe-string-info-present? info)
      (output-error-public (error-from-runtime-kind 0 info.value))
      (let
        [runtime : process_runtime.ProcessRuntimeCommand
          (runtime-command command)]
        (set! runtime.mask-shared-writes mask-shared-writes)
        (output-from-runtime
          (unsafe
            (process_runtime.tl_process_output runtime)))))))

;: Run a command and capture stdout, stderr, and exit status.
(define (output [command : ProcessCommand]) : ResultProcessOutput
  (output-with-creation-mask command false))

;: Capture a Linux command with group/other write bits masked at creation.
;: The child's other inherited mask bits and the parent's mask are preserved.
(cfg
  linux
  (define (output-mask-shared-writes [command : ProcessCommand]) : ResultProcessOutput
    (output-with-creation-mask command true)))

;: Run a command while inheriting the caller's stdout and stderr streams.
;:
;: Child output is visible as it is written instead of being captured until
;: process exit. The successful result carries the exit status and empty
;: captured-output strings.
(define (inherit [command : ProcessCommand]) : ResultProcessOutput
  (let
    [validation : ProcessMaybeString (command-validation-error command)]
    [info : ProcessMaybeStringInfo (maybe-string-info validation)]
    (if (maybe-string-info-present? info)
      (output-error-public (error-from-runtime-kind 0 info.value))
      (output-from-runtime
        (unsafe
          (process_runtime.tl_process_inherit (runtime-command command)))))))

;: Run a command using the same captured-output path as `output`.
(define (run [command : ProcessCommand]) : ResultProcessOutput
  (output command))

;: Start a command without waiting for process completion. The returned child
;: owns the native process and capture resources until it is waited on or dropped.
;: The runtime reserves bounded child-registry capacity before preparing or spawning.
;: If capacity is exhausted, return `ProcessSpawnFailed` without starting a
;: child or waiting for one; waiting/dropping existing children frees capacity.
;: Linux copies supplied stdin into a seekable memfd before spawning, so the
;: start never waits for the child to read it.
;: Linux requires a waitable SIGCHLD disposition. Code sharing the parent
;: process must leave its owned child wait status for this runtime.
(define (start [command : ProcessCommand]) : ResultProcessChild
  (let
    [validation : ProcessMaybeString (command-validation-error command)]
    [info : ProcessMaybeStringInfo (maybe-string-info validation)]
    (if (maybe-string-info-present? info)
      (child-error-public (error-from-runtime-kind 0 info.value))
      (child-from-runtime
        (unsafe
          (process_runtime.tl_process_start (runtime-command command)))))))

;: Start a command in an owned Linux process group or Windows Job.
;: Linux drains adopted descendants through ECHILD. Windows tears down the
;: Job and locks both captures against writes before readback. An expired
;: timed wait returns the live child capability.
;: Explicit termination and dropping also terminate the direct child.
;: This is lifecycle containment. Linux processes that change their process
;: group or session can escape. This mode requires Linux 5.9 or newer or a
;: Windows 10 / Server 2016 or newer host permitting assignment at creation.
;: Windows retains read handles that exclude capture writers during readback.
;: A Linux drain timeout preserves the supervisor, its saved direct status,
;: and the child capability for a later wait. Drop waits for the drain.
(define (start-contained [command : ProcessCommand]) : ResultProcessChild
  (let
    [validation : ProcessMaybeString (command-validation-error command)]
    [info : ProcessMaybeStringInfo (maybe-string-info validation)]
    (if (maybe-string-info-present? info)
      (child-error-public (error-from-runtime-kind 0 info.value))
      (child-from-runtime
        (unsafe
          (process_runtime.start-contained-command (runtime-command command)))))))

;: Wait for a child started by `start` or `start-contained`, collect its
;: captured output, and consume its authority when the child is reaped or
;: is no longer waitable. A recoverable contained wait error leaves the child
;: usable. Linux direct-child waits also preserve the owner on pre-reap errors.
(define (wait [child : (&mut child ProcessChild)]) : ResultProcessOutput
  (output-from-runtime
    (unsafe
      (process_runtime.process-runtime-wait (&mut child.authority)))))

;: Wait for a signed millisecond duration. Zero performs one poll. Observed
;: completion consumes the child and collects both streams. Timeout moves its
;: authority into ProcessWaitTimeout. Negative durations and recoverable native
;: wait errors leave the original child usable. Capture errors and loss of
;: wait authority consume it.
(define (wait-for [child : (&mut child ProcessChild)] [timeout-ms : i64]) : ProcessWaitResult
  (if (< timeout-ms 0)
    (ProcessWaitErr
      (ProcessInvalidCommand "process: wait duration must be nonnegative"))
    (match (unsafe
      (process_runtime.process-runtime-wait-for
        (&mut child.authority)
        timeout-ms))
      [(process_runtime.ProcessRuntimeWaitTimedOut)
        (ProcessWaitTimeout (ProcessChild (replace! child.authority (box 0))))]
      [(process_runtime.ProcessRuntimeWaitFinished result)
        (match (output-from-runtime result)
          [(OkProcessOutput output) (ProcessWaitReady output)]
          [(ErrProcessOutput error) (ProcessWaitErr error)])])))

;: Forcefully terminate the owned child and collect the same output as wait.
;: A contained child also terminates and drains its group or Job before readback.
;: Linux reports 137 after SIGKILL and Windows reports 1 after termination.
;: A child that already exited keeps its natural status. A recoverable native
;: error leaves the child usable. Capture errors and loss of wait authority
;: consume it.
(define (terminate-and-wait [child : (&mut child ProcessChild)]) : ResultProcessOutput
  (output-from-runtime
    (unsafe
      (process_runtime.process-runtime-terminate-and-wait
        (&mut child.authority)))))

;: Preserve typed capture failures when translating the process error variant.
(define (capture-failure-from-runtime
  [failure : process_runtime.ProcessRuntimeCaptureFailure]) : ProcessCaptureFailure
  (match failure
    [(process_runtime.ProcessRuntimeCaptureObservationFailed stream code)
      (ProcessCaptureObservationFailed stream code)]
    [(process_runtime.ProcessRuntimeCaptureReadbackFailed stream error)
      (ProcessCaptureReadbackFailed stream error)]
    [(process_runtime.ProcessRuntimeCaptureProcessFailed error)
      (ProcessCaptureProcessFailed
        (match error
          [(process_runtime.ProcessRuntimeInvalidCommand message)
            (ProcessInvalidCommand message)]
          [(process_runtime.ProcessRuntimeSpawnFailed message)
            (ProcessSpawnFailed message)]
          [(process_runtime.ProcessRuntimeWaitFailed message)
            (ProcessWaitFailed message)]
          [(process_runtime.ProcessRuntimeUnsupported message)
            (ProcessUnsupported message)]))]))

;: Borrow a child started with capture limits and sample both live lengths
;: without consuming its authority or reading its output.
(define (capture-sizes [child : (&mut ProcessChild)]) : ProcessCaptureSizeResult
  (match (unsafe
    (process_runtime.process-runtime-capture-sizes (&mut child.authority)))
    [(process_runtime.ProcessRuntimeCaptureSizesReady sizes)
      (ProcessCaptureSizesReady sizes)]
    [(process_runtime.ProcessRuntimeCaptureSizesErr error)
      (ProcessCaptureSizesErr (capture-failure-from-runtime error))]))

;: Start an owned process tree with independently limited byte captures.
;: The start applies a previously validated policy. Drive capture enforcement
;: with `wait-for-capture`, and use `terminate-and-wait-capture` to cancel.
(define (start-bounded
  [command : ProcessCommand]
  [limits : (& ProcessCaptureLimits)]) : ResultProcessChild
  (apply-capture-limits (start-contained command) limits))

;: Typed sealed launch image failures. Messages are fixed texts plus the
;: native error code; they never quote the image path.
(defenum ProcessImageFailure
  ;; The host cannot provide an executable sealed image, the path is not a
  ;; regular file, or on Windows it is not the file's final path. There is no
  ;; fallback to a mutable path launch.
  (ProcessImageUnsupported String)
  (ProcessImageTooLarge)
  ;; The copied length differs from the length observed when opened.
  (ProcessImageShortCopy)
  (ProcessImageSealFailed String)
  ;; Interpreter scripts (`#!`) are never launched from a descriptor.
  (ProcessImageScript)
  (ProcessImageIo String))

;: Immutable launch image of one executable file. On Linux it is a sealed
;: executable memfd copy (write, grow, shrink, exec and seal seals); on
;: Windows it is a read handle that denies write and delete sharing, on a
;: path that must equal the handle's final path when sealed; the pinned file
;: cannot be rewritten, but the path can be replaced, which
;: `sealed-image-names-path?` detects. It is released exactly once, when its owner's scope
;: ends.
(defstruct ProcessSealedImage
  (:cleanup cleanup-process-sealed-image)
  (handle i64 (:opaque) (:cleanup process-sealed-image-handle-cleanup))
  ;; The sealed path. Windows launches only this path, while the handle pins it.
  (path String (:opaque)))

;: Release a sealed image's native handle.
(define (process-sealed-image-handle-cleanup [handle : i64]) : unit
  (unsafe
    (process_runtime.image-close handle)))

;: A sealed launch image or the reason none was built.
(defenum ResultProcessSealedImage
  (:must-use)
  (:cleanup cleanup-result-process-sealed-image)
  (OkProcessSealedImage ProcessSealedImage (:owned))
  (ErrProcessSealedImage ProcessImageFailure))

;: Bytes read back from a sealed image.
(defenum ProcessImageReadResult
  (:must-use)
  (ProcessImageReadOk byte_buf.ByteBuf)
  (ProcessImageReadErr ProcessImageFailure))

;: Largest accepted `sealed-image-read` request.
(define process-image-max-read-bytes : i64
  16777216)

;: Append the native error code to a fixed sealed image diagnostic.
(define (image-code-text [prefix : (& str)] [code : i64]) : String
  (string.concat4-borrowed
    prefix
    " (native code "
    (& (string.int->string code))
    ")"))

;: Translate a runtime sealed image failure kind into its public failure.
(define (image-failure-public [kind : i64] [code : i64]) : ProcessImageFailure
  (cond
    [(= kind process_runtime.process-image-unsupported)
      (ProcessImageUnsupported
        (image-code-text
          "process: executable sealed images are unsupported"
          code))]
    [(= kind process_runtime.process-image-not-regular)
      (ProcessImageUnsupported "process: image is not a regular file")]
    [(= kind process_runtime.process-image-indirect-path)
      (ProcessImageUnsupported "process: image path is not its final path")]
    [(= kind process_runtime.process-image-not-executable)
      (ProcessImageUnsupported "process: image is not executable")]
    [(= kind process_runtime.process-image-too-large) (ProcessImageTooLarge)]
    [(= kind process_runtime.process-image-short-copy) (ProcessImageShortCopy)]
    [(= kind process_runtime.process-image-seal-failed)
      (ProcessImageSealFailed
        (image-code-text "process: image seals did not verify" code))]
    [(= kind process_runtime.process-image-script) (ProcessImageScript)]
    [else (ProcessImageIo (image-code-text "process: image I/O failed" code))]))

;: Build the sealed launch image of the regular file at `path`, at most
;: `max-bytes` long. Linux copies it into a sealed executable memfd and
;: returns `ProcessImageUnsupported` when the kernel or its memfd policy
;: cannot execute one.
(define (seal-image [path : (& str)] [max-bytes : i64]) : ResultProcessSealedImage
  (cond
    [(string.contains-char path (cast 0 : char))
      (ErrProcessSealedImage
        (ProcessImageIo "process: image path contains NUL"))]
    [(< max-bytes 1) (ErrProcessSealedImage (ProcessImageTooLarge))]
    [else
      (let
        [image : process_runtime.ProcessRuntimeImage
          (unsafe
            (process_runtime.image-seal path max-bytes))]
        (if (= image.failure process_runtime.process-image-ok)
          (OkProcessSealedImage
            (ProcessSealedImage image.handle (string.copy path)))
          (ErrProcessSealedImage
            (image-failure-public image.failure image.code))))]))

;: Read up to `count` bytes of the sealed image at `offset`, for digesting
;: exactly the bytes a launch executes. Fewer bytes mean the end of the image.
(define (sealed-image-read
  [image : (& ProcessSealedImage)]
  [offset : i64]
  [count : i64]) : ProcessImageReadResult
  (if (or (< offset 0) (< count 0) (> count process-image-max-read-bytes))
    (ProcessImageReadErr
      (ProcessImageIo "process: invalid sealed image read range"))
    (match (unsafe
      (process_runtime.image-read image.handle offset count))
      [(process_runtime.ProcessRuntimeImageReadOk bytes)
        (ProcessImageReadOk bytes)]
      [(process_runtime.ProcessRuntimeImageReadErr code)
        (ProcessImageReadErr
          (ProcessImageIo (image-code-text "process: image read failed" code)))])))

;: Whether the sealed image's path still names the pinned file. Windows
;: compares the volume serial and 128-bit file ID of a fresh no-follow open
;: of the path with the pinned handle's. A Linux image is a sealed copy that
;: never launches by path, so this is true there.
(define (sealed-image-names-path? [image : (& ProcessSealedImage)]) : bool
  (unsafe
    (process_runtime.image-path-current? image.handle (& image.path))))

;: Start a contained, capture-limited tree that executes the sealed `image`
;: instead of reopening a path. `command.executable` is the child's
;: `argv[0]`, so the caller passes the selected logical path. Windows
;: `CreateProcess` resolves that path again, so it must be the sealed path,
;: and the launch is refused unless `sealed-image-names-path?` holds
;: immediately before it. The path can still be swapped between that check
;: and `CreateProcess`; a caller that needs the launched bytes rechecks
;: `sealed-image-names-path?` after the child exits and rejects the run
;: otherwise. A replacement undone between the two checks is not detected.
(define (start-bounded-image
  [command : ProcessCommand]
  [image : (& ProcessSealedImage)]
  [limits : (& ProcessCaptureLimits)]) : ResultProcessChild
  (let
    [validation : ProcessMaybeString (command-validation-error command)]
    [info : ProcessMaybeStringInfo (maybe-string-info validation)]
    (cond
      [(maybe-string-info-present? info)
        (child-error-public (error-from-runtime-kind 0 info.value))]
      [(cfg
          windows
          (not (string.eq (& command.executable) (& image.path)))
          false)
        (child-error-public
          (ProcessInvalidCommand
            "process: a Windows sealed image launches only its own path"))]
      [(not (sealed-image-names-path? image))
        (child-error-public
          (ProcessInvalidCommand
            "process: the sealed image path no longer names the pinned file"))]
      [else
        (let
          [runtime : process_runtime.ProcessRuntimeCommand
            (runtime-command command)]
          (set! runtime.exec-image image.handle)
          (apply-capture-limits
            (child-from-runtime
              (unsafe
                (process_runtime.start-contained-command runtime)))
            limits))])))

;: Attach validated stdout and stderr capture limits to a started contained child.
(define (apply-capture-limits
  [started : ResultProcessChild]
  [limits : (& ProcessCaptureLimits)]) : ResultProcessChild
  (match started
    [(OkProcessChild child)
      (if (unsafe
        (process_runtime.bind-child-capture-limits
          (&mut child.authority)
          limits.stdout-bytes
          limits.stderr-bytes))
        (OkProcessChild child)
        (begin
          ;; The tree is already running: stop and reap it before reporting.
          (cleanup-process-child child)
          (child-error-public
            (ProcessSpawnFailed "process: could not attach capture limits"))))]
    [(ErrProcessChild error) (child-error-public error)]))

;: Start an isolated test-harness child wired to a parent result channel and
;: bounded stdout/stderr capture limits.
(unsafe
  (define (start-test-harness
    [command : ProcessCommand]
    [channel : (&mut harness.ParentChannel)]
    [limits : (& ProcessCaptureLimits)]) : ResultProcessChild
    (let
      [validation : ProcessMaybeStringInfo
        (maybe-string-info (command-validation-error command))]
      (if (maybe-string-info-present? validation)
        (child-error-public (error-from-runtime-kind 0 validation.value))
        (apply-capture-limits
          (child-from-runtime
            (unsafe
              (process_runtime.start-harness (runtime-command command) channel)))
          limits)))))

;: Move both owned byte prefixes into the public output record.
(define (captured-output-from-runtime
  [output : process_runtime.ProcessRuntimeCapturedOutput]) : ProcessCapturedOutput
  (ProcessCapturedOutput output.status output.stdout output.stderr))

;: Translate the native result and transfer the original authority on timeout.
(define (capture-wait-from-runtime
  [child : (&mut ProcessChild)]
  [result : process_runtime.ProcessRuntimeCaptureWaitResult]) : ProcessCaptureWaitResult
  (match result
    [(process_runtime.ProcessRuntimeCaptureReady output)
      (ProcessCaptureReady (captured-output-from-runtime output))]
    [(process_runtime.ProcessRuntimeCaptureOutputLimit output)
      (ProcessCaptureOutputLimit (captured-output-from-runtime output))]
    [(process_runtime.ProcessRuntimeCaptureTimeout)
      (ProcessCaptureTimeout (ProcessChild (replace! child.authority (box 0))))]
    [(process_runtime.ProcessRuntimeCaptureWaitErr error)
      (ProcessCaptureWaitErr (capture-failure-from-runtime error))]))

;: Observe each stream at checkpoints up to 10 ms apart in requested native
;: wait time. Scheduling and syscall delays can extend the interval. Native
;: seekable storage may overshoot the caps, including before the first wait
;: and after a timeout. Keep driving the returned live child to enforce them.
;: Zero polls once. Timeout moves the authority, and a recoverable failure
;: leaves it in the original child. A retry still enforces any observed limit.
;: The timeout bounds observation. Cleanup and readback require quiescence
;: and can finish after that observation budget expires. A Linux drain deadline
;: leaves the original child available for retry with its saved leader status.
(define (wait-for-capture [child : (&mut ProcessChild)] [timeout-ms : i64]) : ProcessCaptureWaitResult
  (if (< timeout-ms 0)
    (ProcessCaptureWaitErr
      (ProcessCaptureProcessFailed
        (ProcessInvalidCommand "process: wait duration must be nonnegative")))
    (let
      [result : process_runtime.ProcessRuntimeCaptureWaitResult
        (unsafe
          (process_runtime.process-runtime-wait-capture
            (&mut child.authority)
            timeout-ms
            false))]
      (capture-wait-from-runtime child result))))

;: Terminate the owned tree and return exact byte lengths and bounded
;: prefixes after all its writers have stopped. An already exited leader
;: keeps its natural status. This operation has no timeout outcome.
(define (terminate-and-wait-capture [child : (&mut ProcessChild)]) : ProcessCaptureWaitResult
  (let
    [result : process_runtime.ProcessRuntimeCaptureWaitResult
      (unsafe
        (process_runtime.process-runtime-wait-capture
          (&mut child.authority)
          0
          true))]
    (capture-wait-from-runtime child result)))

;: Inline test failure helper.
(define (test-fail) : unit
  (/ 1 0)
  unit)

;: Inline test boolean assertion.
(define (test-assert [ok : bool]) : unit
  (if ok
    unit
    (test-fail)))

;: Inline test integer assertion.
(define (test-assert-i64-eq [actual : i64] [expected : i64]) : unit
  (test-assert (= actual expected)))

;: Inline test string assertion.
(define (test-assert-string-eq
  [actual : (& actual str)]
  [expected : (& expected str)]) : unit
  (test-assert (string.eq actual expected)))

;: Inline test assertion for the head of a process environment list.
(define (test-assert-env-head
  [env : ProcessEnvList]
  [expected-name : String]
  [expected-value : String]) : unit
  (test-assert (> (env-count env) 0))
  (test-assert-string-eq (& (array-ref env.names 0)) expected-name)
  (test-assert-string-eq (& (array-ref env.values 0)) expected-value))

;: Inline test assertion for a two-entry process environment list.
(define (test-assert-env-list2
  [env : ProcessEnvList]
  [first-name : String]
  [first-value : String]
  [second-name : String]
  [second-value : String]) : unit
  (test-assert-i64-eq (env-count env) 2)
  (test-assert-string-eq (& (array-ref env.names 0)) first-name)
  (test-assert-string-eq (& (array-ref env.values 0)) first-value)
  (test-assert-string-eq (& (array-ref env.names 1)) second-name)
  (test-assert-string-eq (& (array-ref env.values 1)) second-value))

;: Inline test body for dense environment storage, stepping, duplicates, and
;: retained-parent persistence.
(define (test-env-dense-api) : unit
  (let
    [empty : ProcessEnvList (env-empty)]
    [parent : ProcessEnvList
      (env-cons "PARENT" "one" (clone-process-env-list (& empty)))]
    [child : ProcessEnvList
      (env-cons "CHILD" "two" (clone-process-env-list (& parent)))]
    [duplicate : ProcessEnvList
      (env-cons
        "DUP"
        "second"
        (env-cons "DUP" "first" (clone-process-env-list (& empty))))]
    [empty-step : ProcessEnvStep (env-step (clone-process-env-list (& empty)))]
    [child-step : ProcessEnvStep (env-step (clone-process-env-list (& child)))]
    (test-assert-i64-eq (env-count empty) 0)
    (test-assert (not (env-step-present? empty-step)))
    (test-assert-i64-eq (env-count parent) 1)
    (test-assert-env-head parent "PARENT" "one")
    (test-assert-i64-eq (env-count child) 2)
    (test-assert-env-list2 child "CHILD" "two" "PARENT" "one")
    (test-assert (env-step-present? child-step))
    (test-assert-string-eq (env-step-name child-step) "CHILD")
    (test-assert-string-eq (env-step-value child-step) "two")
    (let
      [tail-step : ProcessEnvStep (env-step (env-step-rest child-step))]
      (test-assert (env-step-present? tail-step))
      (test-assert-string-eq (env-step-name tail-step) "PARENT")
      (test-assert-string-eq (env-step-value tail-step) "one"))
    (test-assert-env-list2 duplicate "DUP" "second" "DUP" "first")))