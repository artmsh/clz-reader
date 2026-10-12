;; Tests for the clz-native clojure.data.generators (a real standalone generative
;; capability; the vendored test.generative consumers are reader-/Java-blocked, so
;; this is the proof it works). Covers reproducibility via the rebindable *rnd*
;; seed, value ranges/types, and collection sizing.
(ns data-generators-test
  (:require [clojure.test :refer [deftest is]]
            [clojure.data.generators :as gen]))

(defn- sample [seed]
  (binding [gen/*rnd* (atom seed)]
    [(gen/uniform 0 1000) (gen/long) (gen/boolean) (gen/string) (gen/keyword)]))

(deftest reproducible-with-the-same-seed
  (is (= (sample 42) (sample 42)))
  (is (= (sample 7) (sample 7)))
  (is (not= (sample 1) (sample 2))))

(deftest uniform-stays-in-half-open-range
  (binding [gen/*rnd* (atom 11)]
    (is (every? (fn [_] (let [v (gen/uniform 10 20)] (and (<= 10 v) (< v 20))))
                (range 200)))))

(deftest scalars-have-expected-types
  (binding [gen/*rnd* (atom 3)]
    (is (integer? (gen/long)))
    (is (integer? (gen/int)))
    (is (let [b (gen/boolean)] (or (= true b) (= false b))))
    (is (string? (gen/string)))
    (is (keyword? (gen/keyword)))
    (is (symbol? (gen/symbol)))
    (let [d (gen/double)] (is (and (<= 0.0 d) (< d 1.0))))))

(deftest collections-respect-element-gen-and-size
  (binding [gen/*rnd* (atom 5)]
    (let [v (gen/vec gen/int (fn [] 5))]
      (is (vector? v))
      (is (= 5 (count v)))
      (is (every? integer? v)))
    (is (set? (gen/set gen/boolean)))
    (let [m (gen/hash-map gen/keyword gen/int (fn [] 4))]
      (is (map? m))
      (is (<= (count m) 4)))
    (is (= 3 (count (gen/tuple gen/long gen/boolean gen/string))))))

(deftest one-of-and-call-through-realize-a-generator
  (binding [gen/*rnd* (atom 9)]
    ;; one-of picks a generator and realizes it — never returns the fn itself.
    (is (every? (fn [_] (not (fn? (gen/one-of gen/long gen/boolean gen/string))))
                (range 50)))))

;; core rand/rand-int/rand-nth (newly added builtins; IO-backed, not seedable)
(deftest core-rand-builtins
  (is (every? (fn [_] (let [r (rand)] (and (<= 0.0 r) (< r 1.0)))) (range 100)))
  (is (every? (fn [_] (let [r (rand 5)] (and (<= 0.0 r) (< r 5.0)))) (range 100)))
  (is (every? (fn [_] (let [n (rand-int 10)] (and (<= 0 n) (< n 10) (integer? n)))) (range 100)))
  (is (every? (fn [_] (contains? #{:a :b :c} (rand-nth [:a :b :c]))) (range 100))))
