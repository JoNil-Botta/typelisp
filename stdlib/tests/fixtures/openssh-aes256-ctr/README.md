# OpenSSH aes256-ctr private-section fixtures

Each line of `payloads.txt` is `name length key counter plaintext ciphertext`
(hex). The plaintext is the private section of a throwaway, unencrypted
`ssh-keygen` 10.6p1 key (`ed25519`, `ecdsa` P-256): checkints, key fields and
comment, with the `none` padding replaced by OpenSSH's deterministic `1,2,3,...`
padding to the 16-byte `aes256-ctr` block. The ciphertext was produced by an
independent AES-256-CTR implementation (Python `cryptography`) with key
`20..3f` and counter `0123456789abcdef00fffffffffffffe`, whose third block
carries through seven bytes. The keys protect nothing. The tests never run an
external program.
