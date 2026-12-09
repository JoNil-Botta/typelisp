;# Exclusive staging creation through retained directory owners on Linux and Windows.
;# Bind each acquisition with its declared cleanup and inspect its status before use.
;#
;# ```typelisp
;# (import stdlib.fs_rooted as rooted)
;# (define (main) : i64
;#   (with ([dir (rooted.open-root "." rooted.never-cancelled) rooted.drop-directory])
;#     (if (and (rooted.ok? (rooted.directory-status (& dir)).operation)
;#              (rooted.ok? (rooted.close-directory! (&mut dir))))
;#       42
;#       1)))
;# ```
(import stdlib.fs)
(cfg linux (import stdlib.byte_buf))
(cfg linux (import stdlib.fs_rooted_linux as native))
(cfg linux (import stdlib.string))
(cfg linux (import stdlib.string_utf8))
(cfg windows (import stdlib.fs_rooted_windows as native))
(cfg test (import stdlib.test))

;: Stable creation and I/O results. InvalidUtf8 carries the decoder's failure byte offset.
(defenum Outcome
  (Ok)
  (InvalidComponent)
  (InvalidUtf8 i64)
  (NameTooLong)
  (NotFound)
  (AlreadyExists)
  (UnsafeResolution)
  (WrongKind)
  (PermissionDenied)
  (Unsupported)
  (IoFailure)
  (Cancelled)
  (LengthMismatch)
  (WriteFailure)
  (ModeFailure)
  (FlushFailure)
  (CloseFailure)
  (Closed)
  (SharingViolation)
  (ReadOnly))

;: Operation and close results. Closed in the close slot means no close was attempted.
(defstruct Status
  (operation Outcome)
  (close Outcome))

;: Completion status and executable intent for the caller's inventory.
(defstruct Finished
  (status Status)
  (executable bool))

;: A move-only owner of one native directory in the active arena.
(cfg
  linux
  (defstruct Directory
    (:cleanup drop-directory)
    (owner native.FsLinuxRootedDirectory (:opaque) (:owned))
    (local-error Outcome (:opaque))))

;: A move-only owner of one native directory in the active arena.
(cfg
  windows
  (defstruct Directory
    (:cleanup drop-directory)
    (owner native.Directory (:opaque) (:owned))))

;: A move-only owner of one exclusively created file in the active arena.
(cfg
  linux
  (defstruct File
    (:cleanup drop-file)
    (owner native.FsLinuxRootedFile (:opaque) (:owned))
    (local-error Outcome (:opaque))))

;: A move-only owner of one exclusively created file in the active arena.
(cfg
  windows
  (defstruct File
    (:cleanup drop-file)
    (owner native.File (:opaque) (:owned))))

;: True for a successful operation.
(define (ok? [outcome : Outcome]) : bool
  (match outcome
    [(Ok) true]
    [_ false]))

;: True only after both file completion and its one close succeed.
(define (finished? [result : Finished]) : bool
  (and (ok? result.status.operation) (ok? result.status.close)))

;: A cancellation callback for callers without cancellation state.
(define (never-cancelled) : bool
  false)

;: Translate Linux creation outcomes into the portable taxonomy.
(cfg
  linux
  (define (linux-outcome [outcome : native.FsLinuxRootedResult]) : Outcome
    (match outcome
      [(LinuxRootedOk) Ok]
      [(LinuxRootedInvalidComponent) InvalidComponent]
      [(LinuxRootedNameTooLong) NameTooLong]
      [(LinuxRootedNotFound) NotFound]
      [(LinuxRootedAlreadyExists) AlreadyExists]
      [(LinuxRootedUnsafeResolution) UnsafeResolution]
      [(LinuxRootedWrongKind) WrongKind]
      [(LinuxRootedPermissionDenied) PermissionDenied]
      [(LinuxRootedUnsupported) Unsupported]
      [(LinuxRootedCancelled) Cancelled]
      [(LinuxRootedLengthMismatch) LengthMismatch]
      [(LinuxRootedWriteFailure) WriteFailure]
      [(LinuxRootedModeFailure) ModeFailure]
      [(LinuxRootedFlushFailure) FlushFailure]
      [(LinuxRootedCloseFailure) CloseFailure]
      [(LinuxRootedClosed) Closed]
      [_ IoFailure])))

;: Translate Windows creation outcomes into the portable taxonomy.
(cfg
  windows
  (define (windows-outcome [outcome : native.Outcome]) : Outcome
    (match outcome
      [(Ok) Ok]
      [(InvalidComponent) InvalidComponent]
      [(InvalidUtf8 offset) (InvalidUtf8 offset)]
      [(NameTooLong) NameTooLong]
      [(NotFound) NotFound]
      [(AlreadyExists) AlreadyExists]
      [(UnsafeResolution) UnsafeResolution]
      [(WrongKind) WrongKind]
      [(PermissionDenied) PermissionDenied]
      [(Unsupported) Unsupported]
      [(IoFailure) IoFailure]
      [(Cancelled) Cancelled]
      [(LengthMismatch) LengthMismatch]
      [(WriteFailure) WriteFailure]
      [(FlushFailure) FlushFailure]
      [(CloseFailure) CloseFailure]
      [(Closed) Closed]
      [(SharingViolation) SharingViolation]
      [(ReadOnly) ReadOnly]
      ;; These outcomes belong to the native staging and publication API.
      [(NotAttempted) IoFailure]
      [(CrossVolume) IoFailure]
      [(NotEmpty) IoFailure]
      [(DispositionMarked) IoFailure]
      ;; These belong to the native source-rewrite guard and snapshot API.
      [(IdentityChanged) IoFailure]
      [(SourceChanged) IoFailure]
      [(AttributesUnsupported) IoFailure]
      [(AttributeMismatch) IoFailure]
      [(LockConflict) IoFailure])))

;: Translate the independent Windows operation and close results.
(cfg
  windows
  (define (windows-status [status : native.Status]) : Status
    (Status (windows-outcome status.operation) (windows-outcome status.close))))

;: Inspect directory acquisition and its recorded close outcome.
(define (directory-status [dir : (& Directory)]) : Status
  (cfg
    windows
    (windows-status (native.directory-status (& dir.owner)))
    (Status
      (match dir.local-error
        [(InvalidUtf8 offset) (InvalidUtf8 offset)]
        [(NameTooLong) NameTooLong]
        [_ (linux-outcome (native.linux-rooted-directory-result (& dir.owner)))])
      (linux-outcome (native.linux-rooted-directory-close-result (& dir.owner))))))

;: Inspect file acquisition or completion and its recorded close outcome.
(define (file-status [file : (& File)]) : Status
  (cfg
    windows
    (windows-status (native.file-status (& file.owner)))
    (Status
      (match file.local-error
        [(InvalidUtf8 offset) (InvalidUtf8 offset)]
        [(NameTooLong) NameTooLong]
        [(LengthMismatch) LengthMismatch]
        [_ (linux-outcome (native.linux-rooted-file-result (& file.owner)))])
      (linux-outcome (native.linux-rooted-file-close-result (& file.owner))))))

;: Open a caller-selected directory, checking its final node. The prefix is caller-trusted.
;: The native owner state and checked native path buffer allocate in the active arena.
(define (open-root [path : (& str)] [cancel : (-> bool)]) : Directory
  (cfg
    windows
    (Directory (native.open-root path cancel))
    (let
      [len : i64 (string.string-length path)]
      (Directory
        (if (and (> len 1) (= (string.char-at path (- len 1)) '/'))
          (native.linux-rooted-failed-directory
            native.LinuxRootedInvalidComponent)
          (native.linux-rooted-open-root path cancel))
        Ok))))

;: Extend the Linux leaf's byte-shape checks with the shared UTF-8 decoder and colon rejection.
(cfg
  linux
  (define (linux-component-outcome [name : (& str)]) : Outcome
    (cond
      [(>
          (string.string-length name)
          native.fs-linux-rooted-component-max-bytes)
        NameTooLong]
      [(or
          (not (native.linux-rooted-component-valid? name))
          (>= (string.index-of-byte name 0 (cast ':' : u8)) 0))
        InvalidComponent]
      [else
        (match (string_utf8.validate name)
          [(Valid) Ok]
          [(Invalid failure) (InvalidUtf8 failure.failure-offset)])])))

;: Exclusively create one UTF-8 child directory relative to the retained parent.
;: Allocates owner state and a bounded native name buffer in the active arena.
(define (create-directory
  [parent : (& Directory)]
  [name : (& str)]
  [cancel : (-> bool)]) : Directory
  (cfg
    windows
    (Directory (native.create-directory (& parent.owner) name 255 cancel))
    (let
      [validation : Outcome (linux-component-outcome name)]
      (Directory
        (if (ok? validation)
          (native.linux-rooted-create-directory (& parent.owner) name cancel)
          (native.linux-rooted-failed-directory
            native.LinuxRootedInvalidComponent))
        validation))))

;: Exclusively claim a staging directory for an external process to populate.
;: Use publish-directory! or remove-owned-tree! to finish the claim.
(define (create-population-directory
  [parent : (& Directory)]
  [name : (& str)]
  [_rollback : (&mut Outcome)]
  [cancel : (-> bool)]) : Directory
  (cfg
    windows
    (Directory
      (native.create-population-directory (& parent.owner) name 255 cancel))
    (let
      [validation : Outcome (linux-component-outcome name)]
      [claimed : bool false]
      [dir : Directory
        (Directory
          (if (ok? validation)
            (native.linux-rooted-claim-directory
              (& parent.owner)
              name
              (&mut claimed)
              cancel)
            (native.linux-rooted-failed-directory
              native.LinuxRootedInvalidComponent))
          validation)]
      (when
        (and claimed (not (ok? (directory-status (& dir)).operation)))
        (set!
          (deref _rollback)
          (linux-outcome
            (native.linux-rooted-remove-empty-directory
              (& parent.owner)
              name
              never-cancelled))))
      dir)))

;: Exclusively create one UTF-8 regular file relative to the retained parent.
;: Allocates owner state and a bounded native name buffer in the active arena.
(define (create-file
  [parent : (& Directory)]
  [name : (& str)]
  [cancel : (-> bool)]) : File
  (cfg
    windows
    (File (native.create-file (& parent.owner) name 255 cancel))
    (let
      [validation : Outcome (linux-component-outcome name)]
      (File
        (if (ok? validation)
          (native.linux-rooted-create-file (& parent.owner) name cancel)
          (native.linux-rooted-failed-file native.LinuxRootedInvalidComponent))
        validation))))

;: Open an existing physical directory relative to the retained parent.
(define (reopen-directory [parent : (& Directory)] [name : (& str)]) : Directory
  (cfg
    windows
    (Directory
      (native.reopen-directory (& parent.owner) name 255 never-cancelled))
    (let
      [validation : Outcome (linux-component-outcome name)]
      (Directory
        (if (ok? validation)
          (native.linux-rooted-reopen-directory
            (& parent.owner)
            name
            never-cancelled)
          (native.linux-rooted-failed-directory
            native.LinuxRootedInvalidComponent))
        validation))))

;: Linux name mutations require a directory controlled by the effective user.
;: Windows callers choose a cache root with a trusted ACL.
(define (directory-control [dir : (& Directory)]) : Outcome
  (cfg
    windows
    (directory-status dir).operation
    (linux-outcome (native.linux-rooted-directory-control (& dir.owner)))))

;: Closed means no flush or close was attempted, respectively.
(defstruct Mutation
  (operation Outcome)
  (flush Outcome)
  (close Outcome))

(cfg
  windows
  (define (windows-mutation [result : native.Publication] [close : Outcome]) : Mutation
    (Mutation
      (windows-outcome result.operation)
      (match result.flush
        [(NotAttempted) Closed]
        [_ (windows-outcome result.flush)])
      close)))

;: Report whether `name` under the retained parent still names the retained
;: directory `dir`. Ok means it does; UnsafeResolution means it names another
;: object or a link. Linux compares device and inode numbers, and Windows the
;: volume serial number and file ID. The close slot holds the close outcome of
;: the temporary observation handle.
(define (directory-at
  [parent : (& Directory)]
  [name : (& str)]
  [dir : (& Directory)]) : Status
  (cfg
    windows
    (windows-status
      (native.directory-at
        (& parent.owner)
        name
        255
        (& dir.owner)
        never-cancelled))
    (let
      [validation : Outcome (linux-component-outcome name)]
      (if (ok? validation)
        (let
          [result : native.FsLinuxRootedFinishResult
            (native.linux-rooted-directory-at
              (& parent.owner)
              name
              (& dir.owner))]
          (Status (linux-outcome result.operation) (linux-outcome result.close)))
        (Status validation Closed)))))

;: Move the acquired staging directory into an empty destination name.
;: Windows renames the retained handle itself. Linux renames by name: callers
;: must exclude every other mutation of the source name until this returns.
;: Linux checks that the source name still names `dir` before the rename and
;: that the target names it after. Whenever that post-check fails, it moves
;: the entry back to the source name and returns the check's own failure:
;: UnsafeResolution for a different object, WrongKind for a non-directory, or
;: IoFailure when the observation open fails. Until then the target name can
;: briefly show the foreign entry, and if the move back fails, that entry stays
;: at the target and is not deleted.
(define (publish-directory!
  [_parent : (& Directory)]
  [_name : (& str)]
  [dir : (&mut Directory)]
  [destination : (& Directory)]
  [target : (& str)]
  [cancel : (-> bool)]) : Mutation
  (cfg
    windows
    (let
      [result : (Tuple native.Publication native.Outcome)
        (native.publish-owned-directory!
          (& dir.owner)
          (& destination.owner)
          target
          cancel)]
      (windows-mutation
        (tuple-ref result 0)
        (windows-outcome (tuple-ref result 1))))
    (let
      [result : native.FsLinuxRootedFinishResult
        (native.linux-rooted-publish-directory
          (& _parent.owner)
          _name
          (& dir.owner)
          (& destination.owner)
          target
          cancel)]
      (Mutation
        (linux-outcome result.operation)
        Closed
        (linux-outcome result.close)))))

;: Move the currently named entry under the caller's coordination guard.
(define (quarantine-entry
  [parent : (& Directory)]
  [name : (& str)]
  [target : (& str)]) : Mutation
  (cfg
    windows
    (let
      [result : (Tuple native.Publication native.Outcome)
        (native.rename-entry-no-replace
          (& parent.owner)
          name
          (& parent.owner)
          target)]
      (windows-mutation
        (tuple-ref result 0)
        (windows-outcome (tuple-ref result 1))))
    (Mutation
      (linux-outcome
        (native.linux-rooted-rename-no-replace
          (& parent.owner)
          name
          (& parent.owner)
          target
          never-cancelled))
      Closed
      Closed)))

;: Dispose of an exclusively controlled stage, retaining an independent
;: operation and close outcome. Links are leaves, and walks are bounded.
(define (remove-owned-tree!
  [_parent : (& Directory)]
  [_name : (& str)]
  [dir : (&mut Directory)]) : Status
  (cfg
    windows
    (windows-status
      (native.remove-owned-tree! (& dir.owner) (+ fs.owned-tree-max-depth 1)))
    (let
      [result : native.FsLinuxRootedFinishResult
        (native.linux-rooted-remove-owned-tree
          (& _parent.owner)
          _name
          (&mut dir.owner)
          (+ fs.owned-tree-max-depth 1))]
      (Status (linux-outcome result.operation) (linux-outcome result.close)))))

;: Remove the physical directory tree named `name` under the caller's
;: coordination guard. A link, reparse point or file at `name` is rejected;
;: below it, links are leaves and walks are bounded.
(define (remove-entry-tree! [parent : (& Directory)] [name : (& str)]) : Status
  (cfg
    windows
    (windows-status
      (native.remove-entry-tree!
        (& parent.owner)
        name
        (+ fs.owned-tree-max-depth 1)))
    (with
      ([dir (reopen-directory parent name) drop-directory])
      (let
        [opened : Status (directory-status (& dir))]
        (if (ok? opened.operation)
          (remove-owned-tree! parent name (&mut dir))
          opened)))))

;: Close a directory once. A second call returns Closed.
(define (close-directory! [dir : (&mut Directory)]) : Outcome
  (cfg
    windows
    (windows-outcome (native.close-directory! (&mut dir.owner)))
    (linux-outcome (native.linux-rooted-directory-close! (&mut dir.owner)))))

;: Close an unfinished file once without writing. The created entry stays in the tree.
(define (close-file! [file : (&mut File)]) : Outcome
  (cfg
    windows
    (windows-outcome (native.close-file! (&mut file.owner)))
    (linux-outcome (native.linux-rooted-file-close! (&mut file.owner)))))

;: Write the exact promised bytes, apply executable intent, optionally flush,
;: and close. A failed operation still reports its independent close result.
(define (finish!
  [file : (&mut File)]
  [data : (& bytes)]
  [promised : i64]
  [executable : bool]
  [flush : bool]
  [cancel : (-> bool)]) : Finished
  (cfg
    windows
    (let
      [result : native.Finished
        (native.finish! (&mut file.owner) data promised executable flush cancel)]
      (Finished (windows-status result.status) result.executable))
    (let
      [mode : native.FsLinuxRootedFileMode
        (if executable
          native.LinuxRootedExecutableFile
          native.LinuxRootedRegularFile)]
      [result : native.FsLinuxRootedFinishResult
        (native.linux-rooted-file-finish!
          (&mut file.owner)
          data
          promised
          mode
          flush
          cancel)]
      [operation : Outcome (linux-outcome result.operation)]
      (when
        (match operation
          [(WriteFailure) (!= promised (byte_buf.bytes-length data))]
          [_ false])
        (set! file.local-error LengthMismatch)
        (set! operation LengthMismatch))
      (Finished (Status operation (linux-outcome result.close)) executable))))

(test
  cancelled-root-acquisition
  (with
    ([dir
        (open-root
          "."
          (lambda () : bool
            true))
        drop-directory])
    (let
      [status : Status (directory-status (& dir))]
      (test.assert-true
        (match status.operation
          [(Cancelled) true]
          [_ false])
        "root acquisition cancelled")
      (test.assert-true
        (match status.close
          [(Closed) true]
          [_ false])
        "no native close was needed"))))