;; RFC 8448 §3 through only the public source-stdlib schedule and record APIs.
(import stdlib.byte_buf as buf)
(import stdlib.crypto_hkdf_sha256 as hkdf)
(import stdlib.crypto_secret as secret)
(import stdlib.io)
(import stdlib.net.tls_transcript as transcript)
(import stdlib.net.tls_wire as wire)
(import stdlib.test)
(import stdlib.tls_record as record)
(import stdlib.tls_schedule as schedule)

(define (hex-bytes [hex : (& hex str)]) : buf.ByteBuf
  (let
    [view : (& hex bytes) (buf.str-as-bytes hex)]
    [out : buf.ByteBuf (buf.with-capacity (/ (buf.bytes-length view) 2))]
    [index : i64 0]
    (while (< index (buf.bytes-length view))
      (set!
        out
        (buf.push
          out
          (cast
            (+
              (* 16 (wire.hex-digit (wire.read-be view index 1)))
              (wire.hex-digit (wire.read-be view (+ index 1) 1)))
            : u8)))
      (set! index (+ index 2)))
    out))

(define (assert-bytes [left : (& bytes)] [right : (& bytes)]) : unit
  (test.assert-i64-eq
    (buf.bytes-length left)
    (buf.bytes-length right)
    "exact byte count")
  (let
    [index : i64 0]
    (while (< index (buf.bytes-length left))
      (test.assert-true
        (= (buf.bytes-ref left index) (buf.bytes-ref right index))
        "exact bytes")
      (set! index (+ index 1)))))

(define (absorb [state : (&mut transcript.TlsTranscript)] [frames : (& bytes)]) : i64
  (let
    [reader : wire.TlsHandshakeReader
      (wire.handshake-reader-new (wire.default-limits))]
    [count : i64 0]
    (match (wire.handshake-reader-feed! (&mut reader) frames)
      [(TlsWireOk) unit]
      [_ (io.panic "RFC 8448 handshake feed rejected")])
    (while true
      (match (wire.handshake-reader-next! (&mut reader))
        [(TlsHandshakeReady _ _)
          (match (transcript.absorb! state (& reader))
            [(TlsTranscriptOk) (set! count (+ count 1))]
            [_ (io.panic "RFC 8448 transcript rejected")])]
        [(TlsHandshakeNeedMore) (break)]
        [_ (io.panic "RFC 8448 handshake framing rejected")]))
    count))

(define (snapshot
  [state : (& transcript.TlsTranscript)]
  [boundary : transcript.TlsTranscriptBoundary]) : (Ptr
    transcript.TlsTranscriptHash)
  (match (transcript.snapshot-boundary state boundary)
    [(TlsTranscriptHashOk value) value]
    [_ (io.panic "RFC 8448 snapshot rejected")]))

(define (require-handshake [result : schedule.TlsHandshakeResult]) : schedule.TlsHandshake
  (match result
    [(OkHandshake state) state]
    [_ (io.panic "RFC 8448 schedule rejected")]))

(define (require-handoff [result : schedule.TlsHandshakeRecordKeysResult]) : schedule.TlsHandshakeRecordKeys
  (match result
    [(HandshakeRecordKeysReady keys) keys]
    [_ (io.panic "RFC 8448 handoff rejected")]))

(define (require-write [result : record.TlsWriteResult]) : record.TlsWriteEpoch
  (match result
    [(WriteReady state) state]
    [_ (io.panic "RFC 8448 writer rejected")]))

(define (require-read [result : record.TlsReadResult]) : record.TlsReadEpoch
  (match result
    [(ReadReady state) state]
    [_ (io.panic "RFC 8448 reader rejected")]))

(define (require-record [result : record.TlsProtectResult]) : buf.ByteBuf
  (match result
    [(Protected ciphertext) ciphertext]
    [_ (io.panic "RFC 8448 protect rejected")]))

(define (require-event [result : record.TlsUnprotectResult]) : record.TlsRecordEvent
  (match result
    [(Authenticated event) event]
    [_ (io.panic "RFC 8448 unprotect rejected")]))

(define (check-event
  [event : (& record.TlsRecordEvent)]
  [sequence : i64]
  [content-type : i64]) : unit
  (test.assert-i64-eq
    (cast (record.event-generation event) : i64)
    0
    "initial generation")
  (test.assert-i64-eq
    (cast (record.event-sequence event) : i64)
    sequence
    "RFC 8448 sequence")
  (test.assert-i64-eq
    (record.event-type event)
    content-type
    "RFC 8448 inner content type"))

(define (client-hello) : buf.ByteBuf
  (hex-bytes
    "010000c00303cb34ecb1e78163ba1c38c6dacb196a6dffa21a8d9912ec18a2ef6283024dece7000006130113031302010000910000000b0009000006736572766572ff01000100000a00140012001d0017001800190100010101020103010400230000003300260024001d002099381de560e4bd43d23d8e435a7dbafeb3c06e51c13cae4d5413691e529aaf2c002b0003020304000d0020001e040305030603020308040805080604010501060102010402050206020202002d00020101001c00024001"))

(define (server-hello) : buf.ByteBuf
  (hex-bytes
    "020000560303a6af06a4121860dc5e6e60249cd34c95930c8ac5cb1434dac155772ed3e2692800130100002e00330024001d0020c9828876112095fe66762bdbf7c672e156d6cc253b833df1dd69b1b04e751f0f002b00020304"))

(define (server-handshake) : buf.ByteBuf
  (hex-bytes
    "17030302a2d1ff334a56f5bff6594a07cc87b580233f500f45e489e7f33af35edf7869fcf40aa40aa2b8ea73f848a7ca07612ef9f945cb960b4068905123ea78b111b429ba9191cd05d2a389280f526134aadc7fc78c4b729df828b5ecf7b13bd9aefb0e57f271585b8ea9bb355c7c79020716cfb9b1183ef3ab20e37d57a6b9d7477609aee6e122a4cf51427325250c7d0e509289444c9b3a648f1d71035d2ed65b0e3cdd0cbae8bf2d0b227812cbb360987255cc744110c453baa4fcd610928d809810e4b7ed1a8fd991f06aa6248204797e36a6a73b70a2559c09ead686945ba246ab66e5edd8044b4c6de3fcf2a89441ac66272fd8fb330ef8190579b3684596c960bd596eea520a56a8d650f563aad27409960dca63d3e688611ea5e22f4415cf9538d51a200c27034272968a264ed6540c84838d89f72c24461aad6d26f59ecaba9acbbb317b66d902f4f292a36ac1b639c637ce343117b659622245317b49eeda0c6258f100d7d961ffb138647e92ea330faeea6dfa31c7a84dc3bd7e1b7a6c7178af36879018e3f252107f243d243dc7339d5684c8b0378bf30244da8c87c843f5e56eb4c5e8280a2b48052cf93b16499a66db7cca71e4599426f7d461e66f99882bd89fc50800becca62d6c74116dbd2972fda1fa80f85df881edbe5a37668936b335583b599186dc5c6918a396fa48a181d6b6fa4f9d62d513afbb992f2b992f67f8afe67f76913fa388cb5630c8ca01e0c65d11c66a1e2ac4c85977b7c7a6999bbf10dc35ae69f5515614636c0b9b68c19ed2e31c0b3b66763038ebba42f3b38edc0399f3a9f23faa63978c317fc9fa66a73f60f0504de93b5b845e275592c12335ee340bbc4fddd502784016e4b3be7ef04dda49f4b440a30cb5d2af939828fd4ae3794e44f94df5a631ede42c1719bfdabf0253fe5175be898e750edc53370d2b"))

(define (client-finished) : buf.ByteBuf
  (hex-bytes
    "14000020a8ec436d677634ae525ac1fcebe11a039ec17694fac6e98527b642f2edd5ce61"))

(define (client-finished-record) : buf.ByteBuf
  (hex-bytes
    "170303003575ec4dc238cce60b298044a71e219c56cc77b0517fe9b93c7a4bfc44d87f38f80338ac98fc46deb384bd1caeacab6867d726c40546"))

(define (ticket-record) : buf.ByteBuf
  (hex-bytes
    "17030300de3a6b8f90414a97d6959c3487680de5134a2b240e6cffac116e95d41d6af8f6b580dcf3d11d63c758db289a015940252f55713e061dc13e078891a38efbcf5753ad8ef170ad3c7353d16d9da773b9ca7f2b9fa1b6c0d4a3d03f75e09c30ba1e62972ac46f75f7b981be63439b2999ce13064615139891d5e4c5b406f16e3fc181a77ca475840025db2f0a77f81b5ab05b94c01346755f69232c86519d86cbeeac87aac347d143f9605d64f650db4d023e70e952ca49fe5137121c74bc2697687e248746d6df353005f3bce18696129c8153556b3b6c6779b37bf15985684f"))

(define (client-data-record) : buf.ByteBuf
  (hex-bytes
    "1703030043a23f7054b62c94d0affafe8228ba55cbefacea42f914aa66bcab3f2b9819a8a5b46b395bd54a9a20441e2b62974e1f5a6292a2977014bd1e3deae63aeebb21694915e4"))

(define (server-data-record) : buf.ByteBuf
  (hex-bytes
    "17030300432e937e11ef4ac740e538ad36005fc4a46932fc3225d05f82aa1b36e30efaf97d90e6dffc602dcb501a59a8fcc49c4bf2e5f0a21c0047c2abf332540dd032e167c2955d"))

(define (server-alert-record) : buf.ByteBuf
  (hex-bytes "1703030013b58fd67166ebf599d24720cfbe7efa7a8864a9"))

(define (application-data) : buf.ByteBuf
  (hex-bytes
    "000102030405060708090a0b0c0d0e0f101112131415161718191a1b1c1d1e1f202122232425262728292a2b2c2d2e2f3031"))

(define (check-handshake
  [state : (&mut transcript.TlsTranscript)]
  [handshake : (&mut schedule.TlsHandshake)]) : unit
  (let
    [limit : i64 (record.max-inner-length)]
    [finished : buf.ByteBuf (client-finished)]
    [expected : buf.ByteBuf (client-finished-record)]
    [flight : buf.ByteBuf (server-handshake)]
    (with
      ([write
          (require-write
            (record.write-handshake
              (require-handoff (schedule.take-client-handshake-keys! handshake))
              limit))
          record.close-write])
      (let
        [ciphertext : buf.ByteBuf (buf.with-capacity (buf.len (& expected)))]
        (match (record.protect-into!
          (&mut write)
          wire.content-type-handshake
          (buf.as-bytes (& finished))
          0
          (&mut ciphertext))
          [(RecordOk) unit]
          [_ (io.panic "RFC 8448 protect into buffer rejected")])
        (assert-bytes (buf.as-bytes (& ciphertext)) (buf.as-bytes (& expected)))))
    (match (schedule.take-client-handshake-keys! handshake)
      [(HandshakeRecordKeysRejected (HandshakeRecordKeysTaken)) unit]
      [(HandshakeRecordKeysReady keys)
        (schedule.close-handshake-record-keys keys)
        (io.panic "client handoff could be issued twice")]
      [_ (io.panic "unexpected handoff error")])
    (with
      ([event
          (require-event
            (record.unprotect
              (require-read
                (record.read-handshake
                  (require-handoff
                    (schedule.take-server-handshake-keys! handshake))
                  limit))
              (buf.as-bytes (& flight))))
          record.close-event])
      (check-event (& event) 0 wire.content-type-handshake)
      (test.assert-i64-eq
        (absorb state (record.event-content (& event)))
        4
        "server handshake flight"))))

(define (check-client-application [writer : record.TlsWriteEpoch]) : unit
  (let
    [plain : buf.ByteBuf (application-data)]
    [expected : buf.ByteBuf (client-data-record)]
    [ciphertext : buf.ByteBuf
      (require-record
        (record.protect!
          (&mut writer)
          wire.content-type-application-data
          (buf.as-bytes (& plain))
          0))]
    [encoded : buf.ByteBuf
      (wire.encode-key-update (buf.with-capacity 5) wire.key-update-requested)]
    (assert-bytes (buf.as-bytes (& ciphertext)) (buf.as-bytes (& expected)))
    (match (record.begin-key-update writer (buf.as-bytes (& encoded)) 3 false)
      [(UpdatePending pending)
        (let
          [saved : buf.ByteBuf
            (buf.from-bytes (record.pending-bytes (& pending)))]
          (match (record.acknowledge! (&mut pending) 6)
            [(RecordOk) unit]
            [_ (io.panic "partial write acknowledgement rejected")])
          (match (record.commit-key-update pending)
            [(UpdateIncomplete remaining)
              (let
                [left : i64 (- (buf.len (& saved)) 6)]
                (assert-bytes
                  (record.pending-bytes (& remaining))
                  (buf.bytes-slice-view (buf.as-bytes (& saved)) 6 left))
                (match (record.acknowledge! (&mut remaining) left)
                  [(RecordOk) unit]
                  [_ (io.panic "final acknowledgement rejected")])
                (match (record.commit-key-update remaining)
                  [(UpdateCommitted next)
                    (test.assert-i64-eq
                      (cast (record.write-generation (& next)) : i64)
                      1
                      "write generation")
                    (test.assert-true
                      (=
                        (record.write-records-remaining (& next))
                        (record.send-record-limit))
                      "fresh write budget")
                    (record.close-write next)]
                  [_ (io.panic "fully acknowledged KeyUpdate rejected")]))]
            [_ (io.panic "partial KeyUpdate committed")]))]
      [_ (io.panic "KeyUpdate could not be staged")])))

(define (check-server-application [reader : record.TlsReadEpoch]) : unit
  (let
    [ticket : buf.ByteBuf (ticket-record)]
    [data : buf.ByteBuf (server-data-record)]
    [expected : buf.ByteBuf (application-data)]
    [alert : buf.ByteBuf (server-alert-record)]
    [expected-alert : buf.ByteBuf (hex-bytes "0100")]
    [event : record.TlsRecordEvent
      (require-event (record.unprotect reader (buf.as-bytes (& ticket))))]
    (check-event (& event) 0 wire.content-type-handshake)
    (test.assert-i64-eq
      (buf.bytes-length (record.event-content (& event)))
      205
      "ticket length")
    (let
      [after-ticket : record.TlsReadEpoch (record.continue-read event)]
      [application : record.TlsRecordEvent
        (require-event (record.unprotect after-ticket (buf.as-bytes (& data))))]
      (check-event (& application) 1 wire.content-type-application-data)
      (assert-bytes
        (record.event-content (& application))
        (buf.as-bytes (& expected)))
      (let
        [after-data : record.TlsReadEpoch (record.continue-read application)]
        (with
          ([closed
              (require-event
                (record.unprotect after-data (buf.as-bytes (& alert))))
              record.close-event])
          (check-event (& closed) 2 wire.content-type-alert)
          (assert-bytes
            (record.event-content (& closed))
            (buf.as-bytes (& expected-alert))))))))

;; Synthetic continuation of the RFC 8448 server epoch. Sequence zero
;; coalesces its NewSessionTicket and the first three KeyUpdate header bytes.
;; The next record completes KeyUpdate. The data byte uses the updated
;; server traffic secret at generation one, sequence zero.
(define (check-peer-update [reader : record.TlsReadEpoch]) : unit
  (let
    [first : buf.ByteBuf
      (hex-bytes
        "17030300e13a6b8f90414a97d6959c3487680de5134a2b240e6cffac116e95d41d6af8f6b580dcf3d11d63c758db289a015940252f55713e061dc13e078891a38efbcf5753ad8ef170ad3c7353d16d9da773b9ca7f2b9fa1b6c0d4a3d03f75e09c30ba1e62972ac46f75f7b981be63439b2999ce13064615139891d5e4c5b406f16e3fc181a77ca475840025db2f0a77f81b5ab05b94c01346755f69232c86519d86cbeeac87aac347d143f9605d64f650db4d023e70e952ca49fe5137121c74bc2697687e248746d6df353005f3bce186961c771696b28536456447c288b68bacde7bfebc8f")]
    [last : buf.ByteBuf
      (hex-bytes "17030300132f936a10fbfee1ff79317e5b31e7d135294f2b")]
    [data : buf.ByteBuf
      (hex-bytes "170303001235bd84847853245be28b2061320112abcf7b")]
    [part : record.TlsRecordEvent
      (require-event (record.unprotect reader (buf.as-bytes (& first))))]
    (let
      [event : record.TlsPeerKeyUpdate
        (match (record.unprotect
          (record.continue-read part)
          (buf.as-bytes (& last)))
          [(AuthenticatedKeyUpdate update) update]
          [_ (io.panic "missing fragmented request")])]
      (test.assert-i64-eq
        (record.update-request (& event))
        wire.key-update-requested
        "framed request")
      (test.assert-i64-eq
        (cast (record.update-generation (& event)) : i64)
        0
        "old generation")
      (test.assert-i64-eq
        (cast (record.update-sequence (& event)) : i64)
        1
        "final record sequence")
      (match (record.accept-key-update event)
        [(PeerUpdated next)
          (with
            ([opened
                (require-event (record.unprotect next (buf.as-bytes (& data))))
                record.close-event])
            (test.assert-i64-eq
              (cast (record.event-generation (& opened)) : i64)
              1
              "read generation")
            (test.assert-i64-eq
              (cast (record.event-sequence (& opened)) : i64)
              0
              "updated sequence")
            (assert-bytes
              (record.event-content (& opened))
              (buf.str-as-bytes "B")))]
        [_ (io.panic "peer KeyUpdate refused")]))))

(define (check-trace [peer-update : bool]) : unit
  (let
    [state : transcript.TlsTranscript
      (match (transcript.new (transcript.default-limits))
        [(TlsTranscriptNewOk value) value]
        [_ (io.panic "transcript construction failed")])]
    [limit : i64 (record.max-inner-length)]
    [client : buf.ByteBuf (client-hello)]
    [server : buf.ByteBuf (server-hello)]
    (test.assert-i64-eq
      (absorb (&mut state) (buf.as-bytes (& client)))
      1
      "ClientHello")
    (test.assert-i64-eq
      (absorb (&mut state) (buf.as-bytes (& server)))
      1
      "ServerHello")
    (let
      [hello : (Ptr transcript.TlsTranscriptHash)
        (snapshot (& state) (transcript.ThroughServerHello))]
      [shared-bytes : buf.ByteBuf
        (hex-bytes
          "8bd4054fb55b9d63fdfbacf9f04b9f0d35e6d63f537563efd46272900f89492d")]
      [handshake : schedule.TlsHandshake
        (with
          ([shared
              (match (secret.bytes-from-bytes
                (buf.as-bytes (& shared-bytes))
                32)
                [(SecretBytesOk value) value]
                [_ (io.panic "RFC 8448 shared secret rejected")])
              secret.close-bytes])
          (require-handshake
            (unsafe
              (schedule.start-handshake (& shared) hello))))]
      (check-handshake (&mut state) (&mut handshake))
      (let
        [boundary : (Ptr transcript.TlsTranscriptHash)
          (snapshot (& state) (transcript.ThroughServerFinished))]
        (match (unsafe
          (schedule.advance-application handshake boundary))
          [(ApplicationReady pending application)
            (schedule.close-client-handshake pending)
            (match (schedule.into-application-parts application)
              [(TlsApplicationParts client server exporter)
                (hkdf.close-okm exporter)
                (check-client-application
                  (require-write (record.write-application client limit)))
                (if peer-update
                  (check-peer-update
                    (require-read (record.read-application server limit)))
                  (check-server-application
                    (require-read (record.read-application server limit))))])]
          [_ (io.panic "RFC 8448 application schedule rejected")]))
      (transcript.close! (&mut state)))))

(define (main) : i64
  (check-trace false)
  (check-trace true)
  42)