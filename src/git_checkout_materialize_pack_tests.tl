(import git_checkout_materialize_tests as suite)
(import git_checkout_plan_core as plan)
(import git_object_core as git)
(import git_pack_core as pack)
(import stdlib.byte_buf as bytes)
(import stdlib.io)
(import stdlib.string)

;; Six Git-generated objects: one commit, three trees, and two blobs.
(define (fixture-pack [wide : bool]) : String
  (if wide
    "5041434b00000002000000069c08789c75c93b0ac3300c00d0dda7f0de451f2771a0942c39882cc9345093621cc8f17b82bef58dee1e31235a76f3220693b2e2bab072c6524cb32412cd840624094c85740212e2bace7561491ee41aefb3c7fd96f6fd787cca565e11e2030020e8d9da3186fffb508f7b5cddc30f6ca52953a105789c015100aeff3430303030206100296a12ef5743d30d4c779348606f0a9b42a813f7f0921a7fb5ec4cd374ee35cd313030363434207a003d53e8ae3bbd918c865e7623dd1b6ca06d84929a016318c1b3a94308564947e300f42118a305789c015300acff34303030302065006ef19b41225c5369f1c104d45d8d85efa9b057b53b14b4b9b939dd74decc53213130303735352072756e00858b48861f11fffc7d2a08838d60dee64e644ad2f1bf48cb616a67e1fd89a762c938261f20789c03000000000134789c2b2acde30200041101603c789ccb48cdc9c96728cf2fca49e102001d920447d696e77d0fe170a34f1252f2c20223be7a10c786b19f82e9c8398531b27dedfd"
    "5041434b00000002000000069407789c75c9310ac3300c00c0ddafd09e45756c478652baf4219222d3404c825120cfef0b7aebf93003955c528a5a73b4a5922d55951f42ad244971a675cd2a4c14f8f2ef31e073733f778327bfe50508132262d0a3f7cdddfe7d68dbedd7b0f003e8b82270a903789c3331303030504864488c2ed6fd119f7144da512dfbc896ec08c32cc1278606066626260a550c7db1cbb3556eae981750d9c4287549de4752b4e11b002c8d145dab03789c013b00c4ff34303030302065004b825dc642cb6eb9a060e54bf8d69288fbee49043130303735352072756e00f5bdd214e01603ecd6c83be9f66d88579c588ec6ec781b5c20789c03000000000134789c2b2acde30200041101603c789ccb48cdc9c96728cf2fca49e102001d9204471a76a287c201bbf5787706308298a129ab074316"))

(define (keep-going) : bool
  true)

(define (load-pack [wide : bool]) : pack.GitPackStore
  (let
    [data : bytes.ByteBuf (suite.decode-hex (& (fixture-pack wide)))]
    [size : i64 (bytes.bytes-length (bytes.as-bytes (& data)))]
    (match (pack.new (suite.format-for wide) (pack.default-limits))
      [(Err _) (io.panic "pack reader")]
      [(Ok reader)
        (let
          [step
            (pack.feed-exact!
              (&mut reader)
              (bytes.as-bytes (& data))
              keep-going)]
          (suite.require
            (match (& step.progress)
              [(PackEnd) (= size step.consumed)]
              [_ false])
            "pack feed")
          (match (pack.finish
            reader
            (& (make-array git.GitObjectRecord 0))
            keep-going)
            [(Err _) (io.panic "pack verification")]
            [(Ok store)
              (suite.require
                (= (pack.object-count (& store)) 6)
                "fixture object count")
              store]))])))

;; The store is read-only while workers are live. Each lookup checks the ceiling
;; on the borrowed record before copying bytes into the current scope.
(defenum FixtureStore
  (Empty)
  (Active pack.GitPackStore pack.GitPackStore))

(define fixture-store : FixtureStore
  Empty)

(define (bounded-record
  [store : (& pack.GitPackStore)]
  [id : git.GitObjectId]
  [ceiling : i64]) : plan.SourceResult
  (match (pack.lookup-id store (& id))
    [(Missing) (Missing)]
    [(Found record)
      (let
        [length (string.string-length (& record.content))]
        (if (> length ceiling)
          (OverLimit)
          (Object
            (git.GitObjectRecord
              id
              (pack.entry-kind (pack.kind-code (& record.kind)))
              (string.copy (& record.content)))
            length)))]))

(define (lookup [hex : String] [ceiling : i64]) : plan.SourceResult
  (let
    [wide (= (string.string-length (& hex)) 64)]
    [id (suite.oid (suite.format-for wide) (& hex))]
    (match (& fixture-store)
      [(Empty) (Missing)]
      [(Active narrow wide-store)
        (if wide
          (bounded-record wide-store id ceiling)
          (bounded-record narrow id ceiling))])))

(define (open-fixtures) : unit
  (set! fixture-store (Active (load-pack false) (load-pack true))))