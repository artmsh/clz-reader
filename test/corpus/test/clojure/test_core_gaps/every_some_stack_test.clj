;; clz#185: every?/some (and transitively not-any?) used to recurse per
;; element with no loop/recur, so they blew the VM call-frame stack past a
;; few hundred elements (StackOverflow on realized vectors, TypeError on
;; lazy seqs — same root cause, different surfaced error). These are
;; regression tests for the loop/recur rewrite: stack-flat over large
;; inputs, correct short-circuit behavior, and nil/empty edges preserved.
(ns every-some-stack-test
  (:require [clojure.test :refer [deftest is testing]]))

(def big-n 20000)

(deftest every-stack-flat-on-large-realized-vector
  (is (true? (every? true? (vec (repeat big-n true))))))

(deftest every-stack-flat-on-large-lazy-seq
  (is (true? (every? true? (map pos? (range 1 big-n))))))

(deftest every-stack-flat-on-large-map-two-colls
  (is (true? (every? true? (map < (vec (range big-n)) (vec (range 1 (inc big-n))))))))

(deftest some-stack-flat-on-large-realized-vector
  (is (nil? (some true? (vec (repeat big-n false))))))

(deftest not-any-stack-flat-on-large-realized-vector
  (is (true? (not-any? true? (vec (repeat big-n false))))))

(deftest not-every-stack-flat-on-large-realized-vector
  (is (false? (not-every? true? (vec (repeat big-n true))))))

(deftest not-every-canonical-behavior
  (is (false? (not-every? pos? nil)))
  (is (false? (not-every? pos? [])))
  (is (false? (not-every? pos? [1 2 3])))
  (is (true? (not-every? pos? [1 -2 3])))
  (is (false? (not-every? #{:a} [:a :a])))
  (is (true? (not-every? #{:a} [:a :b]))))

(deftest every-short-circuits-on-first-false
  (is (false? (every? pos? [1 2 -3 4]))))

(deftest some-short-circuits-on-first-truthy
  (is (= 3 (some #(when (pos? %) %) [-1 -2 3 -4]))))

(deftest every-and-some-on-nil-and-empty
  (is (true? (every? pos? nil)))
  (is (nil? (some pos? nil)))
  (is (true? (every? pos? [])))
  (is (nil? (some pos? []))))
