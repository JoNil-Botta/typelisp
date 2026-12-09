;; ssh_sources over a disposable home: known_hosts selection and size caps,
;; credential discovery order, opening credentials under the passphrase
;; policy, and explicit enrollment.
(import stdlib.byte_buf as buf)
(import stdlib.crypto_secret as secret)
(import stdlib.io)
(import stdlib.iterator)
(import stdlib.local_ipc as ipc)
(import stdlib.ssh_agent as agent)
(import stdlib.time)
(import stdlib.ssh_private_key as private_key)
(import stdlib.ssh_sources as sources)
(import stdlib.str_cat)
(import stdlib.string)
(import stdlib.test)
(import stdlib.tests.ssh_sources_home as home)

(include-str clear-key "stdlib/tests/fixtures/openssh-private-key/clear.txt")
(include-str encrypted-key "stdlib/tests/fixtures/openssh-private-key/encrypted.txt")

;: Passphrase callbacks so far.
(define prompts : i64
  0)

;: The key name the last callback received.
(define prompted : String
  "")

;: Count the prompt and decline it.
(define (decline [name : String]) : private_key.Passphrase
  (+= prompts 1)
  (set! prompted name)
  (Declined))

;: Count the prompt and supply the encrypted fixture's passphrase.
(define (supply [name : String]) : private_key.Passphrase
  (+= prompts 1)
  (set! prompted name)
  (match (secret.bytes-from-bytes (buf.str-as-bytes "fixture") 7)
    [(SecretBytesOk passphrase) (Supplied passphrase)]
    [(SecretBytesErr _) (io.panic "passphrase allocation")]))

;: A non-interactive policy over `root` with a short connection allowance.
(define (quiet [root : (& str)]) : sources.Policy
  (let
    [p (sources.policy root "git" false decline)]
    (set! p.connect-ms 5000)
    p))

;: What the known_hosts source yields: its length or the failure label.
(define (known-hosts-text [p : (& sources.Policy)]) : String
  (match (sources.known-hosts p)
    [(KnownHostsLoaded bytes)
      (str_cat.str-cat "loaded " (string.int->string (buf.len (& bytes))))]
    [(KnownHostsFailed why) (sources.failure-label (& why))]))

;: The candidates in order, as text.
(define (candidate-text [p : (& sources.Policy)]) : String
  (let
    [found (sources.candidates p)]
    [out : String ""]
    (for [c (& found)]
      (set!
        out
        (str_cat.str-cat
          out
          (match c
            [(AgentAt _) "agent"]
            [(KeyAt index) (sources.key-name index)])
          " ")))
    out))

;: An agent endpoint that does not exist.
(define (absent-agent) : String
  (cfg
    windows
    "\\\\.\\pipe\\typelisp-no-ssh-agent"
    "/nonexistent/typelisp-agent.sock"))

;: The monotonic clock in ms.
(define (now) : i64
  (match (time.monotonic-ms)
    [(OkTimeMs ms) ms]
    [_ (io.panic "monotonic clock")]))

;: What opening a candidate yields now: its kind or the failure label.
(define (open-text [p : (& sources.Policy)] [c : (& sources.Candidate)]) : String
  (match (sources.open-candidate p c (now))
    [(AgentOpened connection)
      (ipc.cleanup-local-ipc-connection connection)
      "agent"]
    [(KeyOpened key)
      (private_key.close-key key)
      "Ed25519 key"]
    [(RsaKeyOpened key)
      (private_key.close-rsa-key key)
      "RSA key"]
    [(NotOpened why) (sources.failure-label (& why))]))

;: Open `<root>/.ssh/id_ed25519` under `p`.
(define (open-ed25519 [p : (& sources.Policy)]) : String
  (let
    [c (sources.KeyAt 0)]
    (open-text p (& c))))

(test
  ssh-sources-known-hosts-selection
  (let
    [root (home.temp-home)]
    [p (quiet (& root))]
    (test.assert-owned-string-eq
      (known-hosts-text (& p))
      "loaded 0"
      "a missing default file is an empty source")
    (home.put!
      (& root)
      "known_hosts"
      (buf.str-as-bytes "host ssh-ed25519 AAAA\n"))
    (test.assert-owned-string-eq
      (known-hosts-text (& p))
      "loaded 22"
      "the default file")
    (set! p.known-hosts (home.ssh-file (& root) "known_hosts.override"))
    (test.assert-owned-string-eq
      (known-hosts-text (& p))
      "known_hosts override: missing"
      "a missing override fails without its path")
    (home.put!
      (& root)
      "known_hosts.override"
      (buf.str-as-bytes "0123456789abcdef"))
    (set! p.max-known-hosts-bytes 16)
    (test.assert-owned-string-eq
      (known-hosts-text (& p))
      "loaded 16"
      "the override replaces the default file, read up to its cap")
    (set! p.max-known-hosts-bytes 15)
    (test.assert-owned-string-eq
      (known-hosts-text (& p))
      "known_hosts override: too large"
      "one byte past the cap")
    (home.remove-home! (& root))
    (test.assert-owned-string-eq
      (known-hosts-text (& (quiet "")))
      "loaded 0"
      "no home is an empty source")))

(test
  ssh-sources-candidate-order
  (let
    [root (home.temp-home)]
    [p (quiet (& root))]
    (test.assert-owned-string-eq (candidate-text (& p)) "" "an empty home")
    (home.put! (& root) "id_rsa" (buf.str-as-bytes "x"))
    (test.assert-owned-string-eq
      (candidate-text (& p))
      "id_rsa "
      "id_rsa alone")
    (home.put! (& root) "id_ed25519" (buf.str-as-bytes "x"))
    (test.assert-owned-string-eq
      (candidate-text (& p))
      "id_ed25519 id_rsa "
      "Ed25519 before RSA")
    (set! p.auth-sock (absent-agent))
    (test.assert-owned-string-eq
      (candidate-text (& p))
      "agent id_ed25519 id_rsa "
      "the agent first")
    (let
      [long : String ""]
      (for [_ (iterator.range 0 300)]
        (set! long (str_cat.str-cat long "a")))
      (set! p.auth-sock long)
      (test.assert-owned-string-eq
        (candidate-text (& p))
        "id_ed25519 id_rsa "
        "an invalid SSH_AUTH_SOCK is skipped"))
    (home.remove-home! (& root))
    (test.assert-owned-string-eq (candidate-text (& (quiet ""))) "" "no home")))

(test
  ssh-sources-open-candidates
  (let
    [root (home.temp-home)]
    [p (quiet (& root))]
    [agent-at
      (match (agent.endpoint (& (absent-agent)))
        [(Endpoint e) (sources.AgentAt e)]
        [_ (io.panic "agent endpoint")])]
    (test.assert-owned-string-eq
      (open-text (& p) (& agent-at))
      "SSH agent unavailable"
      "an agent that cannot be reached")
    (test.assert-owned-string-eq
      (open-ed25519 (& p))
      "id_ed25519: missing"
      "a key file that went away")
    (home.put! (& root) "id_ed25519" (buf.str-as-bytes (& clear-key)))
    (test.assert-owned-string-eq
      (open-ed25519 (& p))
      "Ed25519 key"
      "a clear key")
    (home.put! (& root) "id_ed25519" (buf.str-as-bytes "not a key"))
    (test.assert-owned-string-eq
      (open-ed25519 (& p))
      "id_ed25519: internal-corrupt"
      "a damaged key names only the key file")
    (home.remove-home! (& root))))

(test
  ssh-sources-passphrase-policy
  (let
    [root (home.temp-home)]
    [p (quiet (& root))]
    (home.put! (& root) "id_ed25519" (buf.str-as-bytes (& encrypted-key)))
    (set! prompts 0)
    (test.assert-owned-string-eq
      (open-ed25519 (& p))
      "id_ed25519: encrypted key needs an interactive passphrase"
      "non-interactive names the locked key")
    (test.assert-i64-eq prompts 0 "non-interactive never prompts")
    (set! p.interactive true)
    (test.assert-owned-string-eq
      (open-ed25519 (& p))
      "id_ed25519: encrypted key needs an interactive passphrase"
      "a declined prompt")
    (test.assert-i64-eq prompts 1 "one prompt")
    (test.assert-string-eq (& prompted) "id_ed25519" "the prompt names the key")
    (set! p.passphrase supply)
    (test.assert-owned-string-eq
      (open-ed25519 (& p))
      "Ed25519 key"
      "a supplied passphrase unlocks the key")
    (test.assert-i64-eq prompts 2 "one more prompt")
    (home.remove-home! (& root))))

;: The outcome of enrolling `[127.0.0.1]:2222` with `token`, as text.
(define (enroll-text [p : (& sources.Policy)] [token : (& str)]) : String
  (match (sources.enroll! p token "ssh-ed25519" "AAAAC3Nz")
    [(Enrolled) "enrolled"]
    [(NotEnrolled why) (sources.failure-label (& why))]))

(test
  ssh-sources-enrollment-is-explicit
  (let
    [root (home.temp-home)]
    [p (quiet (& root))]
    [f "[127.0.0.1]:2222"]
    (test.assert-owned-string-eq
      (enroll-text (& p) f)
      "host key enrollment not enabled"
      "non-interactive")
    (set! p.interactive true)
    (test.assert-owned-string-eq
      (enroll-text (& p) f)
      "host key enrollment not enabled"
      "interactive without the opt-in")
    (set! p.interactive false)
    (set! p.enroll true)
    (test.assert-owned-string-eq
      (enroll-text (& p) f)
      "host key enrollment not enabled"
      "the opt-in alone in a non-interactive run")
    (test.assert-owned-string-eq
      (home.contents (& root) "known_hosts")
      ""
      "nothing written")
    (set! p.interactive true)
    (home.put! (& root) "known_hosts" (buf.str-as-bytes "a b c"))
    (test.assert-owned-string-eq
      (enroll-text (& p) f)
      "enrolled"
      "interactive with the opt-in")
    (test.assert-owned-string-eq
      (home.contents (& root) "known_hosts")
      "a b c\n[127.0.0.1]:2222 ssh-ed25519 AAAAC3Nz\n"
      "one line appended on its own line")
    (test.assert-owned-string-eq
      (enroll-text (& p) "")
      "host key enrollment failed"
      "an empty enrollment field")
    (set! p.known-hosts (home.ssh-file (& root) "known_hosts.override"))
    (test.assert-owned-string-eq
      (enroll-text (& p) f)
      "enrolled"
      "into the override")
    (test.assert-owned-string-eq
      (home.contents (& root) "known_hosts.override")
      "[127.0.0.1]:2222 ssh-ed25519 AAAAC3Nz\n"
      "a new override file")
    (home.remove-home! (& root))))