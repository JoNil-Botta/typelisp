;; Publication target is a new private build/run path supplied by the driver.
(import linker_elf_static_image as image)
(import linker_elf_static_input as input)
(import linker_ar_dialect_reader as ar)
(import linker_static_graph as graph)
(import stdlib.hashmap)
(import (hashmap.hashmap String i64) as names)
(import stdlib.fs)
(import stdlib.io)
(import stdlib.clone)
(import stdlib.byte_buf)
(import stdlib.string)

(define (publish [path : (& str)] [bytes : (& bytes)]) : graph.Status
  (let
    [path-bytes : (__tl_dyn-array u8) (io.c-string path)]
    [fd : i64
      (unsafe
        (io.platform-open
          (io.array-const-ptr path-bytes)
          (io.open-write-create-new-flags)
          511))]
    (when
      (< fd 0)
      (return
        (Err
          (io.error-message (io.error-from-status path (io.last-error-code))))))
    (let
      [status : i64
        (unsafe
          (io.write-bytes-fd-status fd bytes))]
      [closed : i64
        (unsafe
          (io.platform-close fd))]
      (when (and (= status 0) (< closed 0)) (set! status (io.last-error-code)))
      (if (= status 0)
        (Ok)
        (Err (io.error-message (io.error-from-status path status)))))))

(define (link-graph
  [g : (&mut graph.Graph)]
  [object : (& str)]
  [archive : (& str)]
  [path : (& str)]
  [strip-debug : bool]) : graph.Status
  (let
    [groups : names.Map (names.with-capacity 32)]
    (when
      (> (fs.file-size-status object) input.max-input)
      (return
        (Err (graph.capacity! g "static ELF input exceeds reader capacity"))))
    (match (io.try-read-file object)
      [(ErrIoBytes e) (return (Err (io.error-message e)))]
      [(OkIoBytes contents)
        (try
          (input.add-object!
            g
            (&mut groups)
            (& (byte_buf.to-array contents))
            strip-debug))])
    (unless
      (string.eq archive "")
      (when
        (> (fs.file-size-status archive) input.max-input)
        (return
          (Err
            (graph.capacity!
              g
              (ar.diagnostic archive -1 -1 0 "archive exceeds input limit")))))
      (match (io.try-read-file archive)
        [(ErrIoBytes e) (return (Err (io.error-message e)))]
        [(OkIoBytes contents)
          (try
            (input.extract!
              g
              (&mut groups)
              archive
              (& (byte_buf.to-string contents))
              strip-debug))]))
    (let
      [out : byte_buf.ByteBuf (byte_buf.from-array (try (image.render! g)))]
      (publish path (byte_buf.as-bytes (& out))))))

(defenum LinkResult
  (Linked)
  (Capacity String)
  (Failed String))

(clone.gen-clone LinkResult)

(define (link [object : (& str)] [archive : (& str)] [path : (& str)]) : LinkResult
  (let
    [g : graph.Graph (graph.new)]
    (match (link-graph (&mut g) object archive path false)
      [(Ok) (Linked)]
      [(Err reason)
        (if g.capacity-exceeded
          (Capacity reason)
          (Failed reason))])))