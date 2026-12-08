;# Answer ssh_client's public-key userauth steps from one unlocked OpenSSH
;# Ed25519 key file credential (ssh_private_key). `unlock-key` can also return
;# an `UnlockedRsa` key, which this module does not log in with; close it with
;# `ssh_private_key.close-rsa-key`. RSA keys, other key kinds and agents drive
;# the same ssh_client steps through their own ssh_credentials provider.
(import stdlib.byte_buf as buf)
(import stdlib.ssh_client as ssh)
(import stdlib.ssh_client_transport as client)
(import stdlib.ssh_credentials as credentials)
(import stdlib.ssh_private_key as private_key)
(import stdlib.ssh_private_key_format as key_format)
(import stdlib.ssh_transport as tr)
(import stdlib.ssh_userauth_client as ua)
(import (credentials.backend
  stdlib.ssh_private_key
  (adapter.Context r)
  adapter.enumerate!
  adapter.sign!
  adapter.close!
  ssh_key_login.provider) as provider)

;: Answer every provider need from one open OpenSSH key provider.
(define (answer-with-key
  [step : ssh.AuthStep]
  [key : (&mut (provider.Provider key-life))]
  [control : (&mut (credentials.CallControl cancel-life))]
  [w : (& ssh.Waiter)]
  [conf : (& ssh.Config)]) : ssh.AuthStep
  (match step
    [(NeedIdentities u)
      (answer-with-key
        (match (provider.enumerate! key control)
          [(Done) (ssh.give-identities u (provider.identity-view key) w conf)]
          [(Failed why) (ssh.refuse-identities u why w conf)])
        key
        control
        w
        conf)]
    [(NeedSignature u request)
      (answer-with-key
        (match (ua.sign-token (& request) (provider.identity-view key))
          [(SignWith token)
            (let
              [result
                (provider.sign!
                  key
                  token
                  (ua.sign-algorithm (& request))
                  (ua.preimage (& request))
                  control)]
              (ssh.give-signature u request result w conf))]
          [(UnknownIdentity) (ssh.cancel-signature u request w conf)])
        key
        control
        w
        conf)]
    [(LoggedIn done) (ssh.LoggedIn done)]
    [(LoginFailed why) (ssh.LoginFailed why)]))

;: Answer a userauth step to its end from one unlocked OpenSSH key.
(define (answer-key
  [step : ssh.AuthStep]
  [key : (&mut key-life private_key.Key)]
  [w : (& ssh.Waiter)]
  [conf : (& ssh.Config)]) : ssh.AuthStep
  (let
    [cancel (credentials.cancellation)]
    [control (credentials.call-control (& cancel) conf.deadline conf.work)]
    (match (provider.open
      (private_key.context key)
      (credentials.default-limits))
      [(OpenFailed why)
        (ssh.close-auth-step step)
        (ssh.LoginFailed (ssh.CredentialFailed why))]
      [(Opened live)
        (with
          ([active live provider.release-provider])
          (let
            [result (answer-with-key step (&mut active) (&mut control) w conf)]
            (match (provider.close! (&mut active))
              [(Done) result]
              [(Failed why)
                (ssh.close-auth-step result)
                (ssh.LoginFailed (ssh.CredentialFailed why))])))])))

;: Authenticate `user` on an established transport with one unlocked
;: OpenSSH key, through the generic steps.
(define (authenticate
  [transport : tr.Transport]
  [exchange : client.Exchanger]
  [user : String]
  [key : (&mut key-life private_key.Key)]
  [w : (& ssh.Waiter)]
  [conf : (& ssh.Config)]) : ssh.AuthStep
  (answer-key (ssh.start-userauth transport exchange user w conf) key w conf))

;: Unlock one OpenSSH private key from armored bytes before the deadline.
(define (unlock-key
  [armor : (& bytes)]
  [passphrase : (-> private_key.Passphrase)]
  [attempts : (&mut private_key.Attempts)]
  [conf : (& ssh.Config)]) : private_key.UnlockResult
  (let
    [cancel (credentials.cancellation)]
    [control (credentials.call-control (& cancel) conf.deadline conf.work)]
    (private_key.unlock
      armor
      (& (key_format.default-limits))
      passphrase
      (&mut control)
      attempts)))

;: Log in over a connected socket with one unlocked OpenSSH key.
(define (login
  [s : ssh.Socket]
  [endpoint : (& ssh.Endpoint)]
  [sources : (& (Slice buf.ByteBuf))]
  [key : (&mut key-life private_key.Key)]
  [conf : (& ssh.Config)]) : ssh.Connected
  (match (ssh.begin-login s endpoint sources conf)
    [(BeginFailed why) (ssh.NotConnected why)]
    [(Begun live step)
      (let
        [w (ssh.waiter (& live))]
        (ssh.session live (answer-key step key (& w) conf)))]))