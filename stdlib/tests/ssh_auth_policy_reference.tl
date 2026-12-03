;# Independent transcript oracle over four logical identities and four tuples.
;# Two RSA identities have the same blob and different advertised capabilities.
(import stdlib.ssh_auth_policy as auth)
(import stdlib.tests.ssh_auth_policy_api as fixture)
(import stdlib.byte_buf as buf)
(import stdlib.iterator)
(import stdlib.test)

;; Factoradic permutation of the synthetic provider order.
(define (identity-order [code : i64]) : (Array i64 4)
  (let
    [order : (Array i64 4) (array 0 1 2 3)]
    [rest code]
    (for [i (iterator.range 0 3)]
      (let
        [radix (- 4 i)]
        [j (+ i (% rest radix))]
        [previous (array-ref order i)]
        (set! rest (/ rest radix))
        (set! (array-ref order i) (array-ref order j))
        (set! (array-ref order j) previous)))
    order))

(define (algorithm [number : i64]) : auth.Algorithm
  (match number
    [0 (auth.Ed25519)]
    [1 (auth.RsaSha512)]
    [_ (auth.RsaSha256)]))

(define (preference [code : i64]) : (Array i64 3)
  (let
    [first (% code 3)]
    [second (% (+ first (+ 1 (/ code 3))) 3)]
    (array first second (- 3 (+ first second)))))

(define (identity [number : i64]) : auth.Identity
  (match number
    [0 (fixture.rsa 10 5 (fixture.one (auth.RsaSha512)))]
    [1 (fixture.ed 11 9)]
    [2 (fixture.rsa 12 5 (fixture.caps-rsa))]
    [_ (fixture.rsa 13 7 (fixture.one (auth.RsaSha256)))]))

;; Table indexed by logical tuple, independent of production key comparisons.
(define tuple-algorithms : (Array i64 4)
  (array 0 1 2 2))
(define tuple-bits : (Array i64 4)
  (array 1 2 4 8))
(define algorithm-bits : (Array i64 3)
  (array 1 2 4))

(define (members [mask : i64]) : auth.ServerAlgorithms
  (if (= mask 8)
    (auth.Unadvertised)
    (auth.Advertised
      (!= (% mask 2) 0)
      (!= (% (/ mask 2) 2) 0)
      (!= (/ mask 4) 0))))

(defstruct Oracle
  (owners (Array i64 4))
  (ranks (Array i64 4))
  (seen i64)
  (membership i64)
  (generations i64))

;; Assign each tuple its winning identity and lexicographic priority. Only
;; tuple 1 (RSA/512) has two possible owners. The other tuples have one each.
(define (oracle
  [identities : (Array i64 4)]
  [algorithms : (Array i64 3)]
  [count : i64]
  [membership : i64]) : Oracle
  (let
    [identity-rank (make-array i64 4)]
    [algorithm-rank : (Array i64 3) (array 3 3 3)]
    [ranks (make-array i64 4)]
    (for [i (iterator.range 0 4)]
      (set! (array-ref identity-rank (array-ref identities i)) i))
    (for [i (iterator.range 0 count)]
      (set! (array-ref algorithm-rank (array-ref algorithms i)) i))
    (let
      [owner-512 : i64
        (if (< (array-ref identity-rank 0) (array-ref identity-rank 2))
          0
          2)]
      [owners : (Array i64 4) (array 1 owner-512 2 3)]
      (for [i (iterator.range 0 4)]
        (let
          [identity (array-ref owners i)]
          [algorithm (array-ref tuple-algorithms i)]
          [rank (array-ref algorithm-rank algorithm)]
          (set!
            (array-ref ranks i)
            (if (= rank 3)
              16
              (+ (* 3 (array-ref identity-rank identity)) rank)))))
      (Oracle owners ranks 0 membership 0))))

(define (next-tuple [model : (& Oracle)]) : i64
  (let
    [best : i64 -1]
    [rank : i64 16]
    (for [i (iterator.range 0 4)]
      (let
        [r (array-ref model.ranks i)]
        [alg (array-ref tuple-algorithms i)]
        (when
          (and
            (< r rank)
            (= (bit-and model.seen (array-ref tuple-bits i)) 0)
            (or
              (= model.membership 8)
              (!= (bit-and model.membership (array-ref algorithm-bits alg)) 0)))
          (set! rank r)
          (set! best i))))
    best))

(define (tuple-blob [tuple-id : i64]) : buf.ByteBuf
  (match tuple-id
    [0 (fixture.ed-blob 9)]
    [3 (fixture.rsa-blob 7)]
    [_ (fixture.rsa-blob 5)]))

(define (expected-name [tuple-id : i64]) : String
  (match tuple-id
    [0 "ssh-ed25519"]
    [1 "rsa-sha2-512"]
    [_ "rsa-sha2-256"]))

(define (check-request
  [req : (& req auth.Request)]
  [model : (& Oracle)]
  [tuple-id : i64]
  [attempt : i64]) : unit
  (let
    [expected (tuple-blob tuple-id)]
    [left (buf.as-bytes (& expected))]
    [right : (& req bytes) (buf.as-bytes (& req.blob))]
    (test.assert-i64-eq req.attempt attempt "reference attempt")
    (test.assert-true
      (and (= req.token.instance 1) (= req.token.generation 1))
      "reference provider instance and generation")
    (test.assert-i64-eq
      (cast req.token.slot : i64)
      (+ 10 (array-ref model.owners tuple-id))
      "reference first exact tuple owner")
    (test.assert-string-eq (& req.user) "jäne" "reference username")
    (test.assert-owned-string-eq
      (match (& req.algorithm)
        [(Ed25519) "ssh-ed25519"]
        [(RsaSha512) "rsa-sha2-512"]
        [(RsaSha256) "rsa-sha2-256"])
      (expected-name tuple-id)
      "reference algorithm")
    (test.assert-true
      (match (& req.format)
        [(Ed25519Key) (= tuple-id 0)]
        [(RsaKey width) (and (!= tuple-id 0) (= width 128))])
      "reference key format and RSA width")
    (test.assert-i64-eq
      (buf.bytes-length left)
      (buf.bytes-length right)
      "reference blob size")
    (for [i (iterator.range 0 (buf.bytes-length left))]
      (test.assert-true
        (= (buf.bytes-ref left i) (buf.bytes-ref right i))
        "reference blob bytes"))))

;; Move the peer's single late extension across all four outstanding stages.
;; Transport controls exercise the unchanged attempt on each side of the event.
(define (at!
  [state : (&mut auth.State)]
  [model : (&mut Oracle)]
  [stage : i64]
  [replacement-stage : i64]
  [replacement : i64]
  [now : i64]) : unit
  (fixture.expect (auth.peer! state (auth.TransportControl) now) "waiting")
  (when
    (and (= model.generations 0) (= stage replacement-stage))
    (fixture.expect
      (auth.peer!
        state
        (auth.Extension (auth.InAuth) (auth.Extensions 5 (members replacement)))
        now)
      "waiting")
    (set! model.membership replacement)
    (set! model.generations 1)))

;; A deterministic stream of reasonable and unreasonable next inputs.
(define (mix [seed : i64]) : i64
  (% (+ (* seed 1103515245) 12345) 2147483648))

(define (trial
  [provider-order : i64]
  [algorithm-order : i64]
  [count : i64]
  [initial : i64]
  [replacement : i64]
  [seed : i64]
  [exhaustive-retry : bool]) : unit
  (let
    [ids (identity-order provider-order)]
    [algs (preference algorithm-order)]
    [keys
      (array
        (identity (array-ref ids 0))
        (identity (array-ref ids 1))
        (identity (array-ref ids 2))
        (identity (array-ref ids 3)))]
    [model (oracle ids algs count initial)]
    [cfg (fixture.config)]
    [random seed]
    [replacement-stage
      (if (< replacement 0)
        4
        (% seed 5))]
    [now : i64 3]
    [attempt : i64 0]
    [exhausted : String "no-compatible"]
    (set!
      cfg.order
      (auth.AlgorithmOrder
        (array
          (algorithm (array-ref algs 0))
          (algorithm (array-ref algs 1))
          (algorithm (array-ref algs 2)))
        count))
    (let
      [state (fixture.new cfg (members initial) true)]
      (fixture.begin! (&mut state))
      (let
        [action
          (auth.command!
            (&mut state)
            (auth.Identities (auth.identity-snapshot (& keys)))
            now)]
        (for [_ (iterator.range 0 5)]
          (let
            [tuple-id (next-tuple (& model))]
            (when
              (< tuple-id 0)
              (fixture.expect action exhausted)
              (fixture.expect
                (auth.command! (&mut state) (auth.Tick) now)
                "stopped")
              (return unit))
            (+= attempt 1)
            (set!
              model.seen
              (bit-or model.seen (array-ref tuple-bits tuple-id)))
            (match action
              [(Probe probe)
                (check-request (& probe) (& model) tuple-id attempt)]
              [_ (test.assert-true false "reference probe")])
            (set! random (mix random))
            (+= now 1)
            (at! (&mut state) (&mut model) 0 replacement-stage replacement now)
            (let
              [choice
                (cond
                  [(not exhaustive-retry) (% (/ random 65536) 12)]
                  [(< replacement 0) 0]
                  [else 7])]
              [remaining (auth.Methods 1 true)]
              [blob (tuple-blob tuple-id)]
              [algo (algorithm (array-ref tuple-algorithms tuple-id))]
              (cond
                [(< choice 3)
                  (set! exhausted "all-refused")
                  (set!
                    action
                    (auth.peer! (&mut state) (auth.Failure remaining false) now))]
                [(= choice 3)
                  (fixture.expect
                    (auth.peer!
                      (&mut state)
                      (auth.Failure (auth.Methods 0 false) false)
                      now)
                    "no-method")
                  (return unit)]
                [(= choice 4)
                  (fixture.expect
                    (auth.command! (&mut state) (auth.Cancel) now)
                    "canceled")
                  (fixture.expect
                    (auth.command!
                      (&mut state)
                      (auth.SignedRequestSent attempt)
                      now)
                    "stopped")
                  (return unit)]
                [(= choice 5)
                  (fixture.expect
                    (auth.peer! (&mut state) (auth.Success) now)
                    "protocol")
                  (return unit)]
                [else
                  (match (auth.peer!
                    (&mut state)
                    (auth.PublicKeyOk algo (buf.as-bytes (& blob)))
                    now)
                    [(Sign req)
                      (check-request (& req) (& model) tuple-id attempt)]
                    [_ (test.assert-true false "reference sign after PK_OK")])
                  (at!
                    (&mut state)
                    (&mut model)
                    1
                    replacement-stage
                    replacement
                    now)
                  (if (= choice 6)
                    (let
                      [result
                        (auth.command!
                          (&mut state)
                          (auth.ProviderCompleted
                            attempt
                            (auth.SigningFailed (auth.Unsupported)))
                          now)]
                      (set! exhausted "unsupported")
                      (set! action result))
                    (begin
                      (match (auth.command!
                        (&mut state)
                        (auth.ProviderCompleted attempt (auth.SignatureReady))
                        now)
                        [(SendSignedRequest req)
                          (check-request (& req) (& model) tuple-id attempt)]
                        [_
                          (test.assert-true
                            false
                            "reference send after provider success")])
                      (at!
                        (&mut state)
                        (&mut model)
                        2
                        replacement-stage
                        replacement
                        now)
                      (fixture.expect
                        (auth.command!
                          (&mut state)
                          (auth.SignedRequestSent attempt)
                          now)
                        "waiting")
                      (at!
                        (&mut state)
                        (&mut model)
                        3
                        replacement-stage
                        replacement
                        now)
                      (cond
                        [(<= choice 9)
                          (set! exhausted "all-refused")
                          (set!
                            action
                            (auth.peer!
                              (&mut state)
                              (auth.Failure remaining false)
                              now))]
                        [(= choice 10)
                          (fixture.expect
                            (auth.peer!
                              (&mut state)
                              (auth.Failure remaining true)
                              now)
                            "additional-auth")
                          (return unit)]
                        [else
                          (match (auth.peer! (&mut state) (auth.Success) now)
                            [(Authenticated proof)
                              (test.assert-i64-eq
                                proof.attempt
                                attempt
                                "reference authenticated attempt")
                              (test.assert-i64-eq
                                (cast proof.extensions.generation : i64)
                                (+ 4 model.generations)
                                "reference final generation")]
                            [_
                              (test.assert-true false "reference authenticated")])
                          (return unit)])))]))))
        (test.assert-true false "finite transcript")))))

(define (main) : i32
  (let
    [seed : i64 268]
    (for [ids (iterator.range 0 24)]
      (for [algs (iterator.range 0 6)]
        (for [count (iterator.range 1 4)]
          (for [members (iterator.range 0 9)]
            (trial ids algs count members -1 seed true)
            (set! seed (mix seed))
            (trial ids algs count members (% seed 9) seed false)))))
    ;; Exercise every initial/replacement membership pair independently of the
    ;; permutation loop. The early probe can be frozen while policy changes.
    (for [initial (iterator.range 0 9)]
      (for [replacement (iterator.range 0 9)]
        (for [stage (iterator.range 0 4)]
          (trial 0 0 3 initial replacement stage true)))))
  42)