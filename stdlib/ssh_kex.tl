;# RFC 4253 KEXINIT and RFC 8308 EXT_INFO. The ten lists have their wire
;# order. Entries in EXT_INFO preserve duplicates and arbitrary value bytes.
(import stdlib.ssh_wire_core as wire)
(import stdlib.ssh_message_fields as f)
(import stdlib.iterator)

;: Complete KEXINIT span, 16-byte cookie, ten ordered lists, guess bit and reserved word.
(defstruct KexInit
  (raw wire.SshSpan)
  (cookie wire.SshSpan)
  (lists (Array wire.SshNameList 10))
  (first-follows bool)
  (reserved i64))

;: One extension name and arbitrary value, both spans into the input.
(defstruct Extension
  (name wire.SshSpan)
  (value wire.SshSpan))

;: RFC 8308 entries in arrival order, including repeated names.
(defstruct Extensions
  (entries (__tl_dyn-array Extension)))

;: Decode KEXINIT after its message number. Only the two language lists may be empty.
(define (read-init!
  [d : (&mut wire.SshDecoder)]
  [v : (& bytes)]
  [lim : (& wire.SshWireLimits)]) : KexInit
  (let
    [cookie (wire.SshSpan (wire.decoder-take! d 16) 16)]
    [lists (make-array wire.SshNameList 10)]
    (for [i (iterator.range 0 10)]
      (set! (array-ref lists i) (wire.decoder-name-list! d v lim))
      (when
        (and (< i 8) (= (array-ref lists i).data.count 0))
        (wire.decoder-fail! d f.error-field d.pos)))
    (let
      [follows (wire.decoder-boolean! d v)]
      [at d.pos]
      [reserved (wire.decoder-uint32! d v)]
      (unless (= reserved 0) (wire.decoder-fail! d f.error-field at))
      (KexInit (wire.SshSpan 0 d.end) cookie lists follows reserved))))

;: EXT_INFO uses five header bytes and at least nine bytes per name/value pair.
(define (max-extension-count [lim : (& wire.SshWireLimits)]) : i64
  (/ (- lim.max-packet-length 5) 9))

;: Bound the entry count by the configured limit and remaining wire bytes before allocation.
(define (read-extensions!
  [d : (&mut wire.SshDecoder)]
  [v : (& bytes)]
  [lim : (& wire.SshWireLimits)]) : Extensions
  (let
    [at d.pos]
    [count (wire.decoder-uint32! d v)]
    (when
      (> count (max-extension-count lim))
      (wire.decoder-fail! d wire.error-too-many-names at))
    (when
      (> count (/ (wire.decoder-remaining d) 9))
      (wire.decoder-fail! d wire.error-truncated d.pos))
    (let
      [entries
        (__tl_make-array
          Extension
          (if d.failed
            0
            count))]
      [i : i64 0]
      (while (and (not d.failed) (< i count))
        (set!
          (array-ref entries i)
          (Extension
            (f.name! d v lim.max-string-bytes)
            (wire.decoder-string! d v lim.max-string-bytes)))
        (+= i 1))
      (Extensions entries))))

;: Write KEXINIT from its typed fields. Each list uses its comma-separated data span.
(define (write-init!
  [w : (&mut f.Writer)]
  [v : (& bytes)]
  [lim : (& wire.SshWireLimits)]
  [body : (& KexInit)]) : unit
  (unless (= body.cookie.count 16) (f.reject! w f.error-field))
  (f.part! w v (& body.cookie) false 16)
  (for [i (iterator.range 0 10)]
    (f.part! w v (& (array-ref body.lists i).data) true lim.max-name-list-bytes))
  (f.flag! w body.first-follows)
  (f.integer! w body.reserved 4))

;: Write each name and value in order, preserving duplicate entries.
(define (write-extensions!
  [w : (&mut f.Writer)]
  [v : (& bytes)]
  [lim : (& wire.SshWireLimits)]
  [body : (& Extensions)]) : unit
  (let
    [count (array-length body.entries)]
    (when
      (> count (max-extension-count lim))
      (f.reject! w wire.error-too-many-names))
    (f.integer! w count 4)
    (let
      [i : i64 0]
      (while (and (not w.failed) (< i count))
        (let
          [entry (array-ref body.entries i)]
          (f.part! w v (& entry.name) true lim.max-string-bytes)
          (f.part! w v (& entry.value) true lim.max-string-bytes)
          unit)
        (+= i 1)))))