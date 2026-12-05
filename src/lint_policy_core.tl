;# lint_policy_core.tl - Pure deterministic lint policy resolution.
;#
;# This module consumes typed group and assignment values. It deliberately does
;# not parse typelisp.pkg, inspect the environment, read files, or render
;# diagnostics. Registry order is the canonical output order. Precedence is:
;# built-in defaults, project, target/profile, CLI, module/item, then local.
;# Within one layer, group assignments run in input order before individual
;# rule assignments; an individual rule therefore wins over a group. Exact
;# assignments may raise or lower ordinary levels, but no assignment can lower
;# an effective `forbid`. Minimum assignments are monotonic floors used by the
;# legacy CLI adapter.
;#
;# One hashed group index, one three-color dependency walk, and memoized
;# group/rule membership keep resolution O(G + M + A) for G group declarations,
;# M group members, and A assignments with the fixed registry. Finding lookup
;# is O(F) with the fixed rule decision table.
(import stdlib.iterator)
(import lint_core)
(import stdlib.clone)
(import stdlib.str_cat_runtime as str_cat)
(import stdlib.hashmap)
(import (hashmap.hashmap String i64) as lint_policy_string_i64_map)
(import stdlib.string)

(defenum LintPolicyLayer
  (Builtin)
  (Project)
  (Profile)
  (Target)
  (Cli)
  (ModuleItem)
  (Local))

(define (lint-policy-layer-rank [layer : (& layer LintPolicyLayer)]) : i64
  (match layer
    [(Builtin) 0]
    [(Project) 1]
    [(Profile) 2]
    [(Target) 3]
    [(Cli) 4]
    [(ModuleItem) 5]
    [(Local) 6]))

(define (lint-policy-layer-name [layer : LintPolicyLayer]) : String
  (match layer
    [(Builtin) "built-in"]
    [(Project) "project"]
    [(Profile) "profile"]
    [(Target) "target"]
    [(Cli) "cli"]
    [(ModuleItem) "module/item"]
    [(Local) "local"]))

(defenum LintPolicyAssignmentMode
  (Exact)
  (Minimum))

(defenum LintPolicySubject
  (Rule String)
  (Group String))

(define (lint-policy-subject-name [subject : (& subject LintPolicySubject)]) : String
  (match subject
    [(Rule name) (string.copy name)]
    [(Group name) (string.copy name)]))

(define (lint-policy-subject-is-rule? [subject : (& subject LintPolicySubject)]) : bool
  (match subject
    [(Rule _) true]
    [_ false]))

;: Parser-neutral source origin retained verbatim through policy resolution.
;: Configuration adapters may populate the path/span fields; synthetic legacy
;: CLI inputs use zero coordinates and a descriptive `source`/`reason`.
(defstruct LintPolicyOrigin
  (source String)
  (path String)
  (start-line i64)
  (start-column i64)
  (end-line i64)
  (end-column i64)
  (reason String))

(define (lint-policy-origin [source : String] [reason : String]) : LintPolicyOrigin
  (LintPolicyOrigin source "" 0 0 0 0 reason))

(define (lint-policy-built-in-origin) : LintPolicyOrigin
  (lint-policy-origin "registry" "registry default"))

(defstruct LintPolicyAssignment
  (subject LintPolicySubject)
  (level lint_core.LintLevel)
  (layer LintPolicyLayer)
  (mode LintPolicyAssignmentMode)
  (selected bool)
  (origin LintPolicyOrigin))

(clone.gen-clone LintPolicyOrigin)

(clone.gen-clone LintPolicySubject)

(clone.gen-clone LintPolicyAssignment)

(clone.gen-clone LintPolicyDecision)

(defstruct LintPolicyAssignments
  (slots (__tl_dyn-array LintPolicyAssignment))
  (len i64))

(define (lint-policy-assignments-ref
  [items : (& items LintPolicyAssignments)]
  [index : i64]) : (& items LintPolicyAssignment)
  (& (array-ref items.slots index)))

(defenum LintPolicyGroupMember
  (Rule String)
  (Group String))

(defstruct LintPolicyGroupMembers
  (slots (__tl_dyn-array LintPolicyGroupMember))
  (len i64))

(define (lint-policy-group-members-ref
  [items : (& items LintPolicyGroupMembers)]
  [index : i64]) : (& items LintPolicyGroupMember)
  (& (array-ref items.slots index)))

(defstruct LintPolicyGroup
  (name String)
  (members LintPolicyGroupMembers)
  (layer LintPolicyLayer)
  (origin LintPolicyOrigin))

(defstruct LintPolicyGroups
  (slots (__tl_dyn-array LintPolicyGroup))
  (len i64))

(define (lint-policy-groups-empty) : LintPolicyGroups
  (LintPolicyGroups (__tl_make-array LintPolicyGroup 0) 0))

(define (lint-policy-groups-ref
  [items : (& items LintPolicyGroups)]
  [index : i64]) : (& items LintPolicyGroup)
  (& (array-ref items.slots index)))

(defenum LintPolicyDiagnosticKind
  (UnknownRule)
  (UnknownGroup)
  (DuplicateGroup)
  (InvalidGroupReference)
  (ContradictoryAssignment)
  (GroupCycle)
  (ForbidLowering))

(defstruct LintPolicyDiagnostic
  (kind LintPolicyDiagnosticKind)
  (subject String)
  (layer LintPolicyLayer)
  (origin LintPolicyOrigin)
  (message String))

(defstruct LintPolicyDiagnostics
  (slots (__tl_dyn-array LintPolicyDiagnostic))
  (len i64))

(define (lint-policy-diagnostics-with-capacity [capacity : i64]) : LintPolicyDiagnostics
  (LintPolicyDiagnostics
    (__tl_make-array
      LintPolicyDiagnostic
      (if (< capacity 1)
        1
        capacity))
    0))

(define (lint-policy-diagnostics-add!
  [items : (&mut items LintPolicyDiagnostics)]
  [diagnostic : LintPolicyDiagnostic]) : unit
  (set! (array-ref items.slots items.len) diagnostic)
  (+= items.len 1))

(defstruct LintPolicyDecision
  (rule-id String)
  (level lint_core.LintLevel)
  (layer LintPolicyLayer)
  (assignment-index i64)
  (origin LintPolicyOrigin))

(defstruct LintPolicyDecisions
  (slots (__tl_dyn-array LintPolicyDecision))
  (len i64))

(define (lint-policy-decisions-ref
  [items : (& items LintPolicyDecisions)]
  [index : i64]) : (& items LintPolicyDecision)
  (& (array-ref items.slots index)))

(defenum LintMaybePolicyDecision
  (NotFound)
  (Found LintPolicyDecision))

(defenum LintPolicyTraceOutcome
  (Inactive)
  (Applied)
  (Shadowed)
  (Rejected))

(defstruct LintPolicyTraceEntry
  (assignment-index i64)
  (rule-id String)
  (layer LintPolicyLayer)
  (requested-level lint_core.LintLevel)
  (effective-level lint_core.LintLevel)
  (outcome LintPolicyTraceOutcome)
  (origin LintPolicyOrigin)
  (reason String))

(defstruct LintPolicyTrace
  (slots (__tl_dyn-array LintPolicyTraceEntry))
  (len i64))

(define (lint-policy-trace-with-capacity [capacity : i64]) : LintPolicyTrace
  (LintPolicyTrace
    (__tl_make-array
      LintPolicyTraceEntry
      (if (< capacity 1)
        1
        capacity))
    0))

(define (lint-policy-trace-count [items : (& items LintPolicyTrace)]) : i64
  items.len)

(define (lint-policy-trace-add!
  [items : (&mut items LintPolicyTrace)]
  [entry : LintPolicyTraceEntry]) : unit
  (set! (array-ref items.slots items.len) entry)
  (+= items.len 1))

;: Deterministic work census used by bounded-overhead tests and measurements.
(defstruct LintPolicyStats
  (registry-rules i64)
  (group-definitions i64)
  (group-members i64)
  (assignments i64)
  (expanded-rule-updates i64)
  (trace-entries i64))

(defstruct LintPolicyResolution
  (assignments LintPolicyAssignments)
  (decisions LintPolicyDecisions)
  (diagnostics LintPolicyDiagnostics)
  (trace LintPolicyTrace)
  (stats LintPolicyStats))

(define (lint-policy-group-member-total [groups : (& groups LintPolicyGroups)]) : i64
  (let
    [count : i64 0]
    (for [index (iterator.range 0 groups.len)]
      (set! count (+ count (lint-policy-groups-ref groups index).members.len)))
    count))

;: Build one deterministic open-addressed name index for this resolution.
;: The first declaration wins the index; duplicate validation reports later
;: declarations without changing lookup targets.
(define (lint-policy-group-index-build [groups : (& groups LintPolicyGroups)]) : lint_policy_string_i64_map.Map
  (let
    [index-map : lint_policy_string_i64_map.Map
      (lint_policy_string_i64_map.with-capacity (+ groups.len 1))]
    (for [index (iterator.range 0 groups.len)]
      (let
        [group : (& groups LintPolicyGroup)
          (lint-policy-groups-ref groups index)]
        (lint_policy_string_i64_map.insert-if-absent-ref!
          (&mut index-map)
          (string.copy group.name)
          index)))
    index-map))

(define (lint-policy-group-indexed
  [index-map : (& index-map lint_policy_string_i64_map.Map)]
  [name : (& name str)]) : i64
  (lint_policy_string_i64_map.lookup-value-or
    (lint_policy_string_i64_map.get-borrowed index-map name)
    -1))

(define (lint-policy-rule-index-from
  [rules : (& rules lint_core.LintRuleList)]
  [name : (& name str)]) : i64
  (for [index (iterator.range 0 (lint_core.lint-rule-list-count rules))]
    (when
      (string.eq (lint_core.lint-rule-list-ref rules index).rule-id name)
      (return index)))
  -1)

(define (lint-policy-rule-index
  [rules : (& rules lint_core.LintRuleList)]
  [name : (& name str)]) : i64
  (lint-policy-rule-index-from rules name))

(define (lint-policy-diagnostic
  [kind : LintPolicyDiagnosticKind]
  [subject : (& str)]
  [layer : LintPolicyLayer]
  [origin : (& origin LintPolicyOrigin)]
  [message : String]) : LintPolicyDiagnostic
  (LintPolicyDiagnostic
    kind
    (string.copy subject)
    layer
    (clone-lint-policy-origin origin)
    message))

(define (lint-policy-unknown-rule-diagnostic
  [name : (& str)]
  [layer : LintPolicyLayer]
  [origin : (& origin LintPolicyOrigin)]) : LintPolicyDiagnostic
  (lint-policy-diagnostic
    UnknownRule
    name
    layer
    origin
    (str_cat.str-cat "unknown lint rule: " (string.copy name))))

(define (lint-policy-unknown-group-diagnostic
  [name : (& str)]
  [layer : LintPolicyLayer]
  [origin : (& origin LintPolicyOrigin)]) : LintPolicyDiagnostic
  (lint-policy-diagnostic
    UnknownGroup
    name
    layer
    origin
    (str_cat.str-cat "unknown lint group: " (string.copy name))))

(defstruct LintPolicyGroupValidation
  (valid (__tl_dyn-array bool))
  (diagnostics LintPolicyDiagnostics)
  (member-count i64)
  (index-map lint_policy_string_i64_map.Map))

(define (lint-policy-group-diagnostic
  [kind : LintPolicyDiagnosticKind]
  [group : (& group LintPolicyGroup)]
  [prefix : (& str)]) : LintPolicyDiagnostic
  (lint-policy-diagnostic
    kind
    group.name
    (clone.deep group.layer)
    group.origin
    (str_cat.str-cat (string.copy prefix) (string.copy (& group.name)))))

(define (lint-policy-validate-group-names
  [groups : (& groups LintPolicyGroups)]
  [index-map : (& lint_policy_string_i64_map.Map)]
  [valid : (&mut valid (__tl_dyn-array bool))]
  [out : (&mut out LintPolicyDiagnostics)]) : unit
  (for [index (iterator.range 0 groups.len)]
    (let
      [group : (& groups LintPolicyGroup) (lint-policy-groups-ref groups index)]
      [first : i64 (lint-policy-group-indexed index-map group.name)]
      (when
        (> (lint_core.lint-built-in-group-mask group.name) 0)
        (set! (array-ref valid index) false)
        (lint-policy-diagnostics-add!
          out
          (lint-policy-group-diagnostic
            DuplicateGroup
            group
            "custom lint group redefines built-in group: ")))
      (when
        (and (>= first 0) (not (= first index)))
        (set! (array-ref valid first) false)
        (set! (array-ref valid index) false)
        (lint-policy-diagnostics-add!
          out
          (lint-policy-group-diagnostic
            DuplicateGroup
            group
            "duplicate lint group definition: "))))))

(define (lint-policy-validate-group-members
  [rules : (& rules lint_core.LintRuleList)]
  [groups : (& groups LintPolicyGroups)]
  [index-map : (& lint_policy_string_i64_map.Map)]
  [valid : (&mut valid (__tl_dyn-array bool))]
  [out : (&mut out LintPolicyDiagnostics)]) : unit
  (for [group-index (iterator.range 0 groups.len)]
    (let
      [group : (& groups LintPolicyGroup)
        (lint-policy-groups-ref groups group-index)]
      (for [member-index (iterator.range 0 group.members.len)]
        (match (lint-policy-group-members-ref group.members member-index)
          [(Rule name)
            (when
              (< (lint-policy-rule-index rules name) 0)
              (set! (array-ref valid group-index) false)
              (lint-policy-diagnostics-add!
                out
                (lint-policy-unknown-rule-diagnostic
                  name
                  (clone.deep group.layer)
                  group.origin)))]
          [(Group name)
            (when
              (and
                (= (lint_core.lint-built-in-group-mask name) 0)
                (< (lint-policy-group-indexed index-map name) 0))
              (set! (array-ref valid group-index) false)
              (lint-policy-diagnostics-add!
                out
                (lint-policy-unknown-group-diagnostic
                  name
                  (clone.deep group.layer)
                  group.origin)))])))))

;; A graph walk appends diagnostics and returns an in-flight cycle root while
;; unwinding. The root clears propagation, so groups that merely
;; depend on a cycle receive InvalidGroupReference rather than GroupCycle.
(defstruct LintPolicyGroupGraphWalk
  (cycle-root i64)
  (propagating-cycle bool))

(define (lint-policy-validate-group-graph-from
  [groups : (& groups LintPolicyGroups)]
  [index-map : (& lint_policy_string_i64_map.Map)]
  [valid : (&mut valid (__tl_dyn-array bool))]
  [colors : (&mut colors (__tl_dyn-array i64))]
  [current : i64]
  [out : (&mut out LintPolicyDiagnostics)]) : LintPolicyGroupGraphWalk
  (if (= (array-ref colors current) 1)
    (LintPolicyGroupGraphWalk current true)
    (if (= (array-ref colors current) 2)
      (LintPolicyGroupGraphWalk -1 false)
      (let
        [group : (& groups LintPolicyGroup)
          (lint-policy-groups-ref groups current)]
        [member-index : i64 0]
        [cycle-root : i64 -1]
        [propagating : bool false]
        [cycle-here : bool false]
        [invalid-reference : bool false]
        [done : bool false]
        (set! (array-ref colors current) 1)
        (while (and (not done) (< member-index group.members.len))
          (match (lint-policy-group-members-ref group.members member-index)
            [(Rule _) unit]
            [(Group name)
              (let
                [child : i64 (lint-policy-group-indexed index-map name)]
                (when
                  (>= child 0)
                  (if (not (array-ref valid child))
                    (set! invalid-reference true)
                    (if (= (array-ref colors child) 1)
                      (begin
                        (set! cycle-root child)
                        (set! propagating true))
                      (when
                        (= (array-ref colors child) 0)
                        (let
                          [child-walk : LintPolicyGroupGraphWalk
                            (lint-policy-validate-group-graph-from
                              groups
                              index-map
                              valid
                              colors
                              child
                              out)]
                          (if child-walk.propagating-cycle
                            (begin
                              (set! cycle-root child-walk.cycle-root)
                              (set! propagating true))
                            (when
                              (not (array-ref valid child))
                              (set! invalid-reference true)))))))
                  (when
                    propagating
                    (when
                      (array-ref valid current)
                      (set! (array-ref valid current) false)
                      (lint-policy-diagnostics-add!
                        out
                        (lint-policy-group-diagnostic
                          GroupCycle
                          group
                          "cyclic lint group definition: ")))
                    (set! cycle-here true)
                    (set! done true)
                    (when (= current cycle-root) (set! propagating false)))))])
          (+= member-index 1))
        (when
          (and invalid-reference (not cycle-here) (array-ref valid current))
          (set! (array-ref valid current) false)
          (lint-policy-diagnostics-add!
            out
            (lint-policy-group-diagnostic
              InvalidGroupReference
              group
              "lint group depends on an invalid group: ")))
        (set! (array-ref colors current) 2)
        (LintPolicyGroupGraphWalk cycle-root propagating)))))

(define (lint-policy-validate-group-graph
  [groups : (& groups LintPolicyGroups)]
  [index-map : (& lint_policy_string_i64_map.Map)]
  [valid : (&mut valid (__tl_dyn-array bool))]
  [out : (&mut out LintPolicyDiagnostics)]) : unit
  (let
    [colors : (__tl_dyn-array i64) (__tl_make-array i64 groups.len)]
    (for [index (iterator.range 0 groups.len)]
      (when
        (and (array-ref valid index) (= (array-ref colors index) 0))
        (let
          [_walk : LintPolicyGroupGraphWalk
            (lint-policy-validate-group-graph-from
              groups
              index-map
              valid
              (&mut colors)
              index
              out)]
          unit)))))

(define (lint-policy-validate-groups
  [rules : (& rules lint_core.LintRuleList)]
  [groups : (& groups LintPolicyGroups)]
  [capacity : i64]) : LintPolicyGroupValidation
  (let
    [valid : (__tl_dyn-array bool) (__tl_make-array bool groups.len)]
    [index-map : lint_policy_string_i64_map.Map
      (lint-policy-group-index-build groups)]
    [diagnostics : LintPolicyDiagnostics
      (lint-policy-diagnostics-with-capacity capacity)]
    (for [index (iterator.range 0 groups.len)]
      (set! (array-ref valid index) true))
    (lint-policy-validate-group-names
      groups
      (& index-map)
      (&mut valid)
      (&mut diagnostics))
    (lint-policy-validate-group-members
      rules
      groups
      (& index-map)
      (&mut valid)
      (&mut diagnostics))
    (lint-policy-validate-group-graph
      groups
      (& index-map)
      (&mut valid)
      (&mut diagnostics))
    (LintPolicyGroupValidation
      valid
      diagnostics
      (lint-policy-group-member-total groups)
      index-map)))

(define (lint-policy-group-contains-rule?
  [rules : (& rules lint_core.LintRuleList)]
  [groups : (& groups LintPolicyGroups)]
  [index-map : (& index-map lint_policy_string_i64_map.Map)]
  [valid : (& valid (__tl_dyn-array bool))]
  [membership : (&mut membership (__tl_dyn-array bool))]
  [states : (&mut states (__tl_dyn-array i64))]
  [group-index : i64]
  [rule-index : i64]) : bool
  (let
    [rule-count : i64 (lint_core.lint-rule-list-count rules)]
    [slot : i64 (+ (* group-index rule-count) rule-index)]
    [state : i64 (array-ref states slot)]
    (cond
      [(= state 2) (array-ref membership slot)]
      [(= state 1) false]
      [(not (array-ref valid group-index))
        (set! (array-ref membership slot) false)
        (set! (array-ref states slot) 2)
        false]
      [else
        (let
          [group : (& groups LintPolicyGroup)
            (lint-policy-groups-ref groups group-index)]
          [rule : lint_core.LintRule
            (lint_core.lint-rule-list-ref rules rule-index)]
          (set! (array-ref states slot) 1)
          (let
            [found : bool
              (lint-policy-group-members-contain-rule?
                rules
                groups
                index-map
                valid
                membership
                states
                group.members
                rule
                rule-index)]
            (set! (array-ref membership slot) found)
            (set! (array-ref states slot) 2)
            found))])))

(define (lint-policy-group-members-contain-rule?
  [rules : (& rules lint_core.LintRuleList)]
  [groups : (& groups LintPolicyGroups)]
  [index-map : (& index-map lint_policy_string_i64_map.Map)]
  [valid : (& valid (__tl_dyn-array bool))]
  [membership : (&mut membership (__tl_dyn-array bool))]
  [states : (&mut states (__tl_dyn-array i64))]
  [members : (& members LintPolicyGroupMembers)]
  [rule : (& rule lint_core.LintRule)]
  [rule-index : i64]) : bool
  (for [index (iterator.range 0 members.len)]
    (match (lint-policy-group-members-ref members index)
      [(Rule name) (when (string.eq name rule.rule-id) (return true))]
      [(Group name)
        (let
          [mask : i64 (lint_core.lint-built-in-group-mask name)]
          [child : i64 (lint-policy-group-indexed index-map name)]
          (when
            (if (> mask 0)
              (lint_core.lint-rule-in-built-in-group? rule name)
              (and
                (>= child 0)
                (lint-policy-group-contains-rule?
                  rules
                  groups
                  index-map
                  valid
                  membership
                  states
                  child
                  rule-index)))
            (return true)))]))
  false)

(define (lint-policy-build-group-membership
  [rules : (& rules lint_core.LintRuleList)]
  [groups : (& groups LintPolicyGroups)]
  [index-map : (& index-map lint_policy_string_i64_map.Map)]
  [valid : (& valid (__tl_dyn-array bool))]) : (__tl_dyn-array bool)
  (let
    [rule-count : i64 (lint_core.lint-rule-list-count rules)]
    [membership : (__tl_dyn-array bool)
      (__tl_make-array bool (* groups.len rule-count))]
    [states : (__tl_dyn-array i64)
      (__tl_make-array i64 (* groups.len rule-count))]
    (for [group-index (iterator.range 0 groups.len)]
      (for [rule-index (iterator.range 0 rule-count)]
        (lint-policy-group-contains-rule?
          rules
          groups
          index-map
          valid
          (&mut membership)
          (&mut states)
          group-index
          rule-index)
        unit))
    membership))

(define (lint-policy-default-decisions
  [rules : (& rules lint_core.LintRuleList)]) : LintPolicyDecisions
  (let
    [count : i64 (lint_core.lint-rule-list-count rules)]
    [slots : (__tl_dyn-array LintPolicyDecision)
      (__tl_make-array LintPolicyDecision count)]
    (for [index (iterator.range 0 count)]
      (let
        [rule : lint_core.LintRule (lint_core.lint-rule-list-ref rules index)]
        (set!
          (array-ref slots index)
          (LintPolicyDecision
            rule.rule-id
            rule.default-level
            Builtin
            -1
            (lint-policy-built-in-origin)))))
    (LintPolicyDecisions slots count)))

(define (lint-policy-decision-index
  [decisions : (& decisions LintPolicyDecisions)]
  [rule-id : (& rule-id str)]) : i64
  (for [index (iterator.range 0 decisions.len)]
    (when
      (string.eq (lint-policy-decisions-ref decisions index).rule-id rule-id)
      (return index)))
  -1)

(define (lint-policy-decision-find
  [resolution : (& resolution LintPolicyResolution)]
  [rule-id : (& rule-id str)]) : LintMaybePolicyDecision
  (let
    [index : i64 (lint-policy-decision-index resolution.decisions rule-id)]
    (if (< index 0)
      NotFound
      (Found
        (clone-lint-policy-decision
          (lint-policy-decisions-ref resolution.decisions index))))))

(define (lint-policy-assignment-key
  [assignment : (& assignment LintPolicyAssignment)]
  [subject-name : (& subject-name str)]) : String
  (str_cat.str-cat
    (string.int->string (lint-policy-layer-rank assignment.layer))
    ":"
    (if (lint-policy-subject-is-rule? assignment.subject)
      "rule:"
      "group:")
    (string.copy subject-name)))

(define (lint-policy-assignment-signature
  [assignment : (& assignment LintPolicyAssignment)]) : i64
  (+
    (* (lint_core.lint-level-rank assignment.level) 2)
    (match assignment.mode
      [(Exact) 0]
      [(Minimum) 1])))

(define (lint-policy-validate-assignments
  [rules : (& rules lint_core.LintRuleList)]
  [index-map : (& lint_policy_string_i64_map.Map)]
  [valid-groups : (& valid-groups (__tl_dyn-array bool))]
  [assignments : (& assignments LintPolicyAssignments)]
  [out : (&mut out LintPolicyDiagnostics)]) : unit
  (let
    [seen : lint_policy_string_i64_map.Map
      (lint_policy_string_i64_map.with-capacity (+ assignments.len 1))]
    (for [index (iterator.range 0 assignments.len)]
      (let
        [assignment : (& assignments LintPolicyAssignment)
          (lint-policy-assignments-ref assignments index)]
        [subject-name : String (lint-policy-subject-name assignment.subject)]
        [assignment-key : String
          (lint-policy-assignment-key assignment subject-name)]
        [signature : i64 (lint-policy-assignment-signature assignment)]
        [prior-signature : i64
          (lint_policy_string_i64_map.lookup-value-or
            (lint_policy_string_i64_map.get-borrowed
              (& seen)
              (& assignment-key))
            -1)]
        (match (& assignment.subject)
          [(Rule name)
            (when
              (< (lint-policy-rule-index rules name) 0)
              (lint-policy-diagnostics-add!
                out
                (lint-policy-unknown-rule-diagnostic
                  name
                  (clone.deep assignment.layer)
                  assignment.origin)))]
          [(Group name)
            (let
              [custom : i64 (lint-policy-group-indexed index-map name)]
              (if (and
                (= (lint_core.lint-built-in-group-mask name) 0)
                (< custom 0))
                (lint-policy-diagnostics-add!
                  out
                  (lint-policy-unknown-group-diagnostic
                    name
                    (clone.deep assignment.layer)
                    assignment.origin))
                (when
                  (and (>= custom 0) (not (array-ref valid-groups custom)))
                  (lint-policy-diagnostics-add!
                    out
                    (lint-policy-diagnostic
                      InvalidGroupReference
                      name
                      (clone.deep assignment.layer)
                      assignment.origin
                      (str_cat.str-cat
                        "lint assignment references invalid group: "
                        (string.copy name)))))))])
        (when
          assignment.selected
          (if (>= prior-signature 0)
            (when
              (not (= prior-signature signature))
              (lint-policy-diagnostics-add!
                out
                (lint-policy-diagnostic
                  ContradictoryAssignment
                  subject-name
                  (clone.deep assignment.layer)
                  assignment.origin
                  (str_cat.str-cat
                    "contradictory lint assignments in "
                    (lint-policy-layer-name (clone.deep assignment.layer))
                    " layer for "
                    (string.copy subject-name)))))
            (lint_policy_string_i64_map.insert-ref!
              (&mut seen)
              assignment-key
              signature)))))))

(defstruct LintPolicyApplyState
  (diagnostics LintPolicyDiagnostics)
  (trace LintPolicyTrace)
  (expanded-rule-updates i64))

(define (lint-policy-trace-add-entry!
  [trace : (&mut trace LintPolicyTrace)]
  [assignment-index : i64]
  [rule-id : (& str)]
  [effective-level : lint_core.LintLevel]
  [assignment : (& assignment LintPolicyAssignment)]
  [outcome : LintPolicyTraceOutcome]
  [reason : String]) : unit
  (lint-policy-trace-add!
    trace
    (LintPolicyTraceEntry
      assignment-index
      (string.copy rule-id)
      (clone.deep assignment.layer)
      (clone.deep assignment.level)
      effective-level
      outcome
      (clone-lint-policy-origin assignment.origin)
      reason)))

(define (lint-policy-apply-to-rule
  [decisions : (&mut decisions LintPolicyDecisions)]
  [rule-index : i64]
  [assignment : (& assignment LintPolicyAssignment)]
  [assignment-index : i64]
  [state : (&mut state LintPolicyApplyState)]) : unit
  (let
    [current : (& decisions LintPolicyDecision)
      (lint-policy-decisions-ref decisions rule-index)]
    [current-level : lint_core.LintLevel (clone.deep current.level)]
    [current-rank : i64 (lint_core.lint-level-rank current-level)]
    [requested-rank : i64 (lint_core.lint-level-rank assignment.level)]
    [is-minimum : bool
      (match assignment.mode
        [(Minimum) true]
        [_ false])]
    (+= state.expanded-rule-updates 1)
    (cond
      [(and (= current-rank 3) (not is-minimum) (< requested-rank current-rank))
        (lint-policy-diagnostics-add!
          (&mut state.diagnostics)
          (lint-policy-diagnostic
            ForbidLowering
            current.rule-id
            (clone.deep assignment.layer)
            assignment.origin
            (str_cat.str-cat
              "lint level forbid cannot be lowered for rule: "
              (string.copy (& current.rule-id)))))
        (lint-policy-trace-add-entry!
          (&mut state.trace)
          assignment-index
          current.rule-id
          current-level
          assignment
          Rejected
          "forbid cannot be lowered")]
      [(and is-minimum (>= current-rank requested-rank))
        (lint-policy-trace-add-entry!
          (&mut state.trace)
          assignment-index
          current.rule-id
          current-level
          assignment
          Shadowed
          "minimum already satisfied")]
      [else
        (lint-policy-trace-add-entry!
          (&mut state.trace)
          assignment-index
          current.rule-id
          (clone.deep assignment.level)
          assignment
          Applied
          (if is-minimum
            "minimum raised effective level"
            "exact assignment"))
        (let
          [decision (&mut (array-ref decisions.slots rule-index))]
          (set! decision.level (clone.deep assignment.level))
          (set! decision.layer (clone.deep assignment.layer))
          (set! decision.assignment-index assignment-index)
          (set! decision.origin (clone-lint-policy-origin assignment.origin)))])))

(define (lint-policy-group-assignment-valid?
  [groups : (& groups LintPolicyGroups)]
  [index-map : (& index-map lint_policy_string_i64_map.Map)]
  [valid-groups : (& valid-groups (__tl_dyn-array bool))]
  [name : (& name str)]) : bool
  (if (> (lint_core.lint-built-in-group-mask name) 0)
    true
    (let
      [custom : i64 (lint-policy-group-indexed index-map name)]
      (and (>= custom 0) (array-ref valid-groups custom)))))

(define (lint-policy-group-assignment-matches-rule?
  [rules : (& rules lint_core.LintRuleList)]
  [groups : (& groups LintPolicyGroups)]
  [index-map : (& index-map lint_policy_string_i64_map.Map)]
  [valid-groups : (& valid-groups (__tl_dyn-array bool))]
  [membership : (& membership (__tl_dyn-array bool))]
  [name : (& name str)]
  [rule-index : i64]) : bool
  (let
    [mask : i64 (lint_core.lint-built-in-group-mask name)]
    [custom : i64 (lint-policy-group-indexed index-map name)]
    [rule : lint_core.LintRule (lint_core.lint-rule-list-ref rules rule-index)]
    (if (> mask 0)
      (lint_core.lint-rule-in-built-in-group? rule name)
      (and
        (>= custom 0)
        (array-ref valid-groups custom)
        (array-ref
          membership
          (+ (* custom (lint_core.lint-rule-list-count rules)) rule-index))))))

(define (lint-policy-apply-group-assignment
  [rules : (& rules lint_core.LintRuleList)]
  [groups : (& groups LintPolicyGroups)]
  [index-map : (& lint_policy_string_i64_map.Map)]
  [valid-groups : (& valid-groups (__tl_dyn-array bool))]
  [membership : (& membership (__tl_dyn-array bool))]
  [decisions : (&mut decisions LintPolicyDecisions)]
  [assignment : (& assignment LintPolicyAssignment)]
  [assignment-index : i64]
  [state : (&mut state LintPolicyApplyState)]) : unit
  (match (& assignment.subject)
    [(Rule _) unit]
    [(Group name)
      (if (not
        (lint-policy-group-assignment-valid? groups index-map valid-groups name))
        (lint-policy-trace-add-entry!
          (&mut state.trace)
          assignment-index
          ""
          (Allow)
          assignment
          Rejected
          "unknown or invalid group")
        (let
          [matched : bool false]
          (for [rule-index
            (iterator.range 0 (lint_core.lint-rule-list-count rules))]
            (when
              (lint-policy-group-assignment-matches-rule?
                rules
                groups
                index-map
                valid-groups
                membership
                name
                rule-index)
              (set! matched true)
              (lint-policy-apply-to-rule
                decisions
                rule-index
                assignment
                assignment-index
                state)))
          (unless
            matched
            (lint-policy-trace-add-entry!
              (&mut state.trace)
              assignment-index
              ""
              (clone.deep assignment.level)
              assignment
              Shadowed
              "group expands to no rules"))))]))

(define (lint-policy-apply-rule-assignment
  [rules : (& rules lint_core.LintRuleList)]
  [decisions : (&mut decisions LintPolicyDecisions)]
  [assignment : (& assignment LintPolicyAssignment)]
  [assignment-index : i64]
  [state : (&mut state LintPolicyApplyState)]) : unit
  (match (& assignment.subject)
    [(Group _) unit]
    [(Rule name)
      (let
        [rule-index : i64 (lint-policy-rule-index rules name)]
        (if (< rule-index 0)
          (lint-policy-trace-add-entry!
            (&mut state.trace)
            assignment-index
            name
            (Allow)
            assignment
            Rejected
            "unknown rule")
          (lint-policy-apply-to-rule
            decisions
            rule-index
            assignment
            assignment-index
            state)))]))

(define (lint-policy-apply-layer-kind
  [rules : (& rules lint_core.LintRuleList)]
  [groups : (& groups LintPolicyGroups)]
  [index-map : (& lint_policy_string_i64_map.Map)]
  [valid-groups : (& valid-groups (__tl_dyn-array bool))]
  [membership : (& membership (__tl_dyn-array bool))]
  [assignments : (& assignments LintPolicyAssignments)]
  [decisions : (&mut decisions LintPolicyDecisions)]
  [layer-rank : i64]
  [rules-only : bool]
  [state : (&mut state LintPolicyApplyState)]) : unit
  (for [index (iterator.range 0 assignments.len)]
    (let
      [assignment : (& assignments LintPolicyAssignment)
        (lint-policy-assignments-ref assignments index)]
      (when
        (and
          assignment.selected
          (= (lint-policy-layer-rank assignment.layer) layer-rank)
          (if rules-only
            (lint-policy-subject-is-rule? assignment.subject)
            (not (lint-policy-subject-is-rule? assignment.subject))))
        (if rules-only
          (lint-policy-apply-rule-assignment
            rules
            decisions
            assignment
            index
            state)
          (lint-policy-apply-group-assignment
            rules
            groups
            index-map
            valid-groups
            membership
            decisions
            assignment
            index
            state))))))

(define (lint-policy-record-inactive-assignments
  [assignments : (& assignments LintPolicyAssignments)]
  [trace : (&mut trace LintPolicyTrace)]) : unit
  (for [index (iterator.range 0 assignments.len)]
    (let
      [assignment : (& assignments LintPolicyAssignment)
        (lint-policy-assignments-ref assignments index)]
      (unless
        assignment.selected
        (lint-policy-trace-add-entry!
          trace
          index
          ""
          (Allow)
          assignment
          Inactive
          "cfg input not selected")))))

(define (lint-policy-resolve
  [groups : LintPolicyGroups]
  [assignments : LintPolicyAssignments]) : LintPolicyResolution
  (let
    [rules : lint_core.LintRuleList (lint_core.lint-rule-registry)]
    [rule-count : i64 (lint_core.lint-rule-list-count rules)]
    [member-count : i64 (lint-policy-group-member-total groups)]
    [diagnostic-capacity : i64
      (+ 8 member-count (* groups.len 3) (* assignments.len (+ rule-count 2)))]
    [validation : LintPolicyGroupValidation
      (lint-policy-validate-groups rules groups diagnostic-capacity)]
    [valid-groups : (__tl_dyn-array bool) validation.valid]
    [group-index-map : lint_policy_string_i64_map.Map validation.index-map]
    [diagnostics : LintPolicyDiagnostics validation.diagnostics]
    [membership : (__tl_dyn-array bool)
      (lint-policy-build-group-membership
        rules
        groups
        group-index-map
        valid-groups)]
    [decisions : LintPolicyDecisions (lint-policy-default-decisions rules)]
    [trace : LintPolicyTrace
      (lint-policy-trace-with-capacity
        (+ 1 (* assignments.len (+ rule-count 1))))]
    (lint-policy-validate-assignments
      rules
      (& group-index-map)
      (& valid-groups)
      (& assignments)
      (&mut diagnostics))
    (lint-policy-record-inactive-assignments (& assignments) (&mut trace))
    (let
      [state : LintPolicyApplyState (LintPolicyApplyState diagnostics trace 0)]
      (for [layer (iterator.range 0 (+ 1 (lint-policy-layer-rank (& (Local)))))]
        (lint-policy-apply-layer-kind
          rules
          groups
          group-index-map
          valid-groups
          membership
          assignments
          (&mut decisions)
          layer
          false
          (&mut state))
        (lint-policy-apply-layer-kind
          rules
          groups
          group-index-map
          valid-groups
          membership
          assignments
          (&mut decisions)
          layer
          true
          (&mut state)))
      (let
        [trace-count : i64 (lint-policy-trace-count state.trace)]
        [assignment-count : i64 assignments.len]
        (LintPolicyResolution
          assignments
          decisions
          state.diagnostics
          state.trace
          (LintPolicyStats
            rule-count
            groups.len
            validation.member-count
            assignment-count
            state.expanded-rule-updates
            trace-count))))))

(define (lint-policy-rule-assignment
  [name : String]
  [level : lint_core.LintLevel]
  [layer : LintPolicyLayer]
  [mode : LintPolicyAssignmentMode]
  [selected : bool]
  [origin : LintPolicyOrigin]) : LintPolicyAssignment
  (LintPolicyAssignment (Rule name) level layer mode selected origin))

(define (lint-policy-level-enabled? [level : lint_core.LintLevel]) : bool
  (> (lint_core.lint-level-rank level) 0))

(define (lint-policy-rule-level
  [decisions : (& decisions LintPolicyDecisions)]
  [rule-id : (& str)]) : lint_core.LintLevel
  (let
    [index : i64 (lint-policy-decision-index decisions rule-id)]
    (if (< index 0)
      Allow
      (let
        [decision : (& decisions LintPolicyDecision)
          (lint-policy-decisions-ref decisions index)]
        (clone.deep decision.level)))))

(define (lint-policy-rule-enabled?
  [resolution : (& resolution LintPolicyResolution)]
  [rule-id : (& rule-id str)]) : bool
  (lint-policy-level-enabled?
    (lint-policy-rule-level resolution.decisions rule-id)))

(define (lint-policy-legacy-assignment-add
  [slots : (&mut slots (__tl_dyn-array LintPolicyAssignment))]
  [len : i64]
  [name : String]
  [reason : String]) : i64
  (set!
    (array-ref slots len)
    (lint-policy-rule-assignment
      name
      (Warn)
      Cli
      Minimum
      true
      (lint-policy-origin "legacy-cli" reason)))
  (+ len 1))

;: Compatibility policy for the existing staged lint flags. Enabled flags are
;: monotonic at-least-warn floors, so they never lower project deny/forbid.
;: `--name-case` expands to its four current rules. The deprecated dotted-field
;: flag remains a no-op, and `--check` remains separate enforcement state.
(define (lint-policy-legacy-assignments
  [deprecated-string-concat : bool]
  [redundant-function-name : bool]
  [redundant-begin : bool]
  [manual-result-propagation : bool]
  [covered-match-arm : bool]
  [_prefer-dotted-field : bool]
  [name-case : bool]
  [noncanonical-boolean-expression : bool]
  [identical-if-branches : bool]) : LintPolicyAssignments
  (let
    [slots : (__tl_dyn-array LintPolicyAssignment)
      (__tl_make-array LintPolicyAssignment 11)]
    [len : i64 0]
    (if deprecated-string-concat
      (set!
        len
        (lint-policy-legacy-assignment-add
          (&mut slots)
          len
          (lint_core.lint-rule-deprecated-string-concat-id)
          "--deprecated-string-concat at-least-warn"))
      unit)
    (if redundant-function-name
      (set!
        len
        (lint-policy-legacy-assignment-add
          (&mut slots)
          len
          (lint_core.lint-rule-redundant-function-name-id)
          "--redundant-function-name at-least-warn"))
      unit)
    (if redundant-begin
      (set!
        len
        (lint-policy-legacy-assignment-add
          (&mut slots)
          len
          (lint_core.lint-rule-redundant-begin-id)
          "--redundant-begin at-least-warn"))
      unit)
    (when
      manual-result-propagation
      (set!
        len
        (lint-policy-legacy-assignment-add
          (&mut slots)
          len
          (lint_core.lint-rule-manual-result-propagation-id)
          "--manual-result-propagation at-least-warn")))
    (when
      covered-match-arm
      (set!
        len
        (lint-policy-legacy-assignment-add
          (&mut slots)
          len
          (lint_core.lint-rule-covered-match-arm-id)
          "--covered-match-arm at-least-warn")))
    (when
      name-case
      (set!
        len
        (lint-policy-legacy-assignment-add
          (&mut slots)
          len
          (lint_core.lint-rule-global-name-case-id)
          "--name-case expands global-name-case at-least-warn"))
      (set!
        len
        (lint-policy-legacy-assignment-add
          (&mut slots)
          len
          (lint_core.lint-rule-function-name-case-id)
          "--name-case expands function-name-case at-least-warn"))
      (set!
        len
        (lint-policy-legacy-assignment-add
          (&mut slots)
          len
          (lint_core.lint-rule-local-name-case-id)
          "--name-case expands local-name-case at-least-warn"))
      (set!
        len
        (lint-policy-legacy-assignment-add
          (&mut slots)
          len
          (lint_core.lint-rule-type-name-case-id)
          "--name-case expands type-name-case at-least-warn")))
    (when
      noncanonical-boolean-expression
      (set!
        len
        (lint-policy-legacy-assignment-add
          (&mut slots)
          len
          (lint_core.lint-rule-noncanonical-boolean-expression-id)
          "--noncanonical-boolean-expression at-least-warn")))
    (when
      identical-if-branches
      (set!
        len
        (lint-policy-legacy-assignment-add
          (&mut slots)
          len
          (lint_core.lint-rule-identical-if-branches-id)
          "--identical-if-branches at-least-warn")))
    (LintPolicyAssignments slots len)))

(define (lint-policy-legacy-resolution
  [deprecated-string-concat : bool]
  [redundant-function-name : bool]
  [redundant-begin : bool]
  [manual-result-propagation : bool]
  [covered-match-arm : bool]
  [prefer-dotted-field : bool]
  [name-case : bool]
  [noncanonical-boolean-expression : bool]
  [identical-if-branches : bool]) : LintPolicyResolution
  (lint-policy-resolve
    (lint-policy-groups-empty)
    (lint-policy-legacy-assignments
      deprecated-string-concat
      redundant-function-name
      redundant-begin
      manual-result-propagation
      covered-match-arm
      prefer-dotted-field
      name-case
      noncanonical-boolean-expression
      identical-if-branches)))

(defstruct LintPolicyResolvedFinding
  (finding lint_core.LintFinding)
  (decision LintPolicyDecision))

;: Attach the effective level and exact winning origin to a policy-neutral
;: finding. Unknown collector rule ids fail closed to `allow`; registry-aware
;: composition services should diagnose such collector bugs separately.
(define (lint-policy-resolve-finding
  [resolution : (& resolution LintPolicyResolution)]
  [finding : lint_core.LintFinding]) : LintPolicyResolvedFinding
  (let
    [rule-id : String (string.copy (& finding.rule-id))]
    (match (lint-policy-decision-find resolution rule-id)
      [(Found decision) (LintPolicyResolvedFinding finding decision)]
      [(NotFound)
        (LintPolicyResolvedFinding
          finding
          (LintPolicyDecision
            rule-id
            (Allow)
            Builtin
            -1
            (lint-policy-origin
              "registry"
              "unknown collector rule fails closed")))])))

(define (lint-policy-resolved-finding-enabled?
  [finding : LintPolicyResolvedFinding]) : bool
  (lint-policy-level-enabled? finding.decision.level))