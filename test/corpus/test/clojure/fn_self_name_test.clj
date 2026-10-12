(ns fn-self-name-test
  (:require [clojure.test :refer [deftest is]]))

(deftest let-bound-named-fn
  (is (= 120 (let [f (fn fact [n] (if (<= n 1) 1 (* n (fact (dec n)))))] (f 5)))))

(deftest bare-named-fn
  (is (= 120 ((fn fact [n] (if (<= n 1) 1 (* n (fact (dec n))))) 5))))

(deftest multi-arity-self-call
  (is (= 3 ((fn cnt ([xs] (cnt xs 0)) ([xs acc] (if (seq xs) (recur (rest xs) (inc acc)) acc))) [1 2 3]))))

(deftest self-name-captured-by-inner-fn
  (is (= 120 ((fn fact [n] (if (<= n 1) 1 (* n (first (map (fn [x] (fact x)) [(dec n)]))))) 5))))

(deftest param-shadows-self-name
  (is (= 42 ((fn f [f] f) 42))))

(deftest self-name-shadows-outer
  (is (= 24 (let [g 1] ((fn g [n] (if (<= n 1) 1 (* n (g (dec n))))) 4)))))

(deftest multi-arity-self-call-via-builtin
  (is (= [1 2 3] (sort-by (fn h ([x] (h x 10)) ([x y] (+ x y))) [3 1 2]))))
