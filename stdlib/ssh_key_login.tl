;# Answer ssh_client's public-key userauth steps from one credential backend.
;# `login` takes the same arguments as `ssh_credentials.backend` and emits one
;# login module over that backend's provider, so an Ed25519 or RSA key file
;# (ssh_private_key) or an agent drives the same steps.
(import stdlib.comptime)

;: Emit a login module for the backend registered by these arguments.
;: After `(import stdlib.ssh_key_login as key_login)`, for example:
;: `(import (key_login.login stdlib.ssh_private_key (adapter.Context r)
;:     adapter.enumerate! adapter.sign! adapter.close! example.ed25519) as keys)`
;: The emitted provider module is named after the login module with
;: `.provider` appended. Each emitted function consumes one backend context,
;: such as `(private_key.context (&mut key))`, and opens exactly one provider.
(defmacro (login
  [adapter-module : Expr]
  [context-type : Expr]
  [enumerate-hook : Expr]
  [sign-hook : Expr]
  [close-hook : Expr]
  [name : Expr]) : Module
  (let
    [provider-name
      (match name
        [(comptime.Expr.Var text)
          (comptime.expr-var (comptime.string-append text ".provider"))]
        [_
          (comptime.comptime-error
            "ssh_key_login: the login module needs a dotted name")])]
    [provider-type
      (match context-type
        [(comptime.Expr.Call _ lifetimes) `(provider.Provider ,@lifetimes)]
        [_ `provider.Provider])]
    `(begin
      (module ,name)
      (import stdlib.byte_buf as buf)
      (import stdlib.ssh_client as ssh)
      (import stdlib.ssh_client_transport as client)
      (import stdlib.ssh_credentials as credentials)
      (import stdlib.ssh_transport as tr)
      (import stdlib.ssh_userauth_client as ua)
      (import ,adapter-module as adapter)
      (import (credentials.backend
        ,adapter-module
        ,context-type
        ,enumerate-hook
        ,sign-hook
        ,close-hook
        ,provider-name) as provider)
      (define (answer-with-provider
        [step : ssh.AuthStep]
        [live : (&mut ,provider-type)]
        [control : (&mut (credentials.CallControl cancel-life))]
        [w : (& ssh.Waiter)]
        [conf : (& ssh.Config)]) : ssh.AuthStep
        (match step
          [(NeedIdentities u)
            (answer-with-provider
              (match (provider.enumerate! live control)
                [(Done)
                  (ssh.give-identities u (provider.identity-view live) w conf)]
                [(Failed why) (ssh.refuse-identities u why w conf)])
              live
              control
              w
              conf)]
          [(NeedSignature u request)
            (answer-with-provider
              (match (ua.sign-token (& request) (provider.identity-view live))
                [(SignWith token)
                  (let
                    [result
                      (provider.sign!
                        live
                        token
                        (ua.sign-algorithm (& request))
                        (ua.preimage (& request))
                        control)]
                    (ssh.give-signature u request result w conf))]
                [(UnknownIdentity) (ssh.cancel-signature u request w conf)])
              live
              control
              w
              conf)]
          [(LoggedIn done) (ssh.LoggedIn done)]
          [(LoginFailed why) (ssh.LoginFailed why)]))
      (define (answer
        [step : ssh.AuthStep]
        [context : ,context-type]
        [w : (& ssh.Waiter)]
        [conf : (& ssh.Config)]) : ssh.AuthStep
        (let
          [cancel (credentials.cancellation)]
          [control
            (credentials.call-control (& cancel) conf.deadline conf.work)]
          (match (provider.open context (credentials.default-limits))
            [(OpenFailed why)
              (ssh.close-auth-step step)
              (ssh.LoginFailed (ssh.CredentialFailed why))]
            [(Opened live)
              (with
                ([active live provider.release-provider])
                (let
                  [result
                    (answer-with-provider
                      step
                      (&mut active)
                      (&mut control)
                      w
                      conf)]
                  (match (provider.close! (&mut active))
                    [(Done) result]
                    [(Failed why)
                      (ssh.close-auth-step result)
                      (ssh.LoginFailed (ssh.CredentialFailed why))])))])))
      (define (authenticate
        [transport : tr.Transport]
        [exchange : client.Exchanger]
        [user : String]
        [context : ,context-type]
        [w : (& ssh.Waiter)]
        [conf : (& ssh.Config)]) : ssh.AuthStep
        (answer
          (ssh.start-userauth transport exchange user w conf)
          context
          w
          conf))
      (define (login
        [s : ssh.Socket]
        [endpoint : (& ssh.Endpoint)]
        [sources : (& (Slice buf.ByteBuf))]
        [context : ,context-type]
        [conf : (& ssh.Config)]) : ssh.Connected
        (match (ssh.begin-login s endpoint sources conf)
          [(BeginFailed why) (ssh.NotConnected why)]
          [(Begun live step)
            (let
              [w (ssh.waiter (& live))]
              (ssh.session live (answer step context (& w) conf)))])))))