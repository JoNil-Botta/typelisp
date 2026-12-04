;# stdlib/process_harness.tl - Parent-side ownership for the isolated test harness section.
;#
;# Creates, prepares, transfers, and decodes the fixed-size shared-memory result
;# channel between the test coordinator and a generated child test executable.
(import stdlib.process_harness_record as record)
(import stdlib.string)

;: Create and seal a fixed-size Linux memfd backing the harness result channel.
(cfg
  linux
  (unsafe
    (define (create-section) : i64
      (unsafe
        (let
          [name : (Array u8 2) (array (cast 116 : u8) (cast 0 : u8))]
          [fd : i64 (syscall 319 (ptr->int (__tl_array-data name)) 3)]
          (when (< fd 0) (return -1))
          (when
            (< fd 3)
            (let
              [copy : i64 (syscall 72 fd 1030 3)]
              (syscall 3 fd)
              (set! fd copy)))
          (when (< fd 0) (return -1))
          (if (and
            (= (syscall 77 fd record.channel-bytes) 0)
            (= (syscall 72 fd 1033 7) 0))
            fd
            (begin
              (syscall 3 fd)
              -1)))))))

;: Close a Linux harness result-channel file descriptor.
(cfg
  linux
  (unsafe
    (define (close-section [handle : i64]) : bool
      (unsafe
        (= (syscall 3 handle) 0)))))

;: Create an unnamed, pagefile-backed, non-executable Windows section object.
(cfg
  windows
  (unsafe
    (extern (create-mapping
      [file : i64]
      [attributes : i64]
      [protect : u32]
      [high : u32]
      [low : u32]
      [name : i64]) : i64 (:symbol "CreateFileMappingW"))))

;: Map a Windows section object into the current process address space.
(cfg
  windows
  (unsafe
    (extern (map-view
      [section : i64]
      [access : u32]
      [high : u32]
      [low : u32]
      [bytes : i64]) : i64 (:symbol "MapViewOfFile"))))

;: Map a Windows section object into a suspended child process at a fixed address.
(cfg
  windows
  (unsafe
    (extern (map-section-view
      [section : i64]
      [process : i64]
      [address : (MutPtr i64)]
      [zero-bits : i64]
      [commit-size : i64]
      [offset : i64]
      [view-size : (MutPtr i64)]
      [inherit-disposition : u32]
      [allocation-type : u32]
      [protect : u32]) : i32 (:symbol "NtMapViewOfSection"))))

;: Close a Windows kernel object handle.
(cfg
  windows
  (unsafe
    (extern (close-handle [handle : i64]) : i32 (:symbol "CloseHandle"))))

;: Allocate a Windows pagefile-backed section sized for the harness result channel.
(cfg
  windows
  (unsafe
    (define (create-section) : i64
      (unsafe
        (let
          [section : i64
            (create-mapping -1 0 4 0 (cast record.channel-bytes : u32) 0)]
          (if (= section 0)
            -1
            section))))))

;: Map a Windows harness section into the coordinator's address space.
(cfg
  windows
  (unsafe
    (define (map-section [section : i64]) : i64
      (unsafe
        (map-view section 6 0 0 record.channel-bytes)))))

;: Map a Windows harness section into a suspended child at the bootstrap address.
(cfg
  windows
  (unsafe
    (define (install-child-view [section : i64] [process : i64]) : bool
      (unsafe
        (let
          [address : (Array i64 1) (array record.bootstrap-address)]
          [size : (Array i64 1) (array record.channel-bytes)]
          [status : i32
            (map-section-view
              section
              process
              (__tl_array-data address)
              0
              0
              0
              (__tl_array-data size)
              2
              0
              4)]
          (and
            (>= status 0)
            (= (array-ref address 0) record.bootstrap-address)
            (= (array-ref size 0) record.channel-bytes)))))))

;: Close a Windows harness section handle.
(cfg
  windows
  (unsafe
    (define (close-section [section : i64]) : bool
      (unsafe
        (!= (close-handle section) 0)))))

;: Coordinator-owned handle and mapping for one isolated test-harness channel.
;: The coordinator owns the parent mapping; the issued process owns its own
;: section reference until native finalization.
(defstruct ParentChannel
  (:must-use)
  (:cleanup cleanup-parent-channel)
  (section i64 (:opaque) (:cleanup close-parent-section))
  (address i64 (:opaque) (:cleanup unmap-parent-view))
  (selection record.Selection (:opaque)))

;: Cleanup hook closing an owned parent section handle when valid.
(define (close-parent-section [section : i64]) : unit
  (when
    (>= section 0)
    (let
      [_closed : bool
        (unsafe
          (close-section section))]
      unit)))

;: Cleanup hook unmapping an owned parent result-channel view when valid.
(define (unmap-parent-view [address : i64]) : unit
  (when
    (> address 0)
    (let
      [_closed : bool
        (unsafe
          (record.unmap address))]
      unit)))

;: Allocate and map a coordinator-owned harness channel for the given selection.
(define (open-parent-channel
  [file : i64]
  [ordinal : i64]
  [legacy-count : i64]
  [fail-fast : bool]) : ParentChannel
  (unsafe
    (let
      [selection : record.Selection
        (record.Selection 0 file ordinal legacy-count fail-fast)]
      [section : i64 (create-section)]
      (ParentChannel
        section
        (if (>= section 0)
          (cfg windows (map-section section) (record.map-section section))
          0)
        selection))))

;: Write the validated launch selector into the parent channel before child start.
(unsafe
  (define (prepare-parent-channel!
    [channel : (&mut ParentChannel)]
    [launch : i64]) : bool
    (set! channel.selection.launch launch)
    (if (and
      (>= channel.section 0)
      (> channel.address 0)
      (record.valid-selection? (& channel.selection)))
      (unsafe
        (record.select!
          channel.address
          (record.Selection
            launch
            channel.selection.file
            channel.selection.ordinal
            channel.selection.legacy-count
            channel.selection.fail-fast))
        true)
      false)))

;: Return the underlying OS section descriptor or handle held by `channel`.
(unsafe
  (define (parent-section [channel : (& ParentChannel)]) : i64
    channel.section))

;: Relinquish ownership of the parent section handle after transferring it to a child.
(unsafe
  (define (transfer-section! [channel : (&mut ParentChannel)]) : unit
    (replace! channel.section -1)
    unit))

;: Decoded status and diagnostic message for one case in a legacy batch run.
(defstruct LegacyCaseResult
  (status i64)
  (message String)
  (message-overflow bool))

;: Decoded completion state read from a reaped child's harness result channel.
(defenum Completion
  (:must-use)
  (Complete String bool)
  (LegacyComplete (__tl_dyn-array LegacyCaseResult))
  (LegacyIncomplete i64 (__tl_dyn-array LegacyCaseResult))
  (Missing))

;: Copy a validated byte prefix from the parent mapping into an owned `String`.
(unsafe
  (define (copy-report-message [address : i64] [length : i64]) : String
    (if (= length 0)
      ""
      (unsafe
        (let
          [message : String
            (string-from-bytes (int->ptr address : (Ptr u8)) length)]
          (string.copy (& message)))))))

;: Validate and decode per-case records from a legacy batch completion report.
(unsafe
  (define (read-legacy-cases
    [address : i64]
    [report : (& record.Record)]
    [complete? : bool]) : Completion
    (let
      [count : i64 report.selection.legacy-count]
      [messages : i64 (+ address (record.legacy-case-offset count))]
      [results : (__tl_dyn-array LegacyCaseResult)
        (__tl_make-array LegacyCaseResult count)]
      [checked-bytes : i64 0]
      [i : i64 0]
      (unsafe
        (while (< i count)
          (when
            (!= i report.active-ordinal)
            (let
              [entry : record.LegacyCase
                (ptr-read
                  (int->ptr
                    (+ address (record.legacy-case-offset i))
                    : (Ptr record.LegacyCase)))]
              (cond
                [(= entry.status 0)
                  (unless
                    (and
                      (= entry.message-start 0)
                      (= entry.message-length 0)
                      (= entry.message-overflow 0))
                    (return (Missing)))]
                [(and
                  (or (= entry.status 1) (= entry.status 2))
                  (= entry.message-start checked-bytes)
                  (>= entry.message-length 0)
                  (<=
                    entry.message-length
                    (- report.message-length checked-bytes))
                  (<= entry.message-length record.case-message-cap)
                  (or (= entry.message-overflow 0) (= entry.message-overflow 1)))
                  (set!
                    (array-ref results i)
                    (LegacyCaseResult
                      entry.status
                      (copy-report-message
                        (+ messages checked-bytes)
                        entry.message-length)
                      (= entry.message-overflow 1)))
                  (+= checked-bytes entry.message-length)]
                [else (return (Missing))])))
          (+= i 1)))
      (unless (= checked-bytes report.message-length) (return (Missing)))
      (if complete?
        (LegacyComplete results)
        (LegacyIncomplete report.active-ordinal results)))))

;: Decode the child completion record after reaping and copy checked prefixes
;: before releasing the parent view.
(define (parent-completion [channel : (& ParentChannel)] [status : i64]) : Completion
  (if (<= channel.address 0)
    (Missing)
    (unsafe
      (let
        [header : (MutPtr record.Record)
          (int->ptr channel.address : (MutPtr record.Record))]
        [phase : i64 (atomic-load (ptr-cast header : (MutPtr i64)))]
        (unless (or (= phase 2) (= phase 3)) (return (Missing)))
        (let
          [report : record.Record (ptr-read header)]
          [completed? : bool
            (record.completed? (& report) (& channel.selection) status)]
          (cond
            [(= channel.selection.ordinal -1)
              (if (or
                completed?
                (and
                  (= phase 3)
                  (record.matching-record? (& report) (& channel.selection))
                  (>= report.active-ordinal -1)
                  (< report.active-ordinal channel.selection.legacy-count)
                  (>= report.message-length 0)
                  (<= report.message-length record.legacy-message-cap)))
                (read-legacy-cases channel.address (& report) completed?)
                (Missing))]
            [completed?
              (Complete
                (copy-report-message
                  (+ channel.address (record.legacy-case-offset 0))
                  report.message-length)
                (= report.message-overflow 1))]
            [else (Missing)]))))))