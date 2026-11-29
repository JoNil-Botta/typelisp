;; Publication target is a new private build/run path supplied by the driver.
(import linker_elf_static_image as image)
(import linker_elf_static_input as input)
(import linker_static_graph as graph)
(import stdlib.hashmap)
(import (hashmap.hashmap String i64) as names)
(import stdlib.io)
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

(define (link [object : (& str)] [archive : (& str)] [path : (& str)]) : graph.Status
  (let
    [g : graph.Graph (graph.new)]
    [groups : names.Map (names.with-capacity 32)]
    (match (io.try-read-file object)
      [(ErrIoBytes e) (return (Err (io.error-message e)))]
      [(OkIoBytes contents)
        (try
          (input.add-object!
            (&mut g)
            (&mut groups)
            (& (byte_buf.to-array contents))))])
    (unless
      (string.eq archive "")
      (match (io.try-read-file archive)
        [(ErrIoBytes e) (return (Err (io.error-message e)))]
        [(OkIoBytes contents)
          (try
            (input.extract!
              (&mut g)
              (&mut groups)
              (& (byte_buf.to-string contents))))]))
    (when
      (= (graph.global (& g) "__start_tl_abort_sites") graph.undefined)
      (try
        (graph.add-symbol!
          (&mut g)
          (graph.LinkSymbol
            "__start_tl_abort_sites"
            input.first-row
            0
            true
            false
            false
            false
            16
            2
            0))))
    (when
      (= (graph.global (& g) "__stop_tl_abort_sites") graph.undefined)
      (try
        (graph.add-symbol!
          (&mut g)
          (graph.LinkSymbol
            "__stop_tl_abort_sites"
            input.past-rows
            0
            true
            false
            false
            false
            16
            2
            0))))
    (let
      [out : byte_buf.ByteBuf
        (byte_buf.from-array (try (image.render! (&mut g))))]
      (publish path (byte_buf.as-bytes (& out))))))