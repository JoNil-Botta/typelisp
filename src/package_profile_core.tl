;; Package artifact directory and optimization defaults shared by CLI and loader.
(import stdlib.clone as clone_gen)
(import stdlib.string)

(defenum PackageProfile
  (Dev)
  (Release))

(clone_gen.gen-clone PackageProfile)

(define (package-default-profile) : PackageProfile
  (Dev))

(defenum ResultPackageProfile
  (:must-use)
  (Ok PackageProfile)
  (Err String))

(define (package-profile-parse [name : (& str)]) : ResultPackageProfile
  (cond
    [(string.eq name "dev") (Ok Dev)]
    [(string.eq name "release") (Ok Release)]
    [else
      (Err
        (string.concat3-borrowed
          "unknown profile '"
          name
          "'; expected dev or release"))]))

(define (package-profile-name [profile : PackageProfile]) : String
  (match profile
    [(Dev) "dev"]
    [(Release) "release"]))

(define (package-profile-opt-level [profile : (& PackageProfile)]) : i64
  (match profile
    [(Dev) 0]
    [(Release) 2]))

(define (package-profile-release? [profile : (& PackageProfile)]) : bool
  (match profile
    [(Release) true]
    [(Dev) false]))