;; Metadata transparency across the collection mutators (clz#330).
;;
;; `meta` is a wrapper value in clz, not a field on the collection, so every
;; builtin that takes a collection has to strip it to find the subject and then
;; carry it onto the result. `assoc`/`dissoc` already did; `transient`, `conj`
;; and `disj` did not, and each failed differently:
;;
;;   (into (with-meta {} {:t 1}) [[:a 1]])   ; threw "transient called on
;;                                           ;  non-collection"
;;   (conj (with-meta #{} {:t 1}) 3 1)       ; => (1)   — a LIST, silently
;;   (disj (with-meta #{1 2} {:t 1}) 1)      ; => nil
;;
;; The conj/disj shapes are the dangerous ones: no throw, just a wrong value.

(ns collection-meta-test
  (:require [clojure.test :refer [deftest is]]
            [clojure.data]
            [clojure.edn]
            [clojure.string]))

(deftest transient-accepts-with-meta-collections
  ;; The filed symptom: `into`'s 2-arity folds conj! over a transient.
  (is (= {:a 1} (into (with-meta {} {:t 1}) [[:a 1]])))
  (is (= [1 2] (into (with-meta [] {:t 1}) [1 2])))
  (is (= #{1 2} (into (with-meta #{} {:t 1}) [1 2])))
  ;; and directly
  (is (= {:a 1} (persistent! (assoc! (transient (with-meta {} {:t 1})) :a 1)))))

(deftest persistent-bang-drops-meta-like-jvm
  ;; JVM's TransientHashMap carries no metadata, so `persistent!` hands back a
  ;; bare collection. `into` is what re-attaches `(meta to)` — pinning this
  ;; keeps the division of labour where clojure.core puts it.
  (is (nil? (meta (persistent! (transient (with-meta {} {:t 1}))))))
  (is (nil? (meta (persistent! (transient (with-meta [] {:t 1}))))))
  (is (nil? (meta (persistent! (transient (with-meta #{} {:t 1})))))))

(deftest into-preserves-meta
  (is (= {:t 1} (meta (into (with-meta {} {:t 1}) [[:a 1]]))))
  (is (= {:t 1} (meta (into (with-meta [] {:t 1}) [1 2]))))
  (is (= {:t 1} (meta (into (with-meta #{} {:t 1}) [1 2]))))
  ;; a plain `to` must not grow an empty metadata map
  (is (nil? (meta (into {} [[:a 1]]))))
  (is (nil? (meta (into [] [1 2]))))
  (is (nil? (meta (into #{} [1 2])))))

(deftest into-arities-agree-on-meta
  ;; The 3-arity form takes a different route (transduce over `conj`, never a
  ;; transient), so it is the in-binary oracle for the 2-arity form.
  (let [kvs [[:b 2] [:a 1]]
        to (with-meta {} {:t 1})]
    (is (= (meta (into to (map identity) kvs))
           (meta (into to kvs))
           {:t 1}))))

(deftest into-with-meta-sorted-map-stays-sorted
  ;; Metadata and sortedness are carried by different mechanisms (a wrapper vs.
  ;; the comparator restored at `persistent!`, clz#327) — assert both survive
  ;; the same call.
  (let [m (into (with-meta (sorted-map) {:t 1}) [[:b 2] [:a 1]])]
    (is (= {:t 1} (meta m)))
    (is (true? (sorted? m)))
    (is (= [[:a 1] [:b 2]] (seq m)))
    (is (= [[:b 2]] (subseq m >= :b)))))

(deftest conj-is-meta-transparent
  ;; Returned a list built by conj'ing onto nil before the fix.
  (is (= #{1 3} (conj (with-meta (sorted-set) {:t 1}) 3 1)))
  (is (= [1 3] (seq (conj (with-meta (sorted-set) {:t 1}) 3 1))))  ; sorted, not insertion
  (is (true? (sorted? (conj (with-meta (sorted-set) {:t 1}) 3 1))))
  (is (= {:t 1} (meta (conj (with-meta (sorted-set) {:t 1}) 3 1))))
  (is (= {:a 1} (conj (with-meta {} {:t 1}) [:a 1])))
  (is (= {:t 1} (meta (conj (with-meta {} {:t 1}) [:a 1]))))
  (is (= {:t 1} (meta (conj (with-meta {} {:t 1}) :a 1))))  ; legacy (conj m k v)
  (is (= [1] (conj (with-meta [] {:t 1}) 1)))
  (is (= {:t 1} (meta (conj (with-meta [] {:t 1}) 1))))
  ;; plain targets keep working and stay meta-free
  (is (= {:a 1} (conj {} [:a 1])))
  (is (= [1] (conj [] 1)))
  (is (= #{1} (conj #{} 1)))
  (is (= [1] (seq (conj nil 1))))
  (is (nil? (meta (conj {} [:a 1]))))
  ;; multi-element: the metadata is re-attached once, after the conj loop
  (is (= [1 2 3] (conj [] 1 2 3)))
  (is (nil? (meta (conj [] 1 2 3))))
  (is (= [1 2 3] (conj (with-meta [] {:t 1}) 1 2 3)))
  (is (= {:t 1} (meta (conj (with-meta [] {:t 1}) 1 2 3))))
  ;; an unsupported target still yields nil, not a metadata-wrapped nil
  (is (nil? (conj 5 1))))


;; clz#418: transients are counted, but none of the sequence family accepts one.
(deftest transient-sequence-family-refuses-all-kinds
  (doseq [seed [[] {} #{} [1] {:a 1} #{1}]]
    (let [t (transient seed) lazy (lazy-seq t)]
      (doseq [f [seq empty? not-empty]]
        (is (= "transient collections are not seqable"
               (try (f t) (catch Exception e e))))
        (is (thrown? Exception (f lazy))))
      (is (= (count seed) (count t)))
      (is (= seed (persistent! t))))))

(deftest disj-is-meta-transparent
  (is (= #{2} (disj (with-meta #{1 2} {:t 1}) 1)))
  (is (= {:t 1} (meta (disj (with-meta #{1 2} {:t 1}) 1))))
  (is (= #{2} (disj #{1 2} 1)))
  (is (nil? (meta (disj #{1 2} 1))))
  (is (nil? (disj 5 1))))

(deftest assoc-dissoc-meta-unchanged
  ;; These already preserved metadata; guard against a regression from the
  ;; shared `preserveCollectionMeta` helper growing new callers.
  (is (= {:t 1} (meta (assoc (with-meta {} {:t 1}) :a 1))))
  (is (= {:t 1} (meta (dissoc (with-meta {:a 1} {:t 1}) :a))))
  (is (nil? (meta (assoc {} :a 1)))))

;; ---------------------------------------------------------------------------
;; clz#336 — the mutable-side sibling. `mutable-map`/`mutable-vec`/`mutable-set`
;; switched on the raw seed, so a `with-meta`'d collection hit the else arm:
;;
;;   (mutable-map (with-meta {:a 1} {:t 1}))  ; threw "seed must be a map or nil"
;;   (mutable-vec (with-meta [1 2] {:t 1}))   ; threw "seed is not seqable"
;;
;; Mirrors transient-accepts-with-meta-collections / persistent-bang-drops-meta-
;; like-jvm above: the wrapper is transparent for finding the subject, and the
;; mutable itself carries no metadata.

;; clz#370: refuse wrappers at construction, before any read or mutation.
(deftest with-meta-rejects-transient-and-mutable-collections
  (doseq [v [(transient [1]) (transient {:a 1}) (transient #{1})
             (mutable-vec [1]) (mutable-map {:a 1}) (mutable-set #{1})]
          m [{:tag 1} nil]]
    (is (= "with-meta does not support transient or mutable collections"
           (try (with-meta v m) (catch Exception e e))))
    (is (= 1 (count v))))
  (doseq [v [(transient []) (transient {}) (transient #{})
             (mutable-vec) (mutable-map) (mutable-set)]]
    (is (thrown? Exception (with-meta v {:tag 1}))))
  ;; Rejection must not consume or mutate the subject.
  (let [v (transient [1 2])]
    (try (with-meta v {:tag 1}) (catch Exception e nil))
    (is (= [9 2 3] (persistent! (conj! (assoc! v 0 9) 3)))))
  (let [m (mutable-map {:a 1})]
    (try (with-meta m nil) (catch Exception e nil))
    (is (= {:b 2} (freeze (assoc! (dissoc! m :a) :b 2))))))

(deftest mutable-constructors-accept-with-meta-collections
  (is (= {:a 1} (freeze (mutable-map (with-meta {:a 1} {:t 1})))))
  (is (= [1 2] (freeze (mutable-vec (with-meta [1 2] {:t 1})))))
  (is (= #{1 2} (freeze (mutable-set (with-meta #{1 2} {:t 1})))))
  ;; the non-fast-path seeds go through forEachSeqElem
  (is (= [1 2] (freeze (mutable-vec (with-meta (list 1 2) {:t 1})))))
  (is (= #{1 2} (freeze (mutable-set (with-meta (list 1 2) {:t 1})))))
  (is (= [2 3] (freeze (mutable-vec (with-meta (map inc [1 2]) {:t 1})))))
  ;; `stripMeta` unwraps to a fixed point, so a doubly-wrapped seed works too
  (is (= [1] (freeze (mutable-vec (with-meta (with-meta [1] {:a 1}) {:b 2}))))))

(deftest mutable-seq-walk-strips-meta-at-every-depth
  ;; The strip lives inside forEachSeqElem's loop, not on the seed alone:
  ;; `current` is re-assigned from a forced lazy-seq, which can itself be
  ;; meta-wrapped. A seed-only strip leaves this red.
  (is (= [1 2] (freeze (mutable-vec (lazy-seq (with-meta (list 1 2) {:t 1}))))))
  (is (= #{1 2} (freeze (mutable-set (lazy-seq (with-meta (list 1 2) {:t 1})))))))

(deftest mutable-drops-meta-like-jvm
  ;; Same division of labour as persistent-bang-drops-meta-like-jvm: the
  ;; mutable carries no metadata, so `freeze` hands back a bare collection.
  (is (nil? (meta (freeze (mutable-map (with-meta {:a 1} {:t 1}))))))
  (is (nil? (meta (freeze (mutable-vec (with-meta [1 2] {:t 1}))))))
  (is (nil? (meta (freeze (mutable-set (with-meta #{1 2} {:t 1})))))))

(deftest mutable-with-meta-sorted-seed-stays-sorted
  ;; Metadata (a wrapper) and sortedness (the comparator `freeze` restores,
  ;; clz#329) are carried by different mechanisms — assert both survive one call.
  (let [rev (fn [a b] (compare b a))
        m (freeze (mutable-map (with-meta (sorted-map-by rev :a 1 :b 2 :c 3) {:t 1})))
        s (freeze (mutable-set (with-meta (sorted-set 3 1 2) {:t 1})))]
    (is (= [:c :b :a] (vec (keys m))))
    (is (true? (sorted? m)))
    (is (nil? (meta m)))
    (is (= [1 2 3] (vec (seq s))))
    (is (true? (sorted? s)))))

(deftest conj-bang-on-mutable-map-is-meta-transparent
  ;; The transient arm of conj! already stripped the pair; the mutable arm did
  ;; not, which is the same asymmetry clz#330 fixed for conj/disj.
  (is (= {:a 1} (freeze (conj! (mutable-map) (with-meta [:a 1] {:t 1})))))
  (is (= {:a 1} (persistent! (conj! (transient {}) (with-meta [:a 1] {:t 1})))))
  ;; plain pairs keep working on both sides
  (is (= {:a 1} (freeze (conj! (mutable-map) [:a 1]))))
  (is (= {:a 1} (persistent! (conj! (transient {}) [:a 1])))))

;; clz#368 — the rest of the class #330/#336 belong to.
;;
;; Same shape as above: a `switch` over a collection argument that never strips
;; the `.meta` wrapper. Four more sites were measured live on v51:
;;
;;   (cons 0 (with-meta '(1 2 3) {:t 1}))                 ; => nil, no throw
;;   (apply + (with-meta [1 2 3] {:t 1}))                 ; threw "got meta"
;;   (clojure.string/join "," (with-meta '(1 2) {:t 1}))  ; threw NotACollection
;;   (vec (lazy-seq (with-meta '(1 2) {:a 1})))           ; => [], no throw
;;
;; `cons` was the dangerous one: `nil` is a legal seq, so the loss was silent
;; all the way through `vec`/`into`. `type` is NOT in the list — see
;; `type-observes-the-meta-wrapper` at the bottom.

(deftest cons-is-meta-transparent
  ;; Returned nil — the `.meta` wrapper fell through to `else => .nil`.
  (is (= '(0 1 2 3) (cons 0 (with-meta '(1 2 3) {:t 1}))))
  (is (= '(0 1 2 3) (cons 0 (with-meta [1 2 3] {:t 1}))))
  (is (= '(0 2 3 4) (cons 0 (with-meta (map inc [1 2 3]) {:t 1}))))
  ;; stripMeta loops, so a doubly-wrapped tail resolves too
  (is (= '(0 1 2) (cons 0 (with-meta (with-meta '(1 2) {:a 1}) {:t 1}))))
  ;; the wrapper is dropped, not carried: JVM `cons` hands back a bare seq
  (is (nil? (meta (cons 0 (with-meta '(1 2 3) {:t 1})))))
  ;; plain tails keep working; a non-seqable tail throws, as JVM `cons` does
  ;; (clz#428 — it used to answer nil, which dropped set/map/string tails too)
  (is (= '(0 1 2 3) (cons 0 '(1 2 3))))
  (is (= '(0) (cons 0 nil)))
  (is (thrown? Exception (cons 1 5))))

(deftest apply-is-meta-transparent
  ;; Two independent dispatches spread the tail and both missed the strip: the
  ;; VM's `.call_apply` (a literal `apply` call) and `builtinApply` (`apply`
  ;; reached as a value). Assert through both or a fix only lands on one.
  (is (= 6 (apply + (with-meta [1 2 3] {:t 1}))))
  (is (= 6 (apply + (with-meta '(1 2 3) {:t 1}))))
  (is (= 6 (apply + (with-meta #{1 2 3} {:t 1}))))
  (is (= 9 (apply + (with-meta (map inc [1 2 3]) {:t 1}))))
  (is (= 10 (apply + 1 (with-meta [2 3 4] {:t 1}))))
  (let [f apply]                                    ; builtin path
    (is (= 6 (f + (with-meta [1 2 3] {:t 1}))))
    (is (= 6 (f + (with-meta '(1 2 3) {:t 1}))))
    (is (= 6 (f + (with-meta #{1 2 3} {:t 1}))))
    (is (= 10 (f + 1 (with-meta [2 3 4] {:t 1})))))
  (is (= 6 (apply + [1 2 3]))))

(deftest str-join-is-meta-transparent
  (is (= "1,2,3" (clojure.string/join "," (with-meta (list 1 2 3) {:t 1}))))
  (is (= "1,2,3" (clojure.string/join "," (with-meta [1 2 3] {:t 1}))))
  (is (= "2,3,4" (clojure.string/join "," (with-meta (map inc [1 2 3]) {:t 1}))))
  (is (= "123" (clojure.string/join (with-meta [1 2 3] {:t 1}))))
  (is (= "1,2,3" (clojure.string/join "," (list 1 2 3)))))

(deftest meta-is-stripped-at-every-seq-depth
  ;; The seed is not the only place a wrapper appears: these walkers re-seat
  ;; their cursor from a forced lazy tail, and a thunk may return a `with-meta`
  ;; value. Stripping once on the seed leaves all four of these broken, so they
  ;; are the assertions that tell a seed-only fix from a per-iteration one.
  (is (= [1 2] (vec (lazy-seq (with-meta (list 1 2) {:a 1})))))
  (is (= [0 1 2] (vec (cons 0 (lazy-seq (with-meta (list 1 2) {:a 1}))))))
  (is (= 3 (apply + (lazy-seq (with-meta [1 2] {:a 1})))))
  (is (= "1,2" (clojure.string/join "," (lazy-seq (with-meta (list 1 2) {:a 1})))))
  ;; A wrapper around a *lazy* value at depth is the shape that survives a
  ;; strip in `collectItems` alone: the `.lazy_seq` tag reappears after the
  ;; unwrap, and only `collectSeqItems`' own per-iteration strip can force it.
  ;; Demoting that one strip to seed-only turns these two into [] and nil.
  (is (= [1 2] (vec (lazy-seq (with-meta (lazy-seq (list 1 2)) {:a 1})))))
  (is (= '(1 2) (sort-by identity (lazy-seq (with-meta (lazy-seq (list 2 1)) {:a 1})))))
  ;; and the shared collectors reached through other builtins
  (is (= [1 2] (vec (with-meta (list 1 2) {:t 1}))))
  (is (= '(1 2 3) (sort-by identity (with-meta [3 1 2] {:t 1}))))
  (is (= 3 (count (linked-blocking-q (with-meta [1 2 3] {:t 1}))))))

(deftest meta-transparency-sweep
  ;; The gate. #330 → #336 → #368 were each found by tripping over one
  ;; instance; this is the same comparison run as a table — every op below
  ;; must answer identically for a bare collection and a `with-meta`'d one.
  ;; Adding a row is cheaper than a fourth ticket.
  (let [v [1 2 3], l (list 1 2 3), s #{1 2 3}, m {:a 1 :b 2}
        mv (with-meta v {:t 1}), ml (with-meta l {:t 1})
        ms (with-meta s {:t 1}), mm (with-meta m {:t 1})]
    (is (= (first v) (first mv)))
    (is (= (rest v) (rest mv)))
    (is (= (count v) (count mv)))
    (is (= (nth v 1) (nth mv 1)))
    (is (= (last v) (last mv)))
    (is (= (peek v) (peek mv)))
    (is (= (pop v) (pop mv)))
    (is (= (seq v) (seq mv)))
    (is (= (vec l) (vec ml)))
    (is (= (set v) (set mv)))
    (is (= (into [] l) (into [] ml)))
    (is (= (conj v 9) (conj mv 9)))
    (is (= (cons 0 l) (cons 0 ml)))
    (is (= (concat v l) (concat mv ml)))
    (is (= (map inc v) (map inc mv)))
    (is (= (mapcat list v) (mapcat list mv)))
    (is (= (filter odd? v) (filter odd? mv)))
    (is (= (keep identity v) (keep identity mv)))
    (is (= (remove odd? v) (remove odd? mv)))
    (is (= (reduce + v) (reduce + mv)))
    (is (= (apply + v) (apply + mv)))
    (is (= (apply + s) (apply + ms)))
    (is (= (sort v) (sort mv)))
    (is (= (sort-by identity v) (sort-by identity mv)))
    (is (= (reverse v) (reverse mv)))
    (is (= (distinct v) (distinct mv)))
    (is (= (interpose 0 v) (interpose 0 mv)))
    (is (= (partition 2 v) (partition 2 mv)))
    (is (= (take 2 v) (take 2 mv)))
    (is (= (drop 1 v) (drop 1 mv)))
    (is (= (subvec v 1) (subvec mv 1)))
    (is (= (group-by odd? v) (group-by odd? mv)))
    (is (= (frequencies v) (frequencies mv)))
    (is (= (zipmap v v) (zipmap mv mv)))
    (is (= (some odd? v) (some odd? mv)))
    (is (= (every? pos? v) (every? pos? mv)))
    (is (= (empty? v) (empty? mv)))
    (is (= (not-empty v) (not-empty mv)))
    (is (= (empty v) (empty mv)))
    (is (= (str v) (str mv)))
    (is (= (pr-str v) (pr-str mv)))
    (is (= (clojure.string/join "," l) (clojure.string/join "," ml)))
    (is (= (count (linked-blocking-q v)) (count (linked-blocking-q mv))))
    (is (= (persistent! (conj! (transient v) 9)) (persistent! (conj! (transient mv) 9))))
    (is (= (keys m) (keys mm)))
    (is (= (vals m) (vals mm)))
    (is (= (get m :a) (get mm :a)))
    (is (= (contains? m :a) (contains? mm :a)))
    (is (= (assoc m :c 3) (assoc mm :c 3)))
    (is (= (dissoc m :a) (dissoc mm :a)))
    (is (= (merge m {:c 3}) (merge mm {:c 3})))
    (is (= (into {} m) (into {} mm)))
    (is (= (disj s 1) (disj ms 1)))
    (is (= (vector? v) (vector? mv)))
    (is (= (seq? l) (seq? ml)))
    (is (= (coll? v) (coll? mv)))
    (is (= (= v [1 2 3]) (= mv [1 2 3])))))

(deftest type-strips-the-meta-wrapper
  ;; clz#400 reverses the clz#368-era decision this test used to pin (`type`
  ;; deliberately reporting :meta). That decision's rationale was that `type`
  ;; is "the one place the wrapper stays observable, which is what makes
  ;; meta/with-meta inspectable at all" — which is false: `meta` switches on
  ;; the raw subject in core_value_builtins.zig and never routes through
  ;; `type`, so stripping here costs `meta`/`with-meta` nothing. Against that,
  ;; `type` is the standard defmulti/case dispatch value, so an observable
  ;; wrapper is a silent wrong branch for any value that has been through
  ;; `with-meta`, `vary-meta`, `into` or reader metadata. JVM Clojure reports
  ;; the underlying class. Pinned again, the other way.
  (is (= :vector (type (with-meta [1] {:t 1}))))
  (is (= :vector (type [1])))
  (is (= :map (type (with-meta {:a 1} {:t 1}))))
  (is (= :list (type (with-meta (list 1) {:t 1}))))
  (is (= :set (type (with-meta #{1} {:t 1}))))
  (is (= :sorted-map (type (with-meta (sorted-map :a 1) {:t 1}))))
  (is (= :sorted-set (type (with-meta (sorted-set 1 2) {:t 1}))))
  (is (= :symbol (type (with-meta (quote s) {:t 1}))))
  ;; `class` and `instance?` route through the same builtin via clz-type-of
  (is (= (quote clojure.lang.PersistentVector) (class (with-meta [1] {:t 1}))))
  (is (true? (instance? (type [1]) (with-meta [1] {:t 1}))))
  ;; metadata itself is still inspectable — `meta` does not go through `type`
  (is (= {:t 1} (meta (with-meta [1] {:t 1}))))
  ;; the predicates were never affected
  (is (true? (vector? (with-meta [1] {:t 1}))))
  (is (true? (coll? (with-meta [1] {:t 1})))))

(deftest with-meta-rejects-non-iobj-scalars
  ;; Strings and keywords are not IObj on the JVM either, so there is no
  ;; "with-meta'd string" whose `type` could diverge — constructing one throws.
  (is (thrown? Exception (with-meta "s" {:t 1})))
  (is (thrown? Exception (with-meta :kw {:t 1})))
  (is (= :string (type "s")))
  (is (= :keyword (type :kw))))

;; clz#401 — native persistent vector pop, trie/tail boundaries and snapshots.
(deftest vector-pop-boundaries-and-snapshots
  (doseq [n [1 2 31 32 33 64 65 1024 1056 1057 32800 32801]]
    (let [v (vec (range n)) p (pop v)]
      (is (= (dec n) (count p)))
      (is (= (vec (range (dec n))) p))
      (is (= v (conj p (dec n))))
      (is (= (dec n) (peek v)))
      (is (= n (count v)))))
  (is (= [] (loop [s (vec (range 1057))]
              (if (empty? s) s (recur (pop s)))))))

(deftest vector-pop-preserves-meta-and-list-contract
  (is (= [1] (pop (with-meta [1 2] {:t 1}))))
  (is (= {:t 1} (meta (pop (with-meta [1 2] {:t 1})))))
  (is (= {:t 1} (meta (pop (with-meta [1] {:t 1})))))
  (is (nil? (meta (pop [1 2]))))
  (is (= '(2 3) (pop '(1 2 3))))
  (is (= "Can't pop empty vector" (try (pop []) (catch Exception e e))))
  (is (= "Can't pop empty list" (try (pop '()) (catch Exception e e))))
  (is (= "Can't pop empty list" (try (pop nil) (catch Exception e e)))))

;; ---------------------------------------------------------------------------
;; Reader metadata on evaluated vector/map/set literals (clz#529).
;;
;;   (meta ^{:a 1} [1])   ; was nil, JVM {:a 1}
;;
;; The compiler emitted only the collection, so a tagged literal silently lost
;; its metadata. Every literal below sits inside `is`, i.e. it reaches the
;; compiler as a *macro argument* through the CljVal pipeline; the AST pipeline
;; (top level, whole-unit compile) is pinned by
;; `test/fixtures/reader_meta_literals.clj`. Expected values are JVM Clojure
;; 1.12.6's for the same expressions.

(deftest literal-kinds-carry-reader-metadata
  (is (= {:a 1} (meta ^{:a 1} [1])))
  (is (= {:a 1} (meta ^{:a 1} {:x 1})))
  (is (= {:a 1} (meta ^{:a 1} #{1})))
  (is (= {:a 1} (meta ^{:a 1} #:foo{:b 1}))))

(def tagged-vector ^{:a 1} [1])
(def tagged-map ^:private {:k 1})
(def ^{:doc "var metadata is not value metadata"} tagged-set ^:z #{1})

(deftest def-keeps-the-literals-metadata
  (is (= {:a 1} (meta tagged-vector)))
  (is (= {:private true} (meta tagged-map)))
  (is (= {:z true} (meta tagged-set)))
  ;; the value itself is unchanged, and still callable
  (is (= [1] tagged-vector))
  (is (= 1 (tagged-map :k))))

(deftest metadata-values-are-evaluated
  (is (= {:k 2} (meta ^{:k (inc 1)} [])))
  (is (= {:k [2]} (meta ^{:k [(inc 1)]} [1])))
  (let [x 5]
    (is (= {:v 5} (meta ^{:v x} [x])))
    (is (= {:v 5} (meta ^{:v x} {:k x})))
    (is (= {:v 5} (meta ^{:v x} #{x})))))

(deftest shorthand-forms
  (is (= {:kw true} (meta ^:kw [1])))
  (is (= {:tag "str"} (meta ^"str" [1])))
  (is (= {:a true :b true} (meta ^:a ^:b [1])))
  ;; the metadata form's own metadata is irrelevant
  (is (= {:b 1} (meta ^^:a {:b 1} [1])))
  (is (= {:b 1} (when true (meta ^^:a {:b 1} [1]))))
  ;; stacked: the outer annotation wins
  (is (= {:a 1 :b 3} (meta ^{:a 1} ^{:a 2 :b 3} [1]))))

(def HintTarget 1)

(deftest type-hint-is-never-evaluated
  ;; JVM evaluates a `:tag` hint to its Class. clz binds few class names, and
  ;; these literals compiled and ran while metadata was dropped — so a symbol
  ;; hint is syntax: it stays the symbol as written, whether or not something
  ;; by that name exists, and from every entry point (file, -e, eval).
  ;; Deliberate divergence from the JVM.
  (is (= {:tag 'NoSuchClass} (meta ^NoSuchClass [1])))
  (is (= {:tag 'NoSuchClass} (meta ^{:tag NoSuchClass} {})))
  (is (= {:tag 'NoSuchClass :a true} (meta ^:a ^NoSuchClass #{})))
  (is (= {:tag 'NoSuchClass} (meta (eval (read-string "^NoSuchClass [1]")))))
  (is (= {:tag 'String} (meta ^String [1])))
  (is (= {:tag 'String} (meta ^{:tag String} [1])))
  (is (= {:tag 'String} (when true (meta ^String [1]))))
  (is (= {:tag 'HintTarget} (meta ^HintTarget [1])))
  (is (= {:tag 'HintTarget} (meta (eval (read-string "^HintTarget [1]")))))
  (let [T 42]
    (is (= {:tag 'T :o 42} (meta ^{:o T} ^T [1]))))
  ;; anything but a bare symbol under :tag is an ordinary expression
  (is (= {:tag "ab"} (meta ^{:tag (str "a" "b")} [1]))))

(deftest param-tags-shorthand
  ;; `^[A B] x` is `{:param-tags [A B]}`; like `:tag`, the vector is not evaluated
  (is (= {:param-tags '[String]} (meta ^[String] [1])))
  (is (= {:param-tags '[String _]} (when true (meta ^[String _] {}))))
  (is (= {:param-tags '[String] :a true} (meta ^:a ^[String] #{})))
  (is (= {:param-tags '[NoSuchClass]} (meta ^{:param-tags [NoSuchClass]} [1])))
  (is (= {:param-tags [2]} (meta ^{:param-tags (vector (inc 1))} [1]))))

(defmacro returns-nil-meta [] (with-meta [1] nil))
(defmacro returns-empty-meta [] (with-meta {:a 1} {}))

(deftest macro-result-without-metadata-has-none
  (is (nil? (meta (returns-nil-meta))))
  (is (= [1] (returns-nil-meta)))
  (is (nil? (meta (returns-empty-meta)))))

(deftest metadata-inside-destructuring-patterns-is-ignored
  ;; top level of a deftest body is already macro-expanded: CljVal pipeline
  (is (= [1 2] (let [[^:x [a] b] [[1] 2]] [a b])))
  (is (= 1 (let [{:keys ^:x [a]} {:a 1}] a)))
  (is (= [1 2 3] (let [{:strs ^:x [a] :syms ^:y [b] :k/keys ^:z [c]} {"a" 1 'b 2 :k/c 3}] [a b c])))
  (is (= 1 (let [{:keys [a] :or ^:x {a 1}} {}] a)))
  (is (= [1 2 {:v [1 2]}] (let [{^:x [a b] :v :as ^:y m} {:v [1 2]}] [a b m])))
  (is (= [1 2 3] (let [[^long a & ^:x [b c]] [1 2 3]] [a b c])))
  (is (= 2 ((fn [[a ^:x [b]]] b) [1 [2]])))
  (is (= [1 2] ((fn ^:x [a & ^:y [b]] [a b]) 1 2)))
  (is (= [1 2] (loop ^:x [[^:y [a] b] [[1] 2]] [a b])))
  (is (= [1] (for [{:keys ^:x [a]} [{:a 1}]] a)))
  (is (= 1 (if-let [{:keys ^:x [a]} {:a 1}] a)))
  (is (= 5 (letfn [(g ^:x [^:y [a]] a)] (g [5]))))
  (is (= [[1 2]] (let [acc (atom [])] (doseq [[^:x [a] b] [[[1] 2]]] (swap! acc conj [a b])) @acc)))
  ;; expressions inside a pattern keep theirs
  (is (= {:d true} (let [{:keys [a] :or {a ^:d [7]}} {}] (meta a))))
  (is (= {:y true} (let [^:x [a] [^:y [1]]] (meta a)))))

(deftest nested-and-empty-literals
  (is (= {:a true} (meta (first [^:a [1]]))))
  (is (nil? (meta [^:a [1]])))
  (is (= {:a true} (meta (:k {:k ^:a {}}))))
  (is (= {:inner true} (meta (:a (meta ^{:a ^:inner [1]} [1])))))
  (is (= {:a true} (meta ^:a [])))
  (is (= {:a true} (meta ^:a {})))
  (is (= {:a true} (meta ^:a #{}))))

(deftest inside-fn-bodies-and-closures
  (is (= {:y 7} ((fn [y] (meta ^{:y y} [y 1])) 7)))
  (is (= {:y 7} (((fn [y] (fn [] (meta ^{:y y} [y 1]))) 7))))
  (is (= [{:x true} {:x true}]
         (let [v ^:x [1 2]] [(meta v) (meta (assoc v 0 9))])))
  ;; a local named like the builtin must not be what attaches the metadata
  (is (= {:a true} (let [with-meta (fn [& _] :shadowed)] (meta ^:a [])))))

(deftest tagged-literal-is-still-the-same-value
  (is (= [1] ^{:a 1} [1]))
  (is (= [[2] {:k 2} #{2}] [^:a [(inc 1)] ^:a {:k (inc 1)} ^:a #{(inc 1)}]))
  (is (= [1 8 3] [(^:a {:k 1} :k) (^:a [7 8] 1) (^:a #{3} 3)]))
  (is (vector? ^:a [1]))
  (is (map? ^:a {}))
  (is (set? ^:a #{}))
  (is (= {:a 1} (meta (conj ^{:a 1} [1] 2)))))

(defmacro returns-tagged [] (with-meta [1 2] {:mm 1}))
(defmacro arg-meta [x] (list 'quote (meta x)))

(deftest macros-see-and-emit-literal-metadata
  (is (= {:mm 1} (meta (returns-tagged))))
  (is (= {:foo true} (arg-meta ^:foo [1])))
  (is (= {:a 1} (-> ^{:a 1} [1] meta))))

(deftest eval-of-a-read-form-carries-metadata
  ;; CljVal pipeline with no macro in between.
  (is (= {:a 1} (meta (eval (read-string "^{:a 1} [1]")))))
  (is (= {:k 2} (meta (eval (read-string "^{:k (inc 1)} {:x 1}")))))
  (is (= {:a true} (meta (eval (read-string "^:a #{1}"))))))

(deftest quoted-literals-keep-unevaluated-metadata
  (is (= {:a 1} (meta (quote ^{:a 1} [1]))))
  (is (= '{:a (inc 1)} (meta (quote ^{:a (inc 1)} [1]))))
  (is (= {:a true} (meta (first '[^:a [1]])))))

;; A deftest body is macro-expanded, so every literal here goes through the
;; CljVal pipeline's quote walk.
(defmacro quote-arg [x] `(quote ~x))

(deftest quoted-tagged-map-and-set-are-real-collections
  (is (= {:d 1} '^:a {:d 1}))
  (is (= #{1} '^:a #{1}))
  (is (= 1 (:d '^:a {:d 1})))
  (is (map? '^:a {:d 1}))
  (is (set? '^:a #{1}))
  (is (contains? '^:a #{1} 1))
  (is (= {:a true} (meta '^:a {:d 1})))
  (is (= 1 (let [v (quote-arg ^:a #{1 2})] (v 1))))
  (is (= [:d] (keys (quote-arg ^:a {:d 1}))))
  (is (map? (first (quote-arg [^:a {:d 1}]))))
  (is (map? (:c (meta (quote-arg ^{:c {:d 1}} [1])))))
  (is (set? (:c (meta '^{:c #{1}} [1]))))
  (is (= :two ((fn [x] (case x ^:b {:k 1} :two :other)) {:k 1}))))

(deftest syntax-quote-keeps-literal-metadata
  (is (= {:t true} (meta `^:t [1])))
  (is (= {:k 5} (let [x 5] (meta `^{:k ~x} [1]))))
  (is (set? (:k (meta `^{:k #{1}} {:a 1}))))
  (is (nil? (meta `^{} [1])))
  ;; a hint is carried verbatim, never namespace-qualified
  (is (= 'String (:tag (meta `^String [1]))))
  (is (= '[String] (:param-tags (meta `^[String] [1])))))

(defmacro lazy-under-meta []
  (with-meta [(map identity '(+ 1 2))] {:k (map identity '(+ 1 2))}))

(defmacro lazy-under-map [] {:a (map identity '(+ 1 2))})

(deftest macro-result-is-realized-under-metadata
  ;; both lazy seqs are code the macro returned: `(+ 1 2)`
  (is (= [3] (lazy-under-meta)))
  (is (= {:k 3} (meta (lazy-under-meta))))
  (is (= {:a 3} (lazy-under-map))))

(deftest binding-positions-and-call-forms-are-unaffected
  (is (= 3 ((fn ^long [x] x) 3)))
  (is (= ["x" 1 2] (let [^String s "x" ^:foo [a b] [1 2]] [s a b])))
  ;; a tagged *binding vector* is syntax, not a value
  (is (= 1 (let ^:x [a 1] a)))
  (is (= 3 (loop ^:x [a 3] a)))
  ;; metadata on a call form is not carried to the call's result
  (is (nil? (meta ^:k (list 1))))
  (is (nil? (meta ^{:a 1} '[1]))))

;; clz#529 made `^{…} [..]` a real `.meta` value at run time, so a tagged
;; literal now reaches every builtin that takes a collection — a config map
;; with a docstring, a `^:replace` vector. The builtins below switched on the
;; raw tag and threw, or answered as if handed a non-collection. Same class as
;; `meta-transparency-sweep`; these are the ones that sweep's ops do not reach.
(deftest builtins-take-tagged-literals
  (is (= (transit/generate {:port 80 :hosts ["a"]})
         (transit/generate ^{:doc "cfg"} {:port 80 :hosts ^:replace ["a"]})))
  (is (= (transit/generate [[1] {:a #{2}} (list 3)])
         (transit/generate ^:a [^:b [1] ^:c {:a ^:d #{2}} (list 3)])))
  (is (= (transit/generate #{1}) (transit/generate ^:t #{1})))
  (is (true? (ifn? ^{:doc "h"} {:a inc})))
  (is (true? (ifn? ^:t [1])))
  (is (true? (ifn? ^:t #{1})))
  (is (true? (indexed? ^:t [1])))
  (is (= [1 2 3] (seq (byte-array ^:t [1 2 3]))))
  (is (= "a-b" (clojure.string/escape "a,b" ^:t {\, "-"})))
  (is (= {:a 1 :b 2} (struct ^:t [:a :b] 1 2)))
  ;; the metadata map may itself carry metadata
  (is (= {:b 1} (meta (with-meta [1] ^:a {:b 1}))))
  (is (= :e (read-string ^:t {:eof :e} "")))
  (is (= :e (clojure.edn/read-string ^:t {:eof :e} "")))
  (is (= 2 (clojure.edn/read-string ^:t {:readers ^:u {'x inc}} "#x 1")))
  (is (= 2 (binding [*data-readers* ^:t {'x inc}] (read-string "#x 1"))))
  (is (= (clojure.data/diff [1 2] [1 3]) (clojure.data/diff ^:t [1 2] ^:u [1 3])))
  (is (= "m" (ex-message ^:t {:message "m"})))
  (is (nil? (ns-resolve *ns* ^:t {'inc 1} 'inc)))
  (is (= "x\n" (:out (clojure.java.shell/sh "/bin/sh" "-c" "echo $CLZ_META_PROBE" :env ^:t {"CLZ_META_PROBE" "x"}))))
  ;; syntax-quote's splice is `concat` underneath
  (is (= '(a 1 2) `(~'a ~@^:t [1 2])))
  (is (nil? (require '^:t [clojure.string :as tagged-spec-alias]))))
