;; The default limits of native package fetches: what users read when one is
;; reached, and an ordinary pack that a tighter default once refused.
(import git_acquire_core as acquire)
(import git_checkout_plan_core as plan)
(import git_delta_core as delta)
(import git_pack_core as pack)
(import git_pkt_line_core as pkt)
(import package_git_fetch as git_fetch)
(import stdlib.byte_buf as bytes)
(import stdlib.io)
(import stdlib.iterator)
(import stdlib.str_cat_runtime as str_cat)
(import stdlib.string)

(define (require-text [error : acquire.Error] [expected : (& str)]) : unit
  (let
    [actual : String (git_fetch.error-text (& error))]
    (unless
      (string.eq (& actual) expected)
      (io.panic (& (str_cat.str-cat "package git fetch: limit text: " actual))))))

(define (plan-failure [class : plan.ErrorClass]) : acquire.Error
  (acquire.Error.Plan (plan.plan-error class 0 0 "" "")))

(test
  package-git-fetch-limits-are-named
  (require-text
    (acquire.Error.Pack (pack.EntryLimit))
    "the pack is over the fetch limit of 131072 objects")
  (require-text
    (acquire.Error.Pack (pack.PackLimit))
    "the pack is over the fetch limit of 256 MiB")
  (require-text
    (acquire.Error.Pack (pack.InflatedLimit))
    "the unpacked pack is over the fetch limit of 512 MiB")
  (require-text
    (acquire.Error.Pack (pack.ObjectLimit))
    "an object in the pack is over the fetch limit of 100 MiB, or all of them are over 512 MiB")
  (require-text
    (acquire.Error.Pack
      (pack.GitPackError.Delta "git delta: expansion ratio exceeded"))
    "the pack's deltas are over the fetch limit on delta work")
  (require-text
    (acquire.Error.Pack (pack.TrailerMismatch))
    "the fetched pack failed verification")
  (require-text
    (acquire.Error.Protocol (pkt.RefLimit))
    "the remote's ref listing is over the fetch limit of 65536 refs or 8 MiB")
  (require-text
    (acquire.Error.Protocol (pkt.MalformedRef))
    "the remote violated the Git protocol")
  (require-text
    (plan-failure (plan.ErrorClass.EntryLimit))
    "the commit's tree is over the fetch limit of 100000 files and directories")
  (require-text
    (plan-failure (plan.ErrorClass.TreeByteLimit))
    "the commit's tree data is over the fetch limit of 64 MiB")
  (require-text
    (plan-failure (plan.ErrorClass.MalformedTree))
    "the commit's tree cannot be checked out safely"))

(define (whole-blocks [size : i64]) : String
  (let
    [text : String "0123456789abcdef"]
    (while (< (string.string-length (& text)) size)
      (set!
        text
        (str_cat.str-cat (string.copy (& text)) (string.copy (& text)))))
    text))

;; Two similar large files make deltas of 64 KiB copies, each two bytes here:
;; an ordinary pack, far past the expansion a small ratio limit allows.
(test
  package-git-fetch-default-limits-admit-whole-block-deltas
  (let
    [base : String (whole-blocks 1048576)]
    [ops : bytes.ByteBuf (bytes.new)]
    [limits : pack.GitPackLimits (pack.default-limits)]
    [budget (delta.git-delta-budget-new)]
    (for [size (iterator.range 0 2)]
      (set! ops (bytes.push ops (cast 128 : u8)))
      (set! ops (bytes.push ops (cast 128 : u8)))
      (set! ops (bytes.push ops (cast 64 : u8))))
    (for [block (iterator.range 0 16)]
      (set! ops (bytes.push ops (cast 132 : u8)))
      (set! ops (bytes.push ops (cast block : u8))))
    (match (delta.git-delta-apply-with-budget
      (& base)
      (& (bytes.to-string ops))
      (& limits.delta)
      (&mut budget))
      [(Ok result)
        (unless
          (string.eq (& result) (& base))
          (io.panic "package git fetch: whole-block delta result"))]
      [(Err message) (io.panic (& message))])))