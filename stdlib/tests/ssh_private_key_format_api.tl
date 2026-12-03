; Frozen disposable test vectors generated with OpenSSH 10.6p1 ssh-keygen
; -t ed25519 or -t rsa -b 2048, -a 4, with empty passphrase or "fixture".
; External clear-list controls reserialize the same keys with ssh-keygen -p
; and repad to 16. The normal driver uses only these checked-in bytes.
(import stdlib.ssh_private_key_format as key)
(import stdlib.crypto_secret as secret)
(import stdlib.base64 as b64)
(import stdlib.byte_buf as buf)
(import stdlib.iterator)
(import stdlib.test)

(define (ed25519-clear) : String
  "-----BEGIN OPENSSH PRIVATE KEY-----\nb3BlbnNzaC1rZXktdjEAAAAABG5vbmUAAAAEbm9uZQAAAAAAAAABAAAAMwAAAAtzc2gtZW\nQyNTUxOQAAACCmcHi08PVV5DnuQYR0r4hdMd3hjUnjKjQ4hO1yQ38E7gAAAIg+R1fOPkdX\nzgAAAAtzc2gtZWQyNTUxOQAAACCmcHi08PVV5DnuQYR0r4hdMd3hjUnjKjQ4hO1yQ38E7g\nAAAECBm7k5chpxcL0X9DQhGBDjGhETre14rEZBYwZvV2Br6aZweLTw9VXkOe5BhHSviF0x\n3eGNSeMqNDiE7XJDfwTuAAAAAAECAwQF\n-----END OPENSSH PRIVATE KEY-----\n")

(define (ed25519-bcrypt) : String
  "-----BEGIN OPENSSH PRIVATE KEY-----\nb3BlbnNzaC1rZXktdjEAAAAACmFlczI1Ni1jdHIAAAAGYmNyeXB0AAAAGAAAABDDhpGo9A\nCPMgvSSQ4ZxTZkAAAABAAAAAEAAAAzAAAAC3NzaC1lZDI1NTE5AAAAIEI9UE8OVI4CnLis\nl5CdWnc1dAm7Zkqh5aG33iIshGNFAAAAkNuyALRAAmz7wvqXmT5kUoldYrrrNlGdL+pVuZ\nDvwjkh7x1fSmMKwSRqIrpDqJPPqhgqpwVHVI0XqAkT8Duwb/z4pHB4XmNDCwBX3ut2kMP6\n8ypEahDZJAwmzFVJ2SdwawtNJP1pVcfVO1suA4b2H12EybB9hbl+AtFrHa2dpaqgo/JxJB\nFXgzUjh+JkxxrTqw==\n-----END OPENSSH PRIVATE KEY-----\n")

(define (ed25519-list) : String
  "r2qo7q9qqO4AAAALc3NoLWVkMjU1MTkAAAAgQj1QTw5UjgKcuKyXkJ1adzV0CbtmSqHlobfeIiyEY0UAAABADV643wtZ8m4HGr/FKQqr0O0VGGppa+omtnC43GT+KtBCPVBPDlSOApy4rJeQnVp3NXQJu2ZKoeWht94iLIRjRQAAAAABAgMEBQYHCAkKCwwN")

(define (rsa-clear) : String
  "-----BEGIN OPENSSH PRIVATE KEY-----\r\nb3BlbnNzaC1rZXktdjEAAAAABG5vbmUAAAAEbm9uZQAAAAAAAAABAAABFwAAAAdzc2gtcn\r\nNhAAAAAwEAAQAAAQEAzs8wEDl+LcHslJZInOHs+II3sXK1Puol4+9w31dnxvl3e1zG02kh\r\nKCdDA78yj4OsutJHHiuIsD2/o7pF0eKs0YUmRIwJtVKfHlfucS5n8NmdbiJffYAUuGcrb4\r\nT/8B3OafYWys/r9nL+AqNnmGUF1293i+aj0NkMYEj8zP1RD/zy1ejNLbstC7En0M9KhoIb\r\nkSREahfTpnCXuAELUiiik3rWJ6ugJb8foeFvUzOxzo7rxAZkM7PdIQ4GzUx5lwzAGZISYA\r\n3Ahy4Cx17ZtMSn2rh+wCbzdASW+jfFZVAPdma2PbcVdzGcV50woH4jgXAsid0GmEdqH2QV\r\nOzDcqIhtVQAAA8C/FsCMvxbAjAAAAAdzc2gtcnNhAAABAQDOzzAQOX4tweyUlkic4ez4gj\r\nexcrU+6iXj73DfV2fG+Xd7XMbTaSEoJ0MDvzKPg6y60kceK4iwPb+jukXR4qzRhSZEjAm1\r\nUp8eV+5xLmfw2Z1uIl99gBS4ZytvhP/wHc5p9hbKz+v2cv4Co2eYZQXXb3eL5qPQ2QxgSP\r\nzM/VEP/PLV6M0tuy0LsSfQz0qGghuRJERqF9OmcJe4AQtSKKKTetYnq6Alvx+h4W9TM7HO\r\njuvEBmQzs90hDgbNTHmXDMAZkhJgDcCHLgLHXtm0xKfauH7AJvN0BJb6N8VlUA92ZrY9tx\r\nV3MZxXnTCgfiOBcCyJ3QaYR2ofZBU7MNyoiG1VAAAAAwEAAQAAAQAPlbP6yQZd9uL3+JJM\r\nxkbIHHILfIg1j0ofMPRZ1Fmk+Dg9kuqF1IKT5s+JSP+LqqHZ605CMwgoNeMK+NbZoAIjgO\r\nv3FvGFWU5V6Ez2+QcKsq+HNO5qw/vrwJSYoRZzdx+OwyWJD52p0xUayEsehCBqUYNaBt25\r\n951T5TQt03ooIOZGrcLlsgWor89JYe1UKmPPKk9fsrAyWvkT68pSFSWf/uFmfMxCwUDYg2\r\npkbI8nAPPdHeGPYgMbZzRLJNgoxfUx3mGqHSxOpjGXrCaeXIas9XivIJaCK/THB2eoTWao\r\nvHuMdIqsvQREcGz2v393PFg/Sj/TPTvH3NhR6mhzIJ2xAAAAgQCF4LNgH/Y61/Ol61N100\r\nNbrqKisevB4WPNmNq6akTqje50L23J0ETXPVDmzumpq6ZlplnelqdkKGFgERffH/mfRsfY\r\n5AjR2TiOb71byexsPFnqCVn5WD1cDcA3t9IdhKaFkTpom/nJisDJU4Zx/XVmCMDMrDD/zZ\r\nvPRAnnNE8Q4AAAAIEA8oLV0cyQ3Ipq0oIcKbKzhXgoYHqMNB/Txoc8diHDXg7nZ2KCt6Bm\r\nS6HaNMcULRAmqXvpqgIO9DaBOBofMUNxwdJappnI8BJwb56CVBKBoGbuF4NczKj12Qxc3v\r\nrmVUSaydAJ0KlWgvv9uII2rf+743s25NToK8dVg5ocPl16QREAAACBANpP/O9obSZ4DLul\r\nR2rKhGYYdZweMZQKyHCTWhaWtOAbK1CIApoyDCVhUmhC211R7JZoAQMp9LXWVMoe0WpMXk\r\n8jBM1rOqVQB0I56lwdBoXW+CCUzecMcwGgWjJ1tcIeP1hkFSpNS5FVDkjSpBO4h5DNhLsx\r\n/3BBjdPFJVeTUqgFAAAACWMxMjktdGVzdAE=\r\n-----END OPENSSH PRIVATE KEY-----\r\n")

(define (rsa-bcrypt) : String
  "-----BEGIN OPENSSH PRIVATE KEY-----\r\nb3BlbnNzaC1rZXktdjEAAAAACmFlczI1Ni1jdHIAAAAGYmNyeXB0AAAAGAAAABBqt7FCfU\r\n/+751DCv5325oBAAAABAAAAAEAAAEXAAAAB3NzaC1yc2EAAAADAQABAAABAQC1L871txly\r\nsW7R8WVvlsHhMPmtShumGQ9eTpCYNRZVZfI+82r6dlFeumbhz7ZJH7+dV/AxZuRcxugsfD\r\nmLJ3m4l1WQ5kpGnSehgF/m2YHa86yZ+1vGx2jTOn4opTuHkig1oq21aZ/dnzOKUan7E4J5\r\n6S+KuP1kZVYIQISIIOWKAFy4S2EPN3hIku2WbdO4Uwf/BqH1XxCyZ+1ChPlWmLAw8g/Y/7\r\nPoS3XXQD3AQbMcODDUY8WoEcspD6p/HADIQz4p0DgtLi7NxMLd5IVbxuq1TWoqMftwV+Rr\r\nXPrKvcte/eOYC7Qo4Kx+okCfUvvCbhYAZsPt8XHQZVbDMG8zm3KXAAADwB0KNvrQIqA7tA\r\nNND/QLpDXnnTbE57XrLdV8lNPPciiz1CvUIuAGa+EMT3c1pt0tjwhphTdqeFSzXSm4kW4z\r\nrXaTCs9ZLVDNNJTsf02sz+wWOizT5uLq5I3FU44QrKf2Wxd3cnWxQWku2qRQ96Xqvv0G77\r\nYio+gkLrej3k7+JGNVyxTKHE/UeELFDru85ki+sXJ2BQAg8VGaL8s2vzpjF5VrIUn3NlpR\r\ny9M2SQddsQvAsV5XNQeEZ1dopadt7VYTmmpP1+f9OnD0AsEKxaZ5behlguFrCAKyTCtDsK\r\nH3T7JcoXri3ZdlAFFacatQemauOuPfMs+hA2J1WBZ2i84lXJR+CHGvbutyW57MOogCCHJC\r\nzl1n0zjZk09EEFq94hWnYZFk8W+K6uhaeNDHJd9gGAaquxSEdMGvjHuFI8R6LygZnp5rVp\r\ndteuXwJWKk7ZPi5HUYBwNq2rMhYSnoCy8NnfTgieWtUWcpxqfXaK0t2QaaqRemaT1lZVDW\r\nkL5LhdojgJgJymEH6ZwKOyGHFgXfxlSUOgMm8BENUlUVXg9A2GSdMciTduvt/u43DyQPu0\r\n/SigrW81k/SVYZ3WYKMvwVk60gEttry5IADvS5a9rG759c2Do2y/EaaiTLx67yrXEaVamJ\r\n7cOn8LsogJo+kE8T1eazBUHgvEvr87tpHQmj/e0KCK4a+TMJs3u8yWvvd9fCSGTeftjP+o\r\nuGTkQRFrXkYGJjiSpmd4bMMyK5M7pg/M3SOr5OEpX3HsXXXoy0EGp2MZgiYEzqDDA9QDuq\r\n04JKaBk6Fajs8zFh3dG+9A58Kqw7r8LOIL0FBhjCc7L+DHWKCykJY4YbqOgFKeKgS+h8xP\r\nYUrmLNLLdsYF1Fimml6Tg9CGXdhR2vR8cW+pH3+x5Rr+5SLvN1MZg56KbWwW/XhmtGQneC\r\nKOPKnoaT+oibIlylFpSfHis0cey0zEQ2CDq0hW5rWKJZRvCYCN/y57nhTfodkn61ZP/d0n\r\n8um96VLaYbpfASjdq8Ox64Tcq5waFNdverZMkaCMAwyj+svr+4ycKsMo1EYtCocmeh3ptu\r\nU9iUM01k8EBULduVEYc0jnA1/rE+QqIkumIM4ZW+PG3WMhrNkYMGxRKmGFJiT8RE2GOQ5D\r\n59MFuUwlsUyln+E4bIEF8Yp3ePEBT0luW52fjQif+nW6kwkg2Fe/IvZ4oLnDSJl7BjMhtl\r\niJhVWhAKN9knXyY0urpUIgNbvnQ1TVyX2YcGptvoARe+L/AB9hgLh6w2O51jvKPCjIM3IF\r\nvah9mUPg==\r\n-----END OPENSSH PRIVATE KEY-----\r\n")

(define (rsa-list) : String
  "/9z8E//c/BMAAAAHc3NoLXJzYQAAAQEAtS/O9bcZcrFu0fFlb5bB4TD5rUobphkPXk6QmDUWVWXyPvNq+nZRXrpm4c+2SR+/nVfwMWbkXMboLHw5iyd5uJdVkOZKRp0noYBf5tmB2vOsmftbxsdo0zp+KKU7h5IoNaKttWmf3Z8zilGp+xOCeekvirj9ZGVWCECEiCDligBcuEthDzd4SJLtlm3TuFMH/wah9V8QsmftQoT5VpiwMPIP2P+z6Et110A9wEGzHDgw1GPFqBHLKQ+qfxwAyEM+KdA4LS4uzcTC3eSFW8bqtU1qKjH7cFfka1z6yr3LXv3jmAu0KOCsfqJAn1L7wm4WAGbD7fFx0GVWwzBvM5tylwAAAAMBAAEAAAEAKZFf1mCc/oK1jYXnwyufrGXbikWrxTYPoA+/PaRETPBYHNgkrXSSo3x5WQoZ5HnbsKH5saPM9XoOzxHq88FpPA/AKj+jP8MTUgqNNf2lvJFWAne37QlXw8oyImoSF77Q6ck6OBoU+rfpD60/paIqt4Rni1h4jd1v2PHQVhjSAJBE3735frA2Rpiqx8yV+2YNiZbTuwyxGrf+TuIaIWpXAMg+i5IbcwHmhd0uyFAlcOjfveGHt7OUdU+Z6zQPwSFjgVcD57flL5GyG2BDypWDPwb4GIc8Iu5+Z1vwmTFOOWA6mfC7DFreIPG/5hebf9szv2nCryeq387eHzZzzdp9gQAAAIEAxnI11mQHs4DeXfn1x1N1WtzBMQk0p/RS7m72h9pDE7/+GdpRSHSVHmhKB0LVJfOxS3nN0e3WDe1mwrvg5LsOkR2J9cJjxmGiMx6u5pUC3uEwDsr9OQRONdZdhI/2lxE46p3VpjQoVG3KlW61A1rXYAsYAVZUclQfj1lAnaoqGIQAAACBANrpTr/LaH/xbtKCLXbzDpqz2AX7IdxnxifIvhyaOV6QFyrkhRMi1V0MbMHYNmsZgXGjkhJRPU4swxBnSuGoUFKE5V7vwIQPX8tNwYiORdBnBpQ+YM84VtnS5Q4zv/E9trNC0Jxs08Oe0uvEtgTVZXa6be7kF/iixkv/92+IKXuBAAAAgQDT4kwdD5OZiEWH2Bl6Vk5Ld+d1iuV9g9SRsSxzKdxlXkt1aO2kDAVqcj4vj2xLEN2s0J2Sl/E8ClHGJu/HPWtLbBMRuJEGG5t3KE20Lek0cvcBYYpQjwg6tMKrsQj678zc/Gg4p1J/KSUAl9gYd+5vD6qPb6TpljOdh0469XZaFwAAAAljMTI5LXRlc3QB")

(define (assert-wiped [h : (& secret.SecretHandle)] [n : i64]) : unit
  (test.assert-true
    (not
      (unsafe
        (secret.storage-live? h.storage h.generation)))
    "storage closed")
  (let
    [p
      (unsafe
        (secret.storage-data h.storage))]
    (for [i (iterator.range 0 n)]
      (test.assert-i64-eq
        (cast
          (unsafe
            (ptr-read (ptr-offset p i)))
          : i64)
        0
        "capacity wiped"))))

(define (check-result [result : key.KeyResult] [rsa : bool]) : unit
  (match result
    [(ErrKey _) (test.assert-true false "valid private list rejected")]
    [(OkKey raw)
      (let
        [h : secret.SecretHandle
          (match (& raw)
            [(Ed25519Key seed pub)
              (test.assert-false rsa "algorithm")
              (test.assert-i64-eq pub.len 32 "Ed25519 public length")
              (test.assert-i64-eq (secret.bytes-length seed) 32 "seed length")
              seed.handle]
            [(RsaKey n e d inv p q)
              (test.assert-true rsa "RSA algorithm")
              (test.assert-i64-eq n.len 256 "2048-bit modulus")
              (test.assert-i64-eq e.len 3 "exponent")
              (test.assert-true
                (and
                  (> (secret.bytes-length d) 0)
                  (> (secret.bytes-length inv) 0)
                  (> (secret.bytes-length p) 0)
                  (> (secret.bytes-length q) 0))
                "RSA components")
              d.handle])]
        [capacity
          (unsafe
            (secret.live-capacity h.storage h.generation))]
        (key.close-key raw)
        (assert-wiped (& h) capacity))]))

(define (clear-fixture [text : String] [rsa : bool]) : unit
  (match (key.parse-envelope
    (buf.str-as-bytes (& text))
    (& (key.default-limits)))
    [(ErrEnvelope _) (test.assert-true false "clear envelope rejected")]
    [(OkEnvelope envelope)
      (let
        [h (key.payload (& envelope)).handle]
        [n (secret.bytes-length (key.payload (& envelope)))]
        (check-result (key.open-clear envelope) rsa)
        (assert-wiped (& h) n))]))

(define (protected-fixture [text : String] [list-text : String] [rsa : bool]) : unit
  (match (key.parse-envelope
    (buf.str-as-bytes (& text))
    (& (key.default-limits)))
    [(ErrEnvelope _) (test.assert-true false "bcrypt envelope rejected")]
    [(OkEnvelope env)
      (let
        [meta (key.header (& env))]
        (test.assert-i64-eq meta.rounds 4 "public bcrypt rounds")
        (test.assert-i64-eq meta.salt.len 16 "public salt")
        (match (b64.decode (buf.str-as-bytes (& list-text)) 4096)
          [(Base64DecodeErr _) (test.assert-true false "fixture alphabet")]
          [(Base64DecodeOk bytes)
            (match (secret.bytes-from-bytes
              (buf.as-bytes (& bytes))
              (+ bytes.len 8))
              [(SecretBytesErr _) (test.assert-true false "fixture owner")]
              [(SecretBytesOk clear)
                (let
                  [h clear.handle]
                  (check-result (key.parse-decrypted (& env) clear) rsa)
                  (assert-wiped (& h) (+ bytes.len 8)))])
            (set!
              (array-ref bytes.slots 0)
              (bit-xor (array-ref bytes.slots 0) (cast 1 : u8)))
            (match (secret.bytes-from-bytes (buf.as-bytes (& bytes)) bytes.len)
              [(SecretBytesErr _) (test.assert-true false "corrupt owner")]
              [(SecretBytesOk clear)
                (let
                  [h clear.handle]
                  (match (key.parse-decrypted (& env) clear)
                    [(ErrKey (WrongPassphraseOrCorruptKey)) unit]
                    [(ErrKey _) (test.assert-true false "protected collapse")]
                    [(OkKey k)
                      (key.close-key k)
                      (test.assert-true false "accepted corruption")])
                  (assert-wiped (& h) bytes.len))])])
        (match (key.open-clear env)
          [(ErrKey (PassphraseRequired)) unit]
          [(ErrKey _) (test.assert-true false "passphrase classification")]
          [(OkKey k)
            (key.close-key k)
            (test.assert-true false "accepted ciphertext")]))]))

(define (selected-storage [text : String] [capacity : i64] [ok : bool]) : unit
  (let
    [data (buf.with-capacity capacity)]
    (for [i (iterator.range 0 capacity)]
      (set! data (buf.push data (cast 165 : u8))))
    (match (secret.bytes-from-bytes (buf.as-bytes (& data)) capacity)
      [(SecretBytesErr _) (test.assert-true false "test storage")]
      [(SecretBytesOk dst)
        (let
          [h dst.handle]
          (match (key.parse-envelope-using
            (buf.str-as-bytes (& text))
            (& (key.default-limits))
            (UseScratch dst))
            [(OkEnvelope env)
              (key.close-envelope env)
              (test.assert-true ok "unexpected envelope")]
            [(ErrEnvelope _) (test.assert-false ok "expected envelope")])
          (assert-wiped (& h) capacity))])))

(define (main) : i64
  (selected-storage (ed25519-clear) 512 true)
  (selected-storage (ed25519-clear) 16 false)
  (selected-storage "" 64 false)
  (selected-storage
    "-----BEGIN OPENSSH PRIVATE KEY-----\nAB==\n-----END OPENSSH PRIVATE KEY-----\n"
    64
    false)
  (selected-storage
    "-----BEGIN OPENSSH PRIVATE KEY-----\nAAAA\n-----END OPENSSH PRIVATE KEY-----\n"
    64
    false)
  (clear-fixture (ed25519-clear) false)
  (clear-fixture (rsa-clear) true)
  (protected-fixture (ed25519-bcrypt) (ed25519-list) false)
  (protected-fixture (rsa-bcrypt) (rsa-list) true)
  42)