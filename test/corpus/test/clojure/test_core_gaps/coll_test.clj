;; Variadic-parity + collection-basics clusters.
;; NOTE: clz `=` does not equate a lazy-seq with a list literal, so lazy results
;; are normalized to nested vectors via `vv` before comparison.
(ns coll-test
  (:require [clojure.test :refer [deftest is testing are]]))

(defn vv [x] (if (or (vector? x) (seq? x)) (mapv vv x) x))

(deftest map-multi-coll
  (is (= [5 7 9] (vv (map + [1 2 3] [4 5 6]))))
  (is (= [[1 :a] [2 :b]] (vv (map vector [1 2] [:a :b]))))
  (is (= [5 7] (vv (map + [1 2 3] [4 5]))))      ; stops at shortest
  (is (= [2 3 4] (vv (map inc [1 2 3])))))       ; single-coll arity intact

(deftest max-min-variadic
  (is (= 9 (max 3 1 9 2)))
  (is (= 1 (min 3 1 9 2)))
  (is (= 5 (max 5)))
  (is (= 5 (min 5)))
  (is (= 3 (max 1 2 3))))

(deftest merge-variadic
  (is (= {:a 1 :b 2 :c 3} (merge {:a 1} {:b 2} {:c 3})))
  (is (= {:a 2} (merge {:a 1} {:a 2})))          ; later wins
  (is (nil? (merge)))
  (is (= {:a 1} (merge {:a 1} nil))))

(deftest merge-with-variadic
  (is (= {:a 11 :b 22 :c 3}
         (merge-with + {:a 1 :b 2} {:a 10} {:b 20 :c 3})))
  (is (= {:a [1 2]} (merge-with conj {:a [1]} {:a 2}))))

(deftest get-in-with-default
  (is (= 1 (get-in {:a {:b 1}} [:a :b])))
  (is (= :NF (get-in {:a {:b 1}} [:a :c] :NF)))
  (is (nil? (get-in {:a {:b nil}} [:a :b] :NF)))  ; found nil != not-found
  (is (= :NF (get-in {:a 1} [:a :b] :NF))))       ; descend into non-map

(deftest update-in-variadic-args
  (is (= {:a {:b 11}} (update-in {:a {:b 1}} [:a :b] + 10)))
  (is (= {:a 2} (update-in {:a 1} [:a] inc)))
  (is (= {:a {:b {:c 6}}} (update-in {:a {:b {:c 1}}} [:a :b :c] + 2 3))))

(deftest key-val-on-entries
  (is (= :a (key (first {:a 1}))))
  (is (= 1 (val (first {:a 1}))))
  (is (= #{:a :b} (set (map key {:a 1 :b 2}))))   ; map iteration order not guaranteed
  (is (= #{1 2} (set (map val {:a 1 :b 2})))))

(deftest empty-by-type
  (is (= [] (empty [1 2])))
  (is (= {} (empty {:a 1})))
  (is (= #{} (empty #{1 2})))
  (is (= '() (empty (list 1 2))))
  (is (= '() (empty (map inc [1 2]))))            ; lazy seq -> ()
  (is (nil? (empty "abc")))                       ; non-collection -> nil
  (is (nil? (empty nil))))

(deftest peek-fn
  (is (= 3 (peek [1 2 3])))
  (is (nil? (peek [])))
  (is (= 9 (peek (list 9 8 7))))                  ; list peeks head
  (is (nil? (peek nil))))

(deftest pop-fn
  (is (= [1 2] (pop [1 2 3])))
  (is (= '(8 7) (pop (list 9 8 7))))
  (is (thrown? _ (pop [])))
  (is (thrown? _ (pop (list)))))

(deftest subvec-slices
  (is (= [20 30 40] (subvec [10 20 30 40 50] 1 4)))
  (is (= [20 30 40 50] (subvec [10 20 30 40 50] 1)))   ; 2-arity = to end
  (is (= [] (subvec [1 2 3] 1 1)))
  (is (thrown? _ (subvec [1 2 3] 0 9)))
  (is (thrown? _ (subvec [1 2 3] 2 1))))

;; clz#333 — `disj` read only its first value argument, so `(disj s a b)`
;; returned a set that still held `b`. No throw, no arity error: a wrong set.
;; `dissoc` and `disj!` both already looped; this was the odd one out.
(deftest disj-variadic
  (is (= #{3} (disj #{1 2 3} 1 2)))
  (is (= #{} (disj #{1 2 3} 1 2 3)))
  (is (= #{2 3} (disj #{1 2 3} 1)))              ; 2-arity unchanged
  (is (= #{2 3} (disj #{1 2 3} 9 1 9)))          ; absent values are no-ops
  (is (= #{1 2 3} (disj #{1 2 3})))              ; 1-arity is identity
  (is (= 1 (count (disj #{1 2 3} 1 2))))
  ;; a sorted set must stay sorted and keep its `order` slice in step with
  ;; `count` — every removal has to go through `removeOrdered`, not just the
  ;; first (a later `conj` reads that slice).
  (let [s (disj (sorted-set 1 2 3 4) 2 4)]
    (is (= [1 3] (seq s)))
    (is (true? (sorted? s)))
    (is (= 2 (count s)))
    (is (= [3] (subseq s >= 3)))
    (is (= [0 1 3] (seq (conj s 0)))))
  ;; metadata survives a variadic removal too (clz#330)
  (is (= #{3} (disj (with-meta #{1 2 3} {:t 1}) 1 2)))
  (is (= {:t 1} (meta (disj (with-meta #{1 2 3} {:t 1}) 1 2))))
  ;; non-set targets still yield nil rather than throwing
  (is (nil? (disj nil 1 2)))
  (is (nil? (disj 5 1 2))))

;; clz#379: keys/vals accept maps and entry sequences, not arbitrary seqables.
(deftest keys-vals-reject-non-map-receivers
  (doseq [op [keys vals]]
    (doseq [x [#{:a :b} #{} [:a :b] (list :a) "abc" ""
               (transient {:a 1}) (transient []) (transient #{:a})]]
      (is (= :threw (try (vec (op x)) (catch Exception e :threw)))))))

(deftest keys-vals-preserve-maps-and-pair-sequences
  (is (= [:a] (vec (keys {:a 1}))))
  (is (= [1] (vec (vals {:a 1}))))
  (is (= [:a] (vec (keys (mutable-map {:a 1})))))
  (is (= [1] (vec (vals (mutable-map {:a 1})))))
  (is (= [:a] (vec (keys [[:a 1]]))))
  (is (= [1] (vec (vals [[:a 1]]))))
  (is (= [:a] (vec (keys (list [:a 1])))))
  (is (= [1] (vec (vals (list (list :a 1))))))
  (is (= [:a] (vec (keys (filter (fn [entry] (= :a (first entry))) {:a 1 :b 2})))))
  (is (= [1] (vec (vals (filter (fn [entry] (= :a (first entry))) {:a 1 :b 2})))))
  (is (= [:a :b] (vec (keys (sorted-map :b 2 :a 1)))))
  (doseq [op [keys vals]]
    (doseq [x [nil {} [] (list) (mutable-map {})]]
      (is (= [] (vec (op x))))))
  (is (= [:a] (vec (keys (with-meta {:a 1} {:doc "map"})))))
  (is (= [1] (vec (vals (with-meta [[:a 1]] {:doc "entries"}))))))

(defn counted-map-entries [seen n]
  (lazy-seq
    (do (swap! seen inc)
        (cons [n n] (counted-map-entries seen (inc n))))))

(deftest keys-vals-check-no-more-than-first-lazy-entry
  (doseq [op [keys vals]]
    (let [seen (atom 0)
          result (op (counted-map-entries seen 0))]
      (is (<= @seen 1))
      (is (= [0] (vec (take 1 result))))
      (is (= 1 @seen)))))

(deftest keys-vals-reject-malformed-pairs-when-reached
  (doseq [op [keys vals]]
    (doseq [entries [[[:a]] [[:a 1 2]] ["ab"] [[:a 1] :bad]]]
      (is (= :threw (try (vec (op entries)) (catch Exception e :threw)))))
    (let [result (op (lazy-seq (cons [:a 1] (lazy-seq (list :bad)))))]
      (is (= 1 (count (take 1 result))))
      (is (= :threw (try (vec result) (catch Exception e :threw)))))))
