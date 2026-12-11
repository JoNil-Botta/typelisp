(import stdlib.fs)
(import stdlib.io)
(cfg windows (import stdlib.iterator))
(import stdlib.string)
(import stdlib.vector)
(import (vector.vector String) as words)
(import process as proc)

(defstruct Cell
  (mode String)
  (opt String)
  (dir String))

(defstruct Row
  (source String)
  (stem String)
  (diagnostic String)
  (route String)
  (cell i64)
  (coff-archive i64))

(import (vector.vector Cell core) as cells)
(import (vector.vector Row core) as rows)

(defstruct Config
  (compiler String)
  (sysroot String)
  (tools proc.Toolchain)
  (sde String)
  (workers i64)
  (batch-seconds i64)
  (step-seconds i64))

(define config : Config
  (Config "" "" (proc.Toolchain "" "" "" "" "") "" 1 120 30))
(define matrix : cells.Vec
  (cells.new))
(define cases : rows.Vec
  (rows.new))

(define (compile-args [cell : (& cell Cell)] [input : String] [batch : bool]) : words.Vec
  (let
    [args : words.Vec (words.new)]
    (words.push-ref! (&mut args) "compile")
    (when batch (words.push-ref! (&mut args) "--batch"))
    (words.push-ref! (&mut args) input)
    (words.push-ref! (&mut args) "--target")
    (words.push-ref! (&mut args) (cfg windows "windows-x86_64" "linux-x86_64"))
    (words.push-ref! (&mut args) "--sysroot")
    (words.push-ref! (&mut args) (string.copy (& config.sysroot)))
    (words.push-ref! (&mut args) "--backend-mode")
    (words.push-ref! (&mut args) (string.copy (& cell.mode)))
    (words.push-ref! (&mut args) "--opt-level")
    (words.push-ref! (&mut args) (string.copy (& cell.opt)))
    args))

(define (record!
  [stem : (& stem str)]
  [suffix : (& suffix str)]
  [value : (& value str)]) : bool
  (proc.write-text! (string.append stem suffix) (string.append value "\n")))

(define (compile-cell [cell : (& cell Cell)]) : bool
  (let
    [list : String (fs.path-join (& cell.dir) "batch.list")]
    [stem : String (fs.path-join (& cell.dir) "batch")]
    (unless (> (fs.file-size (& list)) 0) (return (proc.file-empty? (& list))))
    (let
      [args : words.Vec (compile-args cell list true)]
      [_coff-options : unit
        (cfg
          windows
          (begin
            (words.push-ref! (&mut args) "--windows-coff-plan")
            (words.push-ref! (&mut args) (string.append (& stem) ".plan")))
          unit)]
      [status : i64
        (proc.run (& config.compiler) (& args) (& stem) config.batch-seconds)]
      [ok : bool
        (and (= status 0) (proc.file-empty? (string.append (& stem) ".err")))]
      (unless
        ok
        (io.eprintln
          "[spmd-simd] FAIL {} O{} batch compile ({})"
          (& cell.mode)
          (& cell.opt)
          (proc.status-text status))
        (proc.dump-streams (& stem)))
      (and (record! (& stem) ".status" (proc.status-text status)) ok))))

(define (batch [index : i64]) : bool
  (with-scratch (compile-cell (& (array-ref matrix.slots index)))))

(define (compile-one [row : (& row Row)] [cell : (& cell Cell)]) : i64
  (let
    [args : words.Vec (compile-args cell (string.copy (& row.source)) false)]
    [stem : String (string.append (& row.stem) ".compile")]
    (words.push-ref! (&mut args) "-o")
    (words.push-ref! (&mut args) (string.append (& row.stem) ".s"))
    (let
      [status : i64
        (proc.run (& config.compiler) (& args) (& stem) config.step-seconds)]
      (if (record! (& stem) ".status" (proc.status-text status))
        status
        proc.launch-failed))))

(define (runnable? [row : (& row Row)]) : bool
  (or (string.eq (& row.route) "native") (string.eq (& row.route) "sde")))

(define (verify-row [row : (& row Row)] [cell : (& cell Cell)]) : String
  (let
    [compile : String (string.append (& row.stem) ".compile")]
    [asm : String (string.append (& row.stem) ".s")]
    [complete : bool true]
    (when
      (> (string.string-length (& row.diagnostic)) 0)
      (if (and
        (= (compile-one row cell) 1)
        (string.contains
          (proc.read-text (string.append (& compile) ".err"))
          (& row.diagnostic)))
        (return "diagnostic")
        (begin
          (io.eprintln
            "[spmd-simd] expected exit 1 and diagnostic {}"
            (& row.diagnostic))
          (proc.dump-streams (& compile))
          (return "failed"))))
    (when
      (and (< row.coff-archive 0) (<= (fs.file-size (& asm)) 0))
      (let
        [batch-stem : String (fs.path-join (& cell.dir) "batch")]
        [status : String
          (string.trim
            (proc.read-text (string.append (& batch-stem) ".status")))]
        (when
          (or
            (string.eq (& status) "timeout")
            (string.eq (& status) "launch-failed"))
          (return "failed"))
        (when
          (and
            (string.eq (& status) "0")
            (proc.file-empty? (string.append (& batch-stem) ".err")))
          (io.eprintln
            "[spmd-simd] {} omitted assembly after successful batch"
            (& row.source))
          (set! complete false))
        (unless
          (and
            (= (compile-one row cell) 0)
            (> (fs.file-size (& asm)) 0)
            (proc.file-empty? (string.append (& compile) ".err")))
          (proc.dump-streams (& compile))
          (return "failed"))))
    (unless
      (runnable? row)
      (return
        (if complete
          "compile-only"
          "failed")))
    (unless
      (if (< row.coff-archive 0)
        (proc.assemble-link
          (& row.stem)
          (& config.tools)
          true
          config.step-seconds)
        (proc.link-object
          (& row.stem)
          (& config.tools)
          "_tl_start"
          (= row.coff-archive 1)
          true
          config.step-seconds))
      (return "failed"))
    (let
      [exe : String (proc.program-path (& row.stem))]
      [args : words.Vec (words.new)]
      [status : i64
        (if (string.eq (& row.route) "sde")
          (begin
            (words.push-ref! (&mut args) "-spr")
            (words.push-ref! (&mut args) "--")
            (words.push-ref! (&mut args) (string.copy (& exe)))
            (proc.run (& config.sde) (& args) (& row.stem) config.step-seconds))
          (proc.run (& exe) (& args) (& row.stem) config.step-seconds))]
      (unless
        (and
          (>= status 0)
          (proc.file-empty? (string.append (& row.stem) ".err")))
        (io.eprintln "[spmd-simd] run failed ({})" (proc.status-text status))
        (proc.dump-streams (& row.stem))
        (return "failed"))
      (if (and
        (record! (& row.stem) ".exit" (proc.status-text status))
        (record! (& row.stem) ".execution" (& row.route))
        complete)
        "run"
        "failed"))))

(define (execute-row [row : (& row Row)] [cell : (& cell Cell)]) : bool
  (let
    [result : String (verify-row row cell)]
    [recorded : bool (record! (& row.stem) ".result" (& result))]
    (when
      (string.eq (& result) "failed")
      (io.eprintln
        "[spmd-simd] FAIL {} {} O{}"
        (& row.source)
        (& cell.mode)
        (& cell.opt)))
    (and recorded (not (string.eq (& result) "failed")))))

(define (execute [index : i64]) : bool
  (with-scratch
    (execute-row
      (& (array-ref cases.slots index))
      (& (array-ref matrix.slots (array-ref cases.slots index).cell)))))

(define (load-matrix [path : (& path str)]) : bool
  (let
    [lines : words.Vec (proc.read-lines path)]
    [index : i64 0]
    (while (< index (words.len (& lines)))
      (let
        [fields : words.Vec
          (proc.split (words.get (& lines) index "") (cast '|' : u8))]
        (unless (= (words.len (& fields)) 3) (return false))
        (cells.push-ref!
          (&mut matrix)
          (Cell
            (words.get (& fields) 0 "")
            (words.get (& fields) 1 "")
            (words.get (& fields) 2 ""))))
      (set! index (+ index 1)))
    (> index 0)))

(define (load-cases [path : (& path str)]) : bool
  (let
    [lines : words.Vec (proc.read-lines path)]
    [index : i64 0]
    [max-cell : i64 (- (cells.len (& matrix)) 1)]
    (while (< index (words.len (& lines)))
      (let
        [fields : words.Vec
          (proc.split (words.get (& lines) index "") (cast '|' : u8))]
        [cell : i64 (proc.number (words.get (& fields) 4 "") max-cell)]
        [route : String (words.get (& fields) 3 "")]
        (unless
          (and
            (= (words.len (& fields)) 5)
            (>= cell 0)
            (or
              (string.eq (& route) "native")
              (string.eq (& route) "sde")
              (string.eq (& route) "unavailable")
              (string.eq (& route) "compile-only")))
          (return false))
        (rows.push-ref!
          (&mut cases)
          (Row
            (words.get (& fields) 0 "")
            (words.get (& fields) 1 "")
            (words.get (& fields) 2 "")
            route
            cell
            -1)))
      (set! index (+ index 1)))
    (> index 0)))

;; The gate validator has already checked each plan against its batch list.
;; Consume the normalized rows in the same order as the positive matrix rows.
(cfg
  windows
  (define (load-coff-artifacts! [path : (& str)]) : bool
    (let
      [lines : words.Vec (proc.read-lines path)]
      [line : i64 0]
      [direct-runs : i64 0]
      (for [index (iterator.range 0 (rows.len (& cases)))]
        (when
          (=
            (string.string-length (& (array-ref cases.slots index).diagnostic))
            0)
          (unless (< line (words.len (& lines))) (return false))
          (let
            [fields : words.Vec
              (proc.split (words.get (& lines) line "") (cast '|' : u8))]
            [source : String (words.get (& fields) 0 "")]
            [kind : String (words.get (& fields) 1 "")]
            [selected : String (words.get (& fields) 2 "")]
            [archive : bool
              (string.eq (words.get (& fields) 7 "") "stdlib-archive")]
            [direct : bool (string.eq (& kind) "coff-object")]
            [stem : String (string.copy (& (array-ref cases.slots index).stem))]
            [artifact : String
              (string.append
                (& stem)
                (if direct
                  ".obj"
                  ".s"))]
            (unless
              (and
                (string.eq (& source) (& (array-ref cases.slots index).source))
                (string.eq (& selected) (& artifact))
                (> (fs.file-size (& artifact)) 0))
              (return false))
            (when
              direct
              (set!
                (array-ref cases.slots index).coff-archive
                (if archive
                  1
                  0))
              (when
                (runnable? (& (array-ref cases.slots index)))
                (+= direct-runs 1))))
          (+= line 1)))
      (io.println
        "[spmd-simd] Windows direct COFF runnable rows={} (assembler launches avoided)"
        direct-runs)
      (= line (words.len (& lines))))))

(cfg
  windows
  (define (verify-coff-plans
    [plan-list : (& str)]
    [awk : (& str)]
    [validator : (& str)]) : bool
    (let
      [args : words.Vec (words.new)]
      [stem : String (string.append plan-list ".validated")]
      (words.push-ref! (&mut args) "-f")
      (words.push-ref! (&mut args) (string.copy validator))
      (words.push-ref! (&mut args) "-v")
      (words.push-ref! (&mut args) "multi=1")
      (words.push-ref! (&mut args) (string.copy plan-list))
      (let
        [status : i64 (proc.run awk (& args) (& stem) config.batch-seconds)]
        (if (and
          (= status 0)
          (proc.file-empty? (string.append (& stem) ".err"))
          (load-coff-artifacts! (string.append (& stem) ".out")))
          true
          (begin
            (io.eprintln
              "[spmd-simd] invalid Windows COFF batch plans ({})"
              (proc.status-text status))
            (proc.dump-streams (& stem))
            false))))))

(define (verify
  [cell-list : (& cell-list str)]
  [row-list : (& row-list str)]
  [options : Config]
  [_plan-list : (& str)]
  [_awk : (& str)]
  [_validator : (& str)]) : i64
  (unless
    (and
      (> options.workers 0)
      (> options.batch-seconds 0)
      (> options.step-seconds 0)
      (load-matrix cell-list)
      (load-cases row-list))
    (io.print-error "spmd-simd: invalid native matrix plan\n")
    (return 2))
  (set! config options)
  (let
    [batch-ok : bool
      (proc.run-queue (cells.len (& matrix)) config.workers batch)]
    [plans-ok : bool
      (cfg
        windows
        (and batch-ok (verify-coff-plans _plan-list _awk _validator))
        true)]
    [rows-ok : bool
      (proc.run-queue (rows.len (& cases)) config.workers execute)]
    (if (and batch-ok plans-ok rows-ok)
      0
      1)))