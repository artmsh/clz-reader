;; Regression test for clz#184: `<`/`>`/`<=`/`>=` used to compare integers by
;; converting both operands to f64, silently losing precision above 2^53.
;; `=`, `-`, and `compare` were already exact; the ordering predicates now
;; take an exact i64 path when both operands are integers.
(ns int-compare-precision-test
  (:require [clojure.test :refer [deftest is testing]]))

(deftest int-compare-exact-above-2-53
  (testing "issue's own repro: distinct large ints, difference 240"
    (is (= true (< 4611686018427380192 4611686018427380432)))
    (is (= true (> 4611686018427380432 4611686018427380192)))
    (is (= false (= 4611686018427380192 4611686018427380432)))
    (is (= 240 (- 4611686018427380432 4611686018427380192)))
    (is (= -1 (compare 4611686018427380192 4611686018427380432))))

  (testing "mantissa-boundary progression from the issue"
    (is (= true (< 1099511627776 1099511627777)))               ; 2^40, well below boundary
    (is (= true (< 9007199254740992 9007199254740993)))          ; 2^53, first previously-broken case
    (is (= true (< 36028797018963968 36028797018963970))))       ; 2^55, differ by 2

  (testing "<=/>= also exact"
    (is (= true (<= 9007199254740993 9007199254740993)))
    (is (= true (>= 9007199254740993 9007199254740992)))
    (is (= false (<= 4611686018427380432 4611686018427380192))))

  (testing "min/max route through < / > and inherit the fix"
    (is (= 4611686018427380192 (min 4611686018427380432 4611686018427380192)))
    (is (= 4611686018427380432 (max 4611686018427380432 4611686018427380192))))

  (testing "mixed int/float still double-promotes (unaffected by this fix)"
    (is (= false (< 9007199254740993 9007199254740992.0))))

  (testing "NaN comparisons stay false, no crash (std.math.order is NOT used for floats)"
    (is (= false (< 1.0 (/ 0.0 0.0))))
    (is (= false (> 1.0 (/ 0.0 0.0))))))
