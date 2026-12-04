(import stdlib.net.http_redirect_chain as chain)

(define (chain-state [upload : (& r chain.ChainUpload)]) : (&
    r
    chain.ChainState)
  (& upload.state))

(define (main) : i64
  42)