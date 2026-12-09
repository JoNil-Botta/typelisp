;; ssh_sources over a disposable home: known_hosts selection and size caps,
;; credential discovery order, the passphrase policy and explicit enrollment.
;; Logins target a closed loopback port, so a credential that unlocks reports
;; the failed TCP connect and one that does not never dials.
(import stdlib.byte_buf as buf)
(import stdlib.crypto_secret as secret)
(import stdlib.io)
(import stdlib.iterator)
(import stdlib.ssh_client as ssh)
(import stdlib.ssh_known_hosts as hosts)
(import stdlib.ssh_known_hosts_parse as parse)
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

;: A closed loopback port's endpoint.
(define (closed-port) : ssh.Endpoint
  (ssh.Endpoint "git" "127.0.0.1" (parse.KnownHostsHostName) 1))

;: The login failure label, or "logged in".
(define (login-text [p : (& sources.Policy)]) : String
  (let
    [endpoint (closed-port)]
    (match (sources.login (& endpoint) p)
      [(LoggedIn live)
        (ssh.close-session live)
        "logged in"]
      [(LoginFailed why) (sources.failure-label (& why))])))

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
  ssh-sources-credential-fallback
  (let
    [root (home.temp-home)]
    [p (quiet (& root))]
    (test.assert-owned-string-eq
      (login-text (& p))
      "no SSH agent or default key file"
      "nothing to try")
    (set! p.auth-sock (absent-agent))
    (test.assert-owned-string-eq
      (login-text (& p))
      "SSH agent unavailable"
      "an agent that cannot be reached")
    (home.put! (& root) "id_ed25519" (buf.str-as-bytes (& clear-key)))
    (test.assert-owned-string-eq
      (login-text (& p))
      "TCP connect failed"
      "an unreachable agent falls back to the key file")
    (home.remove-home! (& root))))

(test
  ssh-sources-passphrase-policy
  (let
    [root (home.temp-home)]
    [p (quiet (& root))]
    (home.put! (& root) "id_ed25519" (buf.str-as-bytes (& encrypted-key)))
    (set! prompts 0)
    (test.assert-owned-string-eq
      (login-text (& p))
      "id_ed25519: encrypted key needs an interactive passphrase"
      "non-interactive names the locked key")
    (test.assert-i64-eq prompts 0 "non-interactive never prompts")
    (set! p.interactive true)
    (test.assert-owned-string-eq
      (login-text (& p))
      "id_ed25519: encrypted key needs an interactive passphrase"
      "a declined prompt")
    (test.assert-i64-eq prompts 1 "one prompt")
    (test.assert-string-eq (& prompted) "id_ed25519" "the prompt names the key")
    (set! p.passphrase supply)
    (test.assert-owned-string-eq
      (login-text (& p))
      "TCP connect failed"
      "a supplied passphrase unlocks the key")
    (test.assert-i64-eq prompts 2 "one more prompt")
    (home.remove-home! (& root))))

;: An Unknown-host refusal for `[127.0.0.1]:2222`.
(define (unknown-host) : sources.Failure
  (LoginRefused
    (HostNotTrusted
      (ssh.HostTrust
        (Unknown
          (hosts.Enrollment
            "[127.0.0.1]:2222"
            "ssh-ed25519"
            "AAAAC3Nz"
            "guidance"))
        "SHA256:x"))))

;: The enrollment outcome, as text.
(define (enroll-text [p : (& sources.Policy)] [f : (& sources.Failure)]) : String
  (match (sources.enroll! p f)
    [(Enrolled) "enrolled"]
    [(NotEnrolled why) (sources.failure-label (& why))]))

(test
  ssh-sources-enrollment-is-explicit
  (let
    [root (home.temp-home)]
    [p (quiet (& root))]
    [f (unknown-host)]
    (test.assert-owned-string-eq
      (enroll-text (& p) (& f))
      "host key enrollment not enabled"
      "non-interactive")
    (set! p.interactive true)
    (test.assert-owned-string-eq
      (enroll-text (& p) (& f))
      "host key enrollment not enabled"
      "interactive without the opt-in")
    (set! p.interactive false)
    (set! p.enroll true)
    (test.assert-owned-string-eq
      (enroll-text (& p) (& f))
      "host key enrollment not enabled"
      "the opt-in alone in a non-interactive run")
    (test.assert-owned-string-eq
      (home.contents (& root) "known_hosts")
      ""
      "nothing written")
    (set! p.interactive true)
    (home.put! (& root) "known_hosts" (buf.str-as-bytes "a b c"))
    (test.assert-owned-string-eq
      (enroll-text (& p) (& f))
      "enrolled"
      "interactive with the opt-in")
    (test.assert-owned-string-eq
      (home.contents (& root) "known_hosts")
      "a b c\n[127.0.0.1]:2222 ssh-ed25519 AAAAC3Nz\n"
      "one line appended on its own line")
    (test.assert-owned-string-eq
      (enroll-text (& p) (& (sources.DialFailed)))
      "host key enrollment failed"
      "only an Unknown host enrolls")
    (set! p.known-hosts (home.ssh-file (& root) "known_hosts.override"))
    (test.assert-owned-string-eq
      (enroll-text (& p) (& f))
      "enrolled"
      "into the override")
    (test.assert-owned-string-eq
      (home.contents (& root) "known_hosts.override")
      "[127.0.0.1]:2222 ssh-ed25519 AAAAC3Nz\n"
      "a new override file")
    (home.remove-home! (& root))))