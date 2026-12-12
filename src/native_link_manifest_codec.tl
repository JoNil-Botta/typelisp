;# Typed canonical profile records. Callers use core validation for admission; these
;# codec primitives also preflight their borrowed input before any owned clone.
;# Only declared sets are normalized. Ordered events and profile input schedules
;# are serialized in their original order, including duplicates.
;# Keep manifest and semantic-input serializer instantiations in their own
;# modules. Closed linking imports this module to bind the toolchain profile.
(import native_link_manifest_types as n)
(import native_link_manifest_wire as wire)
(import native_link_manifest_binary as binary)
(import native_link_manifest_budget as budget)
(import stdlib.clone)
(import native_link_manifest_encoder as encoder)
(import stdlib.comptime)
(import stdlib.iterator)
(import stdlib.string)
(import stdlib.crypto_sha256 as sha)
(import stdlib.byte_buf)
(import (encoder.encoder n.NativeToolchainProfile) as profile_encoder)

(defenum NativeCodecError
  (InputBudgetExceeded)
  (WireError binary.Error)
  (SchemaError String)
  (NonCanonicalRecord))

(defenum NativeBytesResult
  (NativeBytes (__tl_dyn-array u8))
  (NativeEncodeFailed NativeCodecError))

(defenum NativeDigestResult
  (NativeDigest n.ContentIdentity)
  (NativeDigestFailed NativeCodecError))

;; Canonical keys are the wire spellings of payload-free variants.
(defmacro (enum-key [T : type (:kind enum)] [value : comptime.Expr]) : String
  (let
    [arms : comptime.MatchArmList (comptime.match-arm-list-empty)]
    [i : i64 (- (enum-variant-count T) 1)]
    (while (>= i 0)
      (let
        [name : String (enum-variant-name T i)]
        (set!
          arms
          (comptime.match-arm-list-cons
            (comptime.match-arm
              (comptime.pattern-variant name (comptime.pattern-list-empty))
              (comptime.expr-string name))
            arms)))
      (set! i (- i 1)))
    (comptime.expr-match value arms)))

;; The stable key order contains every index exactly once. Transfer the
;; already owned rows after computing the order, with one live bit per row.
(defmacro (take-rows-in-order
  [T : type]
  [items : comptime.Expr]
  [order : comptime.Expr]) : comptime.Expr
  `(let
    [indices ,order]
    [count (array-length indices)]
    [out (__tl_make-array ,T count)]
    [live (all-rows-live count)]
    (for [i (iterator.range 0 count)]
      (set!
        (array-ref out i)
        (tuple-ref (__tl_array-take! ,items live (array-ref indices i)) 1)))
    out))

(define (all-rows-live [count : i64]) : (__tl_dyn-array bool)
  (let
    [live (__tl_make-array bool count)]
    (for [i (iterator.range 0 count)]
      (set! (array-ref live i) true))
    live))

(defmacro (id-key [row : comptime.Expr]) : String
  `(string.copy (& ,(comptime.expr-struct-get row "id"))))

(defmacro (symbol-key [row : comptime.Expr]) : String
  `(string.copy (& ,(comptime.expr-struct-get row "symbol"))))

(defmacro (output-key [row : comptime.Expr]) : String
  `(enum-key n.NativeOutputKind (& ,row)))

(defmacro (capability-key [row : comptime.Expr]) : String
  `(enum-key n.CapabilityKind (& ,(comptime.expr-struct-get row "kind"))))

(defmacro (hardening-feature-key [row : comptime.Expr]) : String
  `(enum-key n.HardeningFeature (& ,(comptime.expr-struct-get row "feature"))))

;; Compute keys once and retain the key sorter's stable order for equal keys.
(defmacro (define-row-sort
  [name : comptime.Expr]
  [T : type]
  [key : comptime.Expr]) : Decls
  `(define (,name [items : (__tl_dyn-array ,T)]) : (__tl_dyn-array ,T)
    (let
      [count (array-length items)]
      [keys (__tl_make-array String count)]
      (for [i (iterator.range 0 count)]
        (set! (array-ref keys i) (,key (array-ref items i))))
      (take-rows-in-order ,T items (wire.key-order (& keys))))))

(define-row-sort sort-outputs n.NativeOutputKind output-key)

(define-row-sort sort-roots n.LogicalRoot id-key)

(define-row-sort sort-files n.ProfileFile id-key)

(define-row-sort sort-tools n.ProfileTool id-key)

(define-row-sort sort-imports n.SystemImport symbol-key)

(define-row-sort sort-capabilities n.CapabilityRow capability-key)

(define-row-sort sort-hardening n.HardeningRow hardening-feature-key)

(define (sort-identities [items : (__tl_dyn-array String)]) : (__tl_dyn-array
    String)
  (take-rows-in-order String items (wire.key-order (& items))))

(define (normalize-profile [value : n.NativeToolchainProfile]) : n.NativeToolchainProfile
  (set! value.outputs (sort-outputs value.outputs))
  (set! value.roots (sort-roots value.roots))
  (set! value.files (sort-files value.files))
  ;; Search roots keep their search order.
  (set! value.tools (sort-tools value.tools))
  (set! value.runtime-identities (sort-identities value.runtime-identities))
  (set! value.imports (sort-imports value.imports))
  (set! value.capabilities (sort-capabilities value.capabilities))
  (set! value.hardening (sort-hardening value.hardening))
  value)

(define (bytes-equal?
  [a : (& a (__tl_dyn-array u8))]
  [b : (& b (__tl_dyn-array u8))]) : bool
  (when (!= (array-length a) (array-length b)) (return false))
  (for [i (iterator.range 0 (array-length a))]
    (when (!= (array-ref a i) (array-ref b i)) (return false)))
  true)

(define (encode-profile-record
  [value : (& v n.NativeToolchainProfile)]
  [limits : (& l binary.Limits)]) : NativeBytesResult
  (let
    [check : budget.Budget (budget.new limits)]
    (budget.observe n.NativeToolchainProfile (deref value) (&mut check))
    (when (not check.ok) (return (NativeEncodeFailed (InputBudgetExceeded))))
    (let
      [tree : wire.Value
        (profile_encoder.encode (normalize-profile (clone.deep (deref value))))]
      (match (binary.encode (& tree) (binary.ProfileDocument) limits)
        [(binary.Encoded data) (NativeBytes data)]
        [(binary.EncodeFailed error) (NativeEncodeFailed (WireError error))]))))

(define (digest-frame [frame : (& bytes)]) : NativeDigestResult
  (match (sha.digest frame)
    [(sha.Sha256FinalizeOk digest)
      (NativeDigest
        (n.ContentIdentity (cast 1 : u32) (sha.digest-bytes (& digest))))]
    [_ (NativeDigestFailed (InputBudgetExceeded))]))

(define (digest-bytes [data : (__tl_dyn-array u8)]) : NativeDigestResult
  (let
    [frame (byte_buf.from-array data)]
    (digest-frame (byte_buf.as-bytes (& frame)))))

(defenum ProfileFrameOutput
  (:lifetimes r)
  (DiscardProfileFrame)
  (RetainProfileFrame (&mut r byte_buf.ByteBuf))
  ;; The caller built a reserved profile from compiled-in constants. Tests pin
  ;; those records to their golden digests, so validation binds the digest.
  (TrustReservedProfile))

(define (profile-identity-into!
  [profile : (& p n.NativeToolchainProfile)]
  [limits : (& l binary.Limits)]
  [output : (ProfileFrameOutput r)]) : NativeDigestResult
  (match (encode-profile-record profile limits)
    [(NativeEncodeFailed error) (NativeDigestFailed error)]
    [(NativeBytes data)
      (let
        [frame (byte_buf.from-array data)]
        [identity (digest-frame (byte_buf.as-bytes (& frame)))]
        (match output
          [(RetainProfileFrame slot) (set! (deref slot) frame)]
          [_ unit])
        identity)]))

(define (profile-identity
  [profile : (& p n.NativeToolchainProfile)]
  [limits : (& l binary.Limits)]) : NativeDigestResult
  (profile-identity-into! profile limits (DiscardProfileFrame)))