;; Proves the embedded test.check generative framework is complete and runs REAL
;; property tests end-to-end through the base `clojure.test.check` namespace
;; (the piece that was missing — quick-check previously only lived in
;; clojure.test.check.clojure-test). Not vacuous: includes a property that must
;; FAIL so we know quick-check actually exercises the generators and reports it.
(ns generative-framework-test
  (:require [clojure.test :refer [deftest is]]
            [clojure.test.check :as chk]
            [clojure.test.check.generators :as gen]
            [clojure.test.check.properties :as prop]
            [clojure.test.check.clojure-test :refer [defspec]]))

(deftest base-ns-quick-check-passes-a-true-property
  (let [res (chk/quick-check 200 (prop/for-all [x gen/int] (= x x)))]
    (is (:pass? res))
    (is (= 200 (:num-tests res)))))

(deftest base-ns-quick-check-reports-a-false-property
  ;; A strictly-positive int is never negative — the property fails on the first
  ;; generated value, so quick-check must report :pass? false with the failing arg.
  (let [res (chk/quick-check 200 (prop/for-all [x gen/s-pos-int] (neg? x)))]
    (is (not (:pass? res)))
    (is (contains? res :fail))))

(deftest generators-produce-values-in-range
  (let [rng (atom 42)
        ints (map (fn [_] (gen/int rng 50)) (range 100))
        pos (map (fn [_] (gen/s-pos-int rng 50)) (range 100))]
    (is (every? (fn [n] (and (<= -50 n) (<= n 50))) ints))
    (is (every? pos? pos))))

;; defspec (from clojure.test.check.clojure-test) wraps a property into a real
;; clojure.test deftest that runs quick-check — exercising the whole stack.
(defspec int-equals-itself 300
  (prop/for-all [x gen/int]
    (= x x)))

(defspec nat-is-non-negative 300
  (prop/for-all [x gen/nat]
    (not (neg? x))))
