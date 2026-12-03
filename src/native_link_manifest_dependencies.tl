;# Append dependency requirements with their original order and provenance.
(import native_link_manifest_types as n)
(import native_link_manifest_builder as events)
(import native_link_manifest_core as core)
(import native_link_manifest_budget as budget)
(import stdlib.clone)

(defenum NativeRequirementValue
  (RequirementLibrary String)
  (RequirementSearchRoot String)
  (RequirementExternalArgument n.ExternalCompatibilityArg)
  (RequirementArchive n.NativePathRef))

(defstruct NativeDependencyRequirement
  (from-package String)
  (declaring-package String)
  (manifest n.NativePathRef)
  (field String)
  (declaration-index u64)
  (value NativeRequirementValue))

(define (append-dependency-requirements!
  [builder : (&mut b events.NativeEventBuilder)]
  [target : n.NativeTarget]
  [requirements : (& r (__tl_dyn-array NativeDependencyRequirement))]
  [group-id : u64]
  [group-origin : n.NativeLinkProvenance]
  [limits : (& l core.NativeLinkLimits)]) : unit
  (when (not builder.ok) (return unit))
  (when
    (not (core.valid-limits? limits))
    (set! builder.ok false)
    (set! builder.error "invalid dependency builder limits")
    (return unit))
  (when
    (or (< builder.count 0) (> builder.count (array-length builder.slots)))
    (set! builder.ok false)
    (set! builder.error "event builder count is outside its backing array")
    (return unit))
  (let
    [count : i64 (array-length requirements)]
    [linux : bool
      (match target
        [(n.LinuxX86_64) true]
        [_ false])]
    [extra : i64
      (if linux
        2
        0)]
    [remaining : i64 (- (array-length builder.slots) builder.count)]
    [allowed : i64 (- limits.max-events builder.count)]
    [i : i64 0]
    (when (= count 0) (return unit))
    (when
      (or
        (< remaining extra)
        (> count (- remaining extra))
        (< allowed extra)
        (> count (- allowed extra)))
      (set! builder.ok false)
      (set! builder.error "dependency section exceeds event capacity or limit")
      (return unit))
    (let
      [check : budget.Budget (budget.new (& limits.wire))]
      (budget.observe
        (__tl_dyn-array NativeDependencyRequirement)
        requirements
        (&mut check))
      (budget.observe n.NativeLinkProvenance group-origin (&mut check))
      (when
        (not check.ok)
        (set! builder.ok false)
        (set!
          builder.error
          "dependency section exceeds typed work/retained budget")
        (return unit)))
    (when
      linux
      (events.append! builder (clone.deep group-origin) (n.BeginGroup group-id))
      unit)
    (while (and builder.ok (< i count))
      (let
        [row : (& r NativeDependencyRequirement) (& (array-ref requirements i))]
        (match row.value
          [(RequirementArchive path)
            (when
              (not
                (match path.kind
                  [(n.StaticArchiveFile) true]
                  [_ false]))
              (set! builder.ok false)
              (set!
                builder.error
                "dependency archive requires StaticArchiveFile kind"))]
          [_ unit])
        (when (not builder.ok) (return unit))
        (events.append!
          builder
          (n.DependencyOrigin
            (clone.deep row.from-package)
            (clone.deep row.declaring-package)
            (clone.deep row.manifest)
            (clone.deep row.field)
            row.declaration-index)
          (match row.value
            [(RequirementLibrary name) (n.LibraryLookup (clone.deep name))]
            [(RequirementSearchRoot root) (n.SearchRoot (clone.deep root))]
            [(RequirementExternalArgument arg)
              (n.ExternalArgument (clone.deep arg))]
            [(RequirementArchive path) (n.FileInput (clone.deep path))])))
      (set! i (+ i 1)))
    (when
      linux
      (events.append! builder group-origin (n.EndGroup group-id))
      unit)))