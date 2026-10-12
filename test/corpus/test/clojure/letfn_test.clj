(ns letfn-test
  (:require [clojure.test :refer [deftest is]]))

(deftest letfn-basic
  (is (= 3 (letfn [(add [a b] (+ a b))] (add 1 2)))))

(deftest letfn-self-recursion
  (is (= 120 (letfn [(fact [n] (if (<= n 1) 1 (* n (fact (dec n)))))]
               (fact 5)))))

(deftest letfn-multi-arity
  (is (= [1 3] (letfn [(f ([x] x) ([x y] (+ x y)))]
                 [(f 1) (f 1 2)]))))

(deftest letfn-sequential-specs
  (is (= 10 (letfn [(double* [x] (* 2 x))
                    (quad [x] (double* (double* x)))]
              (+ (quad 2) (double* 1))))))

(deftest letfn-closes-over-locals
  (is (= 7 (let [base 5]
             (letfn [(bump [x] (+ base x))] (bump 2))))))

(deftest letfn-mutual-recursion
  (is (= [true false] (letfn [(even*? [n] (if (zero? n) true (odd*? (dec n))))
                              (odd*? [n] (if (zero? n) false (even*? (dec n))))]
                        [(even*? 10) (even*? 7)]))))

(deftest letfn-around-def
  ;; medley wraps a defn in a top-level letfn (map-padded)
  (letfn [(pick [s v] (if s s v))]
    (def picked (pick nil :fallback)))
  (is (= :fallback picked)))
