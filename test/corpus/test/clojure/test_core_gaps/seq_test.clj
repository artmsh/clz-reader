;; Small seq funcs + lazy-seq breadth clusters.
;; NOTE: clz `=` does not equate a lazy-seq with a list literal (a pre-existing
;; divergence), so sequence results are normalized to nested vectors via `vv`
;; before comparison.
(ns seq-test
  (:require [clojure.test :refer [deftest is testing are]]))

(defn vv [x] (if (or (vector? x) (seq? x)) (mapv vv x) x))

(deftest first-next-compositions
  (is (= 1 (ffirst [[1 2] [3 4]])))
  (is (= 2 (fnext [1 2 3])))
  (is (= [2] (vv (nfirst [[1 2] [3 4]]))))
  (is (= [3 4] (vv (nnext [1 2 3 4]))))
  (is (nil? (ffirst [])))
  (is (nil? (fnext [1]))))

(deftest nthrest-and-nthnext
  (is (= [3 4 5] (vv (nthrest [1 2 3 4 5] 2))))
  (is (= [3 4 5] (vv (nthnext [1 2 3 4 5] 2))))
  (is (= [1 2 3] (vv (nthrest [1 2 3] 0))))    ; n=0 returns coll unchanged
  (is (nil? (nthnext [1 2] 5)))                ; over-drop next-flavor -> nil
  (is (empty? (nthrest [1 2] 5))))             ; over-drop rest-flavor -> empty

(deftest take-nth-strides
  (is (= [0 2 4 6] (vv (take 4 (take-nth 2 (range 20))))))
  (is (= [0 0 0] (vv (take 3 (take-nth 0 (range 10)))))))  ; step 0 repeats head

(deftest interleave-variadic
  (is (= [1 :a 2 :b 3 :c] (vv (interleave [1 2 3] [:a :b :c]))))
  (is (= [1 :a 2 :b] (vv (interleave [1 2 3] [:a :b]))))   ; stops at shortest
  (is (= [1 :a 7 2 :b 8] (vv (interleave [1 2] [:a :b] [7 8]))))
  (is (empty? (interleave))))

(deftest drop-last-fn
  (is (= [1 2 3] (vv (drop-last [1 2 3 4]))))
  (is (= [1 2 3] (vv (drop-last 2 [1 2 3 4 5]))))
  (is (empty? (drop-last [1]))))

(deftest partition-all-keeps-tail
  (is (= [[1 2] [3 4] [5]] (vv (partition-all 2 [1 2 3 4 5]))))
  (is (= [[0 1] [4 5] [8 9]] (vv (partition-all 2 4 (range 10))))))

(deftest partition-by-runs
  (is (= [[1 1] [2 2] [3 3]] (vv (partition-by odd? [1 1 2 2 3 3]))))
  (is (= [[1 1 1] [2] [3 3]] (vv (partition-by identity [1 1 1 2 3 3]))))
  (is (empty? (partition-by identity []))))

(deftest reductions-prefix-sums
  (is (= [1 3 6 10] (vv (reductions + [1 2 3 4]))))
  (is (= [100 101 103 106] (vv (reductions + 100 [1 2 3]))))
  (is (= [1] (vv (reductions + [1])))))

;; #69: sort / sort-by must force lazy-seq input (collectSeqItems), not bail to nil.
(deftest sort-on-lazy-seq
  (testing "sort over lazy seqs from map/filter/range/take"
    (is (= [2 3 4] (vv (sort (map inc [1 2 3])))))
    (is (= [1 3 5] (vv (sort (filter odd? [5 3 1 4 2 6])))))
    (is (= [0 1 2] (vv (sort (range 3)))))
    (is (= [3 4 5] (vv (sort (take 3 [5 4 3 2 1]))))))
  (testing "eager collections still sort (regression guard)"
    (is (= [1 2 3] (vv (sort [3 1 2]))))
    (is (= [1 2 3] (vv (sort '(3 1 2)))))))

(deftest sort-by-on-lazy-seq
  (testing "sort-by over lazy seqs"
    (is (= [1 3 5] (vv (sort-by identity (filter odd? [5 3 1 4 2])))))
    (is (= [4 3 2] (vv (sort-by - (map inc [1 2 3]))))))           ; key negation -> descending
  (testing "eager collection still sorts (regression guard)"
    (is (= [1 2 3] (vv (sort-by identity [3 1 2]))))))
