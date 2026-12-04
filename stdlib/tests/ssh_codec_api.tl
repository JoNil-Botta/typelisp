;# Black-box payload vectors. Hex literals are independent of the encoders.
(import stdlib.ssh_wire_core as wire)
(import stdlib.ssh_codec as ssh)
(import stdlib.ssh_kex as kex)
(import stdlib.ssh_key_blob as blob)
(import stdlib.ssh_channel_bodies as ch)
(import stdlib.ssh_userauth as auth)
(import stdlib.ssh_message_fields as f)
(import stdlib.byte_buf as buf)
(import stdlib.iterator)
(import stdlib.test)
(import stdlib.string)
(import stdlib.tests.ssh_wire_core_api as fx)

(define (message [result : ssh.Result]) : ssh.Message
  (match result
    [(Frame m) m]
    [(PeerDisconnect reason desc lang) (ssh.Disconnect reason desc lang)]
    [(UnknownMessage n body) (ssh.Unknown n body)]
    [(Malformed e)
      (test.assert-i64-eq e.code 0 "unexpected malformed message")
      (ssh.NewKeys)]))

(define (payload [result : ssh.Encoded]) : buf.ByteBuf
  (match result
    [(Payload data) data]
    [(EncodeError e)
      (test.assert-i64-eq e.code 0 "encode")
      (buf.new)]))

(define (roundtrip
  [src : (& bytes)]
  [ctx : (& ssh.Context)]
  [lim : (& wire.SshWireLimits)]) : unit
  (let
    [m (message (ssh.decode src ctx lim))]
    [encoded (payload (ssh.encode (& m) src ctx lim))]
    (test.assert-true
      (fx.bytes-eq? src (buf.as-bytes (& encoded)))
      "payload bytes")))

(define (variant [m : ssh.Message]) : String
  (match m
    [(Disconnect _ _ _) "Disconnect"]
    [(Ignore _) "Ignore"]
    [(Unimplemented _) "Unimplemented"]
    [(Debug _ _ _) "Debug"]
    [(ServiceRequest _) "ServiceRequest"]
    [(ServiceAccept _) "ServiceAccept"]
    [(ExtInfo _) "ExtInfo"]
    [(KexInit _) "KexInit"]
    [(NewKeys) "NewKeys"]
    [(EcdhInit _) "EcdhInit"]
    [(EcdhReply _ _ _) "EcdhReply"]
    [(UserauthRequest body)
      (match body
        [(Probe _) "Probe"]
        [(Signed _ _ _) "Signed"]
        [(OtherMethod _ _ _ _) "OtherMethod"])]
    [(UserauthFailure _ _) "UserauthFailure"]
    [(UserauthSuccess) "UserauthSuccess"]
    [(UserauthBanner _ _) "UserauthBanner"]
    [(PublicKeyOk _ _) "PublicKeyOk"]
    [(GlobalRequest _ body)
      (match body
        [(TcpForward _ _) "TcpForward"]
        [(CancelForward _ _) "CancelForward"]
        [(OtherGlobalRequest _ _) "OtherGlobalRequest"])]
    [(GlobalSuccess _) "GlobalSuccess"]
    [(ForwardPort _) "ForwardPort"]
    [(GlobalFailure) "GlobalFailure"]
    [(ChannelOpen _ _ _ body)
      (match body
        [(Session) "Session"]
        [(X11 _ _) "X11"]
        [(ForwardedTcp _ _ _ _) "ForwardedTcp"]
        [(DirectTcp _ _ _ _) "DirectTcp"]
        [(OtherChannelKind _ _) "OtherChannelKind"])]
    [(OpenConfirmation _ _ _ _ _) "OpenConfirmation"]
    [(OpenFailure _ _ _ _) "OpenFailure"]
    [(WindowAdjust _ _) "WindowAdjust"]
    [(ChannelData _ _) "ChannelData"]
    [(ExtendedData _ _ _) "ExtendedData"]
    [(Eof _) "Eof"]
    [(Close _) "Close"]
    [(ChannelRequest _ _ body)
      (match body
        [(Pty _ _ _ _ _ _) "Pty"]
        [(X11Request _ _ _ _) "X11Request"]
        [(Environment _ _) "Environment"]
        [(Shell) "Shell"]
        [(Exec _) "Exec"]
        [(Subsystem _) "Subsystem"]
        [(WindowChange _ _ _ _) "WindowChange"]
        [(FlowControl _) "FlowControl"]
        [(Signal _) "Signal"]
        [(ExitStatus _) "ExitStatus"]
        [(ExitSignal _ _ _ _) "ExitSignal"]
        [(OtherChannelRequest _ _) "OtherChannelRequest"])]
    [(ChannelSuccess _) "ChannelSuccess"]
    [(ChannelFailure _) "ChannelFailure"]
    [(Unknown _ _) "Unknown"]))

;: The second complete NEWKEYS packet is available in the final chunk. The
;: consumed count must leave it untouched, including when the split is zero.
(define (vector
  [hex : String]
  [ctx : (& ssh.Context)]
  [lim : (& wire.SshWireLimits)]
  [expected : String]) : unit
  (let
    [data (fx.hex hex)]
    [v (buf.as-bytes (& data))]
    [mode : wire.SshFrameMode (SshFrameClear)]
    [padding-count (+ 4 (% (- 8 (% (+ data.len 9) 8)) 8))]
    [padding (buf.from-array (__tl_make-array u8 padding-count))]
    [packet
      (match (wire.encode-frame (& mode) v (buf.as-bytes (& padding)) lim)
        [(SshFrameOk b) b]
        [_ (buf.new)])]
    [suffix (fx.hex "0000000c 0a 15 00000000000000000000")]
    [first-len packet.len]
    [both (buf.append-bytes packet (buf.as-bytes (& suffix)))]
    [bytes (buf.as-bytes (& both))]
    (let
      [kind (variant (message (ssh.decode v ctx lim)))]
      (unless
        (or
          (string.eq (& kind) "Unknown")
          (string.eq (& kind) "OtherMethod")
          (string.eq (& kind) "OtherChannelRequest")
          (string.eq (& kind) "OtherGlobalRequest")
          (string.eq (& kind) "OtherChannelKind")
          (string.eq (& kind) "GlobalSuccess")
          (and
            (string.eq (& kind) "OpenConfirmation")
            ctx.open-confirmation-extension))
        (for [n (iterator.range 0 data.len)]
          (match (ssh.decode (buf.bytes-slice-view v 0 n) ctx lim)
            [(Malformed _) unit]
            [_ (test.assert-true false "truncated fixed body")]))))
    (test.assert-owned-string-eq
      (variant (message (ssh.decode v ctx lim)))
      expected
      "typed variant")
    (roundtrip v ctx lim)
    (for [split (iterator.range 0 first-len)]
      (let
        [r (wire.packet-reader-new (wire.default-limits) (SshFrameClear))]
        (match (ssh.next-clear!
          (&mut r)
          (buf.bytes-slice-view bytes 0 split)
          ctx)
          [(NeedMore n) (test.assert-i64-eq n split "fragment consumption")]
          [_ (test.assert-true false "premature result")])
        (match (ssh.next-clear!
          (&mut r)
          (buf.bytes-slice-view bytes split (- both.len split))
          ctx)
          [(Complete n seq result)
            (test.assert-i64-eq seq 0 "first sequence")
            (test.assert-i64-eq n (- first-len split) "suffix")
            (let
              [p (wire.packet-reader-payload (& r))]
              [m (message result)]
              (test.assert-true (fx.bytes-eq? p v) "framed payload")
              (let
                [encoded (payload (ssh.encode (& m) p ctx lim))]
                (test.assert-true
                  (fx.bytes-eq? (buf.as-bytes (& encoded)) v)
                  "framed result")))]
          [_ (test.assert-true false "complete")])
        (match (ssh.next-clear!
          (&mut r)
          (buf.bytes-slice-view bytes first-len suffix.len)
          ctx)
          [(Complete n 1 (Frame (NewKeys)))
            (test.assert-i64-eq n suffix.len "second sequence")]
          [_ (test.assert-true false "coalesced packet")])))))

(define (bad
  [hex : String]
  [ctx : (& ssh.Context)]
  [lim : (& wire.SshWireLimits)]
  [code : i64]) : unit
  (let
    [data (fx.hex hex)]
    (match (ssh.decode (buf.as-bytes (& data)) ctx lim)
      [(Malformed e) (test.assert-i64-eq e.code code "malformed code")]
      [_ (test.assert-true false "malformed payload accepted")])))

(define (vectors) : unit
  (let
    [ctx (ssh.Context true true true false false)]
    [forward (ssh.Context false false false true true)]
    [initial (ssh.initial-context)]
    [lim (wire.default-limits)]
    (vector
      "01ffffff ff000000 0368c3a9 00000002 656e"
      (& ctx)
      (& lim)
      "Disconnect")
    ;; 1
    (vector "02000000 03ff0080" (& ctx) (& lim) "Ignore")
    ;; 2
    (vector "03ffffff ff" (& ctx) (& lim) "Unimplemented")
    ;; 3
    (vector "04010000 000368c3 a9000000 02656e" (& ctx) (& lim) "Debug")
    ;; 4
    (vector
      "05000000 0c737368 2d757365 72617574 68"
      (& ctx)
      (& lim)
      "ServiceRequest")
    ;; 5
    (vector
      "06000000 0c737368 2d757365 72617574 68"
      (& ctx)
      (& lim)
      "ServiceAccept")
    ;; 6
    (vector
      "07000000 02000000 01610000 0003ff00 80000000 01610000 0000"
      (& ctx)
      (& lim)
      "ExtInfo")
    ;; 7
    (vector
      "14000102 03040506 0708090a 0b0c0d0e 0f000000 2f637572 76653235 3531392d 73686132 35362c64 69666669 652d6865 6c6c6d61 6e2d6772 6f757031 342d7368 61323536 0000000b 7373682d 65643235 35313900 00000a61 65733132 382d6374 72000000 0a616573 3132382d 63747200 00000d68 6d61632d 73686132 2d323536 0000000d 686d6163 2d736861 322d3235 36000000 046e6f6e 65000000 046e6f6e 65000000 00000000 00010000 0000"
      (& ctx)
      (& lim)
      "KexInit")
    ;; KEXINIT
    (vector "15" (& ctx) (& lim) "NewKeys")
    ;; 21
    (vector "1e000000 00" (& ctx) (& lim) "EcdhInit")
    ;; 30
    (vector
      "1f000000 18000000 07737368 2d727361 00000003 01000100 00000200 80000000 03ff0080 00000017 0000000c 7273612d 73686132 2d323536 00000003 ff0080"
      (& ctx)
      (& lim)
      "EcdhReply")
    ;; 31
    (vector
      "32000000 02c3a500 00000e73 73682d63 6f6e6e65 6374696f 6e000000 09707562 6c69636b 65790000 00000c72 73612d73 6861322d 32353600 00001800 00000773 73682d72 73610000 00030100 01000000 020080"
      (& ctx)
      (& lim)
      "Probe")
    ;; 50
    (vector
      "32000000 02c3a500 00000e73 73682d63 6f6e6e65 6374696f 6e000000 09707562 6c69636b 65790100 00000c72 73612d73 6861322d 32353600 00001800 00000773 73682d72 73610000 00030100 01000000 02008000 00001700 00000c72 73612d73 6861322d 32353600 000003ff 0080"
      (& ctx)
      (& lim)
      "Signed")
    ;; 50
    (vector
      "32000000 01750000 000e7373 682d636f 6e6e6563 74696f6e 00000005 6f746865 72ff0080"
      (& ctx)
      (& lim)
      "OtherMethod")
    ;; 50
    (vector
      "33000000 12707562 6c69636b 65792c70 61737377 6f726401"
      (& ctx)
      (& lim)
      "UserauthFailure")
    ;; 51
    (vector "34" (& ctx) (& lim) "UserauthSuccess")
    ;; 52
    (vector "35000000 0368c3a9 00000002 656e" (& ctx) (& lim) "UserauthBanner")
    ;; 53
    (vector
      "3c000000 0c727361 2d736861 322d3235 36000000 18000000 07737368 2d727361 00000003 01000100 00000200 80"
      (& ctx)
      (& lim)
      "PublicKeyOk")
    ;; 60
    (vector
      "50000000 0d746370 69702d66 6f727761 72640100 0000096c 6f63616c 686f7374 00000000"
      (& ctx)
      (& lim)
      "TcpForward")
    ;; 80
    (vector
      "50000000 1463616e 63656c2d 74637069 702d666f 72776172 64010000 00096c6f 63616c68 6f737400 000000"
      (& ctx)
      (& lim)
      "CancelForward")
    ;; 80
    (vector
      "50000000 056f7468 657200ff 0080"
      (& ctx)
      (& lim)
      "OtherGlobalRequest")
    ;; 80
    (vector "51ff0080" (& ctx) (& lim) "GlobalSuccess")
    ;; 81
    (vector "51ffffff ff" (& forward) (& lim) "ForwardPort")
    ;; 81
    (vector "52" (& ctx) (& lim) "GlobalFailure")
    ;; 82
    (vector
      "5a000000 07736573 73696f6e fedcba98 ffffffff 00008000"
      (& ctx)
      (& lim)
      "Session")
    ;; 90
    (vector
      "5a000000 03783131 fedcba98 ffffffff 00008000 00000003 3a3a3100 000fa0"
      (& ctx)
      (& lim)
      "X11")
    ;; 90
    (vector
      "5a000000 0c646972 6563742d 74637069 70fedcba 98ffffff ff000080 00000000 01610000 00010000 00016200 000002"
      (& ctx)
      (& lim)
      "DirectTcp")
    ;; 90
    (vector
      "5a000000 0f666f72 77617264 65642d74 63706970 fedcba98 ffffffff 00008000 00000001 61000000 03000000 01620000 0004"
      (& ctx)
      (& lim)
      "ForwardedTcp")
    ;; 90
    (vector
      "5a000000 056f7468 6572fedc ba98ffff ffff0000 8000ff00 80"
      (& ctx)
      (& lim)
      "OtherChannelKind")
    ;; 90
    (vector
      "5bfedcba 98000000 07ffffff ff000080 00"
      (& ctx)
      (& lim)
      "OpenConfirmation")
    ;; 91
    (vector
      "5bfedcba 98000000 07ffffff ff000080 00ff0080"
      (& forward)
      (& lim)
      "OpenConfirmation")
    ;; 91
    (vector
      "5cfedcba 98000000 03000000 0368c3a9 00000002 656e"
      (& ctx)
      (& lim)
      "OpenFailure")
    ;; 92
    (vector "5dfedcba 98ffffff ff" (& ctx) (& lim) "WindowAdjust")
    ;; 93
    (vector "5efedcba 98000000 03ff0080" (& ctx) (& lim) "ChannelData")
    ;; 94
    (vector
      "5ffedcba 98ffffff ff000000 03ff0080"
      (& ctx)
      (& lim)
      "ExtendedData")
    ;; 95
    (vector "60fedcba 98" (& ctx) (& lim) "Eof")
    ;; 96
    (vector "61fedcba 98" (& ctx) (& lim) "Close")
    ;; 97
    (vector
      "62fedcba 98000000 07707479 2d726571 01000000 05787465 726d0000 00500000 00180000 00000000 00000000 000100"
      (& ctx)
      (& lim)
      "Pty")
    ;; pty-req
    (vector
      "62fedcba 98000000 07783131 2d726571 01000000 00124d49 542d4d41 4749432d 434f4f4b 49452d31 00000002 30310000 0000"
      (& ctx)
      (& lim)
      "X11Request")
    ;; x11-req
    (vector
      "62fedcba 98000000 03656e76 01000000 044c414e 47000000 03ff0080"
      (& ctx)
      (& lim)
      "Environment")
    ;; env
    (vector "62fedcba 98000000 05736865 6c6c01" (& ctx) (& lim) "Shell")
    ;; shell
    (vector
      "62fedcba 98000000 04657865 63010000 0003ff00 80"
      (& ctx)
      (& lim)
      "Exec")
    ;; exec
    (vector
      "62fedcba 98000000 09737562 73797374 656d0100 00000473 667470"
      (& ctx)
      (& lim)
      "Subsystem")
    ;; subsystem
    (vector
      "62fedcba 98000000 0d77696e 646f772d 6368616e 67650000 00005000 00001800 00000000 000000"
      (& ctx)
      (& lim)
      "WindowChange")
    ;; window-change
    (vector
      "62fedcba 98000000 08786f6e 2d786f66 660001"
      (& ctx)
      (& lim)
      "FlowControl")
    ;; xon-xoff
    (vector
      "62fedcba 98000000 06736967 6e616c00 00000004 5445524d"
      (& ctx)
      (& lim)
      "Signal")
    ;; signal
    (vector
      "62fedcba 98000000 0b657869 742d7374 61747573 00ffffff ff"
      (& ctx)
      (& lim)
      "ExitStatus")
    ;; exit-status
    (vector
      "62fedcba 98000000 0b657869 742d7369 676e616c 00000000 04544552 4d010000 000368c3 a9000000 02656e"
      (& ctx)
      (& lim)
      "ExitSignal")
    ;; exit-signal
    (vector
      "62fedcba 98000000 056f7468 657201ff 0080"
      (& ctx)
      (& lim)
      "OtherChannelRequest")
    ;; other
    (vector "63fedcba 98" (& ctx) (& lim) "ChannelSuccess")
    ;; 99
    (vector "64fedcba 98" (& ctx) (& lim) "ChannelFailure")
    ;; 100
    (vector "ffff0080" (& ctx) (& lim) "Unknown")
    ;; 255
    (vector "1eff0080" (& initial) (& lim) "Unknown")
    ;; 30
    (vector "1fff0080" (& initial) (& lim) "Unknown")
    ;; 31
    (vector "3cff0080" (& initial) (& lim) "Unknown")
    ;; 60
    ))

(define (malformed) : unit
  (let
    [ctx (ssh.Context true true true false false)]
    [initial (ssh.initial-context)]
    [lim (wire.default-limits)]
    (bad
      "01ffffff ff000000 0368c3a9 00000002 656eff"
      (& ctx)
      (& lim)
      wire.error-trailing)
    (bad "02000000 03ff0080 ff" (& ctx) (& lim) wire.error-trailing)
    (bad "03ffffff ffff" (& ctx) (& lim) wire.error-trailing)
    (bad
      "04010000 000368c3 a9000000 02656eff"
      (& ctx)
      (& lim)
      wire.error-trailing)
    (bad
      "05000000 0c737368 2d757365 72617574 68ff"
      (& ctx)
      (& lim)
      wire.error-trailing)
    (bad
      "06000000 0c737368 2d757365 72617574 68ff"
      (& ctx)
      (& lim)
      wire.error-trailing)
    (bad
      "07000000 02000000 01610000 0003ff00 80000000 01610000 0000ff"
      (& ctx)
      (& lim)
      wire.error-trailing)
    (bad
      "14000102 03040506 0708090a 0b0c0d0e 0f000000 2f637572 76653235 3531392d 73686132 35362c64 69666669 652d6865 6c6c6d61 6e2d6772 6f757031 342d7368 61323536 0000000b 7373682d 65643235 35313900 00000a61 65733132 382d6374 72000000 0a616573 3132382d 63747200 00000d68 6d61632d 73686132 2d323536 0000000d 686d6163 2d736861 322d3235 36000000 046e6f6e 65000000 046e6f6e 65000000 00000000 00010000 0000ff"
      (& ctx)
      (& lim)
      wire.error-trailing)
    (bad "15ff" (& ctx) (& lim) wire.error-trailing)
    (bad "1e000000 00ff" (& ctx) (& lim) wire.error-trailing)
    (bad
      "1f000000 18000000 07737368 2d727361 00000003 01000100 00000200 80000000 03ff0080 00000017 0000000c 7273612d 73686132 2d323536 00000003 ff0080ff"
      (& ctx)
      (& lim)
      wire.error-trailing)
    (bad
      "32000000 02c3a500 00000e73 73682d63 6f6e6e65 6374696f 6e000000 09707562 6c69636b 65790000 00000c72 73612d73 6861322d 32353600 00001800 00000773 73682d72 73610000 00030100 01000000 020080ff"
      (& ctx)
      (& lim)
      wire.error-trailing)
    (bad
      "32000000 02c3a500 00000e73 73682d63 6f6e6e65 6374696f 6e000000 09707562 6c69636b 65790100 00000c72 73612d73 6861322d 32353600 00001800 00000773 73682d72 73610000 00030100 01000000 02008000 00001700 00000c72 73612d73 6861322d 32353600 000003ff 0080ff"
      (& ctx)
      (& lim)
      wire.error-trailing)
    (bad
      "33000000 12707562 6c69636b 65792c70 61737377 6f726401 ff"
      (& ctx)
      (& lim)
      wire.error-trailing)
    (bad "34ff" (& ctx) (& lim) wire.error-trailing)
    (bad
      "35000000 0368c3a9 00000002 656eff"
      (& ctx)
      (& lim)
      wire.error-trailing)
    (bad
      "3c000000 0c727361 2d736861 322d3235 36000000 18000000 07737368 2d727361 00000003 01000100 00000200 80ff"
      (& ctx)
      (& lim)
      wire.error-trailing)
    (bad
      "50000000 0d746370 69702d66 6f727761 72640100 0000096c 6f63616c 686f7374 00000000 ff"
      (& ctx)
      (& lim)
      wire.error-trailing)
    (bad
      "50000000 1463616e 63656c2d 74637069 702d666f 72776172 64010000 00096c6f 63616c68 6f737400 000000ff"
      (& ctx)
      (& lim)
      wire.error-trailing)
    (bad "52ff" (& ctx) (& lim) wire.error-trailing)
    (bad
      "5a000000 07736573 73696f6e fedcba98 ffffffff 00008000 ff"
      (& ctx)
      (& lim)
      wire.error-trailing)
    (bad
      "5a000000 03783131 fedcba98 ffffffff 00008000 00000003 3a3a3100 000fa0ff"
      (& ctx)
      (& lim)
      wire.error-trailing)
    (bad
      "5a000000 0c646972 6563742d 74637069 70fedcba 98ffffff ff000080 00000000 01610000 00010000 00016200 000002ff"
      (& ctx)
      (& lim)
      wire.error-trailing)
    (bad
      "5a000000 0f666f72 77617264 65642d74 63706970 fedcba98 ffffffff 00008000 00000001 61000000 03000000 01620000 0004ff"
      (& ctx)
      (& lim)
      wire.error-trailing)
    (bad
      "5bfedcba 98000000 07ffffff ff000080 00ff"
      (& ctx)
      (& lim)
      wire.error-trailing)
    (bad
      "5cfedcba 98000000 03000000 0368c3a9 00000002 656eff"
      (& ctx)
      (& lim)
      wire.error-trailing)
    (bad "5dfedcba 98ffffff ffff" (& ctx) (& lim) wire.error-trailing)
    (bad "5efedcba 98000000 03ff0080 ff" (& ctx) (& lim) wire.error-trailing)
    (bad
      "5ffedcba 98ffffff ff000000 03ff0080 ff"
      (& ctx)
      (& lim)
      wire.error-trailing)
    (bad "60fedcba 98ff" (& ctx) (& lim) wire.error-trailing)
    (bad "61fedcba 98ff" (& ctx) (& lim) wire.error-trailing)
    (bad
      "62fedcba 98000000 07707479 2d726571 01000000 05787465 726d0000 00500000 00180000 00000000 00000000 000100ff"
      (& ctx)
      (& lim)
      wire.error-trailing)
    (bad
      "62fedcba 98000000 07783131 2d726571 01000000 00124d49 542d4d41 4749432d 434f4f4b 49452d31 00000002 30310000 0000ff"
      (& ctx)
      (& lim)
      wire.error-trailing)
    (bad
      "62fedcba 98000000 03656e76 01000000 044c414e 47000000 03ff0080 ff"
      (& ctx)
      (& lim)
      wire.error-trailing)
    (bad
      "62fedcba 98000000 05736865 6c6c01ff"
      (& ctx)
      (& lim)
      wire.error-trailing)
    (bad
      "62fedcba 98000000 04657865 63010000 0003ff00 80ff"
      (& ctx)
      (& lim)
      wire.error-trailing)
    (bad
      "62fedcba 98000000 09737562 73797374 656d0100 00000473 667470ff"
      (& ctx)
      (& lim)
      wire.error-trailing)
    (bad
      "62fedcba 98000000 0d77696e 646f772d 6368616e 67650000 00005000 00001800 00000000 000000ff"
      (& ctx)
      (& lim)
      wire.error-trailing)
    (bad
      "62fedcba 98000000 08786f6e 2d786f66 660001ff"
      (& ctx)
      (& lim)
      wire.error-trailing)
    (bad
      "62fedcba 98000000 06736967 6e616c00 00000004 5445524d ff"
      (& ctx)
      (& lim)
      wire.error-trailing)
    (bad
      "62fedcba 98000000 0b657869 742d7374 61747573 00ffffff ffff"
      (& ctx)
      (& lim)
      wire.error-trailing)
    (bad
      "62fedcba 98000000 0b657869 742d7369 676e616c 00000000 04544552 4d010000 000368c3 a9000000 02656eff"
      (& ctx)
      (& lim)
      wire.error-trailing)
    (bad "63fedcba 98ff" (& ctx) (& lim) wire.error-trailing)
    (bad "64fedcba 98ff" (& ctx) (& lim) wire.error-trailing)
    (bad
      "01ffffff ff000000 03eda080 00000002 656e"
      (& ctx)
      (& lim)
      f.error-utf8)
    (bad "04010000 0003eda0 80000000 02656e" (& ctx) (& lim) f.error-utf8)
    (bad "35000000 03eda080 00000002 656e" (& ctx) (& lim) f.error-utf8)
    (bad
      "5cfedcba 98000000 03000000 03eda080 00000002 656e"
      (& ctx)
      (& lim)
      f.error-utf8)
    (bad
      "62fedcba 98000000 0b657869 742d7369 676e616c 00000000 04544552 4d010000 0003eda0 80000000 02656e"
      (& ctx)
      (& lim)
      f.error-utf8)
    (bad
      "07000000 02000000 01610000 0003ff00 80000000 01610000 0000"
      (& initial)
      (& lim)
      f.error-context)
    (bad "07ffffff ff" (& ctx) (& lim) wire.error-too-many-names)
    (bad "07000000 32" (& ctx) (& lim) wire.error-truncated)
    (bad "02ffffff ff" (& ctx) (& lim) wire.error-length-range)
    (bad "33000000 04612c2c 6200" (& ctx) (& lim) wire.error-name-list)
    (bad
      "14000102 03040506 0708090a 0b0c0d0e 0f000000 2f637572 76653235 3531392d 73686132 35362c64 69666669 652d6865 6c6c6d61 6e2d6772 6f757031 342d7368 61323536 0000000b 7373682d 65643235 35313900 00000a61 65733132 382d6374 72000000 0a616573 3132382d 63747200 00000d68 6d61632d 73686132 2d323536 0000000d 686d6163 2d736861 322d3235 36000000 046e6f6e 65000000 046e6f6e 65000000 00000000 00010000 0001"
      (& ctx)
      (& lim)
      f.error-field)
    (bad
      "62fedcba 98000000 0d77696e 646f772d 6368616e 67650100 00005000 00001800 00000000 000000"
      (& ctx)
      (& lim)
      f.error-field)
    (bad
      "62fedcba 98000000 08786f6e 2d786f66 660101"
      (& ctx)
      (& lim)
      f.error-field)
    (bad
      "62fedcba 98000000 06736967 6e616c01 00000004 5445524d"
      (& ctx)
      (& lim)
      f.error-field)
    (bad
      "62fedcba 98000000 0b657869 742d7374 61747573 01ffffff ff"
      (& ctx)
      (& lim)
      f.error-field)
    (bad
      "62fedcba 98000000 0b657869 742d7369 676e616c 01000000 04544552 4d010000 000368c3 a9000000 02656e"
      (& ctx)
      (& lim)
      f.error-field)
    (bad
      "14000000 00000000 00000000 00000000 00000000 00"
      (& ctx)
      (& lim)
      f.error-field)
    (bad
      "3c000000 01610000 00150000 00077373 682d7273 61000000 01800000 000103"
      (& ctx)
      (& lim)
      wire.error-mpint-negative)
    (bad
      "3c000000 01610000 00160000 00077373 682d7273 61000000 02000100 00000103"
      (& ctx)
      (& lim)
      wire.error-mpint-noncanonical)
    (bad
      "3c000000 01610000 00320000 000b7373 682d6564 32353531 39000000 1f000000 00000000 00000000 00000000 00000000 00000000 00000000 00000000"
      (& ctx)
      (& lim)
      f.error-field)
    (bad
      "3c000000 01610000 00340000 000b7373 682d6564 32353531 39000000 20000000 00000000 00000000 00000000 00000000 00000000 00000000 00000000 0001"
      (& ctx)
      (& lim)
      wire.error-trailing)))

(define (preimages) : unit
  (let
    [ctx (ssh.initial-context)]
    [lim (wire.default-limits)]
    [probe
      (fx.hex
        "32000000 02c3a500 00000e73 73682d63 6f6e6e65 6374696f 6e000000 09707562 6c69636b 65790000 00000c72 73612d73 6861322d 32353600 00001800 00000773 73682d72 73610000 00030100 01000000 020080")]
    [v (buf.as-bytes (& probe))]
    [sig (fx.hex "0000000c 7273612d 73686132 2d323536 00000003 ff0080")]
    [sid (fx.hex "00fe00")]
    (match (ssh.decode v (& ctx) (& lim))
      [(Frame (UserauthRequest (Probe fields)))
        (let
          [prefix (payload (ssh.signed-prefix (& fields) v (& lim)))]
          [pv (buf.as-bytes (& prefix))]
          [preimage
            (payload (ssh.signing-data (buf.as-bytes (& sid)) pv (& lim)))]
          [full (payload (ssh.finish-signed pv (buf.as-bytes (& sig)) (& lim)))]
          (fx.assert-bytes
            pv
            "32000000 02c3a500 00000e73 73682d63 6f6e6e65 6374696f 6e000000 09707562 6c69636b 65790100 00000c72 73612d73 6861322d 32353600 00001800 00000773 73682d72 73610000 00030100 01000000 020080"
            "TRUE prefix")
          (fx.assert-bytes
            (buf.as-bytes (& preimage))
            "00000003 00fe0032 00000002 c3a50000 000e7373 682d636f 6e6e6563 74696f6e 00000009 7075626c 69636b65 79010000 000c7273 612d7368 61322d32 35360000 00180000 00077373 682d7273 61000000 03010001 00000002 0080"
            "signing bytes")
          (fx.assert-bytes
            (buf.as-bytes (& full))
            "32000000 02c3a500 00000e73 73682d63 6f6e6e65 6374696f 6e000000 09707562 6c69636b 65790100 00000c72 73612d73 6861322d 32353600 00001800 00000773 73682d72 73610000 00030100 01000000 02008000 00001700 00000c72 73612d73 6861322d 32353600 000003ff 0080"
            "signed request")
          (match (ssh.finish-signed
            pv
            (buf.bytes-slice-view (buf.as-bytes (& sig)) 0 (- sig.len 1))
            (& lim))
            [(EncodeError _) unit]
            [_ (test.assert-true false "truncated signature")]))]
      [_ (test.assert-true false "probe expected")])
    (let
      [noncanonical
        (fx.hex
          "32000000 02c3a500 00000e73 73682d63 6f6e6e65 6374696f 6e000000 09707562 6c69636b 6579ff00 00000c72 73612d73 6861322d 32353600 00001800 00000773 73682d72 73610000 00030100 01000000 02008000 00001700 00000c72 73612d73 6861322d 32353600 000003ff 0080")]
      [nv (buf.as-bytes (& noncanonical))]
      (roundtrip nv (& ctx) (& lim))
      (match (ssh.decode nv (& ctx) (& lim))
        [(Frame (UserauthRequest (Signed _ prefix _)))
          (fx.assert-bytes
            (wire.span-bytes nv (& prefix))
            "32000000 02c3a500 00000e73 73682d63 6f6e6e65 6374696f 6e000000 09707562 6c69636b 6579ff00 00000c72 73612d73 6861322d 32353600 00001800 00000773 73682d72 73610000 00030100 01000000 020080"
            "received signed bytes")]
        [_ (test.assert-true false "signed expected")]))))

(define (fuzz) : unit
  (let
    [ctx (ssh.Context true true true false false)]
    [lim (fx.small-limits)]
    [state : i64 123]
    (for [number (iterator.range 0 256)]
      (for [body-size (iterator.range 0 9)]
        (let
          [data (wire.push-byte (buf.new) number)]
          (for [_ (iterator.range 0 body-size)]
            (set! state (fx.lcg state))
            (set! data (wire.push-byte data (% (shr state 12) 256))))
          (let
            [v (buf.as-bytes (& data))]
            (match (ssh.decode v (& ctx) (& lim))
              [(Malformed e)
                (test.assert-true
                  (and (>= e.offset 0) (<= e.offset data.len))
                  "error in bounded view")]
              [_ (roundtrip v (& ctx) (& lim))])))))))

(define (bytes [result : blob.EncodedBlob]) : buf.ByteBuf
  (match result
    [(Bytes data) data]
    [(BlobError e)
      (test.assert-i64-eq e.code 0 "blob encoder")
      (buf.new)]))

(define (blobs) : unit
  (let
    [lim (wire.default-limits)]
    ;; RFC 8032 section 7.1, test 1, using RFC 8709 SSH envelopes.
    [key
      (fx.hex
        "d75a980182b10ab7d54bfed3c964073a0ee172f3daa62325af021a68f707511a")]
    [sig
      (fx.hex
        "e5564300c360ac729086e2cc806e828a84877f1eb8e5d974d873e065224901555fb8821590a33bacc61e39701cf9b46bd25bf5f0595bbe24655141438e7a100b")]
    [name : String "ssh-ed25519"]
    [public (bytes (blob.encode-ed25519 (buf.as-bytes (& key)) (& lim)))]
    [signature
      (bytes
        (blob.encode-signature
          (buf.str-as-bytes (& name))
          (buf.as-bytes (& sig))
          (& lim)))]
    [e (fx.hex "010001")]
    [n (fx.hex "80112233")]
    [rsa
      (bytes
        (blob.encode-rsa (buf.as-bytes (& e)) (buf.as-bytes (& n)) (& lim)))]
    (fx.assert-bytes
      (buf.as-bytes (& rsa))
      "00000007 7373682d727361 00000003 010001 00000005 0080112233"
      "RSA sign padding")
    (match (blob.key-blob
      (buf.as-bytes (& public))
      (& (wire.SshSpan 0 public.len))
      (& lim))
      [(Key k)
        (match k.key
          [(Ed25519 q) (test.assert-i64-eq q.start 19 "public key offset")]
          [_ (test.assert-true false "ed25519")])]
      [_ (test.assert-true false "key blob")])
    (match (blob.signature-blob
      (buf.as-bytes (& signature))
      (& (wire.SshSpan 0 signature.len))
      (& lim))
      [(Signature s)
        (test.assert-true
          (fx.bytes-eq?
            (wire.span-bytes (buf.as-bytes (& signature)) (& s.signature))
            (buf.as-bytes (& sig)))
          "exact signature")]
      [_ (test.assert-true false "signature blob")])
    (for [i (iterator.range 0 signature.len)]
      (match (blob.signature-blob
        (buf.as-bytes (& signature))
        (& (wire.SshSpan 0 i))
        (& lim))
        [(InvalidSignature _) unit]
        [_ (test.assert-true false "signature truncation")]))))

(define (transcript) : unit
  (let
    [ctx (ssh.initial-context)]
    [lim (wire.default-limits)]
    [data
      (fx.hex
        "14 00 01 02 03 04 05 06 07 08 09 0a 0b 0c 0d 0e 0f 00 00 00 2f 63 75 72 76 65 32 35 35 31 39 2d 73 68 61 32 35 36 2c 64 69 66 66 69 65 2d 68 65 6c 6c 6d 61 6e 2d 67 72 6f 75 70 31 34 2d 73 68 61 32 35 36 00 00 00 0b 73 73 68 2d 65 64 32 35 35 31 39 00 00 00 0a 61 65 73 31 32 38 2d 63 74 72 00 00 00 0a 61 65 73 31 32 38 2d 63 74 72 00 00 00 0d 68 6d 61 63 2d 73 68 61 32 2d 32 35 36 00 00 00 0d 68 6d 61 63 2d 73 68 61 32 2d 32 35 36 00 00 00 04 6e 6f 6e 65 00 00 00 04 6e 6f 6e 65 00 00 00 00 00 00 00 00 fa 00 00 00 00")]
    [v (buf.as-bytes (& data))]
    (match (ssh.decode v (& ctx) (& lim))
      [(Frame (KexInit init))
        (test.assert-true init.first-follows "guess bit")
        (test.assert-true
          (fx.bytes-eq? (wire.span-bytes v (& init.raw)) v)
          "original KEXINIT including noncanonical TRUE")
        (let
          [kex (array-ref init.lists 0)]
          (test.assert-i64-eq (array-length kex.names) 2 "ordered list")
          (test.assert-true
            (wire.span-equals?
              v
              (& (array-ref kex.names 0))
              "curve25519-sha256")
            "preferred algorithm"))]
      [_ (test.assert-true false "KEXINIT")])))

(define (private-signature) : unit
  (let
    [name : String "vendor@example"]
    [lim (wire.default-limits)]
    [suffix (fx.hex "ff00")]
    [encoded
      (bytes
        (blob.encode-signature
          (buf.str-as-bytes (& name))
          (buf.as-bytes (& suffix))
          (& lim)))]
    (fx.assert-bytes
      (buf.as-bytes (& encoded))
      "0000000e 76656e646f72406578616d706c65 ff00"
      "private signature format")
    (match (blob.signature-blob
      (buf.as-bytes (& encoded))
      (& (wire.SshSpan 0 encoded.len))
      (& lim))
      [(Signature sig)
        (test.assert-i64-eq sig.signature.count 2 "opaque signature suffix")]
      [_ (test.assert-true false "private signature")])))

(define (boundaries) : unit
  (let
    [ctx (ssh.Context true true true false false)]
    [lim (fx.small-limits)]
    [v (fx.hex "5d ffffffff ffffffff")]
    (match (ssh.decode (buf.as-bytes (& v)) (& ctx) (& lim))
      [(Frame (WindowAdjust 4294967295 4294967295)) unit]
      [_ (test.assert-true false "window width")])
    (let
      [ext
        (fx.hex "07 00000002 00000001 61 00000002 ff00 00000001 61 00000000")]
      (match (ssh.decode (buf.as-bytes (& ext)) (& ctx) (& lim))
        [(Frame (ExtInfo body))
          (let
            [cursor body]
            [source (buf.as-bytes (& ext))]
            (test.assert-i64-eq cursor.count 2 "duplicate count")
            (match (kex.next-extension! (&mut cursor) source (& lim))
              [(Entry first)
                (test.assert-true
                  (wire.span-equals? source (& first.name) "a")
                  "first name")
                (fx.assert-bytes
                  (wire.span-bytes source (& first.value))
                  "ff00"
                  "first value")]
              [_ (test.assert-true false "first extension")])
            (match (kex.next-extension! (&mut cursor) source (& lim))
              [(Entry second)
                (test.assert-true
                  (wire.span-equals? source (& second.name) "a")
                  "duplicate name")
                (test.assert-i64-eq second.value.count 0 "present empty value")]
              [_ (test.assert-true false "second extension")])
            (match (kex.next-extension! (&mut cursor) source (& lim))
              [(End) unit]
              [_ (test.assert-true false "exact extension end")]))]
        [_ (test.assert-true false "extension order")]))
    (let
      [unknown (fx.hex "ff ff0080")]
      (match (ssh.decode (buf.as-bytes (& unknown)) (& ctx) (& lim))
        [(UnknownMessage 255 body)
          (fx.assert-bytes
            (wire.span-bytes (buf.as-bytes (& unknown)) (& body))
            "ff0080"
            "unknown body")]
        [_ (test.assert-true false "unknown classification")]))
    (match (ssh.encode
      (& (ssh.Unknown 21 (wire.SshSpan 0 0)))
      (buf.as-bytes (& v))
      (& ctx)
      (& lim))
      [(EncodeError _) unit]
      [_ (test.assert-true false "known number as unknown")])
    (match (ssh.encode
      (& (ssh.Ignore (wire.SshSpan 9223372036854775807 1)))
      (buf.as-bytes (& v))
      (& ctx)
      (& lim))
      [(EncodeError _) unit]
      [_ (test.assert-true false "span overflow")])
    (set! lim.max-packet-length v.len)
    (roundtrip (buf.as-bytes (& v)) (& ctx) (& lim))
    (set! lim.max-packet-length (- v.len 1))
    (match (ssh.decode (buf.as-bytes (& v)) (& ctx) (& lim))
      [(Malformed e)
        (test.assert-i64-eq e.code wire.error-length-range "payload cap")]
      [_ (test.assert-true false "over payload cap")])
    (set! lim.max-packet-length 128)
    (set! lim.max-string-bytes 1)
    (bad "02 00000002 ff00" (& ctx) (& lim) wire.error-length-range)
    (let
      [r (wire.packet-reader-new (wire.default-limits) (SshFrameAesGcm))]
      (match (ssh.next-clear! (&mut r) (buf.as-bytes (& v)) (& ctx))
        [(PacketError e)
          (test.assert-i64-eq e.code f.error-context "sealed bytes")]
        [_ (test.assert-true false "sealed reader")]))))

(define (extension-errors) : unit
  (let
    [ctx (ssh.Context true true true false false)]
    [lim (wire.default-limits)]
    [empty (fx.hex "07 00000000")]
    (roundtrip (buf.as-bytes (& empty)) (& ctx) (& lim))
    (bad "07 ffffffff" (& ctx) (& lim) wire.error-too-many-names)
    (bad
      "07 00000002 00000001 61 00000000"
      (& ctx)
      (& lim)
      wire.error-truncated)
    (bad "07 00000001 00000006 6162636465" (& ctx) (& lim) wire.error-truncated)
    (bad
      "07 00000001 00000001 61 00000002 ff"
      (& ctx)
      (& lim)
      wire.error-truncated)
    (bad "07 00000000 ff" (& ctx) (& lim) wire.error-trailing)
    (bad
      "07 00000001 00000001 61 00000000 ff"
      (& ctx)
      (& lim)
      wire.error-trailing)
    (bad "07 00000001 00000001 2c 00000000" (& ctx) (& lim) f.error-field)
    (let
      [spans
        (array
          (wire.SshSpan -1 9)
          (wire.SshSpan 0 -1)
          (wire.SshSpan 1 9223372036854775807)
          (wire.SshSpan 6 0))]
      (for [i (iterator.range 0 4)]
        (let
          [cursor (kex.Extensions 1 (array-ref spans i))]
          [v (buf.as-bytes (& empty))]
          (match (kex.next-extension! (&mut cursor) v (& lim))
            [(Invalid e)
              (test.assert-i64-eq
                e.code
                wire.error-length-range
                "reader source span")]
            [_ (test.assert-true false "invalid reader source span accepted")])
          (match (ssh.encode (& (ssh.ExtInfo cursor)) v (& ctx) (& lim))
            [(EncodeError e)
              (test.assert-i64-eq
                e.code
                wire.error-length-range
                "encoder source span")]
            [_ (test.assert-true false "invalid encoder source span accepted")]))))))

(define (extension-count) : unit
  (let
    [ctx (ssh.Context true true true false false)]
    [lim (wire.default-limits)]
    [ext (fx.hex "07 00001000")]
    [entry (fx.hex "00000001 61 00000000")]
    (for [i (iterator.range 0 4096)]
      (set! ext (buf.append-bytes ext (buf.as-bytes (& entry)))))
    (let
      [v (buf.as-bytes (& ext))]
      (roundtrip v (& ctx) (& lim))
      (set! lim.max-packet-length ext.len)
      (let
        [m (message (ssh.decode v (& ctx) (& lim)))]
        (set! lim.max-packet-length (- ext.len 1))
        (match (ssh.encode (& m) v (& ctx) (& lim))
          [(EncodeError e)
            (test.assert-i64-eq
              e.code
              wire.error-too-many-names
              "extension count budget")]
          [_ (test.assert-true false "over extension count budget")])))))

;; The modes string starts at payload offset 41 after the empty terminal
;; name and four dimensions. Expected offsets use the same origin on encode.
(define (pty-modes [field : String] [code : i64] [offset : i64]) : unit
  (let
    [ctx (ssh.initial-context)]
    [lim (wire.default-limits)]
    [header
      (fx.hex
        "62 00000000 00000007 7074792d726571 00 00000000 00000000 00000000 00000000 00000000")]
    [suffix (fx.hex field)]
    [data (buf.append-bytes header (buf.as-bytes (& suffix)))]
    [v (buf.as-bytes (& data))]
    (if (= code 0)
      (roundtrip v (& ctx) (& lim))
      (let
        [body
          (ch.Pty (wire.SshSpan 0 0) 0 0 0 0 (wire.SshSpan 41 (- data.len 41)))]
        (match (ssh.decode v (& ctx) (& lim))
          [(Malformed e)
            (test.assert-i64-eq e.code code "invalid modes")
            (test.assert-i64-eq e.offset offset "mode error position")]
          [_ (test.assert-true false "malformed modes decoded")])
        (match (ssh.encode
          (& (ssh.ChannelRequest 0 false body))
          v
          (& ctx)
          (& lim))
          [(EncodeError e)
            (test.assert-i64-eq e.code code "invalid outgoing modes")
            (test.assert-i64-eq e.offset offset "outgoing mode error position")]
          [_ (test.assert-true false "malformed modes encoded")])))))

(define (signed-error-offset [start : i64]) : unit
  (let
    [ctx (ssh.initial-context)]
    [lim (wire.default-limits)]
    [prefix (fx.hex "32 00000001 ff")]
    [source
      (buf.append-bytes
        (buf.from-array (__tl_make-array u8 start))
        (buf.as-bytes (& prefix)))]
    [empty (wire.SshSpan 0 0)]
    [p (auth.PublicKeyFields empty empty empty empty)]
    [req (auth.Signed p (wire.SshSpan start prefix.len) empty)]
    (match (ssh.encode
      (& (ssh.UserauthRequest req))
      (buf.as-bytes (& source))
      (& ctx)
      (& lim))
      [(EncodeError e)
        (test.assert-i64-eq e.code f.error-utf8 "invalid signed username")
        (test.assert-i64-eq e.offset 5 "signed username payload offset")]
      [_ (test.assert-true false "invalid signed prefix encoded")])))

(define (main) : i64
  (vectors)
  (malformed)
  (preimages)
  (blobs)
  (private-signature)
  (transcript)
  (boundaries)
  (extension-count)
  (extension-errors)
  (pty-modes "0000000b 01 ffffffff 9f 01020304 00" 0 0)
  (pty-modes "00000000" wire.error-truncated 41)
  (pty-modes "00000004 9f 112233" wire.error-truncated 42)
  (pty-modes "00000005 01 00000000" wire.error-truncated 46)
  (pty-modes "00000002 00 ff" wire.error-trailing 42)
  (pty-modes "00000004 a0 01 ff 00" 0 0)
  (pty-modes "00000001 ff" 0 0)
  (signed-error-offset 0)
  (signed-error-offset 7)
  (fuzz)
  42)