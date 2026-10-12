;; Regression tests for defmulti/defmethod (core.clj multimethod MVP — exact
;; dispatch-value match + :default; no hierarchies/prefer-method). clz previously
;; had only a no-op defmethod stub and no defmulti.
(ns multimethod-test
  (:require [clojure.test :refer [deftest is testing]]))

;; Distinct name (mm-area) — multimethod/protocol method names share one global
;; registry in clz, so avoid colliding with protocols_test's `area`.
(defmulti mm-area :shape)
(defmethod mm-area :circle [s] (* 3 (:r s) (:r s)))
(defmethod mm-area :square [s] (* (:side s) (:side s)))
(defmethod mm-area :default [_] :unknown)

(deftest keyword-dispatch
  (is (= 12 (mm-area {:shape :circle :r 2})))
  (is (= 9 (mm-area {:shape :square :side 3})))
  (testing ":default fallback"
    (is (= :unknown (mm-area {:shape :triangle})))))

(defmulti combine (fn [a b] [(type a) (type b)]))
(defmethod combine [:int :int] [a b] (+ a b))
(defmethod combine [:string :string] [a b] (str a b))

(deftest multi-arg-dispatch
  (is (= 7 (combine 3 4)))
  (is (= "ab" (combine "a" "b"))))

(defmulti greet (fn [m] (:lang m)))
(defmethod greet :en [_] "hello")
(defmethod greet :uk [_] "pryvit")

(deftest redefinition-overrides
  (is (= "hello" (greet {:lang :en})))
  (defmethod greet :en [_] "hi")
  (is (= "hi" (greet {:lang :en})))
  (testing "no matching method throws"
    (is (thrown? Exception (greet {:lang :fr})))))
