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
