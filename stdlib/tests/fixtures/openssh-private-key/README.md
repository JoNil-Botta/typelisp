These are disposable OpenSSH test keys. The Ed25519 key was generated with
`ssh-keygen -t ed25519 -a 4 -C c168-fixture -N fixture`. The unencrypted
fixture is the same key rewritten with `ssh-keygen -p -P fixture -N ''`.
The RSA fixture was generated with `ssh-keygen -t rsa -b 1024 -a 4 -C
c168-fixture -N fixture`. The public fixture is the Ed25519 public-key blob
from the generated `.pub` file, in base64.

The encrypted mutations flip one bit of the first checkint or last padding
byte or the first seed byte in CTR ciphertext, or alter the cipher name or bcrypt round count in
the envelope. The clear mutations flip a bit of the seed or inner public
key. Each mutation preserves the surrounding armor and field lengths.

The `rsa2048-*` fixtures are a disposable 2048-bit RSA key (ssh-keygen and
openssl at authoring time only; tests never run them):
`rsa2048-encrypted.txt` uses `-a 4 -C c212-fixture -N fixture`,
`rsa2048-clear.txt` is the same key with the passphrase removed,
`rsa2048-public.txt` is its public-key blob in base64, and
`rsa2048-sha256.txt`/`rsa2048-sha512.txt` are base64 OpenSSL
RSASSA-PKCS1-v1_5 signatures over the bytes `2a 00 ff 00 0a`.
`tests/integration/c212_ssh_private_key_rsa.tl` derives its field, factor-swap and ciphertext
mutations from these fixtures in memory.

Recipe used to generate the `rsa2048-*` fixtures (run in a scratch directory):

```sh
ssh-keygen -q -t rsa -b 2048 -a 4 -C c212-fixture -N fixture -f key
cp key rsa2048-encrypted.txt
cp key clear && ssh-keygen -q -p -P fixture -N '' -f clear && cp clear rsa2048-clear.txt
cut -d' ' -f2 key.pub > rsa2048-public.txt
cp clear key.pem && ssh-keygen -q -p -N '' -m PEM -f key.pem
for bits in 256 512; do
  printf '\052\000\377\000\012' | openssl dgst "-sha$bits" -sign key.pem |
    base64 -w0 > "rsa2048-sha$bits.txt"
  printf '\n' >> "rsa2048-sha$bits.txt"
done
```
