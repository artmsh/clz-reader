;; Regression tests for the 2026-07 whole-codebase review fixes:
;; process-killing panics turned into catchable throws, silent-nil builtins
;; implemented, eql/hash contract restored, and number-literal lexing gaps.
(ns review-audit-fixes-test
  (:require [clojure.test :refer [deftest is testing]]))

(deftest ref-trailing-option-keyword-throws
  ;; (ref 1 :validator) used to read one past the args slice -> safety panic.
  (is (thrown? _ (ref 1 :validator)))
  (is (= 1 @(ref 1 :validator pos?)))
  (is (thrown? _ (ref -1 :validator pos?))))

(deftest regex-empty-body-repeat-terminates
  ;; (a*)* used to recurse forever (zero-progress loop) and smash the stack.
  (is (= ["" ""] (re-find "(a*)*" "b")))
  (is (= ["aa" "aa"] (re-find "(a*)*" "aab")))
  (is (= ["" ""] (re-find "(a?)*" "xy")))
  (is (= "aaa" (re-matches "(?:a*)*" "aaa"))))

(deftest arity-over-255-throws-not-panics
  ;; @intCast(u8) on the arg count used to truncation-panic past 255 args.
  (is (thrown? _ (apply (fn [a b] (+ a b)) (range 300)))))

(deftest exponent-and-hex-literals
  (is (= 100000.0 1e5))
  (is (= 1500.0 1.5e3))
  (is (= 0.025 2.5e-2))
  (is (= 1000.0 1E3))
  (is (= 16 0x10))
  (is (= -255 -0xFF))
  (is (= 255 16rFF)))                       ; radix form must stay intact

(deftest sort-with-comparator
  ;; (sort comp coll) and (sort-by keyfn comp coll) used to return nil.
  (is (= '(3 2 1) (sort > [3 1 2])))
  (is (= '(1 2 3) (sort compare [3 1 2])))
  (is (= '(1 2 3) (sort [3 1 2])))          ; 1-arity unchanged
  (is (= '({:k 3} {:k 2} {:k 1})
         (sort-by :k (fn [a b] (> a b)) [{:k 1} {:k 3} {:k 2}]))))

(deftest numeric-eql-hash-contract
  ;; (= 1 1.0) is intentionally true in clz; hash must agree so HAMT
  ;; map/set lookups do not miss keys that compare equal.
  (is (= 1 1.0))
  (is (= :a (get {1 :a} 1.0)))
  (is (contains? #{1} 1.0))
  (is (= :a (get {1.0 :a} 1)))
  (is (= :a (get {1 :a} 1N)))
  (is (= :x (get {1.5 :x} 1.5))))           ; non-integral floats unchanged

(deftest int-char-out-of-range-throws
  (is (thrown? _ (int (/ 1.0 0.0))))
  (is (thrown? _ (char -1)))
  (is (= 3 (int 3.7)))
  (is (= \a (char 97))))

(deftest mod-floats-and-zero-divisor
  (is (= 1.0 (mod 5.0 2)))
  (is (= 1.0 (mod -5.0 2)))
  (is (= -1 (mod 5 -2)))
  (is (thrown? _ (mod 5 0)))
  (testing "float zero divisor follows JVM Clojure: NaN, not a throw"
    (let [r (mod 5.0 0.0)]
      (is (not= r r)))))                    ; NaN is the only self-unequal value
