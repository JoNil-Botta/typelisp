;; Read TypeLisp NDJSON on stdin and print the paths of published artifacts.
;; Returns the compiler's terminal status, or 2 for an incomplete/invalid stream.
(import stdlib.byte_buf)
(import stdlib.io)
(import stdlib.json)
(import stdlib.string)

(define (field [record : (& json.Json)] [name : String]) : json.Json
  (match (json.object-get-value-owned-ref record name)
    [(JsonFound value) value]
    [(JsonMissing) (JsonNull)]))

(define (terminal-status [record : (& json.Json)]) : i64
  (match (field record "exit_code")
    [(JsonNumber number)
      (match (json.number->i64 (& number))
        [(OkJsonNumberI64 status)
          (if (and (>= status 0) (<= status 4294967295))
            status
            -1)]
        [_ -1])]
    [_ -1]))

(define (consume [record : (& json.Json)]) : i64
  (match (field record "schema_version")
    [(JsonNumber version) (unless (string.eq version "1") (return -2))]
    [_ (return -2)])
  (match (field record "kind")
    [(JsonString kind)
      (cond
        [(string.eq kind "artifact")
          (match (field record "path")
            [(JsonString path)
              (io.println "{}" path)
              -1]
            [_ -2])]
        [(string.eq kind "command-status")
          (let
            [status : i64 (terminal-status record)]
            (if (< status 0)
              -2
              status))]
        [else -1])]
    [_ -2]))

(define (main) : i64
  (let
    [status : i64 -1]
    (while (not (io.stdin-eof?))
      (let
        [next : i64
          (with-scratch
            (let
              [line : io.StdinRead (io.stdin-read-line)]
              (cond
                [line.eof
                  (if (= (byte_buf.len line.bytes) 0)
                    status
                    -2)]
                [(>= status 0) -2]
                [else
                  (match (json.parse (& (byte_buf.to-string line.bytes)))
                    [(OkJson record) (consume (& record))]
                    [_ -2])])))]
        (when (= next -2) (return 2))
        (set! status next)))
    (if (>= status 0)
      status
      2)))