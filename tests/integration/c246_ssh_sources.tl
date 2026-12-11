;# git_ssh_login_core logins with ssh_sources over loopback TCP (#11020): the
;# process environment selects the home and agent, an unreachable agent falls
;# back to the key files, an RSA `id_rsa` is discovered and unlocked before
;# dialing, and a dial or transport failure stops the login without trying
;# the next credential.
(import stdlib.byte_buf as buf)
(import stdlib.env)
(import stdlib.io)
(import stdlib.net)
(import stdlib.net.ip)
(cfg linux (import stdlib.net_linux as sockets))
(cfg windows (import stdlib.net_windows as sockets))
(import stdlib.ssh_client as ssh)
(import stdlib.ssh_known_hosts_parse as parse)
(import stdlib.ssh_sources as sources)
(import git_ssh_login_core as ssh_login)
(import stdlib.string)
(import stdlib.tests.ssh_sources_home as home)

(include-str clear-key "stdlib/tests/fixtures/openssh-private-key/clear.txt")
(include-str rsa-key "stdlib/tests/fixtures/openssh-private-key/rsa2048-clear.txt")

;: Bind a listener on an ephemeral loopback port.
(define (listen) : net.TcpListener
  (match (net.socket-addr-v4 (ip.ipv4 127 0 0 1) 0)
    [(Address loopback)
      (match (net.tcp-listener-bind
        (sockets.adapter)
        loopback
        (net.default-limits))
        [(ListenerOk listener) listener]
        [(ListenerError _) (io.panic "loopback bind")])]
    [(AddressError _) (io.panic "loopback address")]))

;: The bound port of a listener.
(define (port-of [listener : (&mut net.TcpListener)]) : i64
  (match (net.tcp-listener-local-address! listener)
    [(Address local) (net.socket-addr-port local)]
    [(AddressError _) (io.panic "loopback port")]))

;: The login failure label at a loopback port, or "logged in".
(define (login-text [port : i64] [p : (& sources.Policy)]) : String
  (let
    [endpoint
      (ssh.Endpoint
        (string.copy (& p.user))
        "127.0.0.1"
        (parse.KnownHostsHostName)
        port)]
    (match (ssh_login.login (& endpoint) p)
      [(LoggedIn live)
        (ssh.close-session live)
        "logged in"]
      [(LoginFailed why) (ssh_login.failure-label (& why))])))

;: Fail with both texts unless they are equal.
(define (expect [actual : String] [expected : (& str)]) : unit
  (unless
    (string.eq (& actual) expected)
    (io.eprintln "got: {}" actual)
    (io.panic (string.copy expected))))

;: HOME, SSH_AUTH_SOCK and USER select the policy's sources.
(define (check-environment [root : (& str)]) : unit
  (let
    [agent-sock
      (cfg
        windows
        "\\\\.\\pipe\\typelisp-no-ssh-agent"
        "/nonexistent/typelisp-agent.sock")]
    (unless
      (and
        (env.set! (cfg windows "USERPROFILE" "HOME") root)
        (env.set! "SSH_AUTH_SOCK" agent-sock)
        (env.unset! (cfg windows "USERNAME" "USER")))
      (io.panic "environment setup"))
    (let
      [p (sources.from-environment false sources.no-passphrase)]
      (expect (string.copy (& p.home)) root)
      (expect (string.copy (& p.auth-sock)) agent-sock)
      (expect (string.copy (& p.user)) "git")
      (unless
        (= (array-length (sources.candidates (& p))) 2)
        (io.panic "the agent and id_rsa are the candidates")))))

;: An unreachable agent falls back to `id_rsa`, which unlocks; the silent
;: peer's deadline then stops the login.
(define (check-rsa-silent) : unit
  (let
    [listener (listen)]
    [port (port-of (&mut listener))]
    [p (sources.from-environment false sources.no-passphrase)]
    (set! p.connect-ms 500)
    (expect (login-text port (& p)) "timed out")
    (net.cleanup-tcp-listener listener)))

;: With nothing usable the last failure is reported; an unreachable agent
;: falls back to the key file.
(define (check-fallback) : unit
  (let
    [root (home.temp-home)]
    [p (sources.policy (& root) "git" false sources.no-passphrase)]
    (set! p.connect-ms 5000)
    (expect (login-text 1 (& p)) "no SSH agent or default key file")
    (set!
      p.auth-sock
      (cfg
        windows
        "\\\\.\\pipe\\typelisp-no-ssh-agent"
        "/nonexistent/typelisp-agent.sock"))
    (expect (login-text 1 (& p)) "SSH agent unavailable")
    (home.put! (& root) "id_ed25519" (buf.str-as-bytes (& clear-key)))
    (expect (login-text 1 (& p)) "TCP connect failed")
    (home.remove-home! (& root))))

;: A failed connect stops the login: the unusable `id_rsa` after a working
;: `id_ed25519` is never read.
(define (check-stop [root : (& str)]) : unit
  (home.put! root "id_ed25519" (buf.str-as-bytes (& clear-key)))
  (home.put! root "id_rsa" (buf.str-as-bytes "not a key"))
  (let
    [p (sources.policy root "git" false sources.no-passphrase)]
    (set! p.connect-ms 5000)
    (expect (login-text 1 (& p)) "TCP connect failed")
    (home.put! root "id_ed25519" (buf.str-as-bytes "not a key"))
    (expect (login-text 1 (& p)) "id_rsa: internal-corrupt")))

;: Run every case; 42 on success.
(define (main) : i64
  (let
    [root (home.temp-home)]
    (home.put! (& root) "id_rsa" (buf.str-as-bytes (& rsa-key)))
    (check-environment (& root))
    (check-rsa-silent)
    (check-fallback)
    (check-stop (& root))
    (home.remove-home! (& root))
    42))