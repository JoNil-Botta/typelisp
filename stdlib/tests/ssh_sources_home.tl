;# A disposable home directory for ssh_sources tests and fixtures: `.ssh`
;# with a known_hosts file and default key files.
(import stdlib.byte_buf as buf)
(import stdlib.fs)
(import stdlib.io)
(import stdlib.str_cat)
(import stdlib.string)

;: `<root>/.ssh/<name>`.
(define (ssh-file [root : (& str)] [name : (& str)]) : String
  (str_cat.str-cat (string.copy root) "/.ssh/" (string.copy name)))

;: Write `<root>/.ssh/<name>`, creating the directories.
(define (put! [root : (& str)] [name : (& str)] [contents : (& bytes)]) : unit
  (match (fs.try-mkdir-if-missing root)
    [(ErrIoUnit _) (io.panic "fake home: mkdir")]
    [(OkIoUnit) unit])
  (match (fs.try-mkdir-if-missing (& (ssh-file root "")))
    [(ErrIoUnit _) (io.panic "fake home: mkdir .ssh")]
    [(OkIoUnit) unit])
  (match (io.try-write-file (& (ssh-file root name)) contents)
    [(ErrIoUnit _) (io.panic "fake home: write")]
    [(OkIoUnit) unit]))

;: A new empty home directory in the host's temporary root.
(define (temp-home) : String
  (match (fs.try-create-temp-dir "ssh-sources")
    [(OkIoString path) path]
    [(ErrIoString _) (io.panic "fake home: temp dir")]))

;: The contents of `<root>/.ssh/<name>`, or empty when it is absent.
(define (contents [root : (& str)] [name : (& str)]) : String
  (match (io.try-read-file (& (ssh-file root name)))
    [(OkIoBytes data) (buf.to-string data)]
    [(ErrIoBytes _) ""]))

;: Remove every file the tests write, then the directories.
(define (remove-home! [root : (& str)]) : unit
  (let
    [names (array "known_hosts" "known_hosts.override" "id_ed25519" "id_rsa")]
    (for [name (& names)]
      (match (fs.try-remove-file-if-exists (& (ssh-file root name)))
        [_ unit])))
  (match (fs.try-remove-dir-if-exists (& (ssh-file root "")))
    [_ unit])
  (match (fs.try-remove-dir-if-exists root)
    [_ unit]))