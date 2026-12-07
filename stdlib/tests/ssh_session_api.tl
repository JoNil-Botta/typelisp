(import stdlib.ssh_session as ssh)
(import stdlib.byte_buf as buf)
(import stdlib.io)
(import stdlib.string)
(import stdlib.test)

(define (limits) : ssh.Limits
  (ssh.Limits 8 4 10 10 10 2 17 12 12 4 4 2048 512 128 10 3 1000))

(define (session [l : ssh.Limits] [env : ssh.Environment]) : ssh.Session
  (match (ssh.configure 17 l env "cmd" 0)
    [(ssh.Ready s) s]
    [_ (io.panic "configuration rejected")]))

(define (channel [msg : ssh.ChannelEvent]) : ssh.Event
  (ssh.Channel 17 msg))

(define (same-data? [a : (& buf.ByteBuf)] [b : (& buf.ByteBuf)]) : bool
  (let
    [n (buf.len a)]
    [i : i64 0]
    (when (!= n (buf.len b)) (return false))
    (while (< i n)
      (when (!= (buf.ref a i) (buf.ref b i)) (return false))
      (set! i (+ i 1)))
    true))

;; Compare each semantic action, including recipient, payload and order.
(define (same-action? [actual : ssh.Action] [want : ssh.Action]) : bool
  (match want
    [(ssh.Idle)
      (match actual
        [(ssh.Idle) true]
        [_ false])]
    [(ssh.SendOpen id w p)
      (match actual
        [(ssh.SendOpen i a b) (and (= i id) (= a w) (= b p))]
        [_ false])]
    [(ssh.SendEnv id name value)
      (match actual
        [(ssh.SendEnv i n v)
          (and (= i id) (string.eq (& name) (& n)) (string.eq (& value) (& v)))]
        [_ false])]
    [(ssh.SendExec id cmd)
      (match actual
        [(ssh.SendExec i x) (and (= id i) (string.eq (& cmd) (& x)))]
        [_ false])]
    [(ssh.SendData id data)
      (match actual
        [(ssh.SendData i d) (and (= id i) (same-data? (& data) (& d)))]
        [_ false])]
    [(ssh.SendAdjust id n)
      (match actual
        [(ssh.SendAdjust i a) (and (= id i) (= n a))]
        [_ false])]
    [(ssh.SendEof id)
      (match actual
        [(ssh.SendEof i) (= id i)]
        [_ false])]
    [(ssh.SendClose id)
      (match actual
        [(ssh.SendClose i) (= id i)]
        [_ false])]
    [(ssh.ChannelFailure id)
      (match actual
        [(ssh.ChannelFailure i) (= id i)]
        [_ false])]
    [(ssh.GlobalFailure)
      (match actual
        [(ssh.GlobalFailure) true]
        [_ false])]
    [(ssh.DenyOpen id reason)
      (match actual
        [(ssh.DenyOpen i r) (and (= id i) (= reason r))]
        [_ false])]))

(define (actions [got : ssh.Actions] [first : ssh.Action] [second : ssh.Action]) : unit
  (test.assert-true (same-action? got.first first) "first action")
  (test.assert-true (same-action? got.second second) "second action"))

(define (advance [s : ssh.Session] [e : ssh.Event] [action : ssh.Action]) : ssh.Session
  (match (ssh.drive s e)
    [(ssh.Continue next sends)
      (actions sends action (ssh.Idle))
      next]
    [_ (io.panic "unexpected terminal transition")]))

(define (finish [s : ssh.Session] [e : ssh.Event] [action : ssh.Action]) : ssh.Result
  (match (ssh.drive s e)
    [(ssh.Terminal result sends)
      (actions sends action (ssh.Idle))
      result]
    [_ (io.panic "missing terminal result")]))

(define (opening [l : ssh.Limits] [env : ssh.Environment]) : ssh.Session
  (advance (session l env) (ssh.Start) (ssh.SendOpen 17 l.window l.max-packet)))

(define (pending [l : ssh.Limits] [w : u32] [p : u32]) : ssh.Session
  (advance
    (opening l (ssh.NoEnv))
    (channel (ssh.Confirmed 3 w p 0))
    (ssh.SendExec 3 "cmd")))

(define (accepted [l : ssh.Limits] [w : u32] [p : u32]) : ssh.Session
  (advance (pending l w p) (channel (ssh.RequestReply true)) (ssh.Idle)))

(define (output [stream : ssh.Stream] [bytes : String]) : ssh.Event
  (channel (ssh.Output stream (buf.from-string bytes))))

(define (assert-run
  [got : ssh.Read]
  [data : (& buf.ByteBuf)]
  [first : i64]
  [want : String]) : unit
  (let
    [expected (buf.from-string want)]
    [i : i64 0]
    (test.assert-i64-eq got.sequence first "receive order")
    (test.assert-i64-eq got.count (buf.len (& expected)) "run length")
    (while (< i got.count)
      (test.assert-true
        (= (buf.ref data i) (buf.ref (& expected) i))
        "retained byte")
      (set! i (+ i 1)))))

(define (transcript) : unit
  (let
    [dest (buf.from-string "....")]
    [s (opening (limits) (ssh.SetEnv "key" "value"))]
    (set!
      s
      (advance
        s
        (channel (ssh.Confirmed 3 0 1 0))
        (ssh.SendEnv 3 "key" "value")))
    (set! s (advance s (output (ssh.Stderr) "ab") (ssh.Idle)))
    (test.assert-i64-eq
      (ssh.peek! (& s) (ssh.Stderr) (buf.as-mut-bytes (&mut dest))).count
      0
      "env quarantine")
    (set! s (advance s (ssh.GlobalRequest true 4) (ssh.GlobalFailure)))
    (set! s (advance s (ssh.PeerOpen 7 3) (ssh.DenyOpen 7 1)))
    (set!
      s
      (advance s (channel (ssh.UnknownRequest true 8)) (ssh.ChannelFailure 3)))
    (set!
      s
      (advance s (channel (ssh.RequestReply true)) (ssh.SendExec 3 "cmd")))
    (set! s (advance s (output (ssh.Stdout) "CD") (ssh.Idle)))
    (set! s (advance s (channel (ssh.ExitStatus false 4294967295)) (ssh.Idle)))
    (set! s (advance s (output (ssh.Stderr) "efgh") (ssh.Idle)))
    (test.assert-i64-eq (ssh.flow (& s)).local-window 0 "one shared window")
    (set! s (advance s (channel (ssh.RequestReply true)) (ssh.Idle)))
    (let
      [read (ssh.peek! (& s) (ssh.Stderr) (buf.as-mut-bytes (&mut dest)))]
      (assert-run read (& dest) 0 "ab"))
    (set! s (advance s (ssh.Consumed (ssh.Stderr) 0 2) (ssh.SendAdjust 3 2)))
    (set! s (advance s (ssh.Consumed (ssh.Stdout) 2 1) (ssh.Idle)))
    (set! s (advance s (ssh.Observe 1) (ssh.SendAdjust 3 1)))
    (set! s (advance s (ssh.Stdin (buf.from-string "xyz")) (ssh.Idle)))
    (set! s (advance s (channel (ssh.PeerEof)) (ssh.Idle)))
    (set!
      s
      (advance
        s
        (channel (ssh.Adjustment 2))
        (ssh.SendData 3 (buf.from-string "x"))))
    (set! s (advance s (ssh.EndInput) (ssh.SendData 3 (buf.from-string "y"))))
    (set!
      s
      (advance
        s
        (channel (ssh.Adjustment 1))
        (ssh.SendData 3 (buf.from-string "z"))))
    (set! s (advance s (ssh.Poll) (ssh.SendEof 3)))
    (let
      [r (finish s (channel (ssh.PeerClose)) (ssh.SendClose 3))]
      (test.assert-true
        (match r.reason
          [(ssh.Complete) true]
          [_ false])
        "normal completion")
      (test.assert-true
        (match r.exit
          [(ssh.Status code) (= code 4294967295)]
          [_ false])
        "unsigned status")
      (test.assert-true
        (and
          r.flags.local-eof
          r.flags.peer-eof
          r.flags.local-close
          r.flags.peer-close)
        "full closure")
      (let
        [read
          (ssh.take-prefix!
            (&mut r)
            (ssh.Stdout)
            (buf.as-mut-bytes (&mut dest)))]
        (assert-run read (& dest) 3 "D"))
      (let
        [read
          (ssh.take-prefix!
            (&mut r)
            (ssh.Stderr)
            (buf.as-mut-bytes (&mut dest)))]
        (assert-run read (& dest) 4 "efgh")))))

(define (make-phase [p : i64]) : ssh.Session
  (match p
    [0 (session (limits) (ssh.NoEnv))]
    [1 (opening (limits) (ssh.NoEnv))]
    [2
      (advance
        (opening (limits) (ssh.SetEnv "k" "v"))
        (channel (ssh.Confirmed 3 2 2 0))
        (ssh.SendEnv 3 "k" "v"))]
    [3 (pending (limits) 2 2)]
    [4 (accepted (limits) 2 2)]
    [_ (advance (accepted (limits) 2 2) (ssh.Close) (ssh.SendClose 3))]))

;; The six columns represent configured, opening, env, exec, running, closing.
;; An empty consume is invalid in every column; nonempty acks are tested separately.
(defstruct Row
  (legal String)
  (event ssh.Event))

(define (row [index : i64]) : Row
  (match index
    [0 (Row "100000" (ssh.Start))]
    [1 (Row "010000" (channel (ssh.Confirmed 3 2 1 0)))]
    [2 (Row "010000" (channel (ssh.OpenFailure 1 "reason" "lang")))]
    [3 (Row "001111" (channel (ssh.Adjustment 1)))]
    [4 (Row "001111" (output (ssh.Stdout) "x"))]
    [5 (Row "001111" (output (ssh.Stderr) "x"))]
    [6 (Row "001111" (channel (ssh.PeerEof)))]
    [7 (Row "001111" (channel (ssh.PeerClose)))]
    [8 (Row "001100" (channel (ssh.RequestReply true)))]
    [9 (Row "001100" (channel (ssh.RequestReply false)))]
    [10 (Row "000111" (channel (ssh.ExitStatus false 1)))]
    [11 (Row "000111" (channel (ssh.ExitSignal false "TERM" false "" "")))]
    [12 (Row "001111" (channel (ssh.UnknownRequest false 0)))]
    [13 (Row "111111" (ssh.GlobalRequest false 0))]
    [14 (Row "000000" (ssh.GlobalReply))]
    [15 (Row "111111" (ssh.PeerOpen 23 0))]
    [16 (Row "111111" (ssh.Disconnect))]
    [17 (Row "111111" (ssh.Cancel))]
    [18 (Row "111111" (ssh.Observe 1))]
    [19 (Row "000010" (ssh.Stdin (buf.from-string "x")))]
    [20 (Row "000010" (ssh.EndInput))]
    [21 (Row "111111" (ssh.Poll))]
    [22 (Row "000010" (ssh.Close))]
    [_ (Row "000000" (ssh.Consumed (ssh.Stdout) 0 0))]))

(define (phase-matrix) : unit
  (let
    [p : i64 0]
    (while (< p 6)
      (let
        [i : i64 0]
        (while (< i 24)
          (let
            [r (row i)]
            [legal (= (cast (string.char-at (& r.legal) p) : i64) 49)]
            [actual
              (match (ssh.drive (make-phase p) r.event)
                [(ssh.Continue _ _) true]
                [(ssh.Terminal result _)
                  (match result.reason
                    [(ssh.Complete) true]
                    [(ssh.MissingReply _) true]
                    [(ssh.Cancelled) true]
                    [(ssh.Disconnected) true]
                    [(ssh.OpenRefused _ _ _) true]
                    [_ false])])]
            (test.assert-bool-eq actual legal "state/event legality"))
          (set! i (+ i 1))))
      (set! p (+ p 1)))))

(define (protocol-error [s : ssh.Session] [e : ssh.Event]) : unit
  (let
    [r (finish s e (ssh.Idle))]
    (test.assert-true
      (match r.reason
        [(ssh.ProtocolError) true]
        [_ false])
      "protocol violation")))

(define (resource-error [s : ssh.Session] [e : ssh.Event]) : unit
  (let
    [r (finish s e (ssh.Idle))]
    (test.assert-true
      (match r.reason
        [(ssh.ResourceLimit) true]
        [_ false])
      "resource limit")))

(define (invalid-config [l : ssh.Limits]) : unit
  (test.assert-true
    (match (ssh.configure 17 l (ssh.NoEnv) "" 0)
      [(ssh.InvalidConfiguration) true]
      [_ false])
    "invalid limits"))

(define (boundaries) : unit
  (let
    [l (limits)]
    (set! l.stderr-cap 9)
    (invalid-config l))
  (let
    [l (limits)]
    (set! l.stdout-cap 9)
    (invalid-config l))
  (let
    [l (limits)]
    (set! l.total-cap 9)
    (invalid-config l))
  (let
    [l (limits)]
    (set! l.receive-payload 16)
    (invalid-config l))
  (let
    [l (limits)]
    (set! l.transport-queued 9223372036854775807)
    (invalid-config l))
  (let
    [l (limits)]
    (set! l.adjust-threshold 9)
    (invalid-config l))
  (protocol-error (make-phase 1) (channel (ssh.Confirmed 3 4 0 0)))
  (protocol-error (make-phase 1) (channel (ssh.Confirmed 3 4 1 1)))
  (protocol-error (pending (limits) 4294967295 1) (channel (ssh.Adjustment 1)))
  (protocol-error (make-phase 2) (output (ssh.Stdout) "12345"))
  (let
    [s (make-phase 3)]
    (set! s (advance s (output (ssh.Stderr) "1234") (ssh.Idle)))
    (set! s (advance s (output (ssh.Stderr) "5678") (ssh.Idle)))
    (set! s (advance s (channel (ssh.PeerEof)) (ssh.Idle)))
    (protocol-error s (output (ssh.Stdout) "9")))
  (let
    [s (advance (make-phase 4) (channel (ssh.PeerEof)) (ssh.Idle))]
    (protocol-error s (output (ssh.Stderr) "")))
  (let
    [s (advance (make-phase 4) (output (ssh.Stdout) "ab") (ssh.Idle))]
    (set! s (advance s (ssh.Consumed (ssh.Stdout) 0 1) (ssh.Idle)))
    (protocol-error s (ssh.Consumed (ssh.Stdout) 0 1)))
  (resource-error
    (accepted (limits) 0 1)
    (ssh.Stdin (buf.from-string "0123456789abc")))
  (let
    [l (limits)]
    (set! l.byte-budget 3)
    (resource-error (pending l 2 1) (output (ssh.Stderr) "1234")))
  (let
    [l (limits)]
    (set! l.event-budget 3)
    (let
      [s (advance (pending l 0 1) (channel (ssh.Adjustment 0)) (ssh.Idle))]
      (resource-error s (channel (ssh.Adjustment 0)))))
  (let
    [r
      (finish (make-phase 3) (ssh.Channel 3 (ssh.RequestReply true)) (ssh.Idle))]
    (test.assert-true
      (match r.reason
        [(ssh.WrongRecipient) true]
        [_ false])
      "recipient namespace"))
  (let
    [r (finish (make-phase 3) (ssh.GlobalReply) (ssh.Idle))]
    (test.assert-true
      (match r.reason
        [(ssh.UnexpectedReply) true]
        [_ false])
      "global correlation"))
  (let
    [r (finish (make-phase 4) (channel (ssh.RequestReply true)) (ssh.Idle))]
    (test.assert-true
      (match r.reason
        [(ssh.LateReply) true]
        [_ false])
      "late reply"))
  (let
    [s (accepted (limits) 10 100)]
    (set!
      s
      (advance
        s
        (ssh.Stdin (buf.from-string "abcdefg"))
        (ssh.SendData 3 (buf.from-string "abc"))))
    (set! s (advance s (ssh.Poll) (ssh.SendData 3 (buf.from-string "def"))))
    (set! s (advance s (ssh.EndInput) (ssh.SendData 3 (buf.from-string "g"))))
    (set! s (advance s (ssh.Poll) (ssh.SendEof 3)))
    (protocol-error s (ssh.EndInput))))

(define (refusal-and-close) : unit
  (let
    [s (advance (make-phase 2) (ssh.GlobalRequest false 5) (ssh.Idle))]
    (set! s (advance s (channel (ssh.UnknownRequest false 1)) (ssh.Idle)))
    (set!
      s
      (advance s (channel (ssh.RequestReply true)) (ssh.SendExec 3 "cmd")))
    (set! s (advance s (ssh.GlobalRequest true 5) (ssh.GlobalFailure)))
    (set! s (advance s (channel (ssh.RequestReply true)) (ssh.Idle)))
    (test.assert-true
      (match (ssh.phase (& s))
        [(ssh.Running) true]
        [_ false])
      "interleaved failure replies"))
  (let
    [r
      (finish
        (make-phase 1)
        (channel (ssh.OpenFailure 4294967295 "untrusted" "en"))
        (ssh.Idle))]
    (test.assert-true
      (match r.reason
        [(ssh.OpenRefused n t lang)
          (and
            (= n 4294967295)
            (string.eq (& t) "untrusted")
            (string.eq (& lang) "en"))]
        [_ false])
      "open refusal"))
  (let
    [s
      (advance
        (make-phase 2)
        (channel (ssh.RequestReply false))
        (ssh.SendExec 3 "cmd"))]
    (set! s (advance s (channel (ssh.RequestReply true)) (ssh.Idle)))
    (test.assert-true
      (match (ssh.phase (& s))
        [(ssh.Running) true]
        [_ false])
      "env refusal continues to exec on the same channel"))
  (let
    [s (advance (make-phase 3) (output (ssh.Stdout) "pre") (ssh.Idle))]
    [dest (buf.from-string "...")]
    (set! s (advance s (channel (ssh.RequestReply false)) (ssh.SendClose 3)))
    (test.assert-i64-eq
      (ssh.peek! (& s) (ssh.Stdout) (buf.as-mut-bytes (&mut dest))).count
      0
      "failed exec quarantine")
    (let
      [r (finish s (channel (ssh.PeerClose)) (ssh.Idle))]
      [read
        (ssh.take-prefix! (&mut r) (ssh.Stdout) (buf.as-mut-bytes (&mut dest)))]
      (test.assert-true
        (match r.reason
          [(ssh.ExecRefused) true]
          [_ false])
        "exec refusal")
      (test.assert-false r.flags.accepted "partial prefix")
      (assert-run read (& dest) 0 "pre")))
  (let
    [r (finish (make-phase 3) (channel (ssh.PeerClose)) (ssh.SendClose 3))]
    (test.assert-true
      (match r.reason
        [(ssh.MissingReply (ssh.ExecPending)) true]
        [_ false])
      "missing exec reply")
    (test.assert-false r.flags.peer-eof "close without EOF"))
  (let
    [s (advance (make-phase 4) (channel (ssh.PeerEof)) (ssh.Idle))]
    (set!
      s
      (advance
        s
        (channel (ssh.ExitSignal false "BREAK@example" true "message" "en"))
        (ssh.Idle)))
    (let
      [r (finish s (channel (ssh.PeerClose)) (ssh.SendClose 3))]
      (test.assert-true
        (match r.exit
          [(ssh.Signal name core text lang)
            (and
              core
              (string.eq (& name) "BREAK@example")
              (string.eq (& text) "message")
              (string.eq (& lang) "en"))]
          [_ false])
        "signal metadata")))
  (protocol-error
    (make-phase 3)
    (channel (ssh.ExitSignal true "TERM" false "" "")))
  (protocol-error (make-phase 3) (channel (ssh.ExitStatus true 0)))
  (protocol-error
    (make-phase 3)
    (channel (ssh.ExitSignal false "SIGTERM" false "" "")))
  (protocol-error
    (make-phase 3)
    (channel (ssh.ExitSignal false "a@b@c" false "" "")))
  (protocol-error
    (make-phase 3)
    (channel (ssh.ExitSignal false "@x" false "" "")))
  (protocol-error
    (make-phase 3)
    (channel (ssh.ExitSignal false "x@" false "" "")))
  (let
    [s
      (advance
        (make-phase 3)
        (channel (ssh.ExitSignal false "TERM" false "" ""))
        (ssh.Idle))]
    (protocol-error s (channel (ssh.ExitStatus false 0))))
  (let
    [s (advance (make-phase 4) (channel (ssh.ExitStatus false 0)) (ssh.Idle))]
    (protocol-error s (channel (ssh.ExitStatus false 0))))
  (let
    [s
      (advance
        (make-phase 4)
        (channel (ssh.ExitSignal false "TERM" false "" ""))
        (ssh.Idle))]
    (protocol-error s (channel (ssh.ExitSignal false "HUP" false "" ""))))
  (let
    [r (finish (make-phase 5) (channel (ssh.PeerClose)) (ssh.Idle))]
    (test.assert-true
      (match r.exit
        [(ssh.MissingExit) true]
        [_ false])
      "missing exit")))

(define (clocks-and-cancel) : unit
  (let
    [r (finish (make-phase 3) (ssh.Observe 10) (ssh.Idle))]
    (test.assert-true
      (match r.reason
        [(ssh.TimedOut (ssh.ExecPending)) true]
        [_ false])
      "phase deadline"))
  (let
    [r (finish (make-phase 4) (ssh.Observe 1000) (ssh.Idle))]
    (test.assert-true
      (match r.reason
        [(ssh.TimedOut (ssh.Running)) true]
        [_ false])
      "overall deadline"))
  (let
    [r (finish (make-phase 5) (ssh.Observe 3) (ssh.Idle))]
    (test.assert-true
      (match r.reason
        [(ssh.TimedOut (ssh.Closing)) true]
        [_ false])
      "close deadline"))
  (let
    [s (advance (make-phase 3) (ssh.Observe 9) (ssh.Idle))]
    (protocol-error s (ssh.Observe 8)))
  (match (ssh.drive (accepted (limits) 0 1) (ssh.Cancel))
    [(ssh.Continue s a)
      (actions a (ssh.SendEof 3) (ssh.SendClose 3))
      (let
        [next (advance s (ssh.Cancel) (ssh.Idle))]
        [r (finish next (channel (ssh.PeerClose)) (ssh.Idle))]
        (test.assert-true
          (match r.reason
            [(ssh.Cancelled) true]
            [_ false])
          "cancel handshake"))]
    [_ (io.panic "cancel must wait for close")]))

;; Generate a common authenticated byte sequence, then replay each eight-byte
;; block with different legal packet splits and independent FIFO consumption.
(define (stderr-at? [position : i64]) : bool
  (match (% (/ position 8) 4)
    [0 true]
    [1 false]
    [2 (= (% position 2) 1)]
    [_ (< (% position 8) 3)]))

(define (value-at [position : i64]) : u8
  (cast (% (+ (* position 37) 250) 256) : u8))

(define (stream-for [err : bool]) : ssh.Stream
  (if err
    (ssh.Stderr)
    (ssh.Stdout)))

(defstruct Model
  (window i64)
  (credit i64)
  (out i64)
  (err i64))

(define (check-model [s : (& ssh.Session)] [m : Model]) : unit
  (let
    [f (ssh.flow s)]
    (test.assert-i64-eq f.local-window m.window "model remaining window")
    (test.assert-i64-eq f.credit m.credit "model unadvertised credit")
    (test.assert-i64-eq f.stdout-count m.out "model stdout queue")
    (test.assert-i64-eq f.stderr-count m.err "model stderr queue")
    (test.assert-i64-eq
      (+ f.local-window f.credit f.stdout-count f.stderr-count)
      8
      "receive invariant")
    (test.assert-true
      (and (= f.remote-window 0) (= f.stdin-count 0))
      "send invariant")))

(define (packet-model [seed : i64] [max-split : i64]) : unit
  (let
    [l (limits)]
    [dest (buf.from-string "....")]
    [base : i64 0]
    [m (Model 8 0 0 0)]
    [s (accepted l 0 1)]
    (check-model (& s) m)
    (while (< base 128)
      (let
        [pos base]
        (while (< pos (+ base 8))
          (set! seed (% (+ (* seed 1103515245) 12345) 2147483648))
          (let
            [width (+ 1 (% seed max-split))]
            [data (buf.with-capacity width)]
            [err (stderr-at? pos)]
            [n : i64 0]
            (while (and (< n width) (< pos (+ base 8)) (= (stderr-at? pos) err))
              (set! data (buf.push data (value-at pos)))
              (set! n (+ n 1))
              (set! pos (+ pos 1)))
            (set!
              s
              (advance
                s
                (channel (ssh.Output (stream-for err) data))
                (ssh.Idle)))
            (set! m.window (- m.window n))
            (if err
              (set! m.err (+ m.err n))
              (set! m.out (+ m.out n)))
            (check-model (& s) m))))
      (let
        [next-out base]
        [next-err base]
        (while (> (+ m.out m.err) 0)
          (set! seed (% (+ (* seed 1103515245) 12345) 2147483648))
          (let
            [err (or (= m.out 0) (and (> m.err 0) (= (% seed 2) 1)))]
            [stream (stream-for err)]
            [first
              (if err
                next-err
                next-out)]
            (while (!= (stderr-at? first) err)
              (set! first (+ first 1)))
            (let
              [read (ssh.peek! (& s) stream (buf.as-mut-bytes (&mut dest)))]
              [run : i64 0]
              (while (and
                (< run 4)
                (< (+ first run) (+ base 8))
                (= (stderr-at? (+ first run)) err))
                (test.assert-true
                  (= (buf.ref (& dest) run) (value-at (+ first run)))
                  "model stream byte")
                (set! run (+ run 1)))
              (test.assert-i64-eq read.sequence first "model stream offset")
              (test.assert-i64-eq read.count run "model run length")
              (let
                [n (+ 1 (% seed run))]
                [credit (+ m.credit n)]
                [advertise (or (= m.window 0) (>= credit 4))]
                (set!
                  s
                  (advance
                    s
                    (ssh.Consumed stream first n)
                    (if advertise
                      (ssh.SendAdjust 3 credit)
                      (ssh.Idle))))
                (if err
                  (begin
                    (set! m.err (- m.err n))
                    (set! next-err (+ first n)))
                  (begin
                    (set! m.out (- m.out n))
                    (set! next-out (+ first n))))
                (set!
                  m.credit
                  (if advertise
                    0
                    credit))
                (when advertise (set! m.window (+ m.window credit)))
                (check-model (& s) m))))))
      (set! base (+ base 8))
      (set!
        s
        (advance
          s
          (ssh.Observe base)
          (if (> m.credit 0)
            (ssh.SendAdjust 3 m.credit)
            (ssh.Idle))))
      (set! m.window (+ m.window m.credit))
      (set! m.credit 0)
      (check-model (& s) m))
    (let
      [r (finish s (channel (ssh.PeerClose)) (ssh.SendClose 3))]
      (test.assert-true
        (match r.reason
          [(ssh.Complete) true]
          [_ false])
        "model close"))))

(define (reserved-close-and-fields) : unit
  (let
    [l (limits)]
    (set! l.event-budget 3)
    (match (ssh.drive (accepted l 0 1) (ssh.Cancel))
      [(ssh.Continue s a)
        (actions a (ssh.SendEof 3) (ssh.SendClose 3))
        (let
          [next (advance s (ssh.Cancel) (ssh.Idle))]
          [r (finish next (channel (ssh.PeerClose)) (ssh.Idle))]
          (test.assert-true
            (match r.reason
              [(ssh.Cancelled) true]
              [_ false])
            "reserved cancel and close"))]
      [_ (io.panic "lost cancellation at work limit")]))
  (let
    [l (limits)]
    (set! l.event-budget 5)
    (let
      [s (accepted l 0 1)]
      (set! s (advance s (output (ssh.Stderr) "1234") (ssh.Idle)))
      (set! s (advance s (output (ssh.Stderr) "5678") (ssh.Idle)))
      (set! s (advance s (channel (ssh.PeerEof)) (ssh.Idle)))
      (let
        [r (finish s (channel (ssh.PeerClose)) (ssh.SendClose 3))]
        (test.assert-true
          (and r.flags.local-close r.flags.peer-close r.flags.peer-eof)
          "reserved close"))))
  (let
    [s
      (advance
        (make-phase 3)
        (channel (ssh.RequestReply false))
        (ssh.SendClose 3))]
    [r (finish s (ssh.Observe 3) (ssh.Idle))]
    (test.assert-true
      (match r.close-cause
        [(ssh.RefusedExec) true]
        [_ false])
      "refusal survives close timeout"))
  (let
    [malformed (buf.to-string (buf.push (buf.new) (cast 255 : u8)))]
    (protocol-error (make-phase 1) (channel (ssh.OpenFailure 1 malformed "en"))))
  (protocol-error (make-phase 4) (ssh.GlobalRequest false 129))
  (protocol-error (make-phase 4) (ssh.PeerOpen 7 -1))
  (let
    [l (limits)]
    (set! l.chunk 2)
    (let
      [s (accepted l 10 100)]
      (set!
        s
        (advance
          s
          (ssh.Stdin (buf.from-string "abcd"))
          (ssh.SendData 3 (buf.from-string "ab"))))
      (set! s (advance s (ssh.Poll) (ssh.SendData 3 (buf.from-string "cd"))))
      (test.assert-i64-eq (ssh.flow (& s)).remote-window 6 "app chunk framing"))))

(define (cancelled-request [phase : i64] [ok : bool]) : ssh.Session
  (let
    [s (advance (make-phase phase) (output (ssh.Stderr) "pre") (ssh.Idle))]
    [dest (buf.from-string "...")]
    (set! s (advance s (ssh.Cancel) (ssh.SendClose 3)))
    (set! s (advance s (channel (ssh.RequestReply ok)) (ssh.Idle)))
    (test.assert-i64-eq
      (ssh.peek! (& s) (ssh.Stderr) (buf.as-mut-bytes (&mut dest))).count
      0
      "cancelled request retains quarantine")
    s))

(define (closing-controls) : unit
  (let
    [p : i64 2]
    (while (<= p 3)
      (let
        [s (cancelled-request p true)]
        [r (finish s (channel (ssh.PeerClose)) (ssh.Idle))]
        [dest (buf.from-string "...")]
        (test.assert-true
          (match r.reason
            [(ssh.Cancelled) true]
            [_ false])
          "cancelled in-flight request")
        (test.assert-false
          r.flags.accepted
          "cancelled exec never releases output")
        (assert-run
          (ssh.take-prefix!
            (&mut r)
            (ssh.Stderr)
            (buf.as-mut-bytes (&mut dest)))
          (& dest)
          0
          "pre"))
      (let
        [r
          (finish
            (cancelled-request p false)
            (channel (ssh.RequestReply true))
            (ssh.Idle))]
        (test.assert-true
          (match r.reason
            [(ssh.LateReply) true]
            [_ false])
          "closed request slot rejects second reply"))
      (set! p (+ p 1))))
  (protocol-error (cancelled-request 2 true) (channel (ssh.ExitStatus false 1)))
  (let
    [s
      (advance
        (make-phase 5)
        (channel (ssh.ExitStatus false 4294967295))
        (ssh.Idle))]
    [r (finish s (channel (ssh.PeerClose)) (ssh.Idle))]
    (test.assert-true
      (match r.exit
        [(ssh.Status n) (= n 4294967295)]
        [_ false])
      "status in flight after local close"))
  (let
    [s
      (advance
        (cancelled-request 3 true)
        (channel (ssh.ExitSignal false "TERM" false "" ""))
        (ssh.Idle))]
    (protocol-error s (channel (ssh.ExitStatus false 0))))
  (let
    [l (limits)]
    (set! l.event-budget 3)
    (let
      [s (pending l 0 1)]
      (set! s (advance s (output (ssh.Stdout) "x") (ssh.Idle)))
      (set! s (advance s (channel (ssh.PeerEof)) (ssh.Idle)))
      (protocol-error s (channel (ssh.PeerEof))))
    (let
      [r (finish (accepted l 0 1) (ssh.Channel 16 (ssh.PeerEof)) (ssh.Idle))]
      (test.assert-true
        (match r.reason
          [(ssh.WrongRecipient) true]
          [_ false])
        "reserved EOF checks recipient")))
  (let
    [l (limits)]
    (set! l.event-budget 5)
    (let
      [s (advance (pending l 0 1) (ssh.Cancel) (ssh.SendClose 3))]
      (set! s (advance s (ssh.Observe 2) (ssh.Idle)))
      (set! s (advance s (ssh.Cancel) (ssh.Idle)))
      (set! s (advance s (ssh.Cancel) (ssh.Idle)))
      (let
        [r (finish s (ssh.Observe 3) (ssh.Idle))]
        (test.assert-true
          (match r.reason
            [(ssh.TimedOut (ssh.Closing)) true]
            [_ false])
          "repeated cancel preserves budget and close deadline"))))
  (let
    [s
      (advance
        (make-phase 3)
        (channel (ssh.RequestReply false))
        (ssh.SendClose 3))]
    (set! s (advance s (ssh.Cancel) (ssh.Idle)))
    (let
      [r (finish s (channel (ssh.PeerClose)) (ssh.Idle))]
      (test.assert-true
        (match r.reason
          [(ssh.ExecRefused) true]
          [_ false])
        "cancel preserves first refusal"))))

(define (suite) : unit
  (closing-controls)
  (reserved-close-and-fields)
  (transcript)
  (phase-matrix)
  (boundaries)
  (refusal-and-close)
  (clocks-and-cancel)
  (packet-model 17 1)
  (packet-model 17 4)
  (packet-model 117 3))

(test bounded-rfc4254-client-session (suite))

(define (main) : i64
  (suite)
  42)