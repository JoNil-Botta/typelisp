;; The shared dictionary every embedded stdlib source frame is coded after (see
;; compiler-load-include-lzss-history), embedded once as its own frame. It is
;; trained over all embedded sources by
;; scripts/train-embedded-stdlib-source-dictionary.sh; a stale dictionary only
;; costs ratio, never correctness.
(include-str-lzss payload-dictionary "compiler_embedded_stdlib_payload.tlsd")