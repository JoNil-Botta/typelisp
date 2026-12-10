;; Native zero-dependency codegen-cases runner entry point.
;; Invoked by scripts/verify-codegen-cases.sh (cached under target/codegen-cases-runner/<key>).
(import stdlib.args)
(import stdlib.byte_buf)
(import stdlib.byte_buf_core as bbc)
(import stdlib.env)
(import stdlib.fs)
(import stdlib.io)
(import stdlib.str_cat)
(import stdlib.string)
(import stdlib.thread)
(import stdlib.time)
(import stdlib.vector)
(import (vector.vector String) as svec)
(import (vector.vector i64) as ivec)
(import exec)
(import parser)
(import util)

(defstruct Fragment
  (file parser.ParsedFile)
  (work-dir String)
  (native-work-dir String))

(import (vector.vector Fragment core) as fragments)

(defstruct VariantJob
  (fragment-idx i64)
  (case-idx i64)
  (target String)
  (opt String)
  (mode String)
  (each String)
  (needs-barrier bool)
  (needs-repo-barrier bool))

(defenum MaybeWorker
  (Empty)
  (Live thread.ThreadString))

(define (cleanup-maybe-worker [slot : MaybeWorker]) : unit
  (match slot
    [(MaybeWorker.Empty) unit]
    [(MaybeWorker.Live handle)
      (match (thread.join-string handle)
        [(thread.ThreadStringJoinOk _) unit]
        [(thread.ThreadStringJoinErr _) unit])]))

(defstruct WorkerHandle
  (:cleanup cleanup-worker-handle)
  (slot MaybeWorker (:cleanup cleanup-maybe-worker)))

(import (vector.vector VariantJob core) as jobvec)
(import (vector.vector exec.VariantResult core) as resvec)
(import (vector.vector WorkerHandle) as thvec)

(defstruct FragmentWork
  (next i64)
  (end i64)
  (active i64)
  (exclusive bool))

(import (vector.vector FragmentWork core) as workvec)

;; Only the dispatcher mutates the work queues, under the wave spinlock.
(define wave-cfg : exec.RunnerConfig
  (exec.RunnerConfig
    ""
    ""
    ""
    "linux"
    "linux-x86_64"
    ""
    "lib"
    ".a"
    (svec.new)
    ""
    "auto"
    ""
    false
    ""
    ""
    ""
    "sh"))
(define wave-fragments : fragments.Vec
  (fragments.new))
(define wave-jobs : jobvec.Vec
  (jobvec.new))
(define wave-work : workvec.Vec
  (workvec.new))
(define wave-lock : i64
  0)
(define wave-unclaimed : i64
  0)

(define (prepare-wave-work! [start : i64] [end : i64] [nf : i64]) : unit
  (let
    [work : workvec.Vec (workvec.with-capacity nf)]
    [fi : i64 0]
    [i : i64 start]
    (while (< fi nf)
      (let
        [first : i64 i]
        (while (and (< i end) (= (array-ref wave-jobs.slots i).fragment-idx fi))
          (+= i 1))
        (workvec.push-ref! (&mut work) (FragmentWork first i 0 false)))
      (+= fi 1))
    (set! wave-work work)
    (set! wave-unclaimed (- end start))))

;; Return a job index, -1 if all jobs have been claimed, or -2 if a fragment
;; barrier needs an active job to finish before any more work can be claimed.
(define (claim-wave-job!) : i64
  (unsafe
    (exec.spinlock-acquire! (ptr-addr-of wave-lock)))
  (let
    [fi : i64 0]
    [nf : i64 (workvec.len (& wave-work))]
    [job : i64
      (if (= wave-unclaimed 0)
        -1
        -2)]
    (while (and (= job -2) (< fi nf))
      (let
        [next : i64 (array-ref wave-work.slots fi).next]
        (when
          (and
            (< next (array-ref wave-work.slots fi).end)
            (not (array-ref wave-work.slots fi).exclusive))
          (let
            [barrier : bool (array-ref wave-jobs.slots next).needs-barrier]
            [active : i64 (array-ref wave-work.slots fi).active]
            (when
              (or (not barrier) (= active 0))
              (set! job next)
              (set! (array-ref wave-work.slots fi).next (+ next 1))
              (set! (array-ref wave-work.slots fi).active (+ active 1))
              (set! (array-ref wave-work.slots fi).exclusive barrier)
              (-= wave-unclaimed 1)))))
      (+= fi 1))
    (unsafe
      (exec.spinlock-release! (ptr-addr-of wave-lock)))
    job))

(define (finish-wave-job! [index : i64]) : unit
  (let
    [fi : i64 (array-ref wave-jobs.slots index).fragment-idx]
    (unsafe
      (exec.spinlock-acquire! (ptr-addr-of wave-lock)))
    (set!
      (array-ref wave-work.slots fi).active
      (- (array-ref wave-work.slots fi).active 1))
    (set! (array-ref wave-work.slots fi).exclusive false)
    (unsafe
      (exec.spinlock-release! (ptr-addr-of wave-lock)))))

(define (env-or [name : (& name str)] [fallback : (& fallback str)]) : String
  (match (env.get name)
    [(env.EnvSomeString v) v]
    [(env.EnvNoString) (string.copy fallback)]))

(define (env-nonempty-or [name : (& name str)] [fallback : (& fallback str)]) : String
  (match (env.get name)
    [(env.EnvSomeString v)
      (if (> (string.string-length (& v)) 0)
        v
        (string.copy fallback))]
    [(env.EnvNoString) (string.copy fallback)]))

(define (default-workers) : i64
  (let
    [raw : String (env-or "TYPELISP_CODEGEN_CASES_WORKERS" "")]
    (if (= (string.string-length (& raw)) 0)
      4
      (let
        [p : util.ParsedI64 (util.parse-u64-strict (& raw))]
        (if (and p.ok (>= p.value 1))
          p.value
          4)))))

;; Encode/decode VariantResult into a length-prefixed string so workers return results
;; safely via `thread.spawn-string` with zero raw pointer sharing across threads.
(define (encode-variant-result!
  [out : (&mut out bbc.ByteBufBuilder)]
  [r : (& r exec.VariantResult)]) : unit
  (bbc.byte-buf-builder-append-string
    out
    (str_cat.str-cat
      (string.int->string r.index)
      "\t"
      (string.int->string r.failures)
      "\t"
      (string.int->string r.rows)
      "\t"
      (string.int->string r.skipped)
      "\t"
      (string.int->string r.simd-native)
      "\t"
      (string.int->string r.simd-emulated)
      "\t"
      (string.int->string r.simd-skipped)
      "\t"
      (string.int->string (string.string-length (& r.stdout-log)))
      "\t"
      (string.int->string (string.string-length (& r.stderr-log)))
      "\n"))
  (bbc.byte-buf-builder-append-string out (string.copy (& r.stdout-log)))
  (bbc.byte-buf-builder-append-string out (string.copy (& r.stderr-log))))

;; Decode worker payload strictly, marking each decoded job index in `completed`
;; (indexed relative to `start`). Returns false if any record is malformed,
;; out-of-range, duplicated, or truncated.
(define (decode-worker-results!
  [start : i64]
  [end : i64]
  [payload : (& payload str)]
  [results : (&mut results resvec.Vec)]
  [completed : (&mut completed ivec.Vec)]) : bool
  (let
    [n : i64 (string.string-length payload)]
    [pos : i64 0]
    [ok : bool true]
    (while (and ok (< pos n))
      (let
        [nl : i64 (util.index-of-byte-from payload pos 10)]
        (if (< nl 0)
          (set! ok false)
          (let
            [hdr : String (string.substring payload pos (- nl pos))]
            [cols : svec.Vec (util.split-by-sep (& hdr) "\t")]
            (if (!= (svec.len (& cols)) 9)
              (set! ok false)
              (let
                [p0 : util.ParsedI64
                  (util.parse-i64-strict (svec.get (& cols) 0 ""))]
                [p1 : util.ParsedI64
                  (util.parse-i64-strict (svec.get (& cols) 1 ""))]
                [p2 : util.ParsedI64
                  (util.parse-i64-strict (svec.get (& cols) 2 ""))]
                [p3 : util.ParsedI64
                  (util.parse-i64-strict (svec.get (& cols) 3 ""))]
                [p4 : util.ParsedI64
                  (util.parse-i64-strict (svec.get (& cols) 4 ""))]
                [p5 : util.ParsedI64
                  (util.parse-i64-strict (svec.get (& cols) 5 ""))]
                [p6 : util.ParsedI64
                  (util.parse-i64-strict (svec.get (& cols) 6 ""))]
                [p7 : util.ParsedI64
                  (util.parse-u64-strict (svec.get (& cols) 7 ""))]
                [p8 : util.ParsedI64
                  (util.parse-u64-strict (svec.get (& cols) 8 ""))]
                (if (not
                  (and p0.ok p1.ok p2.ok p3.ok p4.ok p5.ok p6.ok p7.ok p8.ok))
                  (set! ok false)
                  (let
                    [vidx : i64 p0.value]
                    [olen : i64 p7.value]
                    [elen : i64 p8.value]
                    [ostart : i64 (+ nl 1)]
                    [estart : i64 (+ ostart olen)]
                    [next-pos : i64 (+ estart elen)]
                    (if (or
                      (< vidx start)
                      (>= vidx end)
                      (> next-pos n)
                      (!= (ivec.get completed (- vidx start) 0) 0))
                      (set! ok false)
                      (let
                        [out-s : String (string.substring payload ostart olen)]
                        [err-s : String (string.substring payload estart elen)]
                        (resvec.set-ref!
                          results
                          vidx
                          (exec.VariantResult
                            vidx
                            p1.value
                            p2.value
                            p3.value
                            p4.value
                            p5.value
                            p6.value
                            out-s
                            err-s))
                        (ivec.set-ref! completed (- vidx start) 1)
                        (set! pos next-pos)))))))))))
    ok))

;; Fail closed for any job in [start, end) that did not complete cleanly, or if
;; any worker join or payload decode reported an error.
(define (finalize-wave-results!
  [start : i64]
  [end : i64]
  [join-err : bool]
  [decode-err : bool]
  [completed : (& completed ivec.Vec)]
  [results : (&mut results resvec.Vec)]) : unit
  (let
    [count : i64 (- end start)]
    [missing : i64 0]
    [j : i64 0]
    (while (< j count)
      (when
        (= (ivec.get completed j 0) 0)
        (+= missing 1)
        (let
          [vidx : i64 (+ start j)]
          [reason : String
            (cond
              [(and join-err decode-err)
                "worker join error and malformed worker payload"]
              [join-err "worker thread join failed"]
              [decode-err "truncated or malformed worker payload"]
              [else "worker exited without reporting job result"])]
          (resvec.set-ref!
            results
            vidx
            (exec.VariantResult
              vidx
              1
              0
              0
              0
              0
              0
              ""
              (str_cat.str-cat
                "FAIL: codegen-cases worker did not complete job "
                (string.int->string vidx)
                " ("
                reason
                ")\n")))))
      (+= j 1))
    (when
      (and (> count 0) (= missing 0) (or join-err decode-err))
      (let
        [reason : String
          (if join-err
            "worker thread join failed"
            "truncated or malformed worker payload")]
        (set!
          (array-ref results.slots start).failures
          (+ (array-ref results.slots start).failures 1))
        (set!
          (array-ref results.slots start).stderr-log
          (str_cat.str-cat
            (string.copy (& (array-ref results.slots start).stderr-log))
            "FAIL: codegen-cases wave error ("
            reason
            ")\n"))))))

;; Run one variant job inside a fresh scratch arena, cloning only its small encoded
;; VariantResult out to the caller's arena so 800+ variants never bloat RSS!
(define (run-fragment-job
  [fragment : (& fragment Fragment)]
  [job : (& job VariantJob)]
  [index : i64]) : String
  (let
    [cdef : parser.CaseDef
      (parser.parsed-cases-get (& fragment.file) job.case-idx)]
    [result : exec.VariantResult
      (exec.run-single-variant
        (& wave-cfg)
        (& fragment.file.file-path)
        (& fragment.work-dir)
        (& fragment.native-work-dir)
        (& cdef)
        (& job.target)
        (& job.opt)
        (& job.mode)
        (& job.each)
        index)]
    [buf : bbc.ByteBufBuilder (bbc.byte-buf-builder-new)]
    (encode-variant-result! (&mut buf) (& result))
    (bbc.byte-buf-builder-finish-string (& buf))))

(define (run-job-in-scratch [index : i64]) : String
  (with-scratch
    (run-fragment-job
      (&
        (array-ref
          wave-fragments.slots
          (array-ref wave-jobs.slots index).fragment-idx))
      (& (array-ref wave-jobs.slots index))
      index)))

(define (worker-loop) : String
  (let
    [out : bbc.ByteBufBuilder (bbc.byte-buf-builder-new)]
    [done : bool false]
    (while (not done)
      (let
        [jidx : i64 (claim-wave-job!)]
        (cond
          [(= jidx -1) (set! done true)]
          [(= jidx -2)
            (with-scratch
              (let
                [_ (time.sleep-ms 2)]
                unit))]
          [else
            (bbc.byte-buf-builder-append-string
              (&mut out)
              (run-job-in-scratch jidx))
            (finish-wave-job! jidx)])))
    (bbc.byte-buf-builder-finish-string (& out))))

;; Run jobs [start, end) using up to `workers` threads, returning results in order.
(define (run-wave!
  [start : i64]
  [end : i64]
  [workers : i64]
  [results : (&mut results resvec.Vec)]) : unit
  (let
    [count : i64 (- end start)]
    (when
      (> count 0)
      (let
        [completed : ivec.Vec (ivec.with-capacity count)]
        [ci : i64 0]
        [join-err : bool false]
        [decode-err : bool false]
        [w : i64
          (if (< count workers)
            count
            workers)]
        (while (< ci count)
          (ivec.push-ref! (&mut completed) 0)
          (+= ci 1))
        (if (<= w 1)
          (let
            [i : i64 start]
            (while (< i end)
              (let
                [enc : String (run-job-in-scratch i)]
                (when
                  (not
                    (decode-worker-results!
                      start
                      end
                      (& enc)
                      results
                      (&mut completed)))
                  (set! decode-err true)))
              (+= i 1)))
          (let
            [handles : thvec.Vec (thvec.with-capacity w)]
            [i : i64 0]
            (prepare-wave-work! start end (fragments.len (& wave-fragments)))
            (while (< i w)
              (match (thread.spawn-string
                (lambda () : String
                  ;; prepare-wave-work! publishes wave globals before spawning and all workers join before the next wave.
                  (unsafe
                    (worker-loop))))
                [(thread.ThreadStringSpawnOk h)
                  (thvec.push-ref!
                    (&mut handles)
                    (WorkerHandle (MaybeWorker.Live h)))]
                [(thread.ThreadStringSpawnErr _)
                  ;; If thread spawn fails, drain remaining jobs on caller thread after loop
                  unit])
              (+= i 1))
            ;; Also drain any remaining work if fewer threads spawned than requested
            (when
              (< (thvec.len (& handles)) w)
              (let
                [extra : String (worker-loop)]
                (when
                  (not
                    (decode-worker-results!
                      start
                      end
                      (& extra)
                      results
                      (&mut completed)))
                  (set! decode-err true))))
            (with
              ([iter (thvec.into-iterator handles) thvec.cleanup-into-iter])
              (let
                [done : bool false]
                (while (not done)
                  (match (thvec.into-next (&mut iter))
                    [(thvec.IntoNext.Done) (set! done true)]
                    [(thvec.IntoNext.Item item)
                      (let
                        [taken : MaybeWorker
                          (replace! item.slot (MaybeWorker.Empty))]
                        (cleanup-worker-handle item)
                        (match taken
                          [(MaybeWorker.Live handle)
                            (match (thread.join-string handle)
                              [(thread.ThreadStringJoinOk payload)
                                (when
                                  (not
                                    (decode-worker-results!
                                      start
                                      end
                                      (& payload)
                                      results
                                      (&mut completed)))
                                  (set! decode-err true))]
                              [(thread.ThreadStringJoinErr _)
                                (set! join-err true)])]
                          [(MaybeWorker.Empty) (set! join-err true)]))]))))))
        (finalize-wave-results!
          start
          end
          join-err
          decode-err
          (& completed)
          results)))))

(defstruct ValidateExpandedResult
  (ok bool)
  (error String)
  (output String))

;; Parse all expanded .cases files, enforcing isolated per-file defaults/files
;; and global unique case-ID (and fixture-source in --list-fixtures mode).
(define (validate-expanded-files
  [files : (& files svec.Vec)]
  [root : (& root str)]
  [do-list : bool]
  [do-fixtures : bool]) : ValidateExpandedResult
  (let
    [seen-ids : svec.Vec (svec.new)]
    [seen-sources : svec.Vec (svec.new)]
    [out : bbc.ByteBufBuilder (bbc.byte-buf-builder-new)]
    [n : i64 (svec.len files)]
    [fi : i64 0]
    [ok : bool true]
    [err : String ""]
    (while (and ok (< fi n))
      (let
        [cfile : String (svec.get files fi "")]
        [pf : parser.ParsedFile
          (parser.parse-cases-file (& cfile) root do-fixtures)]
        (if (not pf.ok)
          (begin
            (set! ok false)
            (set! err pf.error))
          (if do-fixtures
            (let
              [flines : svec.Vec (util.split-lines (& pf.fixtures-output))]
              [nf : i64 (svec.len (& flines))]
              [li : i64 0]
              (while (and ok (< li nf))
                (let
                  [fline : String (svec.get (& flines) li "")]
                  (when
                    (> (string.string-length (& fline)) 0)
                    (let
                      [cols : svec.Vec (util.split-by-sep (& fline) "\t")]
                      (when
                        (= (svec.len (& cols)) 2)
                        (let
                          [fid : String (svec.get (& cols) 0 "")]
                          [fsrc : String (svec.get (& cols) 1 "")]
                          (cond
                            [(util.svec-has? (& seen-ids) (& fid))
                              (set! ok false)
                              (set!
                                err
                                (str_cat.str-cat
                                  (string.copy (& cfile))
                                  ": duplicate case "
                                  fid))]
                            [(util.svec-has? (& seen-sources) (& fsrc))
                              (set! ok false)
                              (set!
                                err
                                (str_cat.str-cat
                                  (string.copy (& cfile))
                                  ": duplicate fixture source: "
                                  fsrc))]
                            [else
                              (svec.push-ref! (&mut seen-ids) fid)
                              (svec.push-ref! (&mut seen-sources) fsrc)]))))))
                (+= li 1))
              (when
                ok
                (bbc.byte-buf-builder-append-string
                  (&mut out)
                  (string.copy (& pf.fixtures-output)))))
            (let
              [nc : i64 (parser.parsed-cases-len (& pf))]
              [ci : i64 0]
              (while (and ok (< ci nc))
                (let
                  [cdef : parser.CaseDef (parser.parsed-cases-get (& pf) ci)]
                  (if (util.svec-has? (& seen-ids) (& cdef.id))
                    (begin
                      (set! ok false)
                      (set!
                        err
                        (str_cat.str-cat
                          (string.copy (& cfile))
                          ":"
                          (string.int->string cdef.line)
                          ": duplicate case "
                          cdef.id)))
                    (svec.push-ref! (&mut seen-ids) (string.copy (& cdef.id)))))
                (+= ci 1))
              (when
                (and ok do-list)
                (bbc.byte-buf-builder-append-string
                  (&mut out)
                  (parser.render-list (& pf))))))))
      (+= fi 1))
    (ValidateExpandedResult ok err (bbc.byte-buf-builder-finish-string (& out)))))

(defstruct WaveTotals
  (failures i64)
  (rows i64)
  (skipped i64)
  (simd-native i64)
  (simd-emulated i64)
  (simd-skipped i64))

(define (run-queued-fragments! [workers : i64]) : WaveTotals
  (let
    [count : i64 (jobvec.len (& wave-jobs))]
    [results : resvec.Vec (resvec.with-capacity count)]
    [index : i64 0]
    (while (< index count)
      (resvec.push-ref!
        (&mut results)
        (exec.VariantResult index 0 0 0 0 0 0 "" ""))
      (+= index 1))
    (set! index 0)
    (while (< index count)
      (let
        [end : i64 (+ index 1)]
        [barrier : bool (array-ref wave-jobs.slots index).needs-repo-barrier]
        (unless
          barrier
          (while (and
            (< end count)
            (not (array-ref wave-jobs.slots end).needs-repo-barrier))
            (+= end 1)))
        (run-wave!
          index
          end
          (if barrier
            1
            workers)
          (&mut results))
        (set! index end)))
    (let
      [totals : WaveTotals (WaveTotals 0 0 0 0 0 0)]
      [view : (& results (Slice exec.VariantResult)) (resvec.view (& results))]
      (set! index 0)
      (while (< index count)
        (let
          [result : (& results exec.VariantResult) (& (array-ref view index))]
          (when
            (> (string.string-length (& result.stderr-log)) 0)
            (io.print-error (& result.stderr-log)))
          (when
            (> (string.string-length (& result.stdout-log)) 0)
            (io.stdout-write (byte_buf.str-as-bytes (& result.stdout-log))))
          (+= totals.failures result.failures)
          (+= totals.rows result.rows)
          (+= totals.skipped result.skipped)
          (+= totals.simd-native result.simd-native)
          (+= totals.simd-emulated result.simd-emulated)
          (+= totals.simd-skipped result.simd-skipped))
        (+= index 1))
      (set! wave-jobs (jobvec.new))
      (set! wave-work (workvec.new))
      (set! wave-fragments (fragments.new))
      totals)))

;; ---------------------------------------------------------------- main
(define (usage-error) : i64
  (io.print-error
    "usage: scripts/verify-codegen-cases.sh [--list | --list-fixtures] [--only CASE-GLOB] FILE.cases...\n")
  2)

(define (main) : i64
  (let
    [specs : args.ArgsOptionSpecList
      (args.option-spec-cons
        (args.flag-option "list" "list" "")
        (args.option-spec-cons
          (args.flag-option "list-fixtures" "list-fixtures" "")
          (args.option-spec-cons
            (args.value-option "only" "only" "")
            (args.option-spec-empty))))]
    (match (args.parse-argv specs 1)
      [(args.ErrArgsParsed _) (usage-error)]
      [(args.OkArgsParsed parsed)
        (let
          [do-list : bool (args.option-present? (& parsed) "list")]
          [do-fixtures : bool (args.option-present? (& parsed) "list-fixtures")]
          [only-glob : String (args.option-value-or (& parsed) "only" "*")]
          [nfiles : i64 (svec.len (& parsed.positionals))]
          (when do-fixtures (set! do-list true))
          (if (= nfiles 0)
            (usage-error)
            (let
              [cwd-fallback : String
                (match (fs.try-current-dir)
                  [(io.OkIoString d) d]
                  [(io.ErrIoString _) "."])]
              [root : String
                (env-nonempty-or "TYPELISP_CODEGEN_CASES_ROOT" (& cwd-fallback))]
              [native-root : String
                (env-nonempty-or "TYPELISP_CODEGEN_CASES_NATIVE_ROOT" (& root))]
              [compiler : String (env-or "TYPELISP_CODEGEN_CASES_COMPILER" "")]
              [host : String
                (env-nonempty-or "TYPELISP_CODEGEN_CASES_HOST" (util.host-name))]
              [host-target : String
                (str_cat.str-cat (string.copy (& host)) "-x86_64")]
              [exe-ext : String
                (if (string.eq (& host) "windows")
                  ".exe"
                  "")]
              [lib-prefix : String
                (if (string.eq (& host) "windows")
                  ""
                  "lib")]
              [lib-suffix : String
                (if (string.eq (& host) "windows")
                  ".lib"
                  ".a")]
              [isas-raw : String
                (env-or "TYPELISP_CODEGEN_CASES_NATIVE_ISAS" "")]
              [native-isas : svec.Vec (util.split-words-blank (& isas-raw))]
              [sde-bin : String (env-or "TYPELISP_SDE_BIN" "")]
              [sde-policy : String
                (env-nonempty-or "TYPELISP_AVX512_EXECUTION" "auto")]
              [simd-filter : String (env-or "TYPELISP_SIMD_MODE_FILTER" "")]
              [timing-file : String (env-or "TYPELISP_CI_TIMING_FILE" "")]
              [timing-on : bool
                (and
                  (string.eq (env-or "TYPELISP_CI_TIMING" "0") "1")
                  (> (string.string-length (& timing-file)) 0))]
              [timing-gate : String
                (env-nonempty-or "TYPELISP_CI_TIMING_GATE" "ungated")]
              [timing-host : String
                (env-nonempty-or "TYPELISP_CI_TIMING_HOST" "unknown")]
              [sh-bin : String
                (env-nonempty-or "TYPELISP_CODEGEN_CASES_SH" "sh")]
              [work-root : String
                (env-nonempty-or
                  "CODEGEN_CASES_WORKDIR"
                  (str_cat.str-cat
                    (string.copy (& root))
                    "/target/codegen-cases"))]
              [work-suffix : String
                (if (string.eq (& only-glob) "*")
                  ""
                  (str_cat.str-cat
                    ".only-"
                    (util.sanitize-only-suffix (& only-glob))))]
              [workers : i64 (default-workers)]
              ;; Audited corpora with disjoint work directories may share
              ;; workers across fragments. Other corpora drain each fragment.
              [share-fragments : bool
                (string.eq
                  (env-or "TYPELISP_CODEGEN_CASES_SHARE_FRAGMENTS" "0")
                  "1")]
              [total-failures : i64 0]
              [total-rows : i64 0]
              [total-skipped : i64 0]
              [total-selected : i64 0]
              [total-mode-selected : i64 0]
              [total-simd-native : i64 0]
              [total-simd-emulated : i64 0]
              [total-simd-skipped : i64 0]
              [expanded-res : util.CaseInputsResult
                (util.expand-case-inputs (& parsed.positionals))]
              (if (not expanded-res.ok)
                (begin
                  (io.print-error (str_cat.str-cat expanded-res.error "\n"))
                  2)
                (let
                  [val-res : ValidateExpandedResult
                    (validate-expanded-files
                      (& expanded-res.files)
                      (& root)
                      do-list
                      do-fixtures)]
                  (if (not val-res.ok)
                    (begin
                      (io.print-error (str_cat.str-cat val-res.error "\n"))
                      2)
                    (if do-list
                      (begin
                        (io.stdout-write
                          (byte_buf.str-as-bytes (& val-res.output)))
                        0)
                      (let
                        [expanded-n : i64 (svec.len (& expanded-res.files))]
                        [fi : i64 0]
                        [fatal-exit : i64 0]
                        (set!
                          wave-cfg
                          (exec.RunnerConfig
                            (string.copy (& root))
                            (string.copy (& native-root))
                            compiler
                            host
                            host-target
                            exe-ext
                            lib-prefix
                            lib-suffix
                            native-isas
                            sde-bin
                            sde-policy
                            simd-filter
                            timing-on
                            timing-file
                            timing-gate
                            timing-host
                            sh-bin))
                        (while (and (= fatal-exit 0) (< fi expanded-n))
                          (let
                            [cfile : String
                              (svec.get (& expanded-res.files) fi "")]
                            [pf : parser.ParsedFile
                              (parser.parse-cases-file (& cfile) (& root) false)]
                            (if (not pf.ok)
                              (begin
                                (io.print-error (str_cat.str-cat pf.error "\n"))
                                (set! fatal-exit 2))
                              (let
                                [base-name : String
                                  (util.path-basename-strip-cases (& cfile))]
                                [work-dir : String
                                  (str_cat.str-cat
                                    (string.copy (& work-root))
                                    "/"
                                    base-name
                                    (string.copy (& work-suffix)))]
                                [native-work-dir : String
                                  (util.to-native-path
                                    (& work-dir)
                                    (& root)
                                    (& native-root))]
                                [pre-vars : util.VarTable (util.var-table-new)]
                                (util.rm-rf! (& work-dir))
                                (util.ensure-dir! (& work-dir))
                                (io.stdout-write
                                  (byte_buf.str-as-bytes
                                    (str_cat.str-cat
                                      "[codegen-cases] "
                                      (string.copy (& cfile))
                                      "\n")))
                                ;; Write pre-case file blocks once relative to {{work}}
                                (util.var-table-set!
                                  (&mut pre-vars)
                                  "root"
                                  (& root))
                                (util.var-table-set!
                                  (&mut pre-vars)
                                  "native-root"
                                  (& native-root))
                                (util.var-table-set!
                                  (&mut pre-vars)
                                  "work"
                                  (& work-dir))
                                (util.var-table-set!
                                  (&mut pre-vars)
                                  "native-work"
                                  (& native-work-dir))
                                (util.var-table-set!
                                  (&mut pre-vars)
                                  "host"
                                  (& wave-cfg.host))
                                (util.var-table-set!
                                  (&mut pre-vars)
                                  "host-target"
                                  (& wave-cfg.host-target))
                                (util.var-table-set!
                                  (&mut pre-vars)
                                  "exe"
                                  (& wave-cfg.exe-ext))
                                (util.var-table-set!
                                  (&mut pre-vars)
                                  "lib-prefix"
                                  (& wave-cfg.lib-prefix))
                                (util.var-table-set!
                                  (&mut pre-vars)
                                  "lib-suffix"
                                  (& wave-cfg.lib-suffix))
                                (util.var-table-set!
                                  (&mut pre-vars)
                                  "compiler"
                                  (& wave-cfg.compiler))
                                (let
                                  [npf : i64
                                    (parser.parsed-pre-files-len (& pf))]
                                  [pi : i64 0]
                                  (while (< pi npf)
                                    (let
                                      [fb : parser.FileBlock
                                        (parser.parsed-pre-files-get (& pf) pi)]
                                      (exec.write-file-block!
                                        (& pre-vars)
                                        (& work-dir)
                                        (& fb.path)
                                        (& fb.flags)
                                        (& fb.content)))
                                    (+= pi 1)))
                                ;; Build variant job list (applying --only, hosts, and SIMD_MODE_FILTER)
                                (let
                                  [first-job : i64 (jobvec.len (& wave-jobs))]
                                  [fragment-index : i64
                                    (fragments.len (& wave-fragments))]
                                  [nc : i64 (parser.parsed-cases-len (& pf))]
                                  [ci : i64 0]
                                  (while (< ci nc)
                                    (let
                                      [cdef : parser.CaseDef
                                        (parser.parsed-cases-get (& pf) ci)]
                                      (when
                                        (util.glob-match?
                                          (& only-glob)
                                          (& cdef.id))
                                        (+= total-selected 1)
                                        (if (not
                                          (or
                                            (exec.word-in-list?
                                              "all"
                                              (& cdef.hosts))
                                            (exec.word-in-list?
                                              (& wave-cfg.host)
                                              (& cdef.hosts))))
                                          (io.stdout-write
                                            (byte_buf.str-as-bytes
                                              (str_cat.str-cat
                                                "[codegen-cases] skip "
                                                (string.copy (& cdef.id))
                                                " (hosts: "
                                                (string.copy (& cdef.hosts))
                                                ")\n")))
                                          (let
                                            [repo-barrier : bool
                                              (parser.case-needs-repo-barrier?
                                                (& cdef))]
                                            [ts : svec.Vec
                                              (util.split-words-blank
                                                (& cdef.target))]
                                            [os : svec.Vec
                                              (util.split-words-blank
                                                (& cdef.opt))]
                                            [ms : svec.Vec
                                              (util.split-words-blank
                                                (& cdef.mode))]
                                            [es : svec.Vec
                                              (util.split-words-blank
                                                (& cdef.each))]
                                            [nt : i64 (svec.len (& ts))]
                                            [no : i64 (svec.len (& os))]
                                            [nm : i64 (svec.len (& ms))]
                                            [ne : i64 (svec.len (& es))]
                                            [ti : i64 0]
                                            (while (< ti nt)
                                              (let
                                                [t : String
                                                  (svec.get (& ts) ti "")]
                                                [oi : i64 0]
                                                (while (< oi no)
                                                  (let
                                                    [o : String
                                                      (svec.get (& os) oi "")]
                                                    [mi : i64 0]
                                                    (while (< mi nm)
                                                      (let
                                                        [m : String
                                                          (svec.get
                                                            (& ms)
                                                            mi
                                                            "")]
                                                        [ei : i64 0]
                                                        (while (< ei ne)
                                                          (let
                                                            [e : String
                                                              (svec.get
                                                                (& es)
                                                                ei
                                                                "")]
                                                            (if (not
                                                              (exec.simd-mode-selected?
                                                                (& wave-cfg)
                                                                (& m)))
                                                              (when
                                                                (string.eq
                                                                  (& m)
                                                                  "-")
                                                                (+=
                                                                  total-failures
                                                                  1)
                                                                (io.print-error
                                                                  (str_cat.str-cat
                                                                    "FAIL "
                                                                    (string.copy
                                                                      (& cfile))
                                                                    ":"
                                                                    (string.int->string
                                                                      cdef.line)
                                                                    " "
                                                                    (string.copy
                                                                      (&
                                                                        cdef.id))
                                                                    " ["
                                                                    (exec.variant-name-of
                                                                      (& t)
                                                                      (& o)
                                                                      (& m)
                                                                      (& e))
                                                                    "]: cannot determine the backend mode under TYPELISP_SIMD_MODE_FILTER="
                                                                    (string.copy
                                                                      (&
                                                                        wave-cfg.simd-mode-filter))
                                                                    "\n")))
                                                              (begin
                                                                (+=
                                                                  total-mode-selected
                                                                  1)
                                                                (jobvec.push-ref!
                                                                  (&mut
                                                                    wave-jobs)
                                                                  (VariantJob
                                                                    fragment-index
                                                                    ci
                                                                    (string.copy
                                                                      (& t))
                                                                    (string.copy
                                                                      (& o))
                                                                    (string.copy
                                                                      (& m))
                                                                    e
                                                                    cdef.needs-barrier
                                                                    repo-barrier)))))
                                                          (+= ei 1)))
                                                      (+= mi 1)))
                                                  (+= oi 1)))
                                              (+= ti 1))))))
                                    (+= ci 1))
                                  (when
                                    (> (jobvec.len (& wave-jobs)) first-job)
                                    (exec.prepare-fixture!
                                      (& wave-cfg)
                                      (& work-dir)
                                      (& pf.prepare-script)))
                                  (fragments.push-ref!
                                    (&mut wave-fragments)
                                    (Fragment pf work-dir native-work-dir))
                                  (when
                                    (or
                                      (not share-fragments)
                                      (= (+ fi 1) expanded-n))
                                    (let
                                      [totals : WaveTotals
                                        (run-queued-fragments! workers)]
                                      (+= total-failures totals.failures)
                                      (+= total-rows totals.rows)
                                      (+= total-skipped totals.skipped)
                                      (+= total-simd-native totals.simd-native)
                                      (+=
                                        total-simd-emulated
                                        totals.simd-emulated)
                                      (+=
                                        total-simd-skipped
                                        totals.simd-skipped))))))
                            (+= fi 1)))
                        (cond
                          [(!= fatal-exit 0) fatal-exit]
                          [(= total-selected 0)
                            (io.print-error
                              (str_cat.str-cat
                                "[codegen-cases] no case matches --only "
                                only-glob
                                "\n"))
                            1]
                          [(and
                            (>
                              (string.string-length
                                (& wave-cfg.simd-mode-filter))
                              0)
                            (= total-mode-selected 0))
                            (io.print-error
                              (str_cat.str-cat
                                "[codegen-cases] TYPELISP_SIMD_MODE_FILTER="
                                (string.copy (& wave-cfg.simd-mode-filter))
                                " selected no case variant\n"))
                            1]
                          [(> total-failures 0)
                            (io.print-error
                              (str_cat.str-cat
                                "[codegen-cases] FAILED: "
                                (string.int->string total-failures)
                                " failure(s); "
                                (string.int->string total-rows)
                                " expectation(s) checked, "
                                (string.int->string total-skipped)
                                " skipped\n"))
                            1]
                          [else
                            (io.stdout-write
                              (byte_buf.str-as-bytes
                                (str_cat.str-cat
                                  "[simd-execution] codegen-cases avx512 executed="
                                  (string.int->string
                                    (+ total-simd-native total-simd-emulated))
                                  " native="
                                  (string.int->string total-simd-native)
                                  " emulated="
                                  (string.int->string total-simd-emulated)
                                  " skipped="
                                  (string.int->string total-simd-skipped)
                                  "\n")))
                            (io.stdout-write
                              (byte_buf.str-as-bytes
                                (str_cat.str-cat
                                  "[codegen-cases] passed: "
                                  (string.int->string total-rows)
                                  " expectation(s) checked, "
                                  (string.int->string total-skipped)
                                  " skipped\n")))
                            0])))))))))])))