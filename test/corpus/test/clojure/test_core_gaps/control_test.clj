;; Parity tests for the control-macro cluster.
;; These macros (dotimes, while, when-first, if-some, when-some) were already
;; implemented in core.clj; this file documents/locks their behavior. It also
;; corrects docs/reference/clojure-core-gaps.md, which had listed them as unsupported.
;; Forms adapted from vendor/clojure-test-suite/.../control.clj.
(ns control-test
  (:require [clojure.test :refer [deftest is testing are]]))

(deftest dotimes-runs-n-times
  (let [a (atom 0)]
    (dotimes [i 5] (swap! a + i))
    (is (= 10 @a)))                 ; 0+1+2+3+4
  (let [a (atom 0)]
    (dotimes [_ 0] (swap! a inc))
    (is (= 0 @a))))                 ; zero iterations

(deftest while-loops-until-false
  (let [a (atom 0)]
    (while (< @a 3) (swap! a inc))
    (is (= 3 @a))))

(deftest when-first-binds-head
  (is (= 10 (when-first [x [10 20 30]] x)))
  (is (nil? (when-first [x []] x)))
  (is (nil? (when-first [x nil] x))))

(deftest if-some-tests-nil-not-falsey
  (is (= 1 (if-some [x (get {:a 1} :a)] x :none)))
  (is (= :none (if-some [x (get {:a 1} :b)] x :none)))
  (is (= false (if-some [x false] x :none))))   ; false is some, not nil

(deftest when-some-tests-nil-not-falsey
  (is (= 25 (when-some [x 5] (* x x))))
  (is (nil? (when-some [x nil] :never)))
  (is (= false (when-some [x false] x))))       ; false is some
