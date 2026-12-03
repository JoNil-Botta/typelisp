;# Borrowed process command storage companion surface.
;#
;# `ProcessBorrowedCommand` stores executable, argv, cwd, env, and stdin text as
;# `(& lifetime str)` values without copying at each builder step. Rendering to
;# the runtime-owned `ProcessCommand` copies at the explicit compatibility
;# boundary.
;#
;# This module remains separate from `process.tl` as the explicit borrowed
;# storage companion. Runtime wrappers validate borrowed commands and copy once
;# at the owned `ProcessCommand` boundary before calling `process.tl`.
;#
;# Borrowed commands use the inherited environment policy; for an exact child
;# environment apply `process.command-with-exact-env-list` to `command-owned`.
;#
;# Borrowed argv and env lists keep typed references in dense, capacity-doubling
;# arrays behind opaque fields, so safe code cannot inject raw reference words.
;# Like `process.tl`, builders consume their list or command and append in
;# place; a value kept for later use is copied with `args-clone`, `env-clone`
;# or the `command-argv`/`command-env` accessors and never observes later
;# appends. Bytes are not copied before the explicit owned boundary.
(import stdlib.io)
(import stdlib.iterator)

;: Optional borrowed string value used for cwd and stdin configuration and as
;: the zero-initializable slot of dense borrowed argv/env storage.
(defenum ProcessBorrowedMaybeString
  (:lifetimes text)
  (ProcessBorrowedNoString)
  (ProcessBorrowedSomeString (& text str)))

;: Borrowed process argument strings in argv order. Lists built from
;: independently scoped text take the shortest source lifetime.
(defstruct ProcessBorrowedStringList
  (:lifetimes text)
  (slots (__tl_dyn-array (ProcessBorrowedMaybeString text)) (:opaque))
  (len i64 (:opaque)))

;: Borrowed environment name/value pair. Both strings share the `text` lifetime.
(defstruct ProcessBorrowedEnvEntry
  (:lifetimes text)
  (name (& text str))
  (value (& text str)))

;: Borrowed environment override list. Overrides are stored newest-last in
;: parallel name/value slots so `env-cons` and `command-with-env` add the new
;: first override in place; index 0 is the most recently prepended override.
(defstruct ProcessBorrowedEnvList
  (:lifetimes text)
  (names (__tl_dyn-array (ProcessBorrowedMaybeString text)) (:opaque))
  (values (__tl_dyn-array (ProcessBorrowedMaybeString text)) (:opaque))
  (len i64 (:opaque)))

;: Borrowed mirror of the public command-storage count cap.
(define process-borrowed-storage-max-count : i64
  4096)

;: Borrowed mirror of the per-field C-string byte cap.
(define process-borrowed-storage-max-string-bytes : i64
  1048576)

;: Borrowed process command data. The process runtime still receives owned
;: `ProcessCommand` values; borrowed commands copy at that explicit boundary.
(defstruct ProcessBorrowedCommand
  (:lifetimes executable argv cwd env stdin)
  (executable (& executable str))
  (argv (ProcessBorrowedStringList argv))
  (cwd (ProcessBorrowedMaybeString cwd))
  (env (ProcessBorrowedEnvList env))
  (stdin (ProcessBorrowedMaybeString stdin)))

;: Return `slots` with room for at least `needed` entries, keeping the first
;: `len`. Capacity at least doubles, so repeated appends copy each slot
;: amortized O(1) times.
(define (slots-reserve
  [slots : (__tl_dyn-array (ProcessBorrowedMaybeString text))]
  [len : i64]
  [needed : i64]) : (__tl_dyn-array (ProcessBorrowedMaybeString text))
  (let
    [capacity : i64 (array-length slots)]
    (if (<= needed capacity)
      slots
      (let
        [doubled : i64
          (if (< capacity 2)
            4
            (* capacity 2))]
        [grown : (__tl_dyn-array (ProcessBorrowedMaybeString text))
          (__tl_make-array
            (ProcessBorrowedMaybeString text)
            (if (< doubled needed)
              needed
              doubled))]
        (for [index (iterator.range 0 len)]
          (set! (array-ref grown index) (array-ref slots index)))
        grown))))

;: Return the borrowed text stored in a live dense slot.
(define (slot-text [slot : (& slot (ProcessBorrowedMaybeString text))]) : (&
    text
    str)
  (match slot
    [(ProcessBorrowedSomeString value) value]
    [(ProcessBorrowedNoString)
      (io.panic "process: borrowed storage slot is empty")]))

;: Clone a borrowed argument list into right-sized storage while preserving its
;: borrowed string references without copying bytes.
(define (args-clone [args : (& args (ProcessBorrowedStringList text))]) : (ProcessBorrowedStringList
    text)
  (let
    [slots : (__tl_dyn-array (ProcessBorrowedMaybeString text))
      (__tl_make-array (ProcessBorrowedMaybeString text) args.len)]
    (for [index (iterator.range 0 args.len)]
      (set!
        (array-ref slots index)
        (ProcessBorrowedSomeString (args-ref args index))))
    (ProcessBorrowedStringList slots args.len)))

;: Clone a borrowed environment list into right-sized storage while preserving
;: its borrowed string references without copying bytes.
(define (env-clone [env : (& env (ProcessBorrowedEnvList text))]) : (ProcessBorrowedEnvList
    text)
  (let
    [names : (__tl_dyn-array (ProcessBorrowedMaybeString text))
      (__tl_make-array (ProcessBorrowedMaybeString text) env.len)]
    [values : (__tl_dyn-array (ProcessBorrowedMaybeString text))
      (__tl_make-array (ProcessBorrowedMaybeString text) env.len)]
    (for [index (iterator.range 0 env.len)]
      (set!
        (array-ref names index)
        (ProcessBorrowedSomeString (slot-text (& (array-ref env.names index)))))
      (set!
        (array-ref values index)
        (ProcessBorrowedSomeString (slot-text (& (array-ref env.values index))))))
    (ProcessBorrowedEnvList names values env.len)))

;: Clone a borrowed optional string without copying bytes.
(define (maybe-clone [value : (& value (ProcessBorrowedMaybeString text))]) : (ProcessBorrowedMaybeString
    text)
  (match value
    [(ProcessBorrowedNoString) ProcessBorrowedNoString]
    [(ProcessBorrowedSomeString item) (ProcessBorrowedSomeString item)]))

;: Return an empty borrowed argument list tied to `text` without storing it.
(define (args-empty-like [_text : (& text str)]) : (ProcessBorrowedStringList
    text)
  (ProcessBorrowedStringList
    (__tl_make-array (ProcessBorrowedMaybeString text) 0)
    0))

;: Return the number of borrowed argv entries in `args`.
(define (args-count [args : (& args (ProcessBorrowedStringList text))]) : i64
  args.len)

;: Return the borrowed argv entry at a valid `index`. Callers must validate
;: indexes against `args-count`; no owned string is created.
(define (args-ref
  [args : (& args (ProcessBorrowedStringList text))]
  [index : i64]) : (& text str)
  (if (or (< index 0) (>= index args.len))
    (io.panic "process: borrowed argument index out of bounds")
    (slot-text (& (array-ref args.slots index)))))

;: Append a borrowed argument string after the existing argv entries in place,
;: without copying bytes.
(define (args-push
  [args : (ProcessBorrowedStringList text)]
  [value : (& text str)]) : (ProcessBorrowedStringList text)
  (let
    [len : i64 args.len]
    [slots : (__tl_dyn-array (ProcessBorrowedMaybeString text))
      (slots-reserve args.slots len (+ len 1))]
    (set! (array-ref slots len) (ProcessBorrowedSomeString value))
    (ProcessBorrowedStringList slots (+ len 1))))

;: Return a one-element borrowed argument list.
(define (args-single [value : (& text str)]) : (ProcessBorrowedStringList text)
  (args-push (args-empty-like value) value))

;: Concatenate two borrowed argument lists while preserving argv order. The
;: entries of `right` are appended to the storage of `left` in place.
(define (args-append
  [left : (ProcessBorrowedStringList text)]
  [right : (ProcessBorrowedStringList text)]) : (ProcessBorrowedStringList text)
  (let
    [len : i64 left.len]
    [slots : (__tl_dyn-array (ProcessBorrowedMaybeString text))
      (slots-reserve left.slots len (+ len right.len))]
    (for [index (iterator.range 0 right.len)]
      (set! (array-ref slots (+ len index)) (array-ref right.slots index)))
    (ProcessBorrowedStringList slots (+ len right.len))))

;: Return an empty borrowed environment override list tied to `text`.
(define (env-empty-like [_text : (& text str)]) : (ProcessBorrowedEnvList text)
  (ProcessBorrowedEnvList
    (__tl_make-array (ProcessBorrowedMaybeString text) 0)
    (__tl_make-array (ProcessBorrowedMaybeString text) 0)
    0))

;: Return the number of borrowed env overrides in `env`.
(define (env-count [env : (& env (ProcessBorrowedEnvList text))]) : i64
  env.len)

;: Return a borrowed environment entry at a valid `index`.
(define (env-entry-ref
  [env : (& env (ProcessBorrowedEnvList text))]
  [index : i64]) : (ProcessBorrowedEnvEntry text)
  (if (or (< index 0) (>= index env.len))
    (io.panic "process: borrowed environment index out of bounds")
    (let
      [slot : i64 (- (- env.len 1) index)]
      (ProcessBorrowedEnvEntry
        (slot-text (& (array-ref env.names slot)))
        (slot-text (& (array-ref env.values slot)))))))

;: Return a borrowed environment name at a valid `index`.
(define (env-name-ref
  [env : (& env (ProcessBorrowedEnvList text))]
  [index : i64]) : (& text str)
  (let
    [entry : (ProcessBorrowedEnvEntry text) (env-entry-ref env index)]
    entry.name))

;: Return a borrowed environment value at a valid `index`.
(define (env-value-ref
  [env : (& env (ProcessBorrowedEnvList text))]
  [index : i64]) : (& text str)
  (let
    [entry : (ProcessBorrowedEnvEntry text) (env-entry-ref env index)]
    entry.value))

;: Prepend borrowed environment override strings in place without copying
;: bytes.
(define (env-cons
  [name : (& text str)]
  [value : (& text str)]
  [rest : (ProcessBorrowedEnvList text)]) : (ProcessBorrowedEnvList text)
  (let
    [len : i64 rest.len]
    [names : (__tl_dyn-array (ProcessBorrowedMaybeString text))
      (slots-reserve rest.names len (+ len 1))]
    [values : (__tl_dyn-array (ProcessBorrowedMaybeString text))
      (slots-reserve rest.values len (+ len 1))]
    (set! (array-ref names len) (ProcessBorrowedSomeString name))
    (set! (array-ref values len) (ProcessBorrowedSomeString value))
    (ProcessBorrowedEnvList names values (+ len 1))))

;: Return a one-element borrowed environment override list.
(define (env-single [name : (& text str)] [value : (& text str)]) : (ProcessBorrowedEnvList
    text)
  (env-cons name value (env-empty-like name)))

;: Concatenate borrowed environment override lists while preserving override
;: order. Duplicate names are preserved in list order. Storage is newest-last,
;: so the entries of `left` are appended to the storage of `right` in place.
(define (env-append
  [left : (ProcessBorrowedEnvList text)]
  [right : (ProcessBorrowedEnvList text)]) : (ProcessBorrowedEnvList text)
  (let
    [len : i64 right.len]
    [names : (__tl_dyn-array (ProcessBorrowedMaybeString text))
      (slots-reserve right.names len (+ len left.len))]
    [values : (__tl_dyn-array (ProcessBorrowedMaybeString text))
      (slots-reserve right.values len (+ len left.len))]
    (for [index (iterator.range 0 left.len)]
      (set! (array-ref names (+ len index)) (array-ref left.names index))
      (set! (array-ref values (+ len index)) (array-ref left.values index)))
    (ProcessBorrowedEnvList names values (+ len left.len))))

;: Return a borrowed stdin/cwd value that stores no string but keeps the target
;: type lifetime anchored to `text`.
(define (no-string-like [_text : (& text str)]) : (ProcessBorrowedMaybeString
    text)
  ProcessBorrowedNoString)

;: Return a borrowed stdin/cwd value without copying bytes.
(define (some-string [value : (& text str)]) : (ProcessBorrowedMaybeString text)
  (ProcessBorrowedSomeString value))

;: Return `args` through an aggregate return path for imported callers.
(define (args-normalize [args : (ProcessBorrowedStringList text)]) : (ProcessBorrowedStringList
    text)
  args)

;: Return `env` through an aggregate return path for imported callers.
(define (env-normalize [env : (ProcessBorrowedEnvList text)]) : (ProcessBorrowedEnvList
    text)
  env)

;: Return `value` through an aggregate return path for imported callers.
(define (maybe-normalize [value : (ProcessBorrowedMaybeString text)]) : (ProcessBorrowedMaybeString
    text)
  value)

;: Return the borrowed executable path from `command`.
(define (command-executable
  [command : (& command (ProcessBorrowedCommand executable argv cwd env stdin))]) : (&
    executable
    str)
  command.executable)

;: Return a copy of the borrowed argv list from `command`.
(define (command-argv
  [command : (& command (ProcessBorrowedCommand executable argv cwd env stdin))]) : (ProcessBorrowedStringList
    argv)
  (args-clone (& command.argv)))

;: Return the borrowed cwd setting from `command`.
(define (command-cwd
  [command : (& command (ProcessBorrowedCommand executable argv cwd env stdin))]) : (ProcessBorrowedMaybeString
    cwd)
  (maybe-clone (& command.cwd)))

;: Return a copy of the borrowed env override list from `command`.
(define (command-env
  [command : (& command (ProcessBorrowedCommand executable argv cwd env stdin))]) : (ProcessBorrowedEnvList
    env)
  (env-clone (& command.env)))

;: Return the borrowed stdin setting from `command`.
(define (command-stdin
  [command : (& command (ProcessBorrowedCommand executable argv cwd env stdin))]) : (ProcessBorrowedMaybeString
    stdin)
  (maybe-clone (& command.stdin)))

(import stdlib.process)
(import stdlib.string)

;: Copy a borrowed string into active-arena owned storage.
(define (string-owned [value : (& value str)]) : String
  (string.substring value 0 (string-length value)))

;: Copy borrowed argv storage to the owned process argv representation.
(define (args-owned [args : (& args (ProcessBorrowedStringList text))]) : process.ProcessStringList
  (let
    [n : i64 args.len]
    (if (> n process-borrowed-storage-max-count)
      (io.panic "process: command storage limit exceeded")
      (let
        [slots : (__tl_dyn-array String) (__tl_make-array String n)]
        (for [index (iterator.range 0 n)]
          (set! (array-ref slots index) (string-owned (args-ref args index))))
        (process.ProcessStringList slots)))))

;: Copy borrowed env storage to the owned process env representation.
(define (env-owned [env : (& env (ProcessBorrowedEnvList text))]) : process.ProcessEnvList
  (let
    [n : i64 env.len]
    (if (> n process-borrowed-storage-max-count)
      (io.panic "process: command storage limit exceeded")
      (let
        [names : (__tl_dyn-array String) (__tl_make-array String n)]
        [values : (__tl_dyn-array String) (__tl_make-array String n)]
        (for [index (iterator.range 0 n)]
          (let
            [entry : (ProcessBorrowedEnvEntry text) (env-entry-ref env index)]
            (set! (array-ref names index) (string-owned entry.name))
            (set! (array-ref values index) (string-owned entry.value))))
        (process.ProcessEnvList names values)))))

;: Copy a borrowed optional string to the owned process representation.
(define (maybe-owned [value : (ProcessBorrowedMaybeString text)]) : process.ProcessMaybeString
  (match (maybe-normalize value)
    [(ProcessBorrowedNoString) (process.no-stdin)]
    [(ProcessBorrowedSomeString text)
      (process.stdin-string (string-owned text))]))

;: Construct a borrowed command with default cwd, env, and stdin settings.
(define (command
  [executable : (& executable str)]
  [argv : (ProcessBorrowedStringList argv)]) : (ProcessBorrowedCommand
    executable
    argv
    executable
    executable
    executable)
  (ProcessBorrowedCommand
    executable
    argv
    (no-string-like executable)
    (env-empty-like executable)
    (no-string-like executable)))

;: Construct a borrowed command with no argv entries.
(define (command-empty [executable : (& executable str)]) : (ProcessBorrowedCommand
    executable
    executable
    executable
    executable
    executable)
  (command executable (args-empty-like executable)))

;: Consume `command` and return it with the full argv list replaced.
(define (command-with-argv
  [command : (ProcessBorrowedCommand executable argv cwd env stdin)]
  [args : (ProcessBorrowedStringList next-argv)]) : (ProcessBorrowedCommand
    executable
    next-argv
    cwd
    env
    stdin)
  (ProcessBorrowedCommand
    command.executable
    args
    command.cwd
    command.env
    command.stdin))

;: Consume `command` and return it with `args` appended after existing argv
;: entries. The appended list must share the command argv lifetime.
(define (command-with-args
  [command : (ProcessBorrowedCommand executable argv cwd env stdin)]
  [args : (ProcessBorrowedStringList argv)]) : (ProcessBorrowedCommand
    executable
    argv
    cwd
    env
    stdin)
  (ProcessBorrowedCommand
    command.executable
    (args-append command.argv args)
    command.cwd
    command.env
    command.stdin))

;: Construct a borrowed process command with every field supplied explicitly.
(define (command-full
  [executable : (& executable str)]
  [argv : (ProcessBorrowedStringList argv)]
  [cwd : (ProcessBorrowedMaybeString cwd)]
  [env : (ProcessBorrowedEnvList env)]
  [stdin : (ProcessBorrowedMaybeString stdin)]) : (ProcessBorrowedCommand
    executable
    argv
    cwd
    env
    stdin)
  (ProcessBorrowedCommand executable argv cwd env stdin))

;: Consume `command` and return it with cwd set to `cwd`.
(define (command-with-cwd
  [command : (ProcessBorrowedCommand executable argv cwd env stdin)]
  [cwd : (& next-cwd str)]) : (ProcessBorrowedCommand
    executable
    argv
    next-cwd
    env
    stdin)
  (ProcessBorrowedCommand
    command.executable
    command.argv
    (some-string cwd)
    command.env
    command.stdin))

;: Consume `command` and return it with an additional env override. The new
;: override must share the existing env-list lifetime.
(define (command-with-env
  [command : (ProcessBorrowedCommand executable argv cwd env stdin)]
  [name : (& env str)]
  [value : (& env str)]) : (ProcessBorrowedCommand
    executable
    argv
    cwd
    env
    stdin)
  (ProcessBorrowedCommand
    command.executable
    command.argv
    command.cwd
    (env-cons name value command.env)
    command.stdin))

;: Consume `command` and return it with the full env override list replaced.
(define (command-with-env-list
  [command : (ProcessBorrowedCommand executable argv cwd env stdin)]
  [env : (ProcessBorrowedEnvList next-env)]) : (ProcessBorrowedCommand
    executable
    argv
    cwd
    next-env
    stdin)
  (ProcessBorrowedCommand
    command.executable
    command.argv
    command.cwd
    env
    command.stdin))

;: Consume `command` and return it with stdin set to `stdin`.
(define (command-with-stdin
  [command : (ProcessBorrowedCommand executable argv cwd env stdin)]
  [stdin-value : (& next-stdin str)]) : (ProcessBorrowedCommand
    executable
    argv
    cwd
    env
    next-stdin)
  (ProcessBorrowedCommand
    command.executable
    command.argv
    command.cwd
    command.env
    (some-string stdin-value)))

;: Copy borrowed command storage to the owned runtime command representation.
(define (command-owned
  [command : (& command (ProcessBorrowedCommand executable argv cwd env stdin))]) : process.ProcessCommand
  (process.command-full
    (string-owned command.executable)
    (args-owned (& command.argv))
    (maybe-owned (command-cwd command))
    (env-owned (& command.env))
    (maybe-owned (command-stdin command))))

;: Return the first borrowed argv validation error, including the storage cap,
;: or `ProcessNoString`.
(define (args-validation-error
  [args : (& args (ProcessBorrowedStringList text))]) : process.ProcessMaybeString
  (for [index (iterator.range 0 args.len)]
    (let
      [value : (& text str) (args-ref args index)]
      (cond
        [(>= index process-borrowed-storage-max-count)
          (return
            (process.stdin-string "process: argument storage limit exceeded"))]
        [(> (string-length value) process-borrowed-storage-max-string-bytes)
          (return
            (process.stdin-string "process: argument exceeds storage limit"))]
        [(process.string-contains-char? value '\0')
          (return (process.stdin-string "process: argument contains NUL"))]
        [else unit])))
  (process.no-stdin))

;: Return the first borrowed environment validation error, including the
;: storage cap, or `ProcessNoString`.
(define (env-validation-error [env : (& env (ProcessBorrowedEnvList text))]) : process.ProcessMaybeString
  (for [index (iterator.range 0 env.len)]
    (let
      [entry : (ProcessBorrowedEnvEntry text) (env-entry-ref env index)]
      [name : (& text str) entry.name]
      [value : (& text str) entry.value]
      (cond
        [(>= index process-borrowed-storage-max-count)
          (return
            (process.stdin-string "process: environment storage limit exceeded"))]
        [(= (string-length name) 0)
          (return
            (process.stdin-string "process: environment variable name is empty"))]
        [(process.string-contains-char? name '=')
          (return
            (process.stdin-string
              "process: environment variable name contains '='"))]
        [(> (string-length name) process-borrowed-storage-max-string-bytes)
          (return
            (process.stdin-string
              "process: environment variable name exceeds storage limit"))]
        [(> (string-length value) process-borrowed-storage-max-string-bytes)
          (return
            (process.stdin-string
              "process: environment variable value exceeds storage limit"))]
        [(process.string-contains-char? name '\0')
          (return
            (process.stdin-string
              "process: environment variable name contains NUL"))]
        [(process.string-contains-char? value '\0')
          (return
            (process.stdin-string
              "process: environment variable value contains NUL"))]
        [else unit])))
  (process.no-stdin))

;: Return the first borrowed command validation error, or `ProcessNoString`.
(define (command-validation-error
  [command : (& command (ProcessBorrowedCommand executable argv cwd env stdin))]) : process.ProcessMaybeString
  (cond
    [(= (string-length command.executable) 0)
      (process.stdin-string "process: executable path is empty")]
    [(>
        (string-length command.executable)
        process-borrowed-storage-max-string-bytes)
      (process.stdin-string "process: executable path exceeds storage limit")]
    [(process.string-contains-char? command.executable '\0')
      (process.stdin-string "process: executable path contains NUL")]
    [else
      (match (args-validation-error (& command.argv))
        [(ProcessSomeString message) (process.stdin-string message)]
        [(ProcessNoString)
          (match (& command.cwd)
            [(ProcessBorrowedSomeString cwd)
              (cond
                [(= (string-length cwd) 0)
                  (process.stdin-string "process: cwd path is empty")]
                [(>
                    (string-length cwd)
                    process-borrowed-storage-max-string-bytes)
                  (process.stdin-string
                    "process: cwd path exceeds storage limit")]
                [(process.string-contains-char? cwd '\0')
                  (process.stdin-string "process: cwd path contains NUL")]
                [else (env-validation-error (& command.env))])]
            [(ProcessBorrowedNoString) (env-validation-error (& command.env))])])]))

;: Return true when a borrowed command passes stdlib validation.
(define (command-valid?
  [command : (& command (ProcessBorrowedCommand executable argv cwd env stdin))]) : bool
  (let
    [info : process.ProcessMaybeStringInfo
      (process.maybe-string-info (command-validation-error command))]
    (not (process.maybe-string-info-present? info))))

;: Run a borrowed command by validating borrowed storage, copying to an owned
;: command at the runtime boundary, then using `output`.
(define (output
  [command : (& command (ProcessBorrowedCommand executable argv cwd env stdin))]) : process.ResultProcessOutput
  (let
    [info : process.ProcessMaybeStringInfo
      (process.maybe-string-info (command-validation-error command))]
    (if (process.maybe-string-info-present? info)
      (ErrProcessOutput
        (ProcessInvalidCommand (process.maybe-string-info-value info)))
      (process.output (command-owned command)))))

;: Run a borrowed command using the same captured-output path as
;: `output`.
(define (run
  [command : (& command (ProcessBorrowedCommand executable argv cwd env stdin))]) : process.ResultProcessOutput
  (output command))

;: Start a borrowed command after validation and owned runtime conversion.
(define (start
  [command : (& command (ProcessBorrowedCommand executable argv cwd env stdin))]) : process.ResultProcessChild
  (let
    [info : process.ProcessMaybeStringInfo
      (process.maybe-string-info (command-validation-error command))]
    (if (process.maybe-string-info-present? info)
      (ErrProcessChild
        (ProcessInvalidCommand (process.maybe-string-info-value info)))
      (process.start (command-owned command)))))

;: Inline test helper that forces a borrowed process test failure.
(define (test-fail) : unit
  (/ 1 0)
  unit)

;: Build one owned test string with an embedded NUL byte.
(define (test-string-with-nul) : String
  (let
    [bytes : (__tl_dyn-array u8) (__tl_make-array u8 3)]
    [dst : (MutPtr u8)
      (unsafe
        (__tl_array-data bytes))]
    (set! (array-ref bytes 0) (cast 'a' : u8))
    (set! (array-ref bytes 1) (cast 0 : u8))
    (set! (array-ref bytes 2) (cast 'b' : u8))
    (unsafe
      (string-from-bytes (ptr-cast dst : (Ptr u8)) 3))))

;: Inline test assertion for boolean true.
(define (test-assert-true [condition : bool]) : unit
  (if condition
    unit
    (test-fail)))

;: Inline test assertion for boolean false.
(define (test-assert-false [condition : bool]) : unit
  (test-assert-true (not condition)))

;: Inline test assertion for integer equality.
(define (test-assert-i64-eq [actual : i64] [expected : i64]) : unit
  (test-assert-true (= actual expected)))

;: Inline test assertion for owned process strings.
(define (test-assert-owned-string-eq [actual : String] [expected : String]) : unit
  (test-assert-true (string.eq actual expected)))

;: Inline test assertion for a one-element owned process string list.
(define (test-assert-process-string-list1
  [items : process.ProcessStringList]
  [first : String]) : unit
  (let
    [step : process.ProcessStringStep (process.string-step items)]
    (if (process.string-step-present? step)
      (let
        [rest-step : process.ProcessStringStep
          (process.string-step (process.string-step-rest step))]
        (if (process.string-step-present? rest-step)
          (test-fail)
          (test-assert-owned-string-eq (process.string-step-value step) first)))
      (test-fail))))

;: Inline test assertion for a three-element owned process string list.
(define (test-assert-process-string-list3
  [items : process.ProcessStringList]
  [first : String]
  [second : String]
  [third : String]) : unit
  (let
    [a : process.ProcessStringStep (process.string-step items)]
    (if (not (process.string-step-present? a))
      (test-fail)
      (let
        [b : process.ProcessStringStep
          (process.string-step (process.string-step-rest a))]
        (if (not (process.string-step-present? b))
          (test-fail)
          (let
            [c : process.ProcessStringStep
              (process.string-step (process.string-step-rest b))]
            (if (not (process.string-step-present? c))
              (test-fail)
              (let
                [tail : process.ProcessStringStep
                  (process.string-step (process.string-step-rest c))]
                (if (process.string-step-present? tail)
                  (test-fail)
                  (begin
                    (test-assert-owned-string-eq
                      (process.string-step-value a)
                      first)
                    (test-assert-owned-string-eq
                      (process.string-step-value b)
                      second)
                    (test-assert-owned-string-eq
                      (process.string-step-value c)
                      third)))))))))))

;: Inline test assertion for an owned optional process string.
(define (test-assert-process-some-string
  [value : process.ProcessMaybeString]
  [expected : String]) : unit
  (let
    [info : process.ProcessMaybeStringInfo (process.maybe-string-info value)]
    (if (process.maybe-string-info-present? info)
      (test-assert-owned-string-eq
        (process.maybe-string-info-value info)
        expected)
      (test-fail))))

;: Inline test assertion for a one-element borrowed process string list.
(define (test-assert-borrowed-string-list1
  [items : (& items (ProcessBorrowedStringList text))]
  [expected : String]) : unit
  (test-assert-i64-eq (args-count items) 1)
  (test-assert-true (string.eq (args-ref items 0) (& expected))))

;: Inline test assertion for a borrowed optional process string.
(define (test-assert-borrowed-some-string
  [value : (ProcessBorrowedMaybeString text)]
  [expected : String]) : unit
  (match (maybe-normalize value)
    [(ProcessBorrowedSomeString actual)
      (test-assert-true (string.eq actual (& expected)))]
    [(ProcessBorrowedNoString) (test-fail)]))

;: Inline test assertion for the head of an owned process environment list.
(define (test-assert-process-env-head
  [env : process.ProcessEnvList]
  [expected-name : String]
  [expected-value : String]) : unit
  (let
    [step : process.ProcessEnvStep (process.env-step env)]
    (if (process.env-step-present? step)
      (begin
        (test-assert-owned-string-eq (process.env-step-name step) expected-name)
        (test-assert-owned-string-eq
          (process.env-step-value step)
          expected-value))
      (test-fail))))

;: Inline test assertion for a two-element owned process environment list.
(define (test-assert-process-env-list2
  [env : process.ProcessEnvList]
  [first-name : String]
  [first-value : String]
  [second-name : String]
  [second-value : String]) : unit
  (let
    [first : process.ProcessEnvStep (process.env-step env)]
    (if (not (process.env-step-present? first))
      (test-fail)
      (let
        [second : process.ProcessEnvStep
          (process.env-step (process.env-step-rest first))]
        (if (not (process.env-step-present? second))
          (test-fail)
          (let
            [tail : process.ProcessEnvStep
              (process.env-step (process.env-step-rest second))]
            (if (process.env-step-present? tail)
              (test-fail)
              (begin
                (test-assert-owned-string-eq
                  (process.env-step-name first)
                  first-name)
                (test-assert-owned-string-eq
                  (process.env-step-value first)
                  first-value)
                (test-assert-owned-string-eq
                  (process.env-step-name second)
                  second-name)
                (test-assert-owned-string-eq
                  (process.env-step-value second)
                  second-value)))))))))

;: Inline test assertion for the head of a borrowed process environment list.
(define (test-assert-borrowed-env-head
  [env : (& env (ProcessBorrowedEnvList text))]
  [expected-name : String]
  [expected-value : String]) : unit
  (test-assert-true (> (env-count env) 0))
  (test-assert-true (string.eq (env-name-ref env 0) (& expected-name)))
  (test-assert-true (string.eq (env-value-ref env 0) (& expected-value))))

;: Inline test assertion for invalid borrowed process output results.
(define (test-assert-invalid-output
  [result : process.ResultProcessOutput]
  [message : String]) : unit
  (test-assert-owned-string-eq
    (process.result-error-message-or result "process: expected invalid output")
    message))

;: Inline test assertion for invalid borrowed process child results.
(define (test-assert-invalid-child
  [result : process.ResultProcessChild]
  [message : String]) : unit
  (test-assert-owned-string-eq
    (process.child-result-error-message-or
      result
      "process: expected invalid child")
    message))

;: Inline test body for borrowed process conversion helpers.
(define (test-api-check) : unit
  (let
    [exe : String "echo"]
    [arg : String "hello"]
    [cwd : String "target"]
    [env-pair : String "TL_BORROWED_PROCESS"]
    [stdin : String "stdin"]
    [argv : (ProcessBorrowedStringList arg) (args-single (& arg))]
    [env : (ProcessBorrowedEnvList env-pair)
      (env-cons (& env-pair) (& env-pair) (env-empty-like (& env-pair)))]
    [base : (ProcessBorrowedCommand exe exe exe exe exe)
      (command-empty (& exe))]
    [with-argv : (ProcessBorrowedCommand exe arg exe exe exe)
      (command-with-argv base argv)]
    [with-cwd : (ProcessBorrowedCommand exe arg cwd exe exe)
      (command-with-cwd with-argv (& cwd))]
    [with-env-list : (ProcessBorrowedCommand exe arg cwd env-pair exe)
      (command-with-env-list with-cwd env)]
    [borrowed : (ProcessBorrowedCommand exe arg cwd env-pair stdin)
      (command-with-stdin with-env-list (& stdin))]
    [owned : process.ProcessCommand (command-owned borrowed)]
    [borrowed-argv : (ProcessBorrowedStringList arg) (command-argv borrowed)]
    [borrowed-env : (ProcessBorrowedEnvList env-pair) (command-env borrowed)]
    (test-assert-true (string.eq (command-executable borrowed) (& exe)))
    (test-assert-borrowed-string-list1 borrowed-argv "hello")
    (test-assert-i64-eq (args-count borrowed-argv) 1)
    (test-assert-borrowed-some-string (command-cwd borrowed) "target")
    (test-assert-borrowed-some-string (command-stdin borrowed) "stdin")
    (test-assert-borrowed-env-head
      borrowed-env
      "TL_BORROWED_PROCESS"
      "TL_BORROWED_PROCESS")
    (test-assert-i64-eq (env-count borrowed-env) 1)
    (test-assert-owned-string-eq (process.command-executable owned) "echo")
    (test-assert-process-string-list1 (process.command-argv owned) "hello")
    (test-assert-process-some-string (process.command-cwd owned) "target")
    (test-assert-process-some-string (process.command-stdin owned) "stdin")
    (test-assert-process-env-head
      (process.command-env owned)
      "TL_BORROWED_PROCESS"
      "TL_BORROWED_PROCESS")
    (test-assert-true (command-valid? borrowed))))

(cfg
  test
  (define (process-borrowed-test-ordered-builders-check) : unit
    (let
      [exe : String "echo"]
      [argv-pack : String "firstsecondthird"]
      [env-pack : String "TL_DUPfirstsecond"]
      [first-arg : (& argv-pack str) (string.substring-view (& argv-pack) 0 5)]
      [second-arg : (& argv-pack str) (string.substring-view (& argv-pack) 5 6)]
      [third-arg : (& argv-pack str) (string.substring-view (& argv-pack) 11 5)]
      [empty-args : (ProcessBorrowedStringList argv-pack)
        (args-empty-like first-arg)]
      [single-arg : (ProcessBorrowedStringList argv-pack)
        (args-single first-arg)]
      [env-name : (& env-pack str) (string.substring-view (& env-pack) 0 6)]
      [env-first : (& env-pack str) (string.substring-view (& env-pack) 6 5)]
      [env-second : (& env-pack str) (string.substring-view (& env-pack) 11 6)]
      [empty-env : (ProcessBorrowedEnvList env-pack) (env-empty-like env-name)]
      [single-env : (ProcessBorrowedEnvList env-pack)
        (env-single env-name env-first)]
      [tail-argv : (ProcessBorrowedStringList argv-pack)
        (args-append (args-single second-arg) (args-single third-arg))]
      [env : (ProcessBorrowedEnvList env-pack)
        (env-append
          (env-single env-name env-first)
          (env-single env-name env-second))]
      [first-command : (ProcessBorrowedCommand exe argv-pack exe exe exe)
        (command (& exe) (args-single first-arg))]
      [args-command : (ProcessBorrowedCommand exe argv-pack exe exe exe)
        (command-with-args first-command tail-argv)]
      [cmd : (ProcessBorrowedCommand exe argv-pack exe env-pack exe)
        (command-with-env-list args-command env)]
      [owned : process.ProcessCommand (command-owned cmd)]
      [cmd-argv : (ProcessBorrowedStringList argv-pack) (command-argv cmd)]
      [cmd-env : (ProcessBorrowedEnvList env-pack) (command-env cmd)]
      (test-assert-i64-eq (args-count empty-args) 0)
      (test-assert-i64-eq (args-count single-arg) 1)
      (test-assert-true (string.eq (args-ref single-arg 0) first-arg))
      (test-assert-i64-eq (env-count empty-env) 0)
      (test-assert-i64-eq (env-count single-env) 1)
      (test-assert-true (string.eq (env-name-ref single-env 0) env-name))
      (test-assert-true (string.eq (env-value-ref single-env 0) env-first))
      (test-assert-i64-eq (args-count cmd-argv) 3)
      (test-assert-process-string-list3
        (process.command-argv owned)
        "first"
        "second"
        "third")
      (test-assert-i64-eq (env-count cmd-env) 2)
      (test-assert-process-env-list2
        (process.command-env owned)
        "TL_DUP"
        "first"
        "TL_DUP"
        "second"))))

;: Inline test body for borrowed process validation helpers.
(define (test-validation-check) : unit
  (let
    [exe : String "echo"]
    [empty : String ""]
    [bad-env-name : String "BAD=NAME"]
    [with-nul : String (test-string-with-nul)]
    [nul-valid-name : (& with-nul str) (string.substring-view (& with-nul) 0 1)]
    [empty-command : (ProcessBorrowedCommand empty empty empty empty empty)
      (command-empty (& empty))]
    [empty-cwd-command : (ProcessBorrowedCommand exe exe empty exe exe)
      (command-with-cwd (command-empty (& exe)) (& empty))]
    [empty-env-command : (ProcessBorrowedCommand exe exe exe empty exe)
      (command-with-env-list
        (command-empty (& exe))
        (env-cons (& empty) (& empty) (env-empty-like (& empty))))]
    [bad-env-command : (ProcessBorrowedCommand exe exe exe bad-env-name exe)
      (command-with-env-list
        (command-empty (& exe))
        (env-cons
          (& bad-env-name)
          (& bad-env-name)
          (env-empty-like (& bad-env-name))))]
    [nul-executable-command : (ProcessBorrowedCommand
      with-nul
      with-nul
      with-nul
      with-nul
      with-nul)
      (command-empty (& with-nul))]
    [nul-argument-command : (ProcessBorrowedCommand exe with-nul exe exe exe)
      (command-with-argv (command-empty (& exe)) (args-single (& with-nul)))]
    [nul-cwd-command : (ProcessBorrowedCommand exe exe with-nul exe exe)
      (command-with-cwd (command-empty (& exe)) (& with-nul))]
    [nul-env-name-command : (ProcessBorrowedCommand exe exe exe with-nul exe)
      (command-with-env-list
        (command-empty (& exe))
        (env-cons (& with-nul) (& with-nul) (env-empty-like (& with-nul))))]
    [nul-env-value-command : (ProcessBorrowedCommand exe exe exe with-nul exe)
      (command-with-env-list
        (command-empty (& exe))
        (env-cons nul-valid-name (& with-nul) (env-empty-like (& with-nul))))]
    [nul-stdin-command : (ProcessBorrowedCommand exe exe exe exe with-nul)
      (command-with-stdin (command-empty (& exe)) (& with-nul))]
    (test-assert-invalid-output
      (output empty-command)
      "process: executable path is empty")
    (test-assert-invalid-child
      (start empty-command)
      "process: executable path is empty")
    (test-assert-invalid-output
      (output empty-cwd-command)
      "process: cwd path is empty")
    (test-assert-invalid-output
      (output empty-env-command)
      "process: environment variable name is empty")
    (test-assert-invalid-output
      (output bad-env-command)
      "process: environment variable name contains '='")
    (test-assert-invalid-output
      (output nul-executable-command)
      "process: executable path contains NUL")
    (test-assert-invalid-output
      (output nul-argument-command)
      "process: argument contains NUL")
    (test-assert-invalid-output
      (output nul-cwd-command)
      "process: cwd path contains NUL")
    (test-assert-invalid-output
      (output nul-env-name-command)
      "process: environment variable name contains NUL")
    (test-assert-invalid-output
      (output nul-env-value-command)
      "process: environment variable value contains NUL")
    (test-assert-true (command-valid? nul-stdin-command))
    (test-assert-false (command-valid? empty-command))))

(test
  process-borrowed-api
  (test-api-check)
  (process-borrowed-test-ordered-builders-check)
  (test-validation-check))