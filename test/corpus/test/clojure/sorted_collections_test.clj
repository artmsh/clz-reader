(ns sorted-collections-test
  (:require [clojure.test :refer [deftest is]]))

(deftest sorted-map-by-has-distinct-type
  (is (= :sorted-map (type (sorted-map-by compare :b 2 :a 1))))
  (is (= :map (type (hash-map :a 1)))))

(deftest sorted-map-by-assoc-preserves-order
  (let [m (sorted-map-by compare :z 1 :a 2)
        m2 (assoc m :m 3)]
    (is (= [[:a 2] [:m 3] [:z 1]] (seq m2)))))

(deftest sorted-map-by-assoc-existing-key-preserves-order
  (let [m (sorted-map-by compare :z 1 :a 2 :m 3)
        m2 (assoc m :a 99)]
    (is (= [[:a 99] [:m 3] [:z 1]] (seq m2)))))

(deftest sorted-map-by-dissoc-preserves-order
  (let [m (sorted-map-by compare :z 1 :a 2 :m 3)
        m2 (dissoc m :m)]
    (is (= [[:a 2] [:z 1]] (seq m2)))))

(deftest sorted-map-by-conj-pair-preserves-order
  (let [m (sorted-map-by compare :z 1 :a 2)
        m2 (conj m [:m 3])]
    (is (= [[:a 2] [:m 3] [:z 1]] (seq m2)))))

(deftest sorted-map-by-conj-legacy-kv-preserves-order
  (let [m (sorted-map-by compare :z 1 :a 2)
        m2 (conj m :m 3)]
    (is (= [[:a 2] [:m 3] [:z 1]] (seq m2)))))

(deftest sorted-map-by-conj-map-merge-preserves-order
  (let [m (sorted-map-by compare :z 1 :a 2)
        m2 (conj m {:m 3})]
    (is (= [[:a 2] [:m 3] [:z 1]] (seq m2)))))

(deftest sorted-set-by-conj-disj-preserve-order
  (let [s (sorted-set-by compare 3 1 2)
        s2 (disj (conj s 0) 2)]
    (is (= [0 1 3] (seq s2)))))

(deftest sorted-set-by-basic
  (is (= [1 2 3] (seq (sorted-set-by compare 3 1 2))))
  (is (= :sorted-set (type (sorted-set-by compare 1))))
  (is (= :set (type (hash-set 1)))))

(deftest sorted-set-by-dedups
  (is (= [1 2 3] (seq (sorted-set-by compare 3 1 2 1 3)))))

(deftest issue-152-repro
  (is (= [[:a 2] [:z 1]] (seq (sorted-map :z 1 :a 2))))
  (is (= :sorted-map (type (sorted-map :a 1))))
  (is (= [1 2 3] (seq (sorted-set 3 1 2))))
  (is (= :sorted-set (type (sorted-set 1)))))

(deftest sorted-map-equals-plain-hash-map
  (is (= (sorted-map :a 1 :b 2) {:b 2 :a 1}))
  (is (= (sorted-set 1 2 3) #{3 2 1})))

(deftest sorted-collections-empty-construction
  (is (= nil (seq (sorted-map))))
  (is (= nil (seq (sorted-set))))
  (is (= :sorted-map (type (sorted-map))))
  (is (= :sorted-map (type (assoc (sorted-map) :a 1)))))

(deftest sorted-collections-empty-by-removal
  ;; dissoc-to-empty must leave a still-sorted (not plain) empty map/set behind —
  ;; removeOrdered sets comparator + a zero-length order on the emptied result.
  (let [m (dissoc (sorted-map :a 1) :a)
        s (disj (sorted-set 1) 1)]
    (is (= nil (seq m)))
    (is (= :sorted-map (type m)))
    (is (= :sorted-map (type (assoc m :b 2))))
    (is (= nil (seq s)))
    (is (= :sorted-set (type s)))))

(deftest sorted-map-duplicate-keys-dedup-in-order
  ;; Regression test for the pre-existing builtinSortedMapBy bug (Task 4 review
  ;; finding): order must reflect distinct keys only, matching count.
  (let [m (sorted-map-by compare :a 1 :a 2 :b 3)]
    (is (= 2 (count m)))
    (is (= [[:a 2] [:b 3]] (seq m)))))

(deftest subseq-single-bound
  (let [m (sorted-map :a 1 :b 2 :c 3 :d 4)]
    (is (= [[:c 3] [:d 4]] (subseq m >= :c)))
    (is (= [[:a 1] [:b 2]] (subseq m < :c)))))

(deftest subseq-range
  (let [m (sorted-map :a 1 :b 2 :c 3 :d 4)]
    (is (= [[:b 2] [:c 3]] (subseq m >= :b < :d)))))

(deftest subseq-on-set
  (let [s (sorted-set 1 2 3 4 5)]
    (is (= [3 4 5] (subseq s >= 3)))))

(deftest rsubseq-reverses
  (let [m (sorted-map :a 1 :b 2 :c 3)]
    (is (= [[:c 3] [:b 2]] (rsubseq m >= :b)))))

(deftest subseq-corevector-fs-pattern
  ;; rm = key-range delete via subseq, mv = prefix rewrite — the corevector-fs
  ;; wave-0 usage this ticket unblocks (issue #152 comment).
  (let [snapshot (sorted-map "a/1" 1 "a/2" 2 "b/1" 3 "c/1" 4)
        to-delete (map key (subseq snapshot >= "a/" < "b/"))
        after-rm (reduce dissoc snapshot to-delete)]
    (is (= [["b/1" 3] ["c/1" 4]] (seq after-rm)))
    (is (= :sorted-map (type after-rm)))))

(deftest sorted-map-duplicate-keys-end-to-end
  ;; Task 5 review finding: sorted-map-by's dedup fix (Task 5) needs end-to-end
  ;; coverage through the now-wired `sorted-map`, not just direct sorted-map-by.
  (let [m (sorted-map :a 1 :a 2 :b 3)]
    (is (= 2 (count m)))
    (is (= [[:a 2] [:b 3]] (seq m)))))

(deftest subseq-le-predicate
  ;; Regression coverage: <= predicate (as distinct from <)
  (let [m (sorted-map :a 1 :b 2 :c 3 :d 4)]
    (is (= [[:a 1] [:b 2] [:c 3]] (subseq m <= :c)))
    (is (= [[:d 4]] (subseq m > :c)))))

(deftest rsubseq-range-5arity
  ;; Regression coverage: rsubseq 5-arity (two-boundary reversed range)
  (let [m (sorted-map :a 1 :b 2 :c 3 :d 4 :e 5)]
    (is (= [[:d 4] [:c 3] [:b 2]] (rsubseq m >= :b <= :d)))))

(deftest subseq-empty-result-is-nil
  ;; Regression coverage: empty subseq result must be nil, not (), so
  ;; (when (subseq ...) ...)-style idioms work.
  (is (nil? (subseq (sorted-map :a 1) > :z)))
  (is (nil? (subseq (sorted-map :a 1) >= :b < :d))))

(deftest sorted-predicate-basic
  (is (false? (sorted? {:a 1})))
  (is (false? (sorted? #{1 2})))
  (is (true? (sorted? (sorted-map :a 1))))
  (is (true? (sorted? (sorted-set 1 2))))
  (is (true? (sorted? (sorted-map-by compare :a 1))))
  (is (true? (sorted? (sorted-set-by compare 1 2)))))

(deftest sorted-predicate-meta-transparent
  (is (false? (sorted? (with-meta {:a 1} {:tag :x}))))
  (is (true? (sorted? (with-meta (sorted-map :a 1) {:tag :x}))))
  (is (true? (sorted? (with-meta (sorted-set 1 2) {:tag :x})))))

(deftest subseq-on-with-meta-sorted-map
  ;; Regression test for the review finding: `subseq`'s old `type`-based guard
  ;; reported :meta (not :sorted-map) once metadata was attached, and
  ;; preserveCollectionMeta propagates that metadata through every subsequent
  ;; assoc — permanently un-subseq-able. Guard now uses `sorted?`, which strips
  ;; metadata before checking the comparator field.
  (let [m (with-meta (sorted-map :a 1 :b 2 :c 3) {:tag :snapshot})
        m2 (assoc m :d 4)]
    (is (= {:tag :snapshot} (meta m2)))
    (is (true? (sorted? m2)))
    (is (= [[:c 3] [:d 4]] (subseq m2 >= :c)))
    (is (= [[:d 4] [:c 3]] (rsubseq m2 >= :c)))))

;; ---------------------------------------------------------------------------
;; clz#327 — the transient roundtrip used to drop a sorted collection's
;; comparator, so 2-arity `into` (which folds `conj!` over a transient) silently
;; returned a plain unordered map/set. Sorted MAPS hid it: the keys often came
;; out in order anyway, and only `sorted?`/`subseq`/`rsubseq` revealed the loss,
;; typically far from the `into` that caused it. So assert `sorted?` and
;; `subseq` here, not just `seq` order.
;; ---------------------------------------------------------------------------

(deftest transient-roundtrip-keeps-comparator
  (is (true? (sorted? (persistent! (transient (sorted-map))))))
  (is (true? (sorted? (persistent! (transient (sorted-set))))))
  (is (true? (sorted? (persistent! (transient (sorted-map :b 2 :a 1))))))
  (is (= [1 2 3] (seq (persistent! (reduce conj! (transient (sorted-set)) [3 1 2])))))
  ;; a plain collection must stay plain
  (is (false? (sorted? (persistent! (transient {:a 1})))))
  (is (false? (sorted? (persistent! (transient #{1 2}))))))

(deftest into-sorted-set-keeps-order
  (is (= [1 2 3] (seq (into (sorted-set) [3 1 2]))))
  (is (true? (sorted? (into (sorted-set) [3 1 2]))))
  ;; lazy `from` — `reduce conj!` is the driver
  (is (= [1 2 3 4 5] (seq (into (sorted-set) (map inc (range 4 -1 -1)))))))

(deftest into-sorted-map-keeps-order
  (let [m (into (sorted-map) [[:b 2] [:a 1] [:c 3]])]
    (is (true? (sorted? m)))
    (is (= [[:a 1] [:b 2] [:c 3]] (seq m)))
    (is (= [[:b 2] [:c 3]] (subseq m >= :b)))
    (is (= [[:c 3] [:b 2]] (rsubseq m >= :b)))))

(deftest into-sorted-carries-custom-comparator
  ;; `sorted-map`/`sorted-set` are `sorted-*-by compare`, so testing only those
  ;; would still pass if the rebuild hardcoded `compare` instead of carrying the
  ;; collection's own comparator.
  (let [rev (fn [a b] (compare b a))]
    (is (= [3 2 1] (seq (into (sorted-set-by rev) [1 3 2]))))
    (is (= [[:c 3] [:b 2] [:a 1]]
           (seq (into (sorted-map-by rev) [[:a 1] [:c 3] [:b 2]]))))))

(deftest into-sorted-map-duplicate-keys
  ;; `comparator != null` implies `order.len == count`; a duplicate key must not
  ;; leave a stale entry behind (a later `dissoc` asserts that invariant).
  (let [m (into (sorted-map) [[:b 2] [:a 1] [:b 9]])]
    (is (= 2 (count m)))
    (is (= [[:a 1] [:b 9]] (seq m)))
    (is (= [[:a 1]] (seq (dissoc m :b))))))

(deftest transient-removal-then-persistent-keeps-order
  (is (= [1 3] (seq (persistent! (disj! (reduce conj! (transient (sorted-set)) [3 1 2]) 2)))))
  (is (= [[:a 1] [:c 3]]
         (seq (persistent! (dissoc! (reduce conj! (transient (sorted-map)) [[:b 2] [:a 1] [:c 3]])
                                    :b))))))

(deftest into-sorted-matches-transducer-arity
  ;; The 3-arity form never transients, so it was always correct — it is the
  ;; in-binary oracle for the 2-arity form.
  (let [kvs [[:b 2] [:a 1] [:c 3]]]
    (is (= (seq (into (sorted-map) (map identity) kvs))
           (seq (into (sorted-map) kvs))))
    (is (= (sorted? (into (sorted-map) (map identity) kvs))
           (sorted? (into (sorted-map) kvs))))))

;; ---------------------------------------------------------------------------
;; clz#329 — same shape as clz#327 on the *mutable* side: `mutable-map` /
;; `mutable-set` dropped the seed's comparator, so `freeze` handed back a plain
;; unordered collection. Unlike a transient, `freeze` is non-consuming, so the
;; comparator has to survive repeated freezes and any mutation between them —
;; the sorted `order` is re-derived on each snapshot, never cached.
;; ---------------------------------------------------------------------------

(deftest freeze-keeps-comparator
  (is (true? (sorted? (freeze (mutable-map (sorted-map))))))
  (is (true? (sorted? (freeze (mutable-set (sorted-set))))))
  (let [m (freeze (mutable-map (sorted-map "b" 2 "a" 1)))]
    (is (true? (sorted? m)))
    (is (= [["a" 1] ["b" 2]] (seq m)))
    (is (= [["b" 2]] (subseq m >= "b"))))
  (is (= [1 2 3] (seq (freeze (mutable-set (sorted-set 3 1 2))))))
  ;; a plain seed must stay plain
  (is (false? (sorted? (freeze (mutable-map {"b" 2 "a" 1})))))
  (is (false? (sorted? (freeze (mutable-set #{3 1 2}))))))

(deftest freeze-carries-custom-comparator
  ;; Guards against a rebuild that hardcodes `compare` instead of carrying the
  ;; seed collection's own comparator.
  (let [rev (fn [a b] (compare b a))]
    (is (= [3 2 1] (seq (freeze (mutable-set (sorted-set-by rev 1 3 2))))))
    (is (= [[:c 3] [:b 2] [:a 1]]
           (seq (freeze (mutable-map (sorted-map-by rev :a 1 :c 3 :b 2))))))))

(deftest freeze-is-repeatable-and-resorts
  ;; `freeze` does not consume the mutable, so the comparator must still be there
  ;; on the second call, and the new key must land in sorted position — not
  ;; appended to a cached order slice.
  (let [m (mutable-map (sorted-map :b 2))]
    (is (= [true true] [(sorted? (freeze m)) (sorted? (freeze m))]))
    (assoc! m :a 1)
    (is (true? (sorted? (freeze m))))
    (is (= [[:a 1] [:b 2]] (seq (freeze m))))
    (dissoc! m :b)
    (is (= [[:a 1]] (seq (freeze m)))))
  (let [s (mutable-set (sorted-set 3))]
    (conj! s 1)
    (is (= [1 3] (seq (freeze s))))
    (disj! s 3)
    (is (= [1] (seq (freeze s))))))

(deftest freeze-seq-seeded-set-is-not-sorted
  ;; `mutable-set` takes a fallback path for any non-set seqable seed. A seq is
  ;; not a sorted collection, so no comparator may be attached there.
  (is (false? (sorted? (freeze (mutable-set (seq (sorted-set 3 1 2)))))))
  (is (false? (sorted? (freeze (mutable-set [3 1 2])))))
  (is (false? (sorted? (freeze (mutable-map nil)))))
  (is (false? (sorted? (freeze (mutable-set nil))))))
