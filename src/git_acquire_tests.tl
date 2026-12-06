;; Offline coordinator tests: scripted upload-pack transcripts drive ref
;; selection, negotiated-capability checks, pack verification, tag peeling,
;; typed events and checkout publication through one retained stage owner.
(import git_acquire_core as acquire)
(import git_checkout_materialize_core as materialize)
(import git_checkout_materialize_tests as fixture)
(import git_checkout_plan_core as plan)
(import git_object_core as git)
(import git_pack_fixtures as pack_fixture)
(import git_pkt_line_core as pkt)
(import git_protocol_core as proto)
(import git_protocol_tests as wire_fixture)
(import stdlib.byte_buf as bytes)
(import stdlib.fs)
(import stdlib.fs_rooted as rooted)
(import stdlib.io)
(import stdlib.iterator)
(import stdlib.str_cat)
(import stdlib.string)

;; Git-generated packs contain two independent commits and two nested tags.
;; Only the selected commit's tree contains typelisp.pkg.
(define (commit-id [wide : bool]) : String
  (if wide
    "54d49cf684d6666c10e4fabed2871c51ffb7f4ddd7d48f806af6221712daf22d"
    "9f0157d1d0d1434a2b3648d79e8f3db90b5e8a98"))

(define (tag-id [wide : bool]) : String
  (if wide
    "c7669f2dae958c15c452361daa75abaa632f70c51ca7dde5fe404a6907196463"
    "57608d2cb69f3969f114c3d5c2cbf36747abeaa5"))

(define (other-id [wide : bool]) : String
  (if wide
    "99cf25084ae5675c28a6a2ccdb8ef0096da4eb87a470f062e33acf2b3ab013c4"
    "5b5058656bb063dc79a7aaaaea85830c5acdd351"))

(define (blob-id [wide : bool]) : String
  (if wide
    "cdfae4f0e0a1141b68d4c1b043f84702ca542b1d47e52d6b02297abf47a27084"
    "f2a397dd1d7c795a79bb5c573d8afd41a5de528e"))

(define (full-pack [wide : bool]) : String
  (if wide
    "5041434b00000002000000089f0b789c95cb410ac3201005d0bda7705f28a333890a2574d57b68fcd240242599408edf454fd0dddb3cdd01eb46f6ae6527083978ae22235c642ebe0491d23827a929f2208c2a25a55a3c094920efd2909dc9a7beb7ddbe964bcf1df6d17e78e2cafdb3e2ae3874b22944a6e089ec8d88c8cc5bef8b2afe8ee6c08a5951cd172078398a910c789c95cb410a83400c05d0fd9c62f68592c9d4894291ae7a0f13ff50416bd1081ebf8b9ea0bbb779be0151b349976b61e63689a82abac64693d424985021a65ba6945a4d102d6a560ad7445545091c86c35feb169fd3e9c78678af3f3c700ecb67c6d5b17b1f3b69330913c50b1151b075592677fc1dc3f1de31c31c63f80216833b51c809789c25cb410ac2301005d07d4e317b412663621a1071e53da6e94f50949638857a7b91eedee6cde313c50880608a257baf81a570518f98b94a293e41721c431debc0fe8c205935444d3a09ab4e292039fb2e20d3e64c1bcdaba1ffd5d0e9fed86ceda04bdd71c3a6efe585a3e16357ca69387112663a30333bb7e71f2e552f3fcb09789c25cbcd0ac2300c00e07b9fa27741d2d8a51d8878f23dda261913f7c38c30df5e64b7eff22df529cd7c1739f64d294726226a01246aa9c29853685d50ad492333278e59335051420c292017456467df557c5ba669346765f0e33ccbf6d7209b7f8cbb7d36f1573d7097bd4ceb4bce266fbbf93ee50b2404f0270000e78efc03b0c9302ea403789c3334303033315128a92c48cdc92c2ed02bc84e6738fbebc987070b45a433ae1cdce0fcc39de95488b6acfb53dd6c26cdaafdee8b0a5a002c7d1621b401789cd328484cce4e4c4f55504acbac28292d4a55d2e4020048e80693f50316321fa14e7a723d446e1833b2b744bf3a94d983543ed4b99db20404702195a1789c013500caff34323231303036343420756e73656c656374656400ec7df333a4441eb595284beaf7a19ea4ed01b84a1083f63c663b8059a3c41c17189215f3b001789c2bcd2b4ecd494d2e494d5148cbcc49e5020036f405f709a449853f33e731c49225ca81489b952f874470184fe027da88308e046485dc"
    "5041434b0000000200000008970a789c95cb3b0ac3301005c05ea7d83e10d6b2be1042aadc63919e88c1c2415e838f9fc2274837cde8004824db183c7b57929d5ab0ce356ed5494e129347982aa2afd5c8a19f6dd07b39f518a047bbf0c229fdbbe2aed8f54939a699a365a61b33b3295bef8b2afe8e66c78aa2a8e60710743405990a789c95cb4d0ac3201006d0bda7705f2893d48c0a2574957bf8f34903b12966841cbf8b9ca0bbb779d2003d396f23b361068ae721e4385a9ec8140a3ea6e472363458a34297f7def4b29ed21bf4b35c78e10cf5bbe12e3864d6deba07d99148df888854da6b5d45f07754fd7360431264f50381f034eac008789c25cbc10ac2300c00d07bbf22776164ed661a10f1e47fa4592c8ab2d16530ff5e64b777797379993a60ce8a7d4cdaf344312b6b398f65204b2291479d84991839f8773170a9c1a5c2bcb9b5bfaa35b83f77df9ac1e571e066bb7c96b7756eab5f812927a488082744c4108efc03fbde2788c308789c25cbc10ac2300c00d07bbf227741d2b5b3098878f23fda351d15bb8d1a61febdc86eeff2d6f49449810bda31649b315bef7c1c92bb78ca81858acb89318d4291c9e8771398d6d6aa1a8d33d46591fed72c1d1e75d74f17b8960377d963db5e725679eb0d3890c33020c20911d19823ff00989028dca802789c3334303033315128a92c48cdc92c2ed02bc84e67f8b478fa5dd99acaa8cadd31e1b65d7f1d97de0bea03002d1e10feb401789cd328484cce4e4c4f55504acbac28292d4a55d2e4020048e80693a602789c3334303033315128cd2b4ecd494d2e494d61d0562a2cf19cea25fc734786cd718ba7bf6ad47ccd01f3e10e42b001789c2bcd2b4ecd494d2e494d5148cbcc49e5020036f405f775b5e89e6ef67ac8573dde7d69f30295b8b06afa"))

(define transcript : (Array String 3)
  (make-array String 3))
(define outbound : (Array String 2)
  (make-array String 2))
(define round-index : i64
  0)
(define offset : i64
  0)
(define rounds : i64
  0)
(define read-count : i64
  0)

(define (read-from [wire : (& str)] [max-bytes : i64]) : acquire.Input
  (let
    [remaining (- (string.string-length wire) offset)]
    (cond
      [(= remaining 0)
        (if (= round-index rounds)
          (End)
          (ReadFailed))]
      [else
        (let
          [size
            (if (< remaining 7)
              remaining
              (if (< max-bytes 7)
                max-bytes
                7))]
          [chunk (string.substring wire offset size)]
          (+= offset size)
          (Chunk chunk))])))

(define (read-chunk [max-bytes : i64]) : acquire.Input
  (+= read-count 1)
  (read-from (& (array-ref transcript round-index)) max-bytes))

(define (write-chunk [request : (& str)]) : bool
  (fixture.require (< round-index rounds) "unexpected upload request")
  (fixture.require
    (= offset (string.string-length (& (array-ref transcript round-index))))
    "request preceded response boundary")
  (fixture.require
    (string.eq request (& (array-ref outbound round-index)))
    "unexpected upload request bytes")
  (+= round-index 1)
  (set! offset 0)
  true)

(define script : acquire.Wire
  (acquire.Wire read-chunk write-chunk fixture-continue))

(define (fixture-continue) : bool
  true)

(define (packets [hex : (& str)]) : String
  (let
    [body (fixture.decode-hex hex)]
    [raw (bytes.bytes-to-string (bytes.as-bytes (& body)))]
    [size (string.string-length (& raw))]
    [out : String ""]
    (for [part (iterator.range 0 (/ (+ size 63) 64))]
      (let
        [start (* part 64)]
        [count
          (if (< (- size start) 64)
            (- size start)
            64)]
        (set!
          out
          (str_cat.str-cat
            out
            (wire_fixture.gp-band 1 (string.substring (& raw) start count))))))
    (str_cat.str-cat out (pkt.git-pkt-flush))))

(define (reset [count : i64]) : unit
  (set! rounds count)
  (set! round-index 0)
  (set! offset 0)
  (set! read-count 0))

(define (v2
  [wide : bool]
  [boundary : (& str)]
  [prefix : (& str)]
  [ref-lines : String]
  [want : (& str)]
  [body : (& str)]) : unit
  (reset 2)
  (let
    [shallow (> (string.string-length boundary) 0)]
    [format
      (if wide
        "sha256"
        "sha1")]
    [format-line
      (wire_fixture.gp-line
        (str_cat.str-cat "object-format=" (string.copy (& format))))]
    [ls-prefix
      (if (= (string.string-length prefix) 0)
        ""
        (wire_fixture.gp-line
          (str_cat.str-cat "ref-prefix " (string.copy prefix))))]
    (set!
      (array-ref transcript 0)
      (str_cat.str-cat
        (wire_fixture.gp-line "version 2")
        (wire_fixture.gp-line "ls-refs=unborn")
        (wire_fixture.gp-line
          (if shallow
            "fetch=shallow"
            "fetch"))
        (string.copy (& format-line))
        (pkt.git-pkt-flush)))
    (set!
      (array-ref outbound 0)
      (str_cat.str-cat
        (wire_fixture.gp-line "command=ls-refs")
        (string.copy (& format-line))
        (pkt.git-pkt-delim)
        (wire_fixture.gp-line "peel")
        (wire_fixture.gp-line "symrefs")
        (wire_fixture.gp-line "unborn")
        ls-prefix
        (pkt.git-pkt-flush)))
    (set!
      (array-ref transcript 1)
      (str_cat.str-cat ref-lines (pkt.git-pkt-flush)))
    (set!
      (array-ref outbound 1)
      (str_cat.str-cat
        (wire_fixture.gp-line "command=fetch")
        format-line
        (pkt.git-pkt-delim)
        (wire_fixture.gp-line (str_cat.str-cat "want " (string.copy want)))
        (if shallow
          (wire_fixture.gp-line "deepen 1")
          "")
        (wire_fixture.gp-line "done")
        (pkt.git-pkt-flush)))
    (set!
      (array-ref transcript 2)
      (str_cat.str-cat
        (if shallow
          (str_cat.str-cat
            (wire_fixture.gp-line "shallow-info")
            (wire_fixture.gp-line
              (str_cat.str-cat "shallow " (string.copy boundary)))
            (pkt.git-pkt-delim))
          "")
        (wire_fixture.gp-line "packfile")
        (packets body)))))

(define (ref-line [id : String] [name : String]) : String
  (wire_fixture.gp-line (str_cat.str-cat id " " name)))

(define (legacy [tip : (& str)] [want : (& str)] [permission : String]) : unit
  (reset 1)
  (set!
    (array-ref transcript 0)
    (str_cat.str-cat
      (wire_fixture.gp-line
        (str_cat.str-cat
          (string.copy tip)
          " refs/heads/main"
          (wire_fixture.gp-byte 0)
          "side-band-64k"
          permission))
      (pkt.git-pkt-flush)))
  (set!
    (array-ref outbound 0)
    (str_cat.str-cat
      (wire_fixture.gp-line
        (str_cat.str-cat "want " (string.copy want) " side-band-64k"))
      (pkt.git-pkt-flush)
      (wire_fixture.gp-line "done")))
  (set!
    (array-ref transcript 1)
    (str_cat.str-cat
      (wire_fixture.gp-line "NAK")
      (packets (& (full-pack false))))))

;; --- events ------------------------------------------------------------------
(define events : (Array i64 8)
  (make-array i64 8))
(define event-count : i64
  0)
(define negotiated-deepen : bool
  false)

;; When set, the CheckoutStaged observer replaces the stage name under it.
(define substitute-in : String
  "")

(define (event-code [event : (& acquire.Event)]) : i64
  (match event
    [(Resolve _) 1]
    [(Negotiate _ _ deepen)
      (set! negotiated-deepen deepen)
      2]
    [(PackReceived bytes)
      (if (> bytes 0)
        3
        -3)]
    [(PackVerified objects)
      (if (> objects 0)
        4
        -4)]
    [(CheckoutStaged entries)
      (if (> entries 0)
        5
        -5)]
    [(Published) 6]))

(define (substitute! [parent : (& str)]) : unit
  (fixture.require-io
    (fs.try-rename
      (& (fixture.child parent "stage"))
      (& (fixture.child parent "moved"))))
  (fixture.require-io (fs.try-mkdir (& (fixture.child parent "stage")))))

(define (record [event : acquire.Event]) : unit
  (let
    [code (event-code (& event))]
    (when (< event-count 8) (set! (array-ref events event-count) code))
    (+= event-count 1)
    (when
      (and (= code 5) (> (string.string-length (& substitute-in)) 0))
      (substitute! (& substitute-in)))))

(define (clear-events) : unit
  (set! event-count 0)
  (set! negotiated-deepen false))

;; The recorded codes, in order, equal `expected`, one decimal digit each.
(define (require-events [expected : i64] [count : i64] [message : String]) : unit
  (let
    [value : i64 0]
    (for [i (iterator.range 0 count)]
      (when (< i 8) (set! value (+ (* value 10) (array-ref events i)))))
    (fixture.require (and (= event-count count) (= value expected)) message)))

;; --- acquisition -------------------------------------------------------------
(define (run-acquire [pin : (& git.GitRevSelector)] [limits : acquire.Limits]) : acquire.ResultVerified
  (clear-events)
  (acquire.acquire pin (& (acquire.Any)) (& script) limits record))

(define (obtain [pin : git.GitRevSelector]) : acquire.Verified
  (match (run-acquire (& pin) (acquire.default-limits))
    [(Ok source)
      (fixture.require (= round-index rounds) "finished without all writes")
      (require-events 1234 4 "acquisition events")
      source]
    [(Err (Protocol error)) (io.panic (wire_fixture.gp-error-name (& error)))]
    [(Err (ObjectVerification)) (io.panic "commit or tag verification failed")]
    [(Err (Capability _)) (io.panic "negotiated capabilities rejected")]
    [(Err (Transport)) (io.panic "script transport failed")]
    [(Err (InvalidPin)) (io.panic "script pin rejected")]
    [(Err (InvalidLimits)) (io.panic "script limits rejected")]
    [(Err (Pack _)) (io.panic "script pack rejected")]
    [(Err _) (io.panic "scripted acquisition failed")]))

(define (commit-is? [source : (& source acquire.Verified)] [hex : (& str)]) : bool
  (let
    [id : (& source git.GitObjectId)
      (git.git-verified-commit-id (acquire.verified-commit source))]
    (string.eq (& id.hex) hex)))

(define (require-failure [result : acquire.ResultVerified] [message : String]) : acquire.Error
  (match result
    [(Ok _) (io.panic message)]
    [(Err error)
      (fixture.require (= event-count 0) "events after a failed resolution")
      error]))

;; --- checkout ----------------------------------------------------------------
(define (publish [source : (& acquire.Verified)] [path : (& str)]) : acquire.ResultCheckout
  (clear-events)
  (with
    ([root (rooted.open-root path rooted.never-cancelled) rooted.drop-directory])
    (fixture.require
      (rooted.ok? (rooted.directory-status (& root)).operation)
      "open checkout parent")
    (let
      [result
        (acquire.checkout!
          source
          (& root)
          "stage"
          (& root)
          "tree"
          (plan.v1-limits)
          rooted.never-cancelled
          (materialize.Options false)
          record)]
      (fixture.require
        (rooted.ok? (rooted.close-directory! (&mut root)))
        "close checkout parent")
      result)))

(define (remove-tree [path : (& str)]) : unit
  (fixture.require-io
    (fs.try-remove-file (& (fixture.child path "typelisp.pkg"))))
  (fixture.require-io (fs.try-remove-dir path)))

(define (verify-checkout [source : (& acquire.Verified)]) : String
  (let
    [path (fixture.temp "." "git-acquire")]
    [tree (fixture.child (& path) "tree")]
    [inventory
      (match (publish source (& path))
        [(Ok bytes) bytes]
        [(Err _) (io.panic "verified checkout failed")])]
    (require-events 56 2 "checkout events")
    (fixture.check-file
      (& (fixture.child (& tree) "typelisp.pkg"))
      "(package \"fixture\")\n"
      false)
    (fixture.check-absent (& (fixture.child (& tree) "unselected")))
    (fixture.check-absent (& (fixture.child (& path) "stage")))
    (remove-tree (& tree))
    (fixture.require-io (fs.try-remove-dir (& path)))
    inventory))

(define (canonical [wide : bool]) : unit
  (let
    [body (full-pack wide)]
    [id (commit-id wide)]
    [tag (tag-id wide)]
    [branch "refs/heads/main"]
    [outer "refs/tags/outer"]
    [light "refs/tags/light"]
    (v2
      wide
      (& id)
      (& branch)
      (str_cat.str-cat
        (ref-line (other-id wide) "refs/heads/main-extra")
        (ref-line (string.copy (& id)) (string.copy (& branch)))
        (ref-line (other-id wide) "refs/tags/main"))
      (& id)
      (& body))
    (let
      [source (obtain (git.Branch (string.copy (& branch))))]
      [negotiated (acquire.verified-negotiated (& source))]
      (fixture.require negotiated-deepen "depth-one fetch event")
      (fixture.require negotiated.deepen "depth-one fetch negotiated")
      (fixture.require
        (=
          (git.git-object-id-bytes (fixture.format-for wide))
          (git.git-object-id-bytes
            (proto.git-protocol-format-copy (& negotiated.format))))
        "negotiated object format")
      (fixture.require (commit-is? (& source) (& id)) "branch canonical ID")
      (let
        [inventory (verify-checkout (& source))]
        (v2
          wide
          ""
          (& outer)
          (wire_fixture.gp-line
            (str_cat.str-cat
              (string.copy (& tag))
              " "
              (string.copy (& outer))
              " peeled:"
              (string.copy (& id))))
          (& tag)
          (& body))
        (let
          [nested (obtain (git.GitRevSelector.Tag outer))]
          (fixture.require (not negotiated-deepen) "full fetch event")
          (fixture.require (commit-is? (& nested) (& id)) "nested tag commit")
          (let
            [nested-inventory (verify-checkout (& nested))]
            (fixture.require
              (string.eq (& inventory) (& nested-inventory))
              "nested tag inventory differs"))))
      (v2
        wide
        ""
        (& light)
        (ref-line (string.copy (& id)) (string.copy (& light)))
        (& id)
        (& body))
      (fixture.require
        (commit-is? (& (obtain (git.GitRevSelector.Tag light))) (& id))
        "lightweight tag commit")
      (v2 wide "" "" (ref-line (string.copy (& id)) "HEAD") (& id) (& body))
      (fixture.require
        (commit-is? (& (obtain (git.ExactId (string.copy (& id))))) (& id))
        "advertised exact commit"))))

(define (capabilities [wide : bool]) : unit
  (let
    [body (full-pack wide)]
    [id (commit-id wide)]
    [branch "refs/heads/main"]
    [other : git.GitObjectFormat
      (if wide
        (Sha1)
        (Sha256))]
    (v2
      wide
      ""
      (& branch)
      (ref-line (string.copy (& id)) (string.copy (& branch)))
      (& id)
      (& body))
    (clear-events)
    (match (require-failure
      (acquire.acquire
        (& (git.Branch (string.copy (& branch))))
        (& (acquire.Exactly other))
        (& script)
        (acquire.default-limits)
        record)
      "expected format mismatch accepted")
      [(Capability (FormatMismatch)) unit]
      [_ (io.panic "expected format mismatch error")])
    (fixture.require (= round-index 1) "format mismatch triggered fetch")
    (v2
      wide
      ""
      (& branch)
      (ref-line (string.copy (& id)) (string.copy (& branch)))
      (& id)
      (& body))
    (clear-events)
    (match (acquire.acquire
      (& (git.Branch (string.copy (& branch))))
      (& (acquire.Exactly (fixture.format-for wide)))
      (& script)
      (acquire.default-limits)
      record)
      [(Ok _) (require-events 1234 4 "expected format events")]
      [(Err _) (io.panic "matching expected format rejected")])
    (v2 wide "" "" (ref-line (string.copy (& id)) "HEAD") (& id) (& body))
    (match (require-failure
      (run-acquire
        (& (git.ExactId (commit-id (not wide))))
        (acquire.default-limits))
      "other-width exact pin accepted")
      [(Capability (FormatMismatch)) unit]
      [_ (io.panic "other-width exact pin error")])
    (fixture.require (= round-index 1) "other-width pin triggered fetch")
    (v2
      wide
      (& (other-id wide))
      (& branch)
      (ref-line (string.copy (& id)) (string.copy (& branch)))
      (& id)
      (& body))
    (clear-events)
    (match (run-acquire
      (& (git.Branch (string.copy (& branch))))
      (acquire.default-limits))
      [(Err (Capability (UnexpectedShallow))) unit]
      [_ (io.panic "shallow boundary at another commit accepted")])
    (require-events 123 3 "events before shallow rejection")
    ;; A second boundary fails on arrival, before any pack byte is received.
    (v2
      wide
      (& id)
      (& branch)
      (ref-line (string.copy (& id)) (string.copy (& branch)))
      (& id)
      (& body))
    (set!
      (array-ref transcript 2)
      (str_cat.str-cat
        (wire_fixture.gp-line "shallow-info")
        (wire_fixture.gp-line (str_cat.str-cat "shallow " (string.copy (& id))))
        (wire_fixture.gp-line
          (str_cat.str-cat "shallow " (string.copy (& (other-id wide)))))
        (pkt.git-pkt-delim)
        (wire_fixture.gp-line "packfile")
        (packets (& body))))
    (clear-events)
    (match (run-acquire
      (& (git.Branch (string.copy (& branch))))
      (acquire.default-limits))
      [(Err (Capability (UnexpectedShallow))) unit]
      [_ (io.panic "second shallow boundary accepted")])
    (require-events 12 2 "events before second shallow rejection")))

(define (failures) : unit
  (let
    [body (full-pack false)]
    [id (commit-id false)]
    [branch "refs/heads/main"]
    [pin (git.Branch (string.copy (& branch)))]
    [row (ref-line (string.copy (& id)) (string.copy (& branch)))]
    (v2
      false
      ""
      (& branch)
      (str_cat.str-cat
        (string.copy (& row))
        (ref-line (other-id false) (string.copy (& branch))))
      (& id)
      (& body))
    (match (run-acquire (& pin) (acquire.default-limits))
      [(Err (Protocol (DuplicateRef))) unit]
      [_ (io.panic "ambiguous advertisement accepted")])
    (fixture.require (= round-index 1) "ambiguous ref triggered fetch")
    (v2
      false
      ""
      (& branch)
      (wire_fixture.gp-line "unborn refs/heads/main")
      (& id)
      (& body))
    (match (run-acquire (& pin) (acquire.default-limits))
      [(Err (Unborn)) unit]
      [_ (io.panic "unborn pin accepted")])
    (v2 false "" (& branch) (string.copy (& row)) (& id) (& body))
    (let
      [limits (acquire.default-limits)]
      (set! limits.max-wire-bytes 10)
      (match (run-acquire (& pin) limits)
        [(Err (WireLimit)) unit]
        [_ (io.panic "wire limit not enforced")]))
    (v2 false "" (& branch) (string.copy (& row)) (& id) (& body))
    (let
      [limits (acquire.default-limits)]
      (set! limits.pack.max-entries 0)
      (match (run-acquire (& pin) limits)
        [(Err (Pack (EntryLimit))) unit]
        [_ (io.panic "pack limit not enforced")]))
    (v2
      false
      ""
      (& branch)
      (string.copy (& row))
      (& id)
      (& (pack_fixture.host-thin false)))
    (match (run-acquire (& pin) (acquire.default-limits))
      [(Err (Pack (IncompleteDeltaGraph))) unit]
      [_ (io.panic "external REF_DELTA base accepted")])
    (v2 false "" (& branch) (string.copy (& row)) (& id) (& body))
    (let
      [final : String (string.copy (& (array-ref transcript 2)))]
      (set! (array-ref transcript 2) (str_cat.str-cat final "0000")))
    (match (run-acquire (& pin) (acquire.default-limits))
      [(Err (Protocol (TrailingBytes))) unit]
      [_ (io.panic "trailing bytes accepted")])
    (let
      [tag (tag-id false)]
      [selector (git.GitRevSelector.Tag "refs/tags/outer")]
      (v2
        false
        ""
        "refs/tags/outer"
        (wire_fixture.gp-line
          (str_cat.str-cat
            (string.copy (& tag))
            " refs/tags/outer peeled:"
            (other-id false)))
        (& tag)
        (& body))
      (match (run-acquire (& selector) (acquire.default-limits))
        [(Err (InvalidPeel)) unit]
        [_ (io.panic "incorrect advertised peel accepted")])
      (v2
        false
        ""
        "refs/tags/outer"
        (ref-line (string.copy (& tag)) "refs/tags/outer")
        (& tag)
        (& body))
      (let
        [limits (acquire.default-limits)]
        (set! limits.objects.max-peel-depth 1)
        (match (run-acquire (& selector) limits)
          [(Err (ObjectVerification)) unit]
          [_ (io.panic "tag depth limit not enforced")])))))

(define (legacy-exact) : unit
  (let
    [id (commit-id false)]
    [pin (git.ExactId (string.copy (& id)))]
    (legacy (& (other-id false)) (& id) " allow-reachable-sha1-in-want")
    (fixture.require
      (commit-is? (& (obtain (git.ExactId (string.copy (& id))))) (& id))
      "allowed legacy exact commit")
    (legacy (& (other-id false)) (& id) " allow-any-sha1-in-want")
    (match (run-acquire (& pin) (acquire.default-limits))
      [(Err (Unadvertised)) unit]
      [_ (io.panic "allow-any authorized exact want")])
    (fixture.require (= round-index 0) "unauthorized exact ID triggered fetch")
    (reset 0)
    (match (run-acquire (& (git.ExactId "abcdef")) (acquire.default-limits))
      [(Err (InvalidPin)) unit]
      [_ (io.panic "abbreviated exact pin accepted")])
    (fixture.require (= read-count 0) "invalid pin read transport")))

(define (delta-packs [wide : bool]) : unit
  (let
    [id (pack_fixture.host-commit-id wide)]
    [bodies (array (pack_fixture.host-ofs wide) (pack_fixture.host-ref wide))]
    (for [i (iterator.range 0 2)]
      (v2
        wide
        ""
        ""
        (ref-line (string.copy (& id)) "refs/heads/main")
        (& id)
        (& (array-ref bodies i)))
      (fixture.require
        (commit-is? (& (obtain (git.ExactId (string.copy (& id))))) (& id))
        "internal delta pack commit"))))

(define (checkout-rejections) : unit
  (let
    [body (full-pack false)]
    [other (other-id false)]
    [blob (blob-id false)]
    [tag (tag-id false)]
    [branch "refs/heads/main"]
    [pin (git.Branch (string.copy (& branch)))]
    (v2
      false
      ""
      (& branch)
      (ref-line (string.copy (& blob)) (string.copy (& branch)))
      (& blob)
      (& body))
    (match (run-acquire (& pin) (acquire.default-limits))
      [(Err (WrongKind)) unit]
      [_ (io.panic "blob branch target accepted")])
    (v2
      false
      ""
      ""
      (ref-line (string.copy (& tag)) "refs/tags/outer")
      (& tag)
      (& body))
    (let
      [exact-tag (git.ExactId (string.copy (& tag)))]
      (match (run-acquire (& exact-tag) (acquire.default-limits))
        [(Err (WrongKind)) unit]
        [_ (io.panic "tag exact target accepted")]))
    (v2
      false
      ""
      (& branch)
      (str_cat.str-cat
        (wire_fixture.gp-line
          (str_cat.str-cat
            (string.copy (& other))
            " refs/heads/main symref-target:refs/heads/alias"))
        (wire_fixture.gp-line
          (str_cat.str-cat
            (string.copy (& other))
            " refs/heads/alias symref-target:refs/heads/main")))
      (& other)
      (& body))
    (match (run-acquire (& pin) (acquire.default-limits))
      [(Err (SymbolicRef)) unit]
      [_ (io.panic "symbolic branch cycle accepted")])
    (fixture.require (= round-index 1) "symbolic alias triggered fetch")
    (v2
      false
      ""
      (& branch)
      (ref-line (string.copy (& other)) (string.copy (& branch)))
      (& other)
      (& body))))

(define (publication) : unit
  (let
    [id (commit-id false)]
    [branch "refs/heads/main"]
    (v2
      false
      ""
      (& branch)
      (ref-line (string.copy (& id)) (string.copy (& branch)))
      (& id)
      (& (full-pack false)))
    (let
      [source (obtain (git.Branch (string.copy (& branch))))]
      [path (fixture.temp "." "git-acquire-occupied")]
      (fixture.require-io (fs.try-mkdir (& (fixture.child (& path) "tree"))))
      (match (publish (& source) (& path))
        [(Err (Publish result))
          (match result.operation
            [(AlreadyExists) unit]
            [_ (io.panic "occupied publication outcome")])]
        [_ (io.panic "publication replaced an existing entry")])
      (require-events 5 1 "events of an occupied publication")
      (fixture.check-absent (& (fixture.child (& path) "stage/typelisp.pkg")))
      (fixture.check-absent (& (fixture.child (& path) "tree/typelisp.pkg")))
      (fixture.require-io
        (fs.try-remove-dir (& (fixture.child (& path) "tree"))))
      (fixture.require-io (fs.try-remove-dir (& path)))
      ;; Linux publication compares the stage name with the retained owner.
      ;; Windows renames through the owner, so the name cannot be swapped.
      (cfg
        linux
        (let
          [swapped (fixture.temp "." "git-acquire-swapped")]
          (set! substitute-in (string.copy (& swapped)))
          (match (publish (& source) (& swapped))
            [(Err (Publish _)) unit]
            [_ (io.panic "substituted stage name published")])
          (set! substitute-in "")
          (require-events 5 1 "events of a substituted publication")
          (fixture.check-absent (& (fixture.child (& swapped) "tree")))
          (fixture.check-file
            (& (fixture.child (& swapped) "moved/typelisp.pkg"))
            "(package \"fixture\")\n"
            false)
          (remove-tree (& (fixture.child (& swapped) "moved")))
          (fixture.require-io
            (fs.try-remove-dir (& (fixture.child (& swapped) "stage"))))
          (fixture.require-io (fs.try-remove-dir (& swapped))))
        unit))))

(define (run) : i64
  (canonical false)
  (canonical true)
  (capabilities false)
  (capabilities true)
  (delta-packs false)
  (delta-packs true)
  (legacy-exact)
  (failures)
  (checkout-rejections)
  (publication)
  42)