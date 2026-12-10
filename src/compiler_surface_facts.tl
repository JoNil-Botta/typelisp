;; compiler_surface_facts.tl - relocatable checked-prefix facts shared by
;; package surface producers and consumers.
(import stdlib.iterator)
(import stdlib.byte_reader)
(import compiler_owned_view as owned_view)
(import compiler_surface_identity as surface_identity)
(import compiler_intern_state as cis)
(cfg
  (any compiler-surface-producer compiler-build-identity embedded-stdlib-tlci)
  (import stdlib.arena))
(cfg
  (any compiler-surface-producer compiler-build-identity embedded-stdlib-tlci)
  (import stdlib.byte_buf_core))
(cfg
  (any compiler-surface-producer compiler-build-identity embedded-stdlib-tlci)
  (import stdlib.byte_le))

(defmacro (surface-facts-shared-view [place : Expr]) : Expr
  `(unsafe
    (ptr-read (ptr-addr-of ,place))))

(defstruct SurfaceTypecheckFacts
  (macro-prefix-decl-count i64)
  (prefix-decl-count i64)
  (summary-values i64)
  (summary-functions i64)
  (summary-externs i64)
  (clone-decl-keys (__tl_dyn-array i64))
  (clone-root-keys (__tl_dyn-array i64))
  (clone-call-indices (__tl_dyn-array i64)))

(cfg
  (any compiler-surface-producer compiler-build-identity embedded-stdlib-tlci)
  (defenum ResultSurfaceTypecheckFactBytes
    (:must-use)
    (Ok (__tl_dyn-array u8))
    (Err String)))

(defenum ResultSurfaceTypecheckFacts
  (:must-use)
  (Ok SurfaceTypecheckFacts)
  (Err String))

;; Dependency images are hydrated independently, so their producer-local
;; clone-call indices all start at zero.  Keep composition explicit and
;; checked: the loader builds one candidate off to the side, rebases each
;; fragment into a disjoint call-index range, and publishes only after the
;; complete dependency load succeeds.
(defstruct SurfaceTypecheckFactsBuilder
  (fragment-count i64)
  (macro-prefix-decl-count i64)
  (prefix-decl-count i64)
  (summary-values i64)
  (summary-functions i64)
  (summary-externs i64)
  (clone-decl-keys (__tl_dyn-array i64))
  (clone-root-keys (__tl_dyn-array i64))
  (clone-call-indices (__tl_dyn-array i64))
  (next-clone-call-index i64))

(defenum ResultSurfaceTypecheckFactsBuilder
  (:must-use)
  (Ok SurfaceTypecheckFactsBuilder)
  (Err String))

(cfg
  (any compiler-surface-producer compiler-build-identity embedded-stdlib-tlci)
  (defstruct SurfaceCloneObservation
    (decl-key i64)
    (root-key i64)
    (call-index i64)))

(cfg
  (any compiler-surface-producer compiler-build-identity embedded-stdlib-tlci)
  (defstruct SurfaceCloneObservationSeq
    (slots (__tl_dyn-array SurfaceCloneObservation))
    (len i64)))

(cfg
  (any compiler-surface-producer compiler-build-identity embedded-stdlib-tlci)
  (define (surface-clone-observation-seq-empty)
    (:cold) : SurfaceCloneObservationSeq
    (SurfaceCloneObservationSeq (__tl_make-array SurfaceCloneObservation 0) 0)))

(cfg
  (any compiler-surface-producer compiler-build-identity embedded-stdlib-tlci)
  (define (surface-clone-observation-copy-range!
    [dst : (&mut dst (__tl_dyn-array SurfaceCloneObservation))]
    [src : (& src (__tl_dyn-array SurfaceCloneObservation))]
    [count : i64])
    (:cold) : unit
    (for [index (iterator.range 0 count)]
      (set! (array-ref dst index) (array-ref src index)))))

(cfg
  (any compiler-surface-producer compiler-build-identity embedded-stdlib-tlci)
  (define (surface-clone-observation-seq-grow!
    [seq : (&mut seq SurfaceCloneObservationSeq)])
    (:cold) : unit
    (let
      [count : i64 seq.len]
      [bigger : (__tl_dyn-array SurfaceCloneObservation)
        (__tl_make-array
          SurfaceCloneObservation
          (if (< count 1)
            16
            (* count 2)))]
      (surface-clone-observation-copy-range! (&mut bigger) (& seq.slots) count)
      (set! seq.slots bigger))))

(cfg
  (any compiler-surface-producer compiler-build-identity embedded-stdlib-tlci)
  (define (surface-clone-observation-seq-push!
    [seq : (&mut seq SurfaceCloneObservationSeq)]
    [observation : SurfaceCloneObservation])
    (:cold) : unit
    (if (< seq.len (array-length seq.slots))
      unit
      (surface-clone-observation-seq-grow! seq))
    (let
      [index : i64 seq.len]
      (set! (array-ref seq.slots index) observation)
      (set! seq.len (+ index 1)))))

(define surface-typecheck-facts-magic : i64
  6073461667468337970)
(define surface-typecheck-facts-schema-version : i64
  ;; 2: identity references use surface-identity schema 3, which adds
  ;; validated RuntimePrivateIntrinsic macro-global role code 2 (3*N^2 lane).
  2)

;; Keep composed prefixes within the same deterministic allocation budget as
;; the frontend AST codec. Apart from bounding allocations, checking every sum
;; against this cap makes wrapped i64 arithmetic unreachable.
(define surface-typecheck-facts-max-count : i64
  8388608)
(define surface-typecheck-facts-max-clone-observations : i64
  1048576)

(define (surface-typecheck-facts-empty) : SurfaceTypecheckFacts
  (SurfaceTypecheckFacts
    0
    0
    0
    0
    0
    (__tl_make-array i64 0)
    (__tl_make-array i64 0)
    (__tl_make-array i64 0)))

(define surface-typecheck-facts-installed : bool
  false)
(define surface-typecheck-facts-installed-composite : bool
  false)
(define surface-typecheck-facts-installed-value : (__tl_dyn-array
    SurfaceTypecheckFacts)
  (__tl_make-array (surface-typecheck-facts-empty)))

(define (surface-typecheck-facts-installed-shared-view)
  (:cold) : SurfaceTypecheckFacts
  (unsafe
    (ptr-read
      (ptr-cast
        (__tl_array-data surface-typecheck-facts-installed-value)
        : (Ptr SurfaceTypecheckFacts)))))

(define (surface-typecheck-facts-clear!) : unit
  (set! surface-typecheck-facts-installed false)
  (set! surface-typecheck-facts-installed-composite false)
  (set!
    (array-ref surface-typecheck-facts-installed-value 0)
    (surface-typecheck-facts-empty)))

(define (surface-typecheck-facts-active?) : bool
  surface-typecheck-facts-installed)

(define (surface-typecheck-facts-current) : SurfaceTypecheckFacts
  (surface-typecheck-facts-installed-shared-view))

(define (surface-clone-i64-array [src : (& (__tl_dyn-array i64))])
  (:cold) : (__tl_dyn-array i64)
  (let
    [count : i64 (array-length src)]
    [dst : (__tl_dyn-array i64) (__tl_make-array i64 count)]
    (for [index (iterator.range 0 count)]
      (set! (array-ref dst index) (array-ref src index)))
    dst))

(define (clone-surface-typecheck-facts [facts : (& SurfaceTypecheckFacts)])
  (:cold) : SurfaceTypecheckFacts
  (SurfaceTypecheckFacts
    facts.macro-prefix-decl-count
    facts.prefix-decl-count
    facts.summary-values
    facts.summary-functions
    facts.summary-externs
    (surface-clone-i64-array (& facts.clone-decl-keys))
    (surface-clone-i64-array (& facts.clone-root-keys))
    (surface-clone-i64-array (& facts.clone-call-indices))))

(define (clone-surface-typecheck-facts-builder
  [builder : (& SurfaceTypecheckFactsBuilder)])
  (:cold) : SurfaceTypecheckFactsBuilder
  (SurfaceTypecheckFactsBuilder
    builder.fragment-count
    builder.macro-prefix-decl-count
    builder.prefix-decl-count
    builder.summary-values
    builder.summary-functions
    builder.summary-externs
    (surface-clone-i64-array (& builder.clone-decl-keys))
    (surface-clone-i64-array (& builder.clone-root-keys))
    (surface-clone-i64-array (& builder.clone-call-indices))
    builder.next-clone-call-index))

;; Transfer the installed publication into the caller's current arena before
;; its source frontend is retired. Keep both activation and composite status;
;; prefix rebasing still belongs to macro expansion/typechecking. The caller
;; must clear the publication before releasing the destination owner.
(define (surface-typecheck-facts-retain-current!) : unit
  (if surface-typecheck-facts-installed
    (set!
      (array-ref surface-typecheck-facts-installed-value 0)
      (clone-surface-typecheck-facts
        (& (array-ref surface-typecheck-facts-installed-value 0))))
    unit))

(define (surface-typecheck-facts-composite-active?)
  (:cold) : bool
  (and
    surface-typecheck-facts-installed
    surface-typecheck-facts-installed-composite))

(cfg
  (any compiler-surface-producer compiler-build-identity embedded-stdlib-tlci)
  (define surface-typecheck-facts-recording-active : bool
    false))
(cfg
  (any compiler-surface-producer compiler-build-identity embedded-stdlib-tlci)
  (define surface-typecheck-facts-recording-arena : i64
    0))
(cfg
  (any compiler-surface-producer compiler-build-identity embedded-stdlib-tlci)
  (define surface-typecheck-facts-recording-decl-key : i64
    -1))
(cfg
  (any compiler-surface-producer compiler-build-identity embedded-stdlib-tlci)
  (define surface-typecheck-facts-recording-observations : SurfaceCloneObservationSeq
    (surface-clone-observation-seq-empty)))

(cfg
  (any compiler-surface-producer compiler-build-identity embedded-stdlib-tlci)
  (define (surface-typecheck-facts-recording-observations-shared-view)
    (:cold) : SurfaceCloneObservationSeq
    (unsafe
      (ptr-read (ptr-addr-of surface-typecheck-facts-recording-observations)))))

(cfg
  (any compiler-surface-producer compiler-build-identity embedded-stdlib-tlci)
  (define surface-typecheck-facts-recording-next-call : i64
    0))
(cfg
  (any compiler-surface-producer compiler-build-identity embedded-stdlib-tlci)
  (define surface-typecheck-facts-recording-current-call : i64
    -1))

(cfg
  (any compiler-surface-producer compiler-build-identity embedded-stdlib-tlci)
  (define (surface-typecheck-facts-recording-start! [arena-handle : i64])
    (:cold) : unit
    (set! surface-typecheck-facts-recording-arena arena-handle)
    (set! surface-typecheck-facts-recording-decl-key -1)
    (set!
      surface-typecheck-facts-recording-observations
      (surface-clone-observation-seq-empty))
    (set! surface-typecheck-facts-recording-next-call 0)
    (set! surface-typecheck-facts-recording-current-call -1)
    (set! surface-typecheck-facts-recording-active true)))

(cfg
  (any compiler-surface-producer compiler-build-identity embedded-stdlib-tlci)
  (define (surface-typecheck-facts-recording-select-decl! [decl-key : i64])
    (:cold) : unit
    (if surface-typecheck-facts-recording-active
      (set! surface-typecheck-facts-recording-decl-key decl-key)
      unit)))

(cfg
  (any compiler-surface-producer compiler-build-identity embedded-stdlib-tlci)
  (define (surface-typecheck-facts-recording-start-clone-call!)
    (:cold) : unit
    (when
      surface-typecheck-facts-recording-active
      (set!
        surface-typecheck-facts-recording-current-call
        surface-typecheck-facts-recording-next-call)
      (+= surface-typecheck-facts-recording-next-call 1))))

(cfg
  (any compiler-surface-producer compiler-build-identity embedded-stdlib-tlci)
  (define (surface-typecheck-facts-recording-note-clone-root! [root-key : i64])
    (:cold) : unit
    (if (and
      surface-typecheck-facts-recording-active
      (>= surface-typecheck-facts-recording-decl-key 0)
      (>= surface-typecheck-facts-recording-current-call 0)
      (>= root-key 0))
      (in-arena
        (unsafe
          (arena.from-raw-handle surface-typecheck-facts-recording-arena))
        (surface-clone-observation-seq-push!
          (&mut surface-typecheck-facts-recording-observations)
          (SurfaceCloneObservation
            surface-typecheck-facts-recording-decl-key
            root-key
            surface-typecheck-facts-recording-current-call)))
      unit)))

(cfg
  (any compiler-surface-producer compiler-build-identity embedded-stdlib-tlci)
  (define (surface-typecheck-facts-recording-finish
    [macro-prefix-decl-count : i64]
    [prefix-decl-count : i64]
    [summary-values : i64]
    [summary-functions : i64]
    [summary-externs : i64])
    (:cold) : SurfaceTypecheckFacts
    (let
      [observations : SurfaceCloneObservationSeq
        (surface-typecheck-facts-recording-observations-shared-view)]
      [count : i64 observations.len]
      [decl-keys : (__tl_dyn-array i64) (__tl_make-array i64 count)]
      [root-keys : (__tl_dyn-array i64) (__tl_make-array i64 count)]
      [call-indices : (__tl_dyn-array i64) (__tl_make-array i64 count)]
      [slots : (__tl_dyn-array SurfaceCloneObservation) observations.slots]
      (for [index (iterator.range 0 count)]
        (let
          [observation : SurfaceCloneObservation (array-ref slots index)]
          (set! (array-ref decl-keys index) observation.decl-key)
          (set! (array-ref root-keys index) observation.root-key)
          (set! (array-ref call-indices index) observation.call-index)))
      (set! surface-typecheck-facts-recording-active false)
      (set! surface-typecheck-facts-recording-arena 0)
      (set! surface-typecheck-facts-recording-decl-key -1)
      (set!
        surface-typecheck-facts-recording-observations
        (surface-clone-observation-seq-empty))
      (set! surface-typecheck-facts-recording-next-call 0)
      (set! surface-typecheck-facts-recording-current-call -1)
      (SurfaceTypecheckFacts
        macro-prefix-decl-count
        prefix-decl-count
        summary-values
        summary-functions
        summary-externs
        decl-keys
        root-keys
        call-indices))))

(cfg
  (any compiler-surface-producer compiler-build-identity embedded-stdlib-tlci)
  (define (surface-typecheck-facts-recording-abort!) : unit
    (set! surface-typecheck-facts-recording-active false)
    (set! surface-typecheck-facts-recording-arena 0)
    (set! surface-typecheck-facts-recording-decl-key -1)
    (set!
      surface-typecheck-facts-recording-observations
      (surface-clone-observation-seq-empty))
    (set! surface-typecheck-facts-recording-next-call 0)
    (set! surface-typecheck-facts-recording-current-call -1)))

(cfg
  (any compiler-surface-producer compiler-build-identity embedded-stdlib-tlci)
  (define (surface-typecheck-facts-recording?)
    (:cold) : bool
    surface-typecheck-facts-recording-active))

(define (surface-typecheck-facts-count-valid? [count : i64])
  (:cold) : bool
  (and (>= count 0) (<= count surface-typecheck-facts-max-count)))

(define (surface-typecheck-facts-positive-count-valid? [count : i64])
  (:cold) : bool
  (and (> count 0) (<= count surface-typecheck-facts-max-count)))

(define (surface-typecheck-facts-count-sum-valid? [left : i64] [right : i64])
  (:cold) : bool
  (and
    (surface-typecheck-facts-count-valid? left)
    (surface-typecheck-facts-count-valid? right)
    (<= left (- surface-typecheck-facts-max-count right))))

(define (surface-typecheck-facts-observations-valid?
  [decl-keys : (& decl-keys (__tl_dyn-array i64))]
  [root-keys : (& root-keys (__tl_dyn-array i64))]
  [call-indices : (& call-indices (__tl_dyn-array i64))])
  (:cold) : bool
  (let
    [count : i64 (array-length decl-keys)]
    [index : i64 0]
    [ok : bool
      (and
        (= count (array-length root-keys))
        (= count (array-length call-indices))
        (<= count surface-typecheck-facts-max-clone-observations))]
    (while (and ok (< index count))
      (let
        [decl-key : i64 (array-ref decl-keys index)]
        [root-key : i64 (array-ref root-keys index)]
        [call-index : i64 (array-ref call-indices index)]
        (if (and
          (>= decl-key 0)
          (>= root-key 0)
          (>= call-index 0)
          (< call-index surface-typecheck-facts-max-count)
          (or
            (= index 0)
            (and
              (>= call-index (array-ref call-indices (- index 1)))
              (or
                (not (= call-index (array-ref call-indices (- index 1))))
                (= decl-key (array-ref decl-keys (- index 1)))))))
          (+= index 1)
          (set! ok false))))
    ok))

(define (surface-typecheck-facts-valid?
  [facts : (& facts SurfaceTypecheckFacts)])
  (:cold) : bool
  (and
    (surface-typecheck-facts-positive-count-valid?
      facts.macro-prefix-decl-count)
    (surface-typecheck-facts-positive-count-valid? facts.prefix-decl-count)
    (surface-typecheck-facts-count-valid? facts.summary-values)
    (surface-typecheck-facts-count-valid? facts.summary-functions)
    (surface-typecheck-facts-count-valid? facts.summary-externs)
    (surface-typecheck-facts-observations-valid?
      facts.clone-decl-keys
      facts.clone-root-keys
      facts.clone-call-indices)))

;; Publishing validates first and changes both installed fields only on success,
;; so a rejected candidate cannot disturb the previously active prefix.
(define (surface-typecheck-facts-publish! [facts : SurfaceTypecheckFacts])
  (:cold) : bool
  (if (surface-typecheck-facts-valid? facts)
    (begin
      (set! (array-ref surface-typecheck-facts-installed-value 0) facts)
      (set! surface-typecheck-facts-installed true)
      (set! surface-typecheck-facts-installed-composite false)
      true)
    false))

;; A composite dependency range has producer facts for its clone observations,
;; but its final declaration count and summary depend on overlap removal and on
;; consumer-side specialization.  The loader publishes a valid provisional
;; value; macro expansion and typechecking replace only those derived scalar
;; fields once each phase has established the actual safe prefix.
(define (surface-typecheck-facts-publish-composite!
  [facts : SurfaceTypecheckFacts])
  (:cold) : bool
  (if (surface-typecheck-facts-valid? facts)
    (begin
      (set! (array-ref surface-typecheck-facts-installed-value 0) facts)
      (set! surface-typecheck-facts-installed true)
      (set! surface-typecheck-facts-installed-composite true)
      true)
    false))

(define (surface-typecheck-facts-rebase-composite-macro-prefix! [count : i64])
  (:cold) : bool
  (if (not (surface-typecheck-facts-composite-active?))
    false
    (let
      [current : SurfaceTypecheckFacts (surface-typecheck-facts-current)]
      [candidate : SurfaceTypecheckFacts
        (SurfaceTypecheckFacts
          count
          current.prefix-decl-count
          current.summary-values
          current.summary-functions
          current.summary-externs
          current.clone-decl-keys
          current.clone-root-keys
          current.clone-call-indices)]
      (if (surface-typecheck-facts-valid? candidate)
        (begin
          (set! (array-ref surface-typecheck-facts-installed-value 0) candidate)
          true)
        false))))

(define (surface-typecheck-facts-rebase-composite-typecheck-prefix!
  [count : i64]
  [summary-values : i64]
  [summary-functions : i64]
  [summary-externs : i64])
  (:cold) : bool
  (if (not (surface-typecheck-facts-composite-active?))
    false
    (let
      [current : SurfaceTypecheckFacts (surface-typecheck-facts-current)]
      [candidate : SurfaceTypecheckFacts
        (SurfaceTypecheckFacts
          current.macro-prefix-decl-count
          count
          summary-values
          summary-functions
          summary-externs
          current.clone-decl-keys
          current.clone-root-keys
          current.clone-call-indices)]
      (if (surface-typecheck-facts-valid? candidate)
        (begin
          (set! (array-ref surface-typecheck-facts-installed-value 0) candidate)
          true)
        false))))

(define (surface-typecheck-facts-builder-empty)
  (:cold) : SurfaceTypecheckFactsBuilder
  (SurfaceTypecheckFactsBuilder
    0
    0
    0
    0
    0
    0
    (__tl_make-array i64 0)
    (__tl_make-array i64 0)
    (__tl_make-array i64 0)
    0))

(define (surface-typecheck-facts-builder-valid?
  [builder : SurfaceTypecheckFactsBuilder])
  (:cold) : bool
  (let
    [observation-count : i64 (array-length builder.clone-call-indices)]
    (if (= builder.fragment-count 0)
      (and
        (= builder.macro-prefix-decl-count 0)
        (= builder.prefix-decl-count 0)
        (= builder.summary-values 0)
        (= builder.summary-functions 0)
        (= builder.summary-externs 0)
        (= (array-length builder.clone-decl-keys) 0)
        (= (array-length builder.clone-root-keys) 0)
        (= observation-count 0)
        (= builder.next-clone-call-index 0))
      (and
        (surface-typecheck-facts-positive-count-valid? builder.fragment-count)
        (if (= observation-count 0)
          (= builder.next-clone-call-index 0)
          (and
            (> builder.next-clone-call-index 0)
            (<= builder.next-clone-call-index surface-typecheck-facts-max-count)
            (=
              builder.next-clone-call-index
              (+
                (array-ref builder.clone-call-indices (- observation-count 1))
                1))))
        (let
          [facts : SurfaceTypecheckFacts
            (SurfaceTypecheckFacts
              builder.macro-prefix-decl-count
              builder.prefix-decl-count
              builder.summary-values
              builder.summary-functions
              builder.summary-externs
              builder.clone-decl-keys
              builder.clone-root-keys
              builder.clone-call-indices)]
          (surface-typecheck-facts-valid? (& facts)))))))

(define (surface-typecheck-facts-copy-i64-range!
  [dst : (&mut dst (__tl_dyn-array i64))]
  [dst-offset : i64]
  [src : (& src (__tl_dyn-array i64))])
  (:cold) : unit
  (for [index (iterator.range 0 (array-length src))]
    (set! (array-ref dst (+ dst-offset index)) (array-ref src index))))

(define (surface-typecheck-facts-builder-append
  [builder : SurfaceTypecheckFactsBuilder]
  [fragment : SurfaceTypecheckFacts])
  (:cold) : ResultSurfaceTypecheckFactsBuilder
  (cond
    [(not
        (surface-typecheck-facts-builder-valid?
          (surface-facts-shared-view builder)))
      (Err "surface facts: invalid composition builder")]
    [(not (surface-typecheck-facts-valid? fragment))
      (Err "surface facts: invalid composition fragment")]
    [else
      (let
        [builder-count : i64 (array-length builder.clone-decl-keys)]
        [fragment-count : i64 (array-length fragment.clone-decl-keys)]
        [base-call-index : i64 builder.next-clone-call-index]
        [last-local-call-index : i64
          (if (= fragment-count 0)
            -1
            (array-ref fragment.clone-call-indices (- fragment-count 1)))]
        [call-range-size : i64 (+ last-local-call-index 1)]
        (if (or
          (not
            (surface-typecheck-facts-count-sum-valid? builder.fragment-count 1))
          (not
            (surface-typecheck-facts-count-sum-valid?
              builder.macro-prefix-decl-count
              fragment.macro-prefix-decl-count))
          (not
            (surface-typecheck-facts-count-sum-valid?
              builder.prefix-decl-count
              fragment.prefix-decl-count))
          (not
            (surface-typecheck-facts-count-sum-valid?
              builder.summary-values
              fragment.summary-values))
          (not
            (surface-typecheck-facts-count-sum-valid?
              builder.summary-functions
              fragment.summary-functions))
          (not
            (surface-typecheck-facts-count-sum-valid?
              builder.summary-externs
              fragment.summary-externs))
          (>
            builder-count
            (- surface-typecheck-facts-max-clone-observations fragment-count))
          (>
            base-call-index
            (- surface-typecheck-facts-max-count call-range-size)))
          (Err "surface facts: composition count limit exceeded")
          (let
            [combined-count : i64 (+ builder-count fragment-count)]
            [decl-keys : (__tl_dyn-array i64)
              (__tl_make-array i64 combined-count)]
            [root-keys : (__tl_dyn-array i64)
              (__tl_make-array i64 combined-count)]
            [call-indices : (__tl_dyn-array i64)
              (__tl_make-array i64 combined-count)]
            (surface-typecheck-facts-copy-i64-range!
              (&mut decl-keys)
              0
              (& builder.clone-decl-keys))
            (surface-typecheck-facts-copy-i64-range!
              (&mut root-keys)
              0
              (& builder.clone-root-keys))
            (surface-typecheck-facts-copy-i64-range!
              (&mut call-indices)
              0
              (& builder.clone-call-indices))
            (surface-typecheck-facts-copy-i64-range!
              (&mut decl-keys)
              builder-count
              (& fragment.clone-decl-keys))
            (surface-typecheck-facts-copy-i64-range!
              (&mut root-keys)
              builder-count
              (& fragment.clone-root-keys))
            (for [index (iterator.range 0 fragment-count)]
              (set!
                (array-ref call-indices (+ builder-count index))
                (+
                  base-call-index
                  (array-ref fragment.clone-call-indices index))))
            (Ok
              (SurfaceTypecheckFactsBuilder
                (+ builder.fragment-count 1)
                (+
                  builder.macro-prefix-decl-count
                  fragment.macro-prefix-decl-count)
                (+ builder.prefix-decl-count fragment.prefix-decl-count)
                (+ builder.summary-values fragment.summary-values)
                (+ builder.summary-functions fragment.summary-functions)
                (+ builder.summary-externs fragment.summary-externs)
                decl-keys
                root-keys
                call-indices
                (+ base-call-index call-range-size))))))]))

(define (surface-typecheck-facts-builder-finish
  [builder : SurfaceTypecheckFactsBuilder])
  (:cold) : ResultSurfaceTypecheckFacts
  (if (or
    (= builder.fragment-count 0)
    (not
      (surface-typecheck-facts-builder-valid?
        (surface-facts-shared-view builder))))
    (Err "surface facts: empty or invalid composition")
    (Ok
      (SurfaceTypecheckFacts
        builder.macro-prefix-decl-count
        builder.prefix-decl-count
        builder.summary-values
        builder.summary-functions
        builder.summary-externs
        builder.clone-decl-keys
        builder.clone-root-keys
        builder.clone-call-indices))))

(cfg
  (any compiler-surface-producer compiler-build-identity embedded-stdlib-tlci)
  (define (surface-typecheck-facts-encode
    [facts : (& SurfaceTypecheckFacts)]
    [structural-session : cis.InternStructuralSessionHandle]
    [source-count : i64]
    [identity-count : i64])
    (:cold) : ResultSurfaceTypecheckFactBytes
    (if (not (surface-typecheck-facts-valid? facts))
      (Err "surface facts: invalid checked-prefix facts")
      (let
        [decl-keys : (__tl_dyn-array i64)
          (owned_view.compiler-owned-reference-shared-view
            (& facts.clone-decl-keys))]
        [root-keys : (__tl_dyn-array i64)
          (owned_view.compiler-owned-reference-shared-view
            (& facts.clone-root-keys))]
        [call-indices : (__tl_dyn-array i64)
          (owned_view.compiler-owned-reference-shared-view
            (& facts.clone-call-indices))]
        [out : byte_buf_core.ByteBufBuilder
          (byte_buf_core.byte-buf-builder-new)]
        [index : i64 0]
        [ok : bool true]
        (byte_le.push-u64! (&mut out) surface-typecheck-facts-magic)
        (byte_le.push-u64! (&mut out) surface-typecheck-facts-schema-version)
        (byte_le.push-u64! (&mut out) facts.macro-prefix-decl-count)
        (byte_le.push-u64! (&mut out) facts.prefix-decl-count)
        (byte_le.push-u64! (&mut out) facts.summary-values)
        (byte_le.push-u64! (&mut out) facts.summary-functions)
        (byte_le.push-u64! (&mut out) facts.summary-externs)
        (byte_le.push-u64! (&mut out) (array-length decl-keys))
        (while (and ok (< index (array-length decl-keys)))
          (let
            [decl-key : i64
              (surface_identity.surface-identity-portable-id
                structural-session
                (array-ref decl-keys index)
                source-count
                identity-count)]
            [root-key : i64
              (surface_identity.surface-identity-portable-id
                structural-session
                (array-ref root-keys index)
                source-count
                identity-count)]
            (if (or (< decl-key 0) (< root-key 0))
              (set! ok false)
              (begin
                (byte_le.push-u64! (&mut out) decl-key)
                (byte_le.push-u64! (&mut out) root-key)
                (byte_le.push-u64! (&mut out) (array-ref call-indices index))
                (+= index 1)))))
        (if ok
          (Ok (byte_buf_core.byte-buf-builder-finish-array (& out)))
          (Err "surface facts: identity is not relocatable"))))))

(define (surface-typecheck-fact-reader-u64!
  [reader : (&mut reader byte_reader.ByteReader)])
  (:cold) : i64
  (if reader.ok?
    (let
      [value : i64 (byte_reader.read-u64! reader)]
      (if reader.ok?
        value
        (surface_identity.surface-identity-read-u64-failed!
          reader
          byte_reader.error-truncated
          "surface facts: truncated u64"
          -1
          value)))
    -1))

(define (surface-typecheck-facts-portable-id-valid?
  [id : i64]
  [identity-count : i64])
  (:cold) : bool
  (let
    [identity-count2 : i64 (* identity-count identity-count)]
    [triple-offset : i64 (+ identity-count identity-count2)]
    (or
      (and (>= id 0) (< id identity-count))
      (and (>= id identity-count) (< id (+ identity-count identity-count2)))
      (and
        (>= id triple-offset)
        (< id (+ triple-offset (* identity-count2 identity-count)))))))

(define (surface-typecheck-facts-decode
  [bytes : (& (__tl_dyn-array u8))]
  [structural-session : cis.InternStructuralSessionHandle]
  [remap : (& (__tl_dyn-array i64))])
  (:cold) : ResultSurfaceTypecheckFacts
  (let
    [reader : byte_reader.ByteReader
      (byte_reader.new
        (owned_view.compiler-owned-reference-shared-view bytes)
        byte_reader.unlimited-work)]
    [magic : i64 (surface-typecheck-fact-reader-u64! (&mut reader))]
    [schema : i64 (surface-typecheck-fact-reader-u64! (&mut reader))]
    [macro-prefix-decl-count : i64
      (surface-typecheck-fact-reader-u64! (&mut reader))]
    [prefix-decl-count : i64 (surface-typecheck-fact-reader-u64! (&mut reader))]
    [summary-values : i64 (surface-typecheck-fact-reader-u64! (&mut reader))]
    [summary-functions : i64 (surface-typecheck-fact-reader-u64! (&mut reader))]
    [summary-externs : i64 (surface-typecheck-fact-reader-u64! (&mut reader))]
    [clone-count : i64 (surface-typecheck-fact-reader-u64! (&mut reader))]
    (if (or
      (not (= magic surface-typecheck-facts-magic))
      (not (= schema surface-typecheck-facts-schema-version))
      (<= macro-prefix-decl-count 0)
      (<= prefix-decl-count 0)
      (< summary-values 0)
      (< summary-functions 0)
      (< summary-externs 0)
      (< clone-count 0)
      (> clone-count surface-typecheck-facts-max-clone-observations))
      (Err "surface facts: bad magic, schema, or count")
      (let
        [decl-keys : (__tl_dyn-array i64) (__tl_make-array i64 clone-count)]
        [root-keys : (__tl_dyn-array i64) (__tl_make-array i64 clone-count)]
        [call-indices : (__tl_dyn-array i64) (__tl_make-array i64 clone-count)]
        [identity-count : i64 (array-length remap)]
        [index : i64 0]
        (while (and reader.ok? (< index clone-count))
          (let
            [decl-key : i64 (surface-typecheck-fact-reader-u64! (&mut reader))]
            [root-key : i64 (surface-typecheck-fact-reader-u64! (&mut reader))]
            [call-index : i64
              (surface-typecheck-fact-reader-u64! (&mut reader))]
            (if (or
              (not
                (surface-typecheck-facts-portable-id-valid?
                  decl-key
                  identity-count))
              (not
                (surface-typecheck-facts-portable-id-valid?
                  root-key
                  identity-count))
              (< call-index 0))
              (let
                [offset : i64 reader.offset]
                (byte_reader.fail!
                  (&mut reader)
                  byte_reader.error-invalid
                  offset
                  "surface facts: invalid identity reference"))
              (begin
                (set!
                  (array-ref decl-keys index)
                  (surface_identity.surface-identity-resolve-portable-id
                    structural-session
                    decl-key
                    remap))
                (set!
                  (array-ref root-keys index)
                  (surface_identity.surface-identity-resolve-portable-id
                    structural-session
                    root-key
                    remap))
                (set! (array-ref call-indices index) call-index)
                (+= index 1)))))
        (let
          [facts : SurfaceTypecheckFacts
            (SurfaceTypecheckFacts
              macro-prefix-decl-count
              prefix-decl-count
              summary-values
              summary-functions
              summary-externs
              decl-keys
              root-keys
              call-indices)]
          (cond
            [(not reader.ok?) (Err reader.error-message)]
            [(not (= reader.offset reader.end))
              (Err "surface facts: trailing payload bytes")]
            [(not (surface-typecheck-facts-valid? facts))
              (Err "surface facts: invalid checked-prefix facts")]
            [else (Ok facts)]))))))