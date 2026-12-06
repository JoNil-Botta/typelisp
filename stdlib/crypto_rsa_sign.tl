;# RSASSA-PKCS1-v1_5 signing for SSH `rsa-sha2-256` and `rsa-sha2-512`
;# (RFC 8332 section 3, RFC 8017 sections 8.2.1 and 9.2).
;#
;# `sign!` hashes the caller's exact message bytes once with SHA-256 or
;# SHA-512, builds `EM = 00 || 01 || PS || 00 || DigestInfo || H` at exactly
;# the modulus octet width (PS at least eight `ff` octets), hands EM to
;# `crypto_rsa_private`'s blinded, fault-checked CRT primitive once and
;# returns the modulus-width signature, leading zero octets included.
;# Repeated signing is byte-identical; the blinding is internal.
;#
;# The algorithm is a closed two-variant enum: SHA-1 `ssh-rsa`, PSS, raw
;# digests, caller-chosen padding and raw RSA are unrepresentable. No SSH
;# string or signature-blob framing happens here. The digest is
;# volatile-wiped and the EM scratch zeroed on every outcome. Errors carry no message, digest,
;# encoded block, key or signature data. A detected fault poisons the key
;# (`RsaSignFault`); every later call returns `RsaSignKeyUnusable`.
;#
;# Valid keys are at least 2048 bits, so the modulus-width check is an
;# internal invariant kept for the encoder; it rejects before hashing.
;#
;# Usage: `(import stdlib.crypto_rsa_sign as rsa-sign)`
(import stdlib.byte_buf as buf)
(import stdlib.crypto_random as random)
(import stdlib.crypto_rsa_core as core)
(import stdlib.crypto_rsa_private as private)
(import stdlib.crypto_rsa_verify as verify)
(import stdlib.crypto_sha256 as sha256)
(import stdlib.crypto_sha512 as sha512)
(import stdlib.iterator)
(cfg test (import stdlib.test))

;: The two RFC 8332 signature algorithms.
(defenum RsaSignAlgorithm
  (RsaSha2With256)
  (RsaSha2With512))

;: Bounded, non-secret signing failures.
(defenum RsaSignError
  ; The key was poisoned by an earlier fault.
  (RsaSignKeyUnusable)
  ; The blinding draw failed; the key stays live.
  (RsaSignRandom)
  ; Secret storage failed; the key stays live.
  (RsaSignStorage)
  ; This call detected a fault; the key is now poisoned.
  (RsaSignFault)
  ; The modulus width cannot hold the encoding, or the representative was
  ; refused.
  (RsaSignModulusWidth)
  ; The message exceeds the hash's length limit.
  (RsaSignMessageTooLong))

;: The modulus-width signature octets, or why none was released.
(defenum RsaSignResult
  (:must-use)
  (RsaSigned buf.ByteBuf)
  (RsaSignErr RsaSignError))

;: An encoded message, or why none was built.
(defenum EncodeResult
  (:must-use)
  (OkEncoded buf.ByteBuf)
  (ErrEncoded RsaSignError))

;: SHA-512 DigestInfo DER prefix with the explicit NULL (RFC 8017 section 9.2
;: note 1). The SHA-256 prefix is `crypto_rsa_verify`'s.
(define rsa-sha512-digest-info-prefix : (Array u8 19)
  (array
    0x30
    0x51
    0x30
    0x0d
    0x06
    0x09
    0x60
    0x86
    0x48
    0x01
    0x65
    0x03
    0x04
    0x02
    0x03
    0x05
    0x00
    0x04
    0x40))

;: Inline tests observe that the last call wiped its scratch.
(cfg
  test
  (define last-digest-wiped : bool
    false))
(cfg
  test
  (define last-encoded-wiped : bool
    false))

;: tLen: DigestInfo prefix plus digest octets.
(define (digest-info-length [algorithm : RsaSignAlgorithm]) : i64
  (match algorithm
    [(RsaSha2With256) 51]
    [(RsaSha2With512) 83]))

;: True when `width` holds EM with at least eight `ff` padding octets and
;: lies within the RSA size bound.
(define (width-fits? [algorithm : RsaSignAlgorithm] [width : i64]) : bool
  (and
    (>= width (+ (digest-info-length algorithm) 11))
    (<= width core.rsa-maximum-modulus-bytes)))

(cfg
  test
  (define (zeroed? [octets : (& bytes)]) : bool
    (let
      [all : bool true]
      (for [i (iterator.range 0 (buf.bytes-length octets))]
        (when (!= (buf.bytes-ref octets i) (cast 0 : u8)) (set! all false)))
      all)))

(cfg
  test
  (define (slice-zeroed? [octets : (& (Slice u8))]) : bool
    (let
      [all : bool true]
      (for [i (iterator.range 0 (length octets))]
        (when (!= (array-ref octets i) (cast 0 : u8)) (set! all false)))
      all)))

;: EMSA-PKCS1-v1_5 (RFC 8017 section 9.2) at exactly `width` octets from a
;: DigestInfo prefix and digest. Rejects before allocation when the width
;: leaves fewer than eight padding octets or exceeds the RSA bound.
(define (encode-pkcs1
  [algorithm : RsaSignAlgorithm]
  [digest : (& (Slice u8))]
  [width : i64]) : EncodeResult
  (unless
    (width-fits? algorithm width)
    (return (ErrEncoded (RsaSignModulusWidth))))
  (let
    [prefix : (Array u8 19)
      (match algorithm
        [(RsaSha2With256) verify.rsa-sha256-digest-info-prefix]
        [(RsaSha2With512) rsa-sha512-digest-info-prefix])]
    [encoded : buf.ByteBuf (buf.with-capacity width)]
    (set! encoded (buf.push encoded (cast 0 : u8)))
    (set! encoded (buf.push encoded (cast 1 : u8)))
    (for [_ (iterator.range 0 (- (- width (digest-info-length algorithm)) 3))]
      (set! encoded (buf.push encoded (cast 255 : u8))))
    (set! encoded (buf.push encoded (cast 0 : u8)))
    (for [i (iterator.range 0 19)]
      (set! encoded (buf.push encoded (array-ref prefix i))))
    (for [i (iterator.range 0 (length digest))]
      (set! encoded (buf.push encoded (array-ref digest i))))
    (OkEncoded encoded)))

;: Hash the exact message once and encode it; the digest is wiped after.
(define (encode-message
  [algorithm : RsaSignAlgorithm]
  [message : (& bytes)]
  [width : i64]) : EncodeResult
  (match algorithm
    [(RsaSha2With256)
      (match (sha256.digest message)
        [(Sha256FinalizeErr _) (ErrEncoded (RsaSignMessageTooLong))]
        [(Sha256FinalizeOk owned)
          (let
            [digest owned]
            [encoded (encode-pkcs1 algorithm (& digest.octets) width)]
            (sha256.wipe-digest! (&mut digest))
            (cfg
              test
              (set! last-digest-wiped (slice-zeroed? (& digest.octets)))
              unit)
            encoded)])]
    [(RsaSha2With512)
      (match (sha512.digest message)
        [(Sha512FinalizeErr _) (ErrEncoded (RsaSignMessageTooLong))]
        [(Sha512FinalizeOk owned)
          (let
            [digest owned]
            [encoded (encode-pkcs1 algorithm (& digest.octets) width)]
            (sha512.wipe-digest! (&mut digest))
            (cfg
              test
              (set! last-digest-wiped (slice-zeroed? (& digest.octets)))
              unit)
            encoded)])]))

;: Map a private-primitive failure to a facade category.
(define (from-private [error : private.RsaPrivateError]) : RsaSignError
  (match error
    [(RsaPrivateUnusable) (RsaSignKeyUnusable)]
    [(RsaPrivateRandom) (RsaSignRandom)]
    [(RsaPrivateStorage) (RsaSignStorage)]
    [(RsaPrivateBadRepresentative) (RsaSignModulusWidth)]
    [(or (RsaPrivateInvalidKey) (RsaPrivateFault)) (RsaSignFault)]))

;: Sign the exact `message` bytes with RSASSA-PKCS1-v1_5 under `algorithm`.
;: Returns exactly modulus-width octets. Width and key state are checked
;: before hashing; hashing and encoding failures leave the key live.
(define (sign!
  [key : (&mut private.RsaCrtKey)]
  [algorithm : RsaSignAlgorithm]
  [message : (& bytes)]) : RsaSignResult
  (unless
    (private.crt-key-live? key)
    (return (RsaSignErr (RsaSignKeyUnusable))))
  (let
    [width : i64 (core.modulus-octet-width (private.crt-key-public key))]
    (unless
      (width-fits? algorithm width)
      (return (RsaSignErr (RsaSignModulusWidth))))
    (match (encode-message algorithm message width)
      [(ErrEncoded error) (RsaSignErr error)]
      [(OkEncoded owned)
        (let
          [encoded owned]
          [result
            : RsaSignResult
            ; Contract: `encoded` is this call's own EMSA-PKCS1-v1_5 block.
            (match (unsafe
              (private.sign-encoded-representative!
                key
                (buf.as-bytes (& encoded))))
              [(OkRepresentative signature) (RsaSigned signature)]
              [(ErrRepresentative error) (RsaSignErr (from-private error))])]
          (random.wipe! (buf.as-mut-bytes (&mut encoded)))
          (cfg
            test
            (set! last-encoded-wiped (zeroed? (buf.as-bytes (& encoded))))
            unit)
          result)])))

(cfg
  test
  (define fx-msg-empty : String
    ""))
(cfg
  test
  (define fx-msg-abc : String
    "616263"))
(cfg
  test
  (define fx-msg-long : String
    "b56af5f0694c3b71433440b1ab0d4a92cf5e6bac3a58f4321ac8193aa742b882d02df0b8a2c531fad2d9c1d9800cbcf2ef2fd755d08121542f812ce2db2d2c7d45c7bba8a3070489dceb344e6378d64312f09620a17b9e049974a85309b6742dc39bcaf50d7e523ea8d7bfaa649d7f7501c4b535deef1d91fa42bf181186fd278a1198baead306f2105ea33a3de6e59f97e1a4174abe62fcadd2123a2aa20e6a3dc78cdf0003e10401eb1a981e1cd82e74a0fc3e1cd91f7083e5e42f0fb72f6a06c81244a59ce450c66333f1fca615de3ee06bf2666f9d259b7052206c522787be3e0b3ac42fd03247f6703b0402277a9b98934bcb602d82a880036474cdd5c323a893e0c4dadb9db55b0603fad1689644811603c699c712b4c2b75222c0a2edc3c845e6654fde7c4d9e9662"))
(cfg
  test
  (define fx-k2048-n : String
    "b7c3f634f4a8aa33485dcca8ce49987dfa60e7435348383e26866d07a863a80aa1b0821a66b90382a16979ecbefe3e108d7840928430b21cf3a3f61f36f2ecc2c77663bf6cbc3c3325e60cd89450abb78d869f92f08cf7ec7879d666620e541e6f8f2156c434b28ec31bacbe0d18188f04dbadaee8ca81ca22bf3f425761157504aaa8b0e4af592a974edba7ae3f2af9d54133818053e480e1db3809d18cc27a1632857f0501b387f415dd7ff309d78f4b0e7f9cb2cad13d8bd3e95091a91b1fc118bea6ec11daf43dd7411993297aad87fc620226099aa5729bb52a67732ab46b60e211fff7e88bf3df22e8b5d15a829a918f68555404ff02a6db234cb62c9f"))
(cfg
  test
  (define fx-k2048-d : String
    "10a2f68ebbc4409db799a500cbfae0b4830433dba600b34ace77bc0b85ef4e6976a841571236acbe83a370c22cabb2c312890650dd692a84317b30b9df0d261474df5f24c23b810db66024889500d552f4469c50140eb1c14af4e8cd4867a358f00b9ab3e8111c9b37c706755c3fc80abbf606bc2a34c4844ac4affd99bb347dc617c0a6c0069bd595b8d43c21a04ddc20f175f0927fdd56bcc20be629bd0fb25832d8d116883a905b0f89ffbb10515da101451e8fcf7509531a976477efed3711ffd4be28dc10481bc4b39092265d33495489ccebe52a60f7f71601e03b43a0974419180b8bf005e09ef5a97807f5f71a0437ff53b0d6f444b1a4851695e8b1"))
(cfg
  test
  (define fx-k2048-iqmp : String
    "b8430ad606918a303e2d031667005e9d477d5c2fdb61ba1bf7089108cf75fc49565744ef58328a814dc166b04bee314be2a00f983147a23f9a9fa36ed1a047e36763c5dc427521706c6d7c9e34f4d3fc228a4ef85b6c79fd171f19fda7026ff1b84c616cd3a26993cba4f13d047ab07a0b24db721c7880db089cc3ba809f910a"))
(cfg
  test
  (define fx-k2048-p : String
    "cf1dc9751d6f904e1eda0ff36e16fdf585a6da60f34b4ee2500a045ea08ce2a4a2e7ece44ad848a525e9c899b586fc5c4201e91081076be6b37f40b153ffd7b0af2500bc3ccec7527f95f072f33227b43216e7fcd8a4ce199a7913ba717e9d4eb1ae9f8354621942cdc747dfa61cac2a4d725a4834f64d3dcf8368527d952a2f"))
(cfg
  test
  (define fx-k2048-q : String
    "e323498a858abccb0ee4979928fd5878138f43aca194e0ab71e3ed9c2d6a7198b7c7891c3276dcdcf06bd9ca5416e7a0c9396d57909f2a7b3bd4fa95bbf709790ad29bd2d7611d900948362008349f0cee262d734e184048764f93aea4b977ddadee381c07707675edf1ac2503305ce5015cefb13e82fbccec17d70039313891"))
(cfg
  test
  (define fx-k2048-sha256-empty : String
    "280dfb6108d19e01377f0593230be215a1be7478f6c3a18f021a4d4c5a20a495034aa6ca9004a2dc9b9b060fcae8aafb5639bed464f18fbfd0eedb921d651fff8a50476d9a2ff09a0e67f47a6d2de02c6cfb988f1b01432cbbc5b894d6ffda20739694769e1f03a9cde335b1597dc1c6a377d1012b7e575c81961d76e546c9783778aef39a69b914ac40631dd181a3a5b1ce13e8e9d67db47f5fbd291651e10dde60fef453a08a303c9ced775122d4cd8abf46f070751e007ea79ecb5a81554f92a3e2e8a17fef39a4df04494b86f136bc70802fa814a311b6301d891e1dcf6b6a9cb5c5133d5ae8968730a79c8ff5db43aa552f56f7c9dbde47baaf306ea843"))
(cfg
  test
  (define fx-k2048-sha256-abc : String
    "2c052c109fcd72b9ee6a65918a09b9ce17b81f2fdcf2a6995a359950e43294abecbc8bb564bde3f5fc9167b06492e321381d7cf4de57c42e0a9197cd599269b3864a3ff34b1ea273ebb595faec470112d722c5c0072ec8884f75eedf60c89315ec9adf8a37b339f1dd8a0ef969b87a54840ab370bbf44ad27157a021376f97b790bbcb47b6fe6e7e806ce4607aa2ec603e20f7f79330941f470a43c4cd77e89b23ed66d5ee5ad12167841a6644d2124a03a849d67ccb8e6edfee5568365ba298ea054ccb9d33cf95b30feb4bb68ff694145621e90f439018c2a53436d4c709e25d1e3fa17928df64eaa70c0a798b0713f2987ba291dc5aa13e2634c8eb9664bc"))
(cfg
  test
  (define fx-k2048-sha256-long : String
    "b5693613113efd87a231ca65460ab9df0a2f0d16c903cbe26616cce8df470c49b31c2acb0275fa2656c7ebedee0e3cbe76a8091172d53097a53d704cb8c2c77b1bd81224056cbb334b8ec2f3f84767449f11e648817542e403b54be83c719a669d1d693e206b8b7f1c938ff196bef6a7361338194bf1649131e58703d213ef78c745229c571c972de40cd28ab8a76c04a5b1bdf6e50d2985d12121fe008d4631e00062bdcb9137cf3973fc7ff4d47617daddf911c181eb76cc67325f7b9447eac10a27f4e6c147a714d11ce6e0879cec3a7e36d655fcb8a36ff8d6da2f8314999588338e46ce6eec4f652b4f70966f2a68bfe0b9019824c1fa77dc8f0667ca2a"))
(cfg
  test
  (define fx-k2048-sha512-empty : String
    "353b58e9ff86723d05ebe990e5f142c21b30b636cda6c7e5923607dd484e606886c3c04e70cea739b51e572ff014adace2c9d61efca21354a96a2c8ad9c939dbf2df3d4486436ce5f396e5fe27ce7ec274bca4b09447a9c59a25ef99e7b2872046127c4093ae5b4a712373c894a823f2cfd132fac575ce950f0a6264fd2278ad43eb0ee956d214ccfc12cfcd357e4e97c6d3647fb2d14c874dbc8c2a1c5e62ff9ea56bd0c166b61b13433a056313c3203d0506a712809f70809b164ac02f4052a6e55b4707bcac0034b26667bdf43f1de6c3d95c61ce20ccdce9d7214d1a9538ac512ae8b576922b97af24a45ffb6cf9676fa7b0beb4c412e3c50d2e4b15a3e7"))
(cfg
  test
  (define fx-k2048-sha512-abc : String
    "77ea03c43b976f7e7784012d42c02e2bb55ce85c15fd9a524db05f816f2af05874a0ad1083fb15b67b63014f604bbfb9781b56e46175517f1a6fa6dd7f3c56021281dc1819c0daa1ab5b9a0a6f1137a97d5102d7983bca2e04488cbdea561e55f52f561c925c87091d9f0d78e464946e5091e42c787aa461a90b06f2d55b30082c7cb611495d54de005beff17ab9eebb07655fe0f311ccb040f13bb72fb514698dd6e7f79a20619f5d7f1cb355b1d98d207825ecdcc97301a4af622a90f5a446cfe3ce0d1145f259d2a2eed827eea2ee0f7193ef2c4d3f5a01f42d580c52923eb7ba5e81a4b225cb17159002796b9e5a3ee9444da9b1fb7a517bbf152901024c"))
(cfg
  test
  (define fx-k2048-sha512-long : String
    "83abe2085b364fad0058d38480e7b6f3bd258d573d728aa0c63c2fe5630a68f850071c545c39cf243142ee1c254de9fa962e8bcf15f7093c3bb97087c96227ccae5170ceed89adac0f6f6e7e5b88bed39fa8d41485a63c1de5efbc272ca6270c1625e88ce830ea0a076bca154c0be28ca7dc11c994121797f4221e39ae2f3ed36be06f12446cbf6103d2c015733697aa2858be627e7f3814dd909f508240516e30bdec4a2f9dbb7c5033cf667740eabb03ee48b8d97c0b2f42ebe58a8f88374ac2113ddc9f55857d9104a717dad7560394f3dbbad5f65990d8aff8440f84200699f7726d52b65299d0d99172f3e1e13e967de62578fd5904c82f45887c1105aa"))
(cfg
  test
  (define fx-k3072-n : String
    "d65a1dec27ea3c7c24dd7e926447be1cb6247810a58a75149680d2def9a17a93583d7d6d98ab93aed0ab9902be817d546fca1cbda1b56cf4fc93f0d1413f53e8648ce42251fe15e41002fb815be739068e0ec3c82d2ca80a7f782224ee58f7d5c22eb803c70bf0961127914989f57c63506e5436b2497e4fb2af82a5384aa245423f25689c2331b3a7b1a45b6e9a2c3c4b1ba59f30d231b0d7aacd4e31c96066417ff5b50df79ae4859e1c86fc9b76e6bba2768345d50b89595ac0c1ad4611fe406c0c9382b6f9021c6eff597a0c357d563fd9bd8f900acb03da224d7d0a5697c70889db3845272ebf8c83124a837c737a8bce122bf809e6ba842e4d462b29353294bab121058598d5a3daa09eed3600333c1cf610372848d64de003a111c07bd26e76e3b7733118d7b80a82ab5361c9bf7d80eb254e6e5c10160bfcbc298f4ba5cca2def06ea070dd44a3802dc0b5d55ba9747df149dc10ea0006b204d99581a06aa2908f36cd27384d4acfe065c4823452edc5080b0239b19361c47288bd03"))
(cfg
  test
  (define fx-k3072-d : String
    "0f109a55c4a063cbddd36b57e290603e2856fbd13fb1317556f68adb7cf3ea677ca625b094304adad87396f768683564bfce96a28540f8fd66db06ebce08235f8be1930f0e702b1db23a636ebe04cc2f37c0b5e5d5b6f3c07920fa555a230a980d63b72f1cc82c0a7ffe25e9e3364b9db74369cbc64ffffe9df253de44cc8a071016dc0c341d0d1b3147fce3282cd1bb131448599dd6c80343c50f54d58eefa58028fc1dd3737981621ab0aa940a611aea490ac7431b2c0a652b49acd2febfb8dbe39ea631d947cd6fa3e4cc12a0c3285095567e4323857a01141ee9882bc044fa0c6cfa628da78ad0782028a9412dee00388109f014c16df1ed297429985a3c5321a84de3e49910b9b1ad14bce28a2703ba809457652e93fde2871f11b74eb9d7d93a05c6ce103d292314a74a49b07d528dbcb877777521f23886f0b3a2b5d9a56cd3d5ed2e03488c6d36f1f176c7d0728f6f9dfa65610bcd45c4b0ee999b7eec03315df5bdede8588ef117edd4c5f369f530378f03a97e7c3e0c1096279fb1"))
(cfg
  test
  (define fx-k3072-iqmp : String
    "6bb41e5cc18f8f6913b416d404f9c7a828bd6a603cf0188d656e3b7dfe1743ce28359fa384745228b0a25030ee9370899b616dc0c3fe9058cec1714dc3e04f4dcf90748bb8a41203e1d7df5597103eb07f5cfa12cc2282ff6a62254e14dbe9fded75f7d6e351ee844062161e80ce163e368fb8341195583dc7ab9d35f61d412b5eb372967623b97d7ec88af39f3fdbde346c93af79935cd35ed6e16773419096604ade07315be34ca5b3408309081ab5a0b86c90f8b20dff5880e6d3c4d9f281"))
(cfg
  test
  (define fx-k3072-p : String
    "e65783308c0287223d14030e2e972ad5f8ac6afa54a3a8ae5871901d9874f62f0d6cfe85752e365239c06f3eb5e9760836544eb8752d22b47e9595e3145ba48698e30b6a059457f387c95a0d497c2732db3b70576417190f06d3592c87ea42caca1f97a527d1c3095e287da47f51a7383c9a349678f5a0656981d7ac64fd6ea6b242fb28cffcf675a9f670a5c462f6e2b17bd4be98824b5dba4473737da8d51e538f230e253dc706789eb69b48b95ebe79efb0e040aeb94344c83afa2884e58f"))
(cfg
  test
  (define fx-k3072-q : String
    "ee3aa2686200b832d40ded83047db9561f5891cccf71bd82e7c2d53c485553078dd811ae7e479f93ef58a8bc7def1b7943a2077f00576f8cc0eda11f6feb8a33cdf0a1da456ee6dff43c9ce5ed5352140c3803b8cbd50744ada844b909e78cbec8c6d1f5ed91b2ccd05cdf8cc03d27e499ba521986ab07774c4a8d6534db57dee7d6f3b3d8dc59ea51ffa4d69c03bf368ff37a51be314f0cdfd54147e7a5931dda5b5da72564c1bfe72ee04d1b782a2c39136a6d6fb2f6078ee3cfd40f16bf4d"))
(cfg
  test
  (define fx-k3072-sha256-empty : String
    "1a75b68ca3f901ff6c7b47bea6687e7ce8bca20462f5247d2ac5a9ae281d095a6a5e7eb1257dc36cb76e5ac2343c5d36a113c2502663c135ea2048e7ade5e7db5295028e0c537ff7a4183deaac0fcccfec1a1f7284e740e4a3f6b3bf54c45ef064e89d3b7c82a0a43a22d21d51f806d5d94331fdc848115cfe3fbf1a148b024866c2bb410126270b72dd2f1b36ba320021e6325e19b932b428a154440bbb2c381b6a6a01afd3bc5055e8e0fd6df397d676c9c2ba77d146d749ac773a7599eefb63b050e340e3d24d90151f5cd8ebabfa356bb449ce9b23760260144fb64e05d4da743221de8aa8a0eeb6f365f823f6df8ec65342311922e7e19d22f64ca8af8aa9ebca1204b40160da89025b46976f4ee220deea940a5a74cc8f91edd26e42d28893ab7dad0659c6f707767b40bba2f96356869d3f3ca1e0a7f20a4b190710395bb26797bf9896092b119343d504bb37697d4167c74444609d8c1de204f48ac56cf8a664b302016e811efc8863f33ea82fe06f0a6b4b115e03dff212545870a2"))
(cfg
  test
  (define fx-k3072-sha256-abc : String
    "705e5e49fe7a5a2997c3ba5c72db783dd3495af5c7280b0eab952587c3a9d36c5868cac707fdd2d7a80860f276f6b7f5a25802ddaafa2febb65346cf5b05cc6a15f4f8ba9b82c028bbb9841b84ba5c2bab1303ba68e756183a1a015e2372eaa76db0f7820baa90ea7953a67a492605ea427754a05096a7f78581ec7bbea36cae41ac3119aa0fce296f358a26ff083388dcf0dee6b529c304980891c738e77b54b373c6855b13026945b5d3fff0e2b0071e2f3f71b03e3704b2a96d83b4371c2afe4408c6bb57826b050bae3d16a4dccc0fca1cb7447ba5662c3adad04545b37b2d31fe73965e3247aaf13107d335fd47669513a39b7ade35531d80519ed1071c968f61e41f6fe05606dc84a41c600fec1b5d9f15fc9bdb66c1575641d5b49576f9d533fc99086bf10e39c943c177282e92a81054dc685db978e1224bfa61b2b0da286cc4a4ca8aa7fbbe4d2350592ce18b33717a1412e9e377b2800ddd62ea5b4117e8b11e2b123c678878d96803e3eeb823a6251e7ad0ea36e36c124b44ca89"))
(cfg
  test
  (define fx-k3072-sha256-long : String
    "b6abb041a91b02ebe68e6bd1fb6c749cd4bdba47d6a8864bb9894d1fe46ea0091f8ef0c1ea32f0b83edeae52f6528d48b57f3687f699a878aaae861868c0bda130337e360a153366bb9dbf622ecbd38322ff5446eab215cc32925bbb83d4fe17e81b0573b8dd5406285095763c41c26d7158f204cff79be56b3a69c31e387d6f13c33b9ae1b553fc04d5486b8a50a379f63f6e32b8915ef5d0c91d44b91d9155293814d2e20e571697fc52b62a610f244b27d3c5780a85870cf6f2b45070d9e8135ec93c7fb959d2177ef38382b77d72c5e0bc88332c03f0fb4cb9bb338160fb85b65b2e255b5227ad6fc06ac16ab7dcf7fb5e88a009b91533b78eb03df481f4858d8058498aa5d049721f867f163558c1e76bec2a199267ffb7d6ada2b47fafc2a93b86e4b3eecd632aa8fd9b9725b6daffb78db44a47d83d49df91174469ced6bbd3dff5ab2f4ad654f0573cba790c48d4f3407fc7ccc2c6e9feae791aaab9c07b016540f5f084ccaf2f599449a29cbef337cbb8447fa429733cf3a6740372"))
(cfg
  test
  (define fx-k3072-sha512-empty : String
    "8cb72f6baf570799bee97fd5601ddbfab27d9a5ff4fd05cad061aa1d3a22aad0840149b7d0bd15d6e710ff629d813e544b6605478d5159d8d7e9ae5f8f5cca42f74e7d06fefcc1542690834dfedd29ca69cae02c95059063757738321441cd4cc654e38636934b00b313b329ff99fa80bc59e6d1cabb53212499606459a6fa36d1ffc7ef985068cf4e85c5c5c7944a52727c84b2736c7ede1a040a671efeb1f8673f658e1b988e83535b52d6be339c9dbd9290fffebdb1bf3010824a23e8f38b24f9b2756d18cd074aab2e1e690fc16818a095f3685b71fc8ee9cbe546bc2437bdd3b2bb421a94cad23d652728a96fe922d554d04897967a08791809bca15fbd7a37d4a5324a06bb2502edf75821a8afc460545e69eac776805b04a4309158b357ce86170b211c83d3202b496a3bf3ad90368b3bd7d4cf436ac27a800649a15b3cc3bcde68914528e1e15d03afc622b12e17899908dd5715705fd1dfd06abd9038cd8e79c3f102e716995523d8c475b40f67f4e4a411d6153c3d52d8a94152a4"))
(cfg
  test
  (define fx-k3072-sha512-abc : String
    "9ced1324f493d1a88f1cc23e16a4e9cb066fd25e29a3f4c6682c13572dfdad483c59c139c8960de1196c40e3c8b74dd48f16b338d437bd3b0ab09c6a736e7e44f5e31435e8b2677b3288c99e0992b2f2aa95304d74ad46886045dd27a2f88187e4465119efb518ee0ae0ef917341f89e3bb54bf51993edc2a10b63417a7e5fd3838be1586230a6149dd9757a7b8e076ecd773ce52b02b6d5145b78b62a6ad7f69b3714e696f0922cc85f51d565e3e3f22fec34c02efa345cf2e6ba1993bc4a14f642aa5653eb76c2c239f906fef4cd9d2ffa5ae12467ae86c367d832961bf41e67e87c65d083d14811668f29b10b74b4f68ddb806c7a5cfde629b50c4fb078b9bbe9e84c5ab5a9d9a80b9d054713650c2e1f52e4836be2a41986ef208018595f423d00a6572adb6f3305158cd6929ecd31ddbfc35fea547b16a12090ac9fcef297bbd7b0aca415fef115b045fa5a50437281f975ebc63ff04b6cc4d8afed9c080eb7ddd7a3c10621ea5facd340b3bd137086b28592a6bf845feeb6115fd52a8f"))
(cfg
  test
  (define fx-k3072-sha512-long : String
    "d06b483135ffbb804363172313b00ba81968c5fa793da668b85c2d155df49e2438e26e64cbccd2f337ac288dc7a348f7e97d8585bae24b4632ac5bd8e1d76805bcbc884994df930a4ea3b70736684db55bb947a78dca3df1a7ceb0611f7cff8c007fa2c53de921d7eb3e092b6509443c2b793ee200a542c54b82c68378986e1b7c7d6f139dfffbdf5525eb6f6d2133380d7cba0c09453a8cf9eccd80fb29cc94f5eda9ff0fd39ddfde663dd33f4fe5f6a1fd6f74a5f7512528b788f20996d71e7163f820750589ea44cb2896e9ff4b6efda3553126188282a09a8d79dda084a810c6025fbf17995a912c339117dbabc944a9b81229c9ac4ceb7eb4c6d4a8218e11e116360a0c971f7e15e298e295003e8915208579074e7ac2f5a1d6c6703e47ad70c75048d6703ae3198b8277eed73d7f90e08d23f6efcc9b983da09131abe32269aa0bcfc553c1c4177b6e4dcffccf63260901977e8fe343ffc04ddb8b23a00aeff3e6b1df26ae27056cf73fa6edc4188db6e89fc2316584f08cdedd10cbe2"))

(cfg test (import stdlib.crypto_rsa_arith as arith))
(cfg test (import stdlib.io))
(cfg test (import stdlib.string))

(cfg
  test
  (define (error-code [error : RsaSignError]) : i64
    (match error
      [(RsaSignKeyUnusable) 1]
      [(RsaSignRandom) 2]
      [(RsaSignStorage) 3]
      [(RsaSignFault) 4]
      [(RsaSignModulusWidth) 5]
      [(RsaSignMessageTooLong) 6])))

;: 0 when `actual` equals the exact-width hex `expected`, else 1.
(cfg
  test
  (define (differs [actual : (& bytes)] [expected : (& buf.ByteBuf)]) : i64
    (if (!= (buf.bytes-length actual) (buf.length expected))
      1
      (let
        [diff : i64 0]
        (for [i (iterator.range 0 (buf.length expected))]
          (when
            (!= (buf.bytes-ref actual i) (buf.ref expected i))
            (set! diff 1)))
        diff))))

;: Independent RFC 8017 section 9.2 check of a recovered representative:
;: 00 01, k - tLen - 3 `ff`, 00, the DigestInfo prefix, then SHA-2(message).
(cfg
  test
  (define (emsa-valid?
    [algorithm : RsaSignAlgorithm]
    [em : (& bytes)]
    [message : (& bytes)]) : bool
    (let
      [k : i64 (buf.bytes-length em)]
      [hex : buf.ByteBuf
        (match algorithm
          [(RsaSha2With256)
            (match (sha256.digest message)
              [(Sha256FinalizeOk d)
                (let
                  [t : buf.ByteBuf
                    (arith.hex-bytes "3031300d060960864801650304020105000420")]
                  (for [i (iterator.range 0 32)]
                    (set! t (buf.push t (sha256.digest-byte (& d) i))))
                  t)]
              [(Sha256FinalizeErr _) (io.panic "sha256")])]
          [(RsaSha2With512)
            (match (sha512.digest message)
              [(Sha512FinalizeOk d)
                (let
                  [t : buf.ByteBuf
                    (arith.hex-bytes "3051300d060960864801650304020305000440")]
                  (for [i (iterator.range 0 64)]
                    (set! t (buf.push t (sha512.digest-byte (& d) i))))
                  t)]
              [(Sha512FinalizeErr _) (io.panic "sha512")])])]
      [t-length : i64 (buf.length (& hex))]
      [ok : bool
        (and
          (= (buf.bytes-ref em 0) (cast 0 : u8))
          (= (buf.bytes-ref em 1) (cast 1 : u8))
          (= (buf.bytes-ref em (- (- k t-length) 1)) (cast 0 : u8)))]
      (for [i (iterator.range 2 (- (- k t-length) 1))]
        (when (!= (buf.bytes-ref em i) (cast 255 : u8)) (set! ok false)))
      (for [i (iterator.range 0 t-length)]
        (when
          (!= (buf.bytes-ref em (+ (- k t-length) i)) (buf.ref (& hex) i))
          (set! ok false)))
      ok)))

;: Sign, compare with the pow(EM, d, n) fixture, recover EM with the public
;: exponent and, for SHA-256, verify through `crypto_rsa_verify`.
(cfg
  test
  (define (signs-vector
    [key : (&mut private.RsaCrtKey)]
    [algorithm : RsaSignAlgorithm]
    [message-hex : (& str)]
    [signature-hex : (& str)]) : unit
    (let
      [width : i64 (core.modulus-octet-width (private.crt-key-public key))]
      [message : buf.ByteBuf (arith.hex-bytes message-hex)]
      [expected : buf.ByteBuf (private.padded signature-hex width)]
      (set! last-digest-wiped false)
      (set! last-encoded-wiped false)
      (match (sign! key algorithm (buf.as-bytes (& message)))
        [(RsaSignErr error)
          (test.assert-i64-eq (error-code error) 0 "signing succeeds")]
        [(RsaSigned signature)
          (test.assert-i64-eq
            (buf.length (& signature))
            width
            "modulus-width signature")
          (test.assert-i64-eq
            (differs (buf.as-bytes (& signature)) (& expected))
            0
            "signature matches pow(EM, d, n)")
          (test.assert-true last-digest-wiped "digest wiped")
          (test.assert-true last-encoded-wiped "encoded message wiped")
          (match (core.public-exponentiate
            (private.crt-key-public key)
            (buf.as-bytes (& signature)))
            [(ErrRsaPublicBytes _) (io.panic "public exponentiation")]
            [(OkRsaPublicBytes em)
              (test.assert-true
                (emsa-valid?
                  algorithm
                  (buf.as-bytes (& em))
                  (buf.as-bytes (& message)))
                "s^e mod n is the EMSA-PKCS1-v1_5 block")])
          (match algorithm
            [(RsaSha2With256)
              (match (verify.verify-pkcs1-sha256
                (private.crt-key-public key)
                (buf.as-bytes (& message))
                (buf.as-bytes (& signature)))
                [(RsaVerifyOk) unit]
                [_ (io.panic "crypto_rsa_verify rejected the signature")])]
            [(RsaSha2With512) unit])]))))

(cfg
  test
  (define (signs-all
    [key : (&mut private.RsaCrtKey)]
    [sha256-empty : (& str)]
    [sha256-abc : (& str)]
    [sha256-long : (& str)]
    [sha512-empty : (& str)]
    [sha512-abc : (& str)]
    [sha512-long : (& str)]) : unit
    (signs-vector key (RsaSha2With256) (& fx-msg-empty) sha256-empty)
    (signs-vector key (RsaSha2With256) (& fx-msg-abc) sha256-abc)
    (signs-vector key (RsaSha2With256) (& fx-msg-long) sha256-long)
    (signs-vector key (RsaSha2With512) (& fx-msg-empty) sha512-empty)
    (signs-vector key (RsaSha2With512) (& fx-msg-abc) sha512-abc)
    (signs-vector key (RsaSha2With512) (& fx-msg-long) sha512-long)
    ; Fresh blinding, identical PKCS#1 v1.5 bytes.
    (signs-vector key (RsaSha2With256) (& fx-msg-abc) sha256-abc)
    (signs-vector key (RsaSha2With512) (& fx-msg-abc) sha512-abc)
    (test.assert-true (private.crt-key-live? key) "key stays live")))

(cfg
  test
  (define (key-2048) : private.RsaCrtKey
    (private.key-of
      (& fx-k2048-n)
      (& fx-k2048-d)
      (& fx-k2048-iqmp)
      (& fx-k2048-p)
      (& fx-k2048-q))))

(test
  crypto-rsa-sign-2048-vectors
  (with
    ([key (key-2048) private.close-crt-key])
    (signs-all
      (&mut key)
      (& fx-k2048-sha256-empty)
      (& fx-k2048-sha256-abc)
      (& fx-k2048-sha256-long)
      (& fx-k2048-sha512-empty)
      (& fx-k2048-sha512-abc)
      (& fx-k2048-sha512-long))))

(test
  crypto-rsa-sign-3072-vectors
  (with
    ([key
        (private.key-of
          (& fx-k3072-n)
          (& fx-k3072-d)
          (& fx-k3072-iqmp)
          (& fx-k3072-p)
          (& fx-k3072-q))
        private.close-crt-key])
    (signs-all
      (&mut key)
      (& fx-k3072-sha256-empty)
      (& fx-k3072-sha256-abc)
      (& fx-k3072-sha256-long)
      (& fx-k3072-sha512-empty)
      (& fx-k3072-sha512-abc)
      (& fx-k3072-sha512-long))))

(cfg
  test
  (define (octet [octets : (& buf.ByteBuf)] [index : i64]) : i64
    (cast (buf.ref octets index) : i64)))

;: The encoder's width bound: tLen + 10 rejected, tLen + 11 holds exactly
;: eight `ff`, and every wider width one more.
(cfg
  test
  (define (encoder-widths [algorithm : RsaSignAlgorithm]) : unit
    (let
      [t-length : i64 (digest-info-length algorithm)]
      [digest : (Array u8 64) (make-array u8 64)]
      [h-length : i64 (- t-length 19)]
      (for [i (iterator.range 0 64)]
        (set! (array-ref digest i) (cast (+ i 1) : u8)))
      (for [width (iterator.range 0 (+ t-length 11))]
        (match (encode-pkcs1 algorithm (slice-view digest 0 h-length) width)
          [(OkEncoded _) (io.panic "accepted a too-short modulus width")]
          [(ErrEncoded error)
            (test.assert-i64-eq (error-code error) 5 "too-short width")]))
      (match (encode-pkcs1
        algorithm
        (slice-view digest 0 h-length)
        (+ core.rsa-maximum-modulus-bytes 1))
        [(OkEncoded _) (io.panic "accepted an oversized width")]
        [(ErrEncoded error)
          (test.assert-i64-eq (error-code error) 5 "oversized width")])
      (for [extra (iterator.range 0 3)]
        (let
          [width : i64 (+ (+ t-length 11) extra)]
          (match (encode-pkcs1 algorithm (slice-view digest 0 h-length) width)
            [(ErrEncoded _) (io.panic "rejected a minimal width")]
            [(OkEncoded encoded)
              (test.assert-i64-eq (buf.length (& encoded)) width "exact width")
              (test.assert-i64-eq (octet (& encoded) 0) 0 "leading 00")
              (test.assert-i64-eq (octet (& encoded) 1) 1 "block type 01")
              (for [i (iterator.range 2 (+ 10 extra))]
                (test.assert-i64-eq (octet (& encoded) i) 255 "ff padding"))
              (test.assert-i64-eq
                (octet (& encoded) (+ 10 extra))
                0
                "padding separator")
              (for [i (iterator.range 0 19)]
                (test.assert-i64-eq
                  (octet (& encoded) (+ (+ 11 extra) i))
                  (cast
                    (match algorithm
                      [(RsaSha2With256)
                        (array-ref verify.rsa-sha256-digest-info-prefix i)]
                      [(RsaSha2With512)
                        (array-ref rsa-sha512-digest-info-prefix i)])
                    : i64)
                  "DigestInfo prefix"))
              (for [i (iterator.range 0 h-length)]
                (test.assert-i64-eq
                  (octet (& encoded) (+ (+ 30 extra) i))
                  (+ i 1)
                  "digest octets"))]))))))

(test
  crypto-rsa-sign-encoder-width-boundary
  (test.assert-i64-eq (digest-info-length (RsaSha2With256)) 51 "SHA-256 tLen")
  (test.assert-i64-eq (digest-info-length (RsaSha2With512)) 83 "SHA-512 tLen")
  (encoder-widths (RsaSha2With256))
  (encoder-widths (RsaSha2With512)))

(test
  crypto-rsa-sign-fault-poisons-key
  (with
    ([key (key-2048) private.close-crt-key])
    (let
      [message : buf.ByteBuf (arith.hex-bytes (& fx-msg-abc))]
      (private.set-test-hooks! (cast 7358 : u64) 0 true)
      (set! last-encoded-wiped false)
      (match (sign! (&mut key) (RsaSha2With256) (buf.as-bytes (& message)))
        [(RsaSigned _) (io.panic "released a faulted signature")]
        [(RsaSignErr error)
          (test.assert-i64-eq (error-code error) 4 "fault reported")])
      (test.assert-true last-encoded-wiped "encoded message wiped on fault")
      (private.set-test-hooks! (cast 7358 : u64) 0 false)
      (test.assert-false (private.crt-key-live? (& key)) "key poisoned")
      (match (sign! (&mut key) (RsaSha2With512) (buf.as-bytes (& message)))
        [(RsaSigned _) (io.panic "signed with a poisoned key")]
        [(RsaSignErr error)
          (test.assert-i64-eq (error-code error) 1 "poisoned key refused")]))))

(test
  crypto-rsa-sign-random-failure-keeps-key
  (with
    ([key (key-2048) private.close-crt-key])
    (let
      [message : buf.ByteBuf (arith.hex-bytes (& fx-msg-empty))]
      (for [fill (iterator.range 1 3)]
        (private.set-test-hooks! (cast 7358 : u64) fill false)
        (set! last-digest-wiped false)
        (set! last-encoded-wiped false)
        (match (sign! (&mut key) (RsaSha2With512) (buf.as-bytes (& message)))
          [(RsaSigned _) (io.panic "signed without entropy")]
          [(RsaSignErr error)
            (test.assert-i64-eq (error-code error) 2 "random failure")])
        (test.assert-true last-digest-wiped "digest wiped on failure")
        (test.assert-true last-encoded-wiped "encoded message wiped on failure"))
      (private.set-test-hooks! (cast 7358 : u64) 0 false)
      (test.assert-true (private.crt-key-live? (& key)) "key stays live")
      (signs-vector
        (&mut key)
        (RsaSha2With512)
        (& fx-msg-empty)
        (& fx-k2048-sha512-empty)))))

(test
  crypto-rsa-sign-algorithms-differ
  (test.assert-true
    (not (string.eq (& fx-k2048-sha256-abc) (& fx-k2048-sha512-abc)))
    "SHA-256 and SHA-512 signatures differ"))