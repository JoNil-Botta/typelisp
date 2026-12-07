;; Stage one opaque, fully preflighted checkout through portable rooted owners.
(import git_checkout_plan_core as plan)
(import git_object_core as git)
(import stdlib.byte_buf as bytes)
(import stdlib.crypto_sha1_git as sha1)
(import stdlib.crypto_sha256 as sha256)
(import stdlib.fs_rooted as rooted)
(import stdlib.iterator)
(import stdlib.string)

(defenum Operation
  (OpenRoot)
  (CreateDirectory)
  (CreateFile)
  (FinishFile)
  (CloseDirectory))

(defenum Error
  (Filesystem i64 Operation rooted.Status)
  (Blob i64 plan.ErrorClass)
  (Cancelled i64)
  (InvalidParent i64))

(defenum Result
  (:must-use)
  (:lifetimes checked)
  (Ok (& checked str))
  (Err Error))

(defstruct Options
  (flush-files bool))

;; A native digest callback suitable for commit resolution and planning.
(define (native-digest [format : git.GitObjectFormat]) : (-> String String)
  (lambda ([input : String]) : String
    (let
      [data (bytes.str-as-bytes (& input))]
      [width (git.git-object-id-bytes format)]
      [out : bytes.ByteBuf (bytes.from-array (__tl_make-array u8 width))]
      [view (bytes.as-mut-bytes (&mut out))]
      (match format
        [(Sha1)
          (match (sha1.git-digest data)
            [(GitSha1FinalizeOk digest)
              (for [i (iterator.range 0 width)]
                (bytes.bytes-set! view i (sha1.digest-byte (& digest) i)))]
            [_ (return "")])]
        [(Sha256)
          (match (sha256.digest data)
            [(Sha256FinalizeOk digest)
              (for [i (iterator.range 0 width)]
                (bytes.bytes-set! view i (sha256.digest-byte (& digest) i)))]
            [_ (return "")])])
      (bytes.bytes-to-string (bytes.as-bytes (& out))))))

;; The caller's `lookup` and `cancel` run inside the writer's scratch scopes.
;; Each entry scope calls them by name outside `unsafe`, and `materialize`
;; passes them to the walk outside `unsafe`, so the checker proves at each
;; call of `materialize` that neither callback stores an allocation where it
;; would outlive an arena scope. That also covers their calls from rooted
;; operations and from the recursive walk below.
(defenum Step
  (:must-use)
  (Ok)
  (Err Error))

(define (stage-file
  [parent : (& rooted.Directory)]
  [row : (& plan.Entry)]
  [index : i64]
  [found : plan.SourceResult]
  [digest : (-> String String)]
  [cancel : (-> bool)]
  [options : (& Options)]
  [executable : bool]) : Step
  (match (plan.verify-planned-blob row found digest)
    [(Err failure) (Err (Blob index failure))]
    [(Ok content)
      (when (cancel) (return (Err (Cancelled index))))
      (with
        ([file
            (rooted.create-file parent (plan.entry-component row) cancel)
            rooted.drop-file])
        (let
          [status (rooted.file-status (& file))]
          (unless
            (rooted.ok? status.operation)
            (return (Err (Filesystem index (CreateFile) status))))
          (let
            [finished
              (rooted.finish!
                (&mut file)
                (bytes.str-as-bytes (& content))
                (plan.entry-blob-length row)
                executable
                options.flush-files
                cancel)]
            (if (rooted.finished? finished)
              (Ok)
              (Err (Filesystem index (FinishFile) finished.status))))))]))

(define (matches-parent? [row : (& plan.Entry)] [index : i64]) : bool
  (match (plan.entry-parent row)
    [(Root) (= index -1)]
    [(Directory parent) (= index parent)]))

;; Only the directory issued for the current subtree is used for its children.
;; Each child scope owns its native state and is reclaimed at the subtree end.
(define (stage-children
  [parent : (& rooted.Directory)]
  [parent-index : i64]
  [end : i64]
  [checked : (& checked plan.Plan)]
  [lookup : (-> String i64 plan.SourceResult)]
  [digest : (-> String String)]
  [cancel : (-> bool)]
  [options : (& Options)]) : Step
  (let
    [index : i64 (+ parent-index 1)]
    (while (< index end)
      (let
        [row : (& checked plan.Entry) (plan.entry checked index)]
        (unless
          (matches-parent? row parent-index)
          (return (Err (InvalidParent index))))
        (let
          [subtree-end (plan.entry-subtree-end row)]
          [directory : bool
            (match (plan.entry-kind row)
              [(Directory) true]
              [_ false])]
          [executable : bool
            (match (plan.entry-kind row)
              [(Executable) true]
              [_ false])]
          (try
            (with-scratch
              ;; Rooted operations allocate only in this scope. The borrowed
              ;; parent, row and callback configuration keep their owners.
              ;; Only the staging calls are unchecked: rooted owners keep the
              ;; cancel callback in their arena state, which the arena-store
              ;; check reports as a store through that argument.
              (cond
                [(cancel) (Step.Err (Cancelled index))]
                [directory
                  (unsafe
                    (stage-directory
                      parent
                      row
                      index
                      subtree-end
                      checked
                      lookup
                      digest
                      cancel
                      options))]
                [else
                  (let
                    [id (plan.entry-id row)]
                    [found
                      (lookup
                        (string.copy (& id.hex))
                        (plan.entry-blob-length row))]
                    (unsafe
                      (stage-file
                        parent
                        row
                        index
                        found
                        digest
                        cancel
                        options
                        executable)))])))
          (set!
            index
            (if (< subtree-end 0)
              (+ index 1)
              subtree-end)))))
    (Ok)))

(define (close-directory
  [dir : (&mut rooted.Directory)]
  [index : i64]
  [children : Step]) : Step
  (let
    [close (rooted.close-directory! dir)]
    (try children)
    (if (rooted.ok? close)
      (Ok)
      (Err (Filesystem index (CloseDirectory) (rooted.Status (Ok) close))))))

(define (stage-directory
  [parent : (& rooted.Directory)]
  [row : (& plan.Entry)]
  [index : i64]
  [end : i64]
  [checked : (& checked plan.Plan)]
  [lookup : (-> String i64 plan.SourceResult)]
  [digest : (-> String String)]
  [cancel : (-> bool)]
  [options : (& Options)]) : Step
  (with
    ([dir
        (rooted.create-directory parent (plan.entry-component row) cancel)
        rooted.drop-directory])
    (let
      [status (rooted.directory-status (& dir))]
      (unless
        (rooted.ok? status.operation)
        (return (Err (Filesystem index (CreateDirectory) status))))
      (let
        [children
          (stage-children
            (& dir)
            index
            end
            checked
            lookup
            digest
            cancel
            options)]
        (close-directory (&mut dir) index children)))))

;; Stage every planned entry under `dir`, which stands for the plan root.
(define (stage-root
  [dir : (& rooted.Directory)]
  [checked : (& checked plan.Plan)]
  [lookup : (-> String i64 plan.SourceResult)]
  [cancel : (-> bool)]
  [options : (& Options)]) : Step
  (stage-children
    dir
    -1
    (plan.plan-usage checked).entries
    checked
    lookup
    (native-digest (plan.object-format (plan.plan-root checked)))
    cancel
    options))

;; Open the caller's existing unique stage and borrow the plan inventory only
;; after every operation and close succeeds. The caller owns stage cleanup.
;; The root owner and digest live in the caller's active arena; each entry
;; allocates in its own scratch scope.
(define (materialize
  [checked : (& checked plan.Plan)]
  [path : (& str)]
  [lookup : (-> String i64 plan.SourceResult)]
  [cancel : (-> bool)]
  [options : Options]) : (Result checked)
  (when (cancel) (return (Err (Cancelled -1))))
  (with
    ([dir (rooted.open-root path cancel) rooted.drop-directory])
    (let
      [status (rooted.directory-status (& dir))]
      (unless
        (rooted.ok? status.operation)
        (return (Err (Filesystem -1 (OpenRoot) status))))
      (let
        [children (stage-root (& dir) checked lookup cancel (& options))]
        (try (close-directory (&mut dir) -1 children)))))
  (when (cancel) (return (Err (Cancelled (plan.plan-usage checked).entries))))
  (Ok (plan.inventory-bytes checked)))

;; Stage into the caller's retained, exclusively created stage owner instead
;; of reopening a path, so the directory later published through this same
;; owner is the one written here. The caller keeps the owner open and closes,
;; publishes or removes it.
(define (materialize-into
  [checked : (& checked plan.Plan)]
  [stage : (& rooted.Directory)]
  [lookup : (-> String i64 plan.SourceResult)]
  [cancel : (-> bool)]
  [options : Options]) : (Result checked)
  (when (cancel) (return (Err (Cancelled -1))))
  (let
    [status (rooted.directory-status stage)]
    (unless
      (rooted.ok? status.operation)
      (return (Err (Filesystem -1 (OpenRoot) status)))))
  (try (stage-root stage checked lookup cancel (& options)))
  (when (cancel) (return (Err (Cancelled (plan.plan-usage checked).entries))))
  (Ok (plan.inventory-bytes checked)))