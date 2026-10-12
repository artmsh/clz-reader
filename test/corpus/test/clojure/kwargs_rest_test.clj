(ns kwargs-rest-test
  (:require [clojure.test :refer [deftest is]]))

(defn kwargs-score
  [x & {:keys [with-scores?]}]
  (if with-scores? (+ x 10) x))

(defn kwargs-multi
  ([x] x)
  ([x & {:keys [with-scores?]}]
   (if with-scores? (+ x 10) x)))

(letfn [(h [x] x)]
  (defn legacy-kwargs
    [x & {:keys [with-scores?]}]
    (if with-scores? (+ (h x) 10) (h x))))

(defn kwargs-or
  [x & {:keys [step] :or {step 3}}]
  (+ x step))

(deftest kwargs-rest-destructuring
  (is (= 15 (kwargs-score 5 :with-scores? true)))
  (is (= 15 (kwargs-score 5 {:with-scores? true})))
  (is (= 5 (kwargs-score 5)))
  (is (= 7 (kwargs-multi 7)))
  (is (= 17 (kwargs-multi 7 :with-scores? true)))
  (is (= 17 (legacy-kwargs 7 {:with-scores? true}))))

(deftest kwargs-or-defaults
  (is (= 8 (kwargs-or 5)))
  (is (= 8 (kwargs-or 5 {})))
  (is (= 105 (kwargs-or 5 :step 100)))
  (is (= 105 (kwargs-or 5 {:step 100})))
  (is (= [1 99] (let [{:keys [a b] :or {b 99}} {:a 1}] [a b])))
  (is (= [1 2] (let [{:keys [a b] :or {b 99}} {:a 1 :b 2}] [a b])))
  (is (= [1 nil] (let [{:keys [a b] :or {b 99}} {:a 1 :b nil}] [a b]))))

