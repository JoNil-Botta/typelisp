;; The coordinator's session over one SSH exec channel (#7080). The caller
;; logs in with its own credential and known-hosts sources and starts the
;; upload-pack exec for the session `git_acquire_core.new-session` made from
;; the same request; the coordinator sees only the session's events. Failures
;; keep closed reason codes and drop all remote text.
(import git_acquire_core as acquire)
(import git_ssh_transport_core as gs)
(import git_protocol_core as proto)
(import stdlib.ssh_client as ssh)

(define (fault [error : gs.GitSshError]) : acquire.Error
  (match error
    [(GitSshInvalidLimits) (InvalidLimits)]
    [(GitSshInvalidRequest) (Transport (Refused))]
    [(GitSshStartRefused) (Transport (Refused))]
    [(GitSshOpenRefused _) (Transport (Refused))]
    [(GitSshExecRefused) (Transport (Refused))]
    [(GitSshChannelProtocol) (Transport (Framing))]
    [(GitSshDisconnected) (Transport (Io))]
    [(GitSshTimedOut) (Transport (TimedOut))]
    [(GitSshCancelled) (Cancelled)]
    [(GitSshResourceLimit) (WireLimit)]
    [(GitSshMalformedAdvertisement error) (Protocol error)]
    [(GitSshProtocol error) (Protocol error)]
    [(GitSshRemoteFailed _) (Remote)]
    [(GitSshExitStatus _) (Transport (ExitStatus))]
    [(GitSshExitSignal _) (Transport (ExitStatus))]
    [(GitSshMissingExitStatus) (Transport (ExitStatus))]))

(define (next [keep-going : (-> bool)] [transport : gs.GitSshTransport]) : gs.GitSshStep
  (gs.git-ssh-step
    transport
    (if (keep-going)
      (gs.GitSshContinue)
      (gs.GitSshCancel))
    (ssh.now)))

(define (stop
  [link : gs.GitSshLink]
  [transport : gs.GitSshTransport]
  [error : acquire.Error]) : acquire.ResultVerified
  (gs.git-ssh-abandon transport)
  (gs.git-ssh-close-link link)
  (Err error))

;; Check the planned fetch once its request left.
(define (planned!
  [fetch : (&mut acquire.Fetch)]
  [transport : (& gs.GitSshTransport)]
  [report : (&mut acquire.Report)]
  [observe : (-> acquire.Event unit)]) : acquire.Status
  (acquire.planned!
    fetch
    (& (proto.git-session-facts (gs.git-ssh-session transport)))
    report
    observe))

;; From the selected want to the verified store.
(define (receive
  [link : gs.GitSshLink]
  [first : gs.GitSshStep]
  [fetch : acquire.Fetch]
  [limits : (& acquire.Limits)]
  [keep-going : (-> bool)]
  [report : (&mut acquire.Report)]
  [observe : (-> acquire.Event unit)]) : acquire.ResultVerified
  (let
    [pumped : gs.GitSshPumped (gs.git-ssh-pump link first)]
    [open : acquire.Fetch fetch]
    (while true
      (let
        [held : gs.GitSshLink pumped.link]
        (match pumped.step
          [(GitSshNeedWants transport)
            (set!
              pumped
              (gs.git-ssh-pump
                held
                (gs.git-ssh-want transport (acquire.fetch-wants (& open)))))]
          [(GitSshPack bytes transport)
            (match (planned! (&mut open) (& transport) report observe)
              [(Err error) (return (stop held transport error))]
              [(Ok) unit])
            (match (acquire.pack! (&mut open) (& bytes) keep-going report)
              [(Err error) (return (stop held transport error))]
              [(Ok)
                (set! pumped (gs.git-ssh-pump held (next keep-going transport)))])]
          [(GitSshShallow id transport)
            (match (planned! (&mut open) (& transport) report observe)
              [(Err error) (return (stop held transport error))]
              [(Ok) unit])
            (match (acquire.shallow! (&mut open) id)
              [(Err error) (return (stop held transport error))]
              [(Ok)
                (set! pumped (gs.git-ssh-pump held (next keep-going transport)))])]
          [(GitSshProgress _ transport)
            (set! pumped (gs.git-ssh-pump held (next keep-going transport)))]
          [(GitSshComplete facts)
            (gs.git-ssh-close-link held)
            (return
              (acquire.complete open (& facts) limits keep-going report observe))]
          [(GitSshFailed error _)
            (gs.git-ssh-close-link held)
            (return (Err (fault error)))]
          [(GitSshRefs _ transport)
            (return (stop held transport (Protocol (UnexpectedPacket))))]
          ;; The pump services these itself.
          [(GitSshAdvance transport)
            (return (stop held transport (Protocol (UnexpectedPacket))))]
          [(GitSshWait _ _ transport)
            (return (stop held transport (Protocol (UnexpectedPacket))))]
          [(GitSshNeedKexInit transport)
            (return (stop held transport (Protocol (UnexpectedPacket))))]
          [(GitSshNeedKexReply transport)
            (return (stop held transport (Protocol (UnexpectedPacket))))])))
    (gs.git-ssh-close-pumped pumped)
    (Err (Cancelled))))

;; One fresh fetch over the started exec of `request`'s session.
(define (fetch
  [started : gs.GitSshPumped]
  [request : acquire.Request]
  [keep-going : (-> bool)]
  [report : (&mut acquire.Report)]
  [observe : (-> acquire.Event unit)]) : acquire.ResultVerified
  (let
    [pumped : gs.GitSshPumped started]
    (while true
      (let
        [held : gs.GitSshLink pumped.link]
        (match pumped.step
          [(GitSshProgress _ transport)
            (set! pumped (gs.git-ssh-pump held (next keep-going transport)))]
          [(GitSshRefs refs transport)
            (let
              [listed (gs.git-ssh-session (& transport))]
              (match (acquire.open
                (& request)
                request.limits.pack
                (& listed.advert)
                (& refs)
                report
                observe)
                [(Err error) (return (stop held transport error))]
                [(Ok opened)
                  (return
                    (receive
                      held
                      (next keep-going transport)
                      opened
                      (& request.limits)
                      keep-going
                      report
                      observe))]))]
          [(GitSshFailed error _)
            (gs.git-ssh-close-link held)
            (return (Err (fault error)))]
          [(GitSshComplete _)
            (gs.git-ssh-close-link held)
            (return (Err (Protocol (UnexpectedPacket))))]
          [(GitSshPack _ transport)
            (return (stop held transport (Protocol (UnexpectedPacket))))]
          [(GitSshShallow _ transport)
            (return (stop held transport (Protocol (UnexpectedPacket))))]
          [(GitSshNeedWants transport)
            (return (stop held transport (Protocol (UnexpectedPacket))))]
          [(GitSshAdvance transport)
            (return (stop held transport (Protocol (UnexpectedPacket))))]
          [(GitSshWait _ _ transport)
            (return (stop held transport (Protocol (UnexpectedPacket))))]
          [(GitSshNeedKexInit transport)
            (return (stop held transport (Protocol (UnexpectedPacket))))]
          [(GitSshNeedKexReply transport)
            (return (stop held transport (Protocol (UnexpectedPacket))))])))
    (gs.git-ssh-close-pumped pumped)
    (Err (Cancelled))))