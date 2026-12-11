;; A loopback smart-HTTP Git server for package fetch transcripts (#7081).
;; The compiler under test never runs Git; only this server runs
;; `GIT http-backend`.
;;
;;   git_http_server publish SRC ROOT OWNER/REPO
;;     serve the repository SRC, as it changes, as OWNER/REPO
;;   git_http_server serve GIT ROOT [FAULT]
;;     serve ROOT/repos in the foreground (start it in the background)
;;   git_http_server ready ROOT
;;     wait until that server is ready, then consume its ready marker
;;
;; `serve` binds 127.0.0.1 on an ephemeral port and writes the origin to
;; ROOT/origin and a user config pointing github-origin at it to
;; ROOT/config/typelisp/config.json, then ROOT/ready. Run the compiler with
;; XDG_CONFIG_HOME and APPDATA set to ROOT/config and ROOT/nogit first on PATH:
;; its `git` only records that it ran, in ROOT/nogit/called. Each request runs
;; `GIT http-backend` as CGI on its own connection and its request line is
;; appended to ROOT/requests. A request for /OWNER/REPO.git/... serves the
;; repository named by ROOT/repos/OWNER/REPO.git.path (or REPO.path without
;; the suffix). The server exits after 120 idle seconds. FAULT is one of:
;;   auth      every request is answered 401 with a Basic challenge
;;   redirect  every request is answered 302 to another origin
;;   cut-pack  a pack response stops halfway through its declared length
;;   flood     a pack response turns into endless 64 KiB progress packets
;;   trickle   a pack response turns into endless empty progress packets
;;   hold      before a pack response, append a line to ROOT/repos/held and
;;             wait while the file ROOT/repos/hold exists
(import stdlib.byte_buf)
(import stdlib.fs)
(import stdlib.io)
(import stdlib.iterator)
(import stdlib.net)
(import stdlib.net.ip)
(cfg (not windows) (import stdlib.net_linux as sockets))
(cfg windows (import stdlib.net_windows as sockets))
(import stdlib.process)
(import stdlib.str_cat)
(import stdlib.string)
(import stdlib.time)

(define idle-ms : i64
  120000)

(define (never?) : bool
  false)

(define (limits [deadline : i64]) : net.NetLimits
  (net.NetLimits (net.Deadline deadline) never? 1048576))

;; The first offset of NEEDLE in TEXT at or after START, or -1.
(define (find [text : (& str)] [needle : (& str)] [start : i64]) : i64
  (let
    [last : i64 (- (string.string-length text) (string.string-length needle))]
    [at : i64 start]
    (while (<= at last)
      (when (string.is-string-prefix-at text needle at) (return at))
      (set! at (+ at 1)))
    -1))

(define (last-slash [text : (& str)]) : i64
  (let
    [at : i64 (- (string.string-length text) 1)]
    (while (>= at 0)
      (let
        [c : char (string.string-ref text at)]
        (when (or (= c '/') (= c '\\')) (return at)))
      (set! at (- at 1)))
    0))

(define (lower [text : (& str)]) : String
  (let
    [out (byte_buf.new)]
    (for [i (iterator.range 0 (string.string-length text))]
      (let
        [c : u8 (cast (string.string-ref text i) : u8)]
        (set!
          out
          (byte_buf.push
            out
            (if (and (>= c (cast 65 : u8)) (<= c (cast 90 : u8)))
              (+ c (cast 32 : u8))
              c)))))
    (byte_buf.to-string out)))

(define (append-text! [path : (& str)] [text : (& str)]) : unit
  (let
    [old : String
      (match (io.try-read-file path)
        [(OkIoBytes data) (byte_buf.to-string data)]
        [(ErrIoBytes _) ""])]
    [joined : String (str_cat.str-cat old (string.copy text))]
    (io.write-file path (byte_buf.str-as-bytes (& joined)))))

;; The offset just past the blank line ending a header block, or -1.
(define (head-end [text : (& str)]) : i64
  (let
    [crlf : i64 (find text "\r\n\r\n" 0)]
    [lf : i64 (find text "\n\n" 0)]
    (cond
      [(and (>= crlf 0) (or (< lf 0) (< crlf lf))) (+ crlf 4)]
      [(>= lf 0) (+ lf 2)]
      [else -1])))

;; The trimmed value of header NAME (lowercase) in HEAD, or "".
(define (header [head : (& str)] [name : (& str)]) : String
  (let
    [folded : String (lower head)]
    [key : String (str_cat.str-cat "\n" (string.copy name) ":")]
    [at : i64 (find (& folded) (& key) 0)]
    (if (< at 0)
      ""
      (let
        [start : i64 (+ at (string.string-length (& key)))]
        [end : i64 (string.index-of-byte head start (cast 10 : u8))]
        (string.trim
          (&
            (string.substring
              head
              start
              (-
                (if (< end 0)
                  (string.string-length head)
                  end)
                start))))))))

(define (read-request [stream : (&mut net.TcpStream)] [deadline : i64]) : String
  (let
    [data (byte_buf.new)]
    [chunk (byte_buf.from-array (__tl_make-array u8 65536))]
    [wanted : i64 -1]
    (while true
      (when
        (>= wanted 0)
        (when (>= data.len wanted) (return (byte_buf.to-string data))))
      (let
        [r
          (net.tcp-stream-read!
            stream
            (byte_buf.as-mut-bytes (&mut chunk))
            0
            65536
            (limits deadline))]
        (when
          (or (not (net.status-ok? r.status)) r.eof? (= r.count 0))
          (return (byte_buf.to-string data)))
        (for [i (iterator.range 0 r.count)]
          (set! data (byte_buf.push data (byte_buf.ref (& chunk) i))))
        (when
          (< wanted 0)
          (let
            [text : String
              (byte_buf.bytes-to-string (byte_buf.as-bytes (& data)))]
            [end : i64 (head-end (& text))]
            (when
              (>= end 0)
              (let
                [length : String
                  (header
                    (& (string.substring (& text) 0 end))
                    "content-length")]
                (set!
                  wanted
                  (+
                    end
                    (if (string.eq (& length) "")
                      0
                      (string.>int (& length)))))))))))
    ""))

(define (send-all
  [stream : (&mut net.TcpStream)]
  [text : (& text str)]
  [deadline : i64]) : unit
  (let
    [view (byte_buf.str-as-bytes text)]
    [n (byte_buf.bytes-length view)]
    (when
      (> n 0)
      (let
        [_sent (net.tcp-stream-write-all! stream view 0 n (limits deadline))]
        unit))))

(define (response [status : (& str)] [headers : (& str)] [body : (& str)]) : String
  (str_cat.str-cat
    "HTTP/1.1 "
    (string.copy status)
    "\r\n"
    (string.copy headers)
    "Content-Length: "
    (string.int->string (string.string-length body))
    "\r\nConnection: close\r\n\r\n"
    (string.copy body)))

(define (cgi
  [git : (& str)]
  [root : (& str)]
  [method : (& str)]
  [route : (& str)]
  [query : (& str)]
  [head : (& str)]
  [body : String]) : String
  (let
    [refs : i64 (find route "/info/refs" 0)]
    [split : i64
      (if (>= refs 0)
        refs
        (find route "/git-upload-pack" 0))]
    [key : String
      (if (< split 0)
        (string.copy route)
        (string.substring route 0 split))]
    [plain : String
      (str_cat.str-cat (string.copy root) (string.copy (& key)) ".path")]
    [repository : String
      (match (io.try-read-file (& plain))
        [(OkIoBytes data) (string.trim (& (byte_buf.to-string data)))]
        [(ErrIoBytes _)
          (match (io.try-read-file
            (& (str_cat.str-cat (string.copy root) key ".git.path")))
            [(OkIoBytes data) (string.trim (& (byte_buf.to-string data)))]
            [(ErrIoBytes _) ""])])]
    [slash : i64 (last-slash (& repository))]
    [project : String (string.substring (& repository) 0 slash)]
    [path : String
      (str_cat.str-cat
        (string.substring
          (& repository)
          slash
          (- (string.string-length (& repository)) slash))
        (if (< split 0)
          ""
          (string.substring route split (- (string.string-length route) split))))]
    [env : process.ProcessEnvList
      (process.env-cons
        "GIT_PROJECT_ROOT"
        project
        (process.env-cons
          "GIT_HTTP_EXPORT_ALL"
          "1"
          (process.env-cons
            "REQUEST_METHOD"
            (string.copy method)
            (process.env-cons
              "PATH_INFO"
              path
              (process.env-cons
                "QUERY_STRING"
                (string.copy query)
                (process.env-cons
                  "CONTENT_TYPE"
                  (header head "content-type")
                  (process.env-cons
                    "CONTENT_LENGTH"
                    (string.int->string (string.string-length (& body)))
                    (process.env-cons
                      "GIT_PROTOCOL"
                      (header head "git-protocol")
                      (process.env-cons
                        "REMOTE_ADDR"
                        "127.0.0.1"
                        (process.env-empty))))))))))]
    [command
      (process.command-with-stdin
        (process.command-with-env-list
          (process.command
            (string.copy git)
            (process.args-single "http-backend"))
          env)
        body)]
    ;; A failed run becomes an error response; say why on stderr.
    (match (process.output command)
      [(OkProcessOutput output)
        (let
          [status : i64 (process.output-status (& output))]
          (unless
            (= status 0)
            (io.print-error
              (&
                (str_cat.str-cat
                  "git http-backend exited "
                  (string.int->string status)
                  ": "
                  (process.output-stderr (& output))
                  "\n"))))
          (process.output-stdout (& output)))]
      [(ErrProcessOutput error)
        (io.print-error
          (&
            (str_cat.str-cat
              "git http-backend did not run: "
              (process.error-message error)
              "\n")))
        ""])))

;; Turn CGI output into an HTTP response, keeping its Status and headers.
(define (cgi-response [out : (& str)] [cut? : bool]) : String
  (let
    [end : i64 (head-end out)]
    (if (< end 0)
      (response "502 Bad Gateway" "" "")
      (let
        [head : String (str_cat.str-cat "\n" (string.substring out 0 end))]
        [body : String
          (string.substring out end (- (string.string-length out) end))]
        [status-text : String (header (& head) "status")]
        [lines : String ""]
        [start : i64 1]
        (while (< start (string.string-length (& head)))
          (let
            [stop : i64 (string.index-of-byte (& head) start (cast 10 : u8))]
            [line : String
              (string.trim
                (&
                  (string.substring
                    (& head)
                    start
                    (-
                      (if (< stop 0)
                        (string.string-length (& head))
                        stop)
                      start))))]
            (when
              (and
                (> (string.string-length (& line)) 0)
                (not
                  (string.is-string-prefix-at (& (lower (& line))) "status:" 0)))
              (set! lines (str_cat.str-cat lines line "\r\n")))
            (set!
              start
              (if (< stop 0)
                (string.string-length (& head))
                (+ stop 1)))))
        (let
          [full : String
            (response
              (&
                (if (string.eq (& status-text) "")
                  "200 OK"
                  (string.copy (& status-text))))
              (& lines)
              (& body))]
          (if cut?
            (string.substring
              (& full)
              0
              (-
                (string.string-length (& full))
                (/ (string.string-length (& body)) 2)))
            full))))))

;; Answer a pack request with the real response up to its pack data, then
;; repeat PACKET until the client hangs up. The body has no declared length.
(define (send-endless!
  [stream : (&mut net.TcpStream)]
  [out : (& str)]
  [packet : (& str)]) : unit
  (let
    [marker : String "packfile\n"]
    [at : i64 (find out (& marker) 0)]
    [start : i64 (head-end out)]
    [batch : String (string.copy packet)]
    (when (or (< at 0) (< start 0)) (return unit))
    (while (< (string.string-length (& batch)) 65000)
      (set!
        batch
        (str_cat.str-cat (string.copy (& batch)) (string.copy (& batch)))))
    (send-all
      stream
      (&
        (str_cat.str-cat
          "HTTP/1.1 200 OK\r\nContent-Type: application/x-git-upload-pack-result\r\nConnection: close\r\n\r\n"
          (string.substring
            out
            start
            (- (+ at (string.string-length (& marker))) start))))
      (+ (sockets.now-ms 0) idle-ms))
    (let
      [view (byte_buf.str-as-bytes (& batch))]
      [n : i64 (byte_buf.bytes-length view)]
      (while (net.status-ok?
        (net.tcp-stream-write-all!
          stream
          view
          0
          n
          (limits (+ (sockets.now-ms 0) idle-ms))).status)
        unit))))

(define (progress-channel) : String
  (byte_buf.to-string (byte_buf.push (byte_buf.new) (cast 2 : u8))))

(define (progress-flood) : String
  (let
    [text : String "counting\n"]
    (while (< (string.string-length (& text)) 65515)
      (set!
        text
        (str_cat.str-cat (string.copy (& text)) (string.copy (& text)))))
    (str_cat.str-cat
      "fff0"
      (progress-channel)
      (string.substring (& text) 0 65515))))

(define (serve!
  [stream : (&mut net.TcpStream)]
  [git : (& str)]
  [root : (& str)]
  [log : (& str)]
  [fault : (& str)]) : unit
  (let
    [deadline : i64 (+ (sockets.now-ms 0) idle-ms)]
    [request : String (read-request stream deadline)]
    [end : i64 (head-end (& request))]
    (when (< end 0) (return unit))
    (let
      [line-end : i64 (string.index-of-byte (& request) 0 (cast 13 : u8))]
      [line : String (string.substring (& request) 0 line-end)]
      [space : i64 (string.index-of-byte (& line) 0 (cast 32 : u8))]
      [space2 : i64 (string.index-of-byte (& line) (+ space 1) (cast 32 : u8))]
      [method : String (string.substring (& line) 0 space)]
      [target : String
        (string.substring (& line) (+ space 1) (- space2 (+ space 1)))]
      [mark : i64 (string.index-of-byte (& target) 0 (cast 63 : u8))]
      [path : String
        (if (< mark 0)
          (string.copy (& target))
          (string.substring (& target) 0 mark))]
      [query : String
        (if (< mark 0)
          ""
          (string.substring
            (& target)
            (+ mark 1)
            (- (string.string-length (& target)) (+ mark 1))))]
      [head : String (string.substring (& request) 0 end)]
      [body : String
        (string.substring
          (& request)
          end
          (- (string.string-length (& request)) end))]
      (append-text! log (& (str_cat.str-cat method " " path "\n")))
      (send-all
        stream
        (&
          (cond
            [(string.eq fault "auth")
              (response
                "401 Unauthorized"
                "WWW-Authenticate: Basic realm=\"fixture\"\r\n"
                "")]
            [(string.eq fault "redirect")
              (response
                "302 Found"
                "Location: http://127.0.0.1:9/elsewhere.git\r\n"
                "")]
            [else
              (let
                [pack? : bool
                  (and
                    (string.eq (& method) "POST")
                    (string.contains (& body) "done"))]
                (when
                  (and pack? (string.eq fault "hold"))
                  (append-text!
                    (& (str_cat.str-cat (string.copy root) "/held"))
                    "held\n")
                  (while (io.file-exists?
                    (str_cat.str-cat (string.copy root) "/hold"))
                    (match (time.sleep-ms 50)
                      [(time.OkTimeUnit) unit]
                      [(time.ErrTimeUnit _) unit])))
                (when
                  (and
                    pack?
                    (or (string.eq fault "flood") (string.eq fault "trickle")))
                  (return
                    (send-endless!
                      stream
                      (&
                        (cgi
                          git
                          root
                          (& method)
                          (& path)
                          (& query)
                          (& head)
                          body))
                      (&
                        (if (string.eq fault "flood")
                          (progress-flood)
                          (str_cat.str-cat "0005" (progress-channel)))))))
                (cgi-response
                  (& (cgi git root (& method) (& path) (& query) (& head) body))
                  (and pack? (string.eq fault "cut-pack"))))]))
        deadline))))

;; Create PATH and its missing parents; an existing directory is kept.
(define (mkdir-all! [path : (& str)]) : unit
  (for [at (iterator.range 1 (string.string-length path))]
    (let
      [c : char (string.string-ref path at)]
      (when
        (or (= c '/') (= c '\\'))
        (match (fs.try-mkdir-if-missing (& (string.substring path 0 at)))
          [OkIoUnit unit]
          [(ErrIoUnit _) unit]))))
  (match (fs.try-mkdir-if-missing path)
    [OkIoUnit unit]
    [(ErrIoUnit _) unit]))

(define (write-text! [path : (& str)] [text : (& str)]) : unit
  (io.write-file path (byte_buf.str-as-bytes text)))

(define (publish! [source : (& str)] [root : (& str)] [name : (& str)]) : i64
  (let
    [path : String
      (str_cat.str-cat (string.copy root) "/repos/" (string.copy name))]
    (mkdir-all! (& (string.substring (& path) 0 (last-slash (& path)))))
    (write-text!
      (& (str_cat.str-cat (string.copy (& path)) ".git.path"))
      (& (str_cat.str-cat (string.copy source) "\n")))
    0))

;; ROOT/nogit/git: a `git` that records that it ran and fails.
(define (write-git-stub! [root : (& str)]) : unit
  (let
    [dir : String (str_cat.str-cat (string.copy root) "/nogit")]
    [stub : String (str_cat.str-cat (string.copy (& dir)) "/git")]
    (mkdir-all! (& dir))
    (write-text!
      (& stub)
      (&
        (str_cat.str-cat
          "#!/bin/sh\necho called >> \""
          (string.copy (& dir))
          "/called\"\nexit 97\n")))
    (cfg
      (not windows)
      (match (process.output
        (process.command
          "/bin/chmod"
          (process.args-cons "+x" (process.args-single (string.copy (& stub))))))
        [(OkProcessOutput _) unit]
        [(ErrProcessOutput _) unit]))))

(define (serve-root [git : (& str)] [root : (& str)] [fault : (& str)]) : i64
  (let
    [repos : String (str_cat.str-cat (string.copy root) "/repos")]
    [log : String (str_cat.str-cat (string.copy root) "/requests")]
    (mkdir-all! (& repos))
    (mkdir-all! (& (str_cat.str-cat (string.copy root) "/config/typelisp")))
    (write-git-stub! root)
    (match (net.tcp-listener-bind
      (sockets.adapter)
      (net.V4 (net.SocketAddrV4 (ip.ipv4 127 0 0 1) 0))
      (limits (+ (sockets.now-ms 0) idle-ms)))
      [(ListenerError _) 1]
      [(ListenerOk socket)
        (with
          ([listener socket net.cleanup-tcp-listener])
          (match (net.tcp-listener-local-address! (&mut listener))
            [(Address addr)
              (let
                [origin : String
                  (str_cat.str-cat
                    "http://127.0.0.1:"
                    (string.int->string (net.socket-addr-port addr)))]
                (write-text!
                  (& (str_cat.str-cat (string.copy root) "/origin"))
                  (& (str_cat.str-cat (string.copy (& origin)) "\n")))
                (write-text!
                  (&
                    (str_cat.str-cat
                      (string.copy root)
                      "/config/typelisp/config.json"))
                  (&
                    (str_cat.str-cat
                      "{\"version\": 1, \"github-origin\": \""
                      (string.copy (& origin))
                      "\"}\n")))
                (write-text!
                  (& (str_cat.str-cat (string.copy root) "/ready"))
                  "ready\n"))]
            [(AddressError _) (return 1)])
          (while true
            (match (net.tcp-listener-accept!
              (&mut listener)
              (limits (+ (sockets.now-ms 0) idle-ms)))
              [(AcceptOk peer _)
                (with
                  ([stream peer net.cleanup-tcp-stream])
                  (serve! (&mut stream) git (& repos) (& log) fault))]
              [(AcceptError _) (return 0)]))
          0)])))

;; Wait up to ten seconds for ROOT/ready and remove it, so that the next
;; `ready` on ROOT sees only a server started after this one.
(define (ready [root : (& str)]) : i64
  (let
    [ready : String (str_cat.str-cat (string.copy root) "/ready")]
    [tries : i64 0]
    (while (< tries 200)
      (when
        (io.file-exists? (string.copy (& ready)))
        (match (fs.try-remove-file-if-exists (& ready))
          [OkIoUnit (return 0)]
          [(ErrIoUnit _) (return 1)]))
      (match (time.sleep-ms 50)
        [OkTimeUnit unit]
        [(ErrTimeUnit _) unit])
      (set! tries (+ tries 1)))
    (io.print-error "git fixture server did not start\n")
    1))

(define (main) : i64
  (let
    [count : i64 (io.arg-count)]
    [mode : String
      (if (> count 1)
        (io.arg 1)
        "")]
    (cond
      [(and (string.eq (& mode) "publish") (= count 5))
        (publish! (& (io.arg 2)) (& (io.arg 3)) (& (io.arg 4)))]
      [(and (string.eq (& mode) "serve") (or (= count 4) (= count 5)))
        (serve-root
          (& (io.arg 2))
          (& (io.arg 3))
          (&
            (if (= count 5)
              (io.arg 4)
              "")))]
      [(and (string.eq (& mode) "ready") (= count 3)) (ready (& (io.arg 2)))]
      [else
        (io.print-error
          "usage: git_http_server publish SRC ROOT OWNER/REPO | serve GIT ROOT [FAULT] | ready ROOT\n")
        2])))