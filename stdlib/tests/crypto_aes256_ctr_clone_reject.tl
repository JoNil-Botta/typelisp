(import stdlib.clone)
(import stdlib.crypto_aes256_ctr as ctr)

(define (copy-plaintext [result : ctr.CtrResult]) : ctr.CtrResult
  (let
    [copy : ctr.CtrResult (clone.deep result)]
    (ctr.close-result result)
    copy))