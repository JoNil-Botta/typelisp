;; Stage one opaque, fully preflighted checkout through portable rooted owners.
(import git_checkout_plan_core as plan)
(import git_object_core as git)
(import stdlib.byte_buf as bytes)
(import stdlib.crypto_sha1_git as sha1)
(import stdlib.crypto_sha256 as sha256)
(import stdlib.fs_rooted as rooted)
(import stdlib.iterator)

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
  (flush-files bool)
  (cancel (-> bool)))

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

(defenum Step
  (:must-use)
  (Ok)
  (Err Error))

(define (stage-file
  [parent : (& rooted.Directory)]
  [row : (& plan.Entry)]
  [index : i64]
  [source : (& plan.Source)]
  [options : (& Options)]
  [executable : bool]) : Step
  (match (plan.verify-planned-blob row source)
    [(Err failure) (Err (Blob index failure))]
    [(Ok content)
      (when (options.cancel) (return (Err (Cancelled index))))
      (with
        ([file
            (rooted.create-file
              parent
              (plan.entry-component row)
              options.cancel)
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
                options.cancel)]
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
  [source : (& plan.Source)]
  [options : (& Options)]) : Step
  (let
    [index : i64 (+ parent-index 1)]
    (while (< index end)
      (when (options.cancel) (return (Err (Cancelled index))))
      (let
        [row : (& checked plan.Entry) (plan.entry checked index)]
        (unless
          (matches-parent? row parent-index)
          (return (Err (InvalidParent index))))
        (let
          [subtree-end (plan.entry-subtree-end row)]
          (try
            (with-scratch
              ;; Rooted operations allocate only in this scope. The borrowed
              ;; parent, row and callback configuration keep their owners.
              (unsafe
                (match (plan.entry-kind row)
                  [(Directory)
                    (stage-directory
                      parent
                      row
                      index
                      subtree-end
                      checked
                      source
                      options)]
                  [(Regular) (stage-file parent row index source options false)]
                  [(Executable)
                    (stage-file parent row index source options true)]))))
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
  [source : (& plan.Source)]
  [options : (& Options)]) : Step
  (with
    ([dir
        (rooted.create-directory
          parent
          (plan.entry-component row)
          options.cancel)
        rooted.drop-directory])
    (let
      [status (rooted.directory-status (& dir))]
      (unless
        (rooted.ok? status.operation)
        (return (Err (Filesystem index (CreateDirectory) status))))
      (let
        [children (stage-children (& dir) index end checked source options)]
        (close-directory (&mut dir) index children)))))

(define (stage-root
  [path : (& str)]
  [checked : (& checked plan.Plan)]
  [source : (& plan.Source)]
  [options : (& Options)]) : Step
  (with
    ([dir (rooted.open-root path options.cancel) rooted.drop-directory])
    (let
      [status (rooted.directory-status (& dir))]
      (unless
        (rooted.ok? status.operation)
        (return (Err (Filesystem -1 (OpenRoot) status))))
      (let
        [children
          (stage-children
            (& dir)
            -1
            (plan.plan-usage checked).entries
            checked
            source
            options)]
        (close-directory (&mut dir) -1 children)))))

;; Open the caller's existing unique stage and borrow the plan inventory only
;; after every operation and close succeeds. The caller owns stage cleanup.
(define (materialize
  [checked : (& checked plan.Plan)]
  [path : (& str)]
  [lookup : (-> String i64 plan.SourceResult)]
  [options : Options]) : (Result checked)
  (when (options.cancel) (return (Err (Cancelled -1))))
  (try
    (with-scratch
      (let
        [source
          (plan.Source
            lookup
            (native-digest (plan.object-format (plan.plan-root checked))))]
        (unsafe
          (stage-root path checked (& source) (& options))))))
  (when
    (options.cancel)
    (return (Err (Cancelled (plan.plan-usage checked).entries))))
  (Ok (plan.inventory-bytes checked)))