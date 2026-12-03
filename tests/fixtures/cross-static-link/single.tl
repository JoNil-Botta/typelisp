(import stdlib.fs)
(import stdlib.io)
(import stdlib.string)
(cfg windows (import stdlib.fs_rooted_windows as rooted))
(cfg linux (import stdlib.fs_rooted_linux as rooted))

(cfg
  windows
  (define (rooted-ready? [path : (& str)]) : bool
    (match (rooted.wide-name path false 256)
      [(Encoded units) (> (array-length units) 0)]
      [_ false])))

(cfg
  linux
  (define (rooted-ready? [path : (& str)]) : bool
    (with
      ([root
          (rooted.linux-rooted-open-root
            path
            rooted.linux-rooted-never-cancelled)
          rooted.cleanup-linux-rooted-directory])
      (rooted.linux-rooted-directory-open? (& root)))))

(define (main) : i64
  (let
    [path : String (io.arg 1)]
    (io.print "Cross build: {}\n" path)
    (match (fs.try-file-metadata (& path))
      [(OkFsMetadata _)
        (if (rooted-ready? (& path))
          (+ 42 (string.index-of-byte (& path) 0 (cast 46 : u8)))
          1)]
      [_ 2])))