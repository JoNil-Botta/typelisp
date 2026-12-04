# OpenSSH hashed known_hosts fixtures

- `ssh-keygen-hashed.txt`: output of `ssh-keygen -H` (OpenSSH 10.6p1) over a
  plaintext file listing, in order, `example.com`, `[example.com]:2222`,
  `2001:db8::1`, `[2001:db8::1]:2222`, `a.example`,
  `host-55-bytes-padding-boundary-xxxxxxxxxxxxx.example.net` and
  `[git.example.org]:65535`, all with one throwaway ed25519 host key. Salts are
  random. `ssh-keygen -F <host> -f ssh-keygen-hashed.txt` finds each host.
- `pinned-salt.txt`: the selectors with salt bytes `00..13` pinned by issue
  #7373 for `example.com`, `[example.com]:2222`, `2001:db8::1` and
  `[2001:db8::1]:2222`, each confirmed with `ssh-keygen -F`.

The tests only read these files; they never run `ssh-keygen`.
