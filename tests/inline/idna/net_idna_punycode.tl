; RFC 3492 section 7.1 samples A–S. The core ignores optional mixed-case
; annotation on nonbasic digits, so expected digits are normalized there.
(import stdlib.net.idna_punycode as puny)
(import stdlib.string)
(import stdlib.string_utf8 as utf8)
(import stdlib.iterator)
(import stdlib.test)

(define (vector [plain : (& str)] [encoded : (& str)] [name : (& str)]) : unit
  (let
    [raw : (Array u8 80) (make-array u8 80)]
    [runes : (Array puny.Rune 80) (make-array puny.Rune 80)]
    [decoded : puny.Decoded (puny.Decoded (make-array puny.Rune 80) 0)]
    [result : puny.Payload (puny.Payload (make-array u8 80) 0)]
    [count : i64 0]
    [cursor : i64 0]
    [size : i64 (string.string-length encoded)]
    (while (< cursor (string.string-length plain))
      (match (utf8.decode-at plain cursor)
        [(utf8.Scalar cp next)
          (set!
            (array-ref runes count)
            (puny.Rune (cast cp.value : i64) cursor))
          (+= count 1)
          (set! cursor next)]
        [_ (test.assert-true false (string.copy name))]))
    (for [j (iterator.range 0 size)]
      (set! (array-ref raw j) (cast (string.string-ref encoded j) : u8)))
    (match (puny.decode! (slice-view raw 0 size) (&mut decoded))
      [(puny.DecodedOk) unit]
      [_ (test.assert-true false (string.copy name))])
    (test.assert-i64-eq decoded.count count (string.copy name))
    (for [j (iterator.range 0 count)]
      (test.assert-i64-eq
        (array-ref decoded.runes j).cp
        (array-ref runes j).cp
        (string.copy name)))
    (match (puny.encode! (slice-view runes 0 count) (&mut result) 80)
      [(puny.Encoded) unit]
      [_ (test.assert-true false (string.copy name))])
    (test.assert-i64-eq result.count size (string.copy name))
    (for [j (iterator.range 0 size)]
      (test.assert-i64-eq
        (cast (array-ref result.digits j) : i64)
        (cast (array-ref raw j) : i64)
        (string.copy name)))))

(define (main) : i64
  (vector
    "ليهمابتكلموشعربي؟"
    "egbpdaj6bu4bxfgehfvwxn"
    "RFC 3492 A")
  (vector "他们为什么不说中文" "ihqwcrb4cv8a8dqg056pqjye" "RFC 3492 B")
  (vector
    "他們爲什麽不說中文"
    "ihqwctvzc91f659drss3x8bo0yb"
    "RFC 3492 C")
  (vector
    "Pročprostěnemluvíčesky"
    "Proprostnemluvesky-uyb24dma41a"
    "RFC 3492 D")
  (vector
    "למההםפשוטלאמדבריםעברית"
    "4dbcagdahymbxekheh6e0a7fei0b"
    "RFC 3492 E")
  (vector
    "यहलोगहिन्दीक्योंनहींबोलसकतेहैं"
    "i1baa7eci9glrd9b2ae1bj0hfcgg6iyaf8o0a1dig0cd"
    "RFC 3492 F")
  (vector
    "なぜみんな日本語を話してくれないのか"
    "n8jok5ay5dzabd5bym9f0cm5685rrjetr6pdxa"
    "RFC 3492 G")
  (vector
    "세계의모든사람들이한국어를이해한다면얼마나좋을까"
    "989aomsvi5e83db1d2a355cv1e0vak1dwrv93d5xbh15a0dt30a5jpsd879ccm6fea98c"
    "RFC 3492 H")
  (vector
    "почемужеонинеговорятпорусски"
    "b1abfaaepdrnnbgefbadotcwatmq2g4l"
    "RFC 3492 I")
  (vector
    "PorquénopuedensimplementehablarenEspañol"
    "PorqunopuedensimplementehablarenEspaol-fmd56a"
    "RFC 3492 J")
  (vector
    "TạisaohọkhôngthểchỉnóitiếngViệt"
    "TisaohkhngthchnitingVit-kjcr8268qyxafd2f1b9g"
    "RFC 3492 K")
  (vector "3年B組金八先生" "3B-ww4c5e180e575a65lsy2b" "RFC 3492 L")
  (vector
    "安室奈美恵-with-SUPER-MONKEYS"
    "-with-SUPER-MONKEYS-pc58ag80a8qai00g7n9n"
    "RFC 3492 M")
  (vector
    "Hello-Another-Way-それぞれの場所"
    "Hello-Another-Way--fc4qua05auwb3674vfr0b"
    "RFC 3492 N")
  (vector "ひとつ屋根の下2" "2-u9tlzr9756bt3uc0v" "RFC 3492 O")
  (vector "MajiでKoiする5秒前" "MajiKoi5-783gue6qz075azm5e" "RFC 3492 P")
  (vector "パフィーdeルンバ" "de-jg4avhby1noc0d" "RFC 3492 Q")
  (vector "そのスピードで" "d9juau41awczczp" "RFC 3492 R")
  (vector "-> $1.00 <-" "-> $1.00 <--" "RFC 3492 S")
  0)