(ns clojure.test.sort-seqable-filterv-test
  "sort / sort-by over maps and strings (clz#458) and filterv (clz#459).
   Expected values are what JVM Clojure / bb return."
  (:require [clojure.test :refer [deftest is]]))

(deftest sort-by-map-sorts-entries
  (is (= '([:b 1] [:a 2]) (sort-by val {:a 2 :b 1})))
  (is (= '([:a 2] [:b 1]) (sort-by key {:b 1 :a 2})))
  (is (= [:b :a] (map key (sort-by val > {:b 3 :a 1})))))

(deftest sort-map-sorts-entries
  (is (= '([:a 2] [:b 1]) (sort {:b 1 :a 2})))
  (is (= '([:b 1] [:a 2]) (sort (fn [x y] (compare (val x) (val y))) {:a 2 :b 1}))))

(deftest sort-string-sorts-chars
  (is (= '(\a \b \c) (sort "cba")))
  (is (= '(\c \b \a) (sort-by identity #(compare %2 %1) "abc"))))

(deftest sort-empty-and-meta-map
  (is (= '() (sort {})))
  (is (= '() (sort "")))
  (is (= '([:a 1]) (sort (with-meta {:a 1} {:m true})))))

(deftest sort-existing-shapes-unchanged
  (is (= '(1 2 3) (sort [3 1 2])))
  (is (= '(1 2 3) (sort '(3 1 2))))
  (is (= '(1 2 3) (sort #{3 1 2})))
  (is (= '(1 2 3) (sort (map inc [2 0 1]))))
  (is (= '(3 2 1) (sort-by - (lazy-seq [1 3 2])))))

(deftest filterv-returns-vector
  (is (= [1 3] (filterv odd? [1 2 3])))
  (is (vector? (filterv odd? '(1 2 3))))
  (is (= [] (filterv odd? nil)))
  (is (= [[:a 1]] (filterv (comp odd? val) {:a 1 :b 2}))))

(deftest default-sort-orders-types-without-fast-path
  ;; These fell through to `false` in the default less-than and came back unsorted.
  (is (= [\a \b \c] (sort [\c \a \b])))
  (is (= [false true] (sort [true false])))
  (is (= [nil 1] (sort [1 nil]))))

;; clz#417: default sort and sort-by share compare's rejection contract.
(defn comparison-outcome [f]
  (try (f) :accepted (catch Exception e e)))

(deftest natural-sort-refuses-every-incomparable-pair
  (let [values [nil false 1 1.5 1N "s" :k 'sym \a [1] [:k]
                {} #{} (atom 1) (fn [x] x) (with-meta [1] {:m true})
                (with-meta [1] {:clz/java-class "example.Vector"})]]
    (doseq [a values b values]
      (let [expected (comparison-outcome (fn [] (compare a b)))]
        (when (not= :accepted expected)
          (is (= "compare: incomparable types" expected))
          (is (= expected (comparison-outcome (fn [] (sort [a b])))))
          (is (= expected (comparison-outcome (fn [] (sort-by identity [a b]))))))))))

(deftest natural-sort-preserves-comparable-and-custom-paths
  (is (= [1 2 3N] (vec (sort [3N 1 2]))))
  (is (= [1 2 3N] (vec (sort-by identity [3N 1 2]))))
  (is (= [[1] [2]] (vec (sort [(with-meta [2] {:m 1}) [1]]))))
  (is (= [[1] [2]] (vec (sort-by identity [[2] (with-meta [1] {:m 1})]))))
  (is (= [] (vec (sort []))))
  (is (= [:a] (vec (sort [:a]))))
  (is (= [3 2 1] (vec (sort > [3 1 2]))))
  (is (= [3 2 1] (vec (sort-by identity > [3 1 2]))))
  (is (= :custom-error (comparison-outcome (fn [] (sort (fn [a b] (throw :custom-error)) [1 2])))))
  (is (= :custom-error (comparison-outcome (fn [] (sort-by identity (fn [a b] (throw :custom-error)) [1 2]))))))
