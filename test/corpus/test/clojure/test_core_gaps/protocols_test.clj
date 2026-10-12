;; Regression tests for the defrecord/defprotocol/extend MVP (core.clj).
;; Records are map-backed with a :clz/type key; protocol methods dispatch on
;; (clz-type-of x) via the multimethod registry. No reify, no field mutation.
;; The vendor protocols.clj is Java-import-gated, so this file is the coverage.
(ns protocols-test
  (:require [clojure.test :refer [deftest is testing]]))

(defrecord Point [x y])

(deftest record-construction-and-access
  (let [p (->Point 1 2)]
    (is (= 1 (:x p)))
    (is (= 2 (:y p)))
    (is (record? p))
    (is (map? p))
    (testing "map->Record"
      (is (= 7 (:x (map->Point {:x 7 :y 8})))))
    (testing "assoc preserves record-ness"
      (is (= 9 (:x (assoc p :x 9))))
      (is (record? (assoc p :x 9))))
    (testing "records compare by value, and differ from a plain map"
      (is (= (->Point 1 2) (->Point 1 2)))
      (is (not= (->Point 1 2) {:x 1 :y 2})))))

(defprotocol Shape
  (area [this])
  (describe [this]))

(extend-type Point
  Shape
  (area [this] (* (:x this) (:y this)))
  (describe [this] (str "point " (:x this) "," (:y this))))

(deftest protocol-dispatch
  (let [p (->Point 3 4)]
    (is (= 12 (area p)))
    (is (= "point 3,4" (describe p))))
  (testing "no implementation throws"
    (is (thrown? Exception (area "not-a-shape")))))

(defrecord Circle [r])
(extend-protocol Shape
  Circle
  (area [this] (* 3 (:r this) (:r this)))
  (describe [this] (str "circle r=" (:r this))))

(deftest extend-protocol-multiple
  (is (= 75 (area (->Circle 5))))
  (is (= "circle r=5" (describe (->Circle 5))))
  (testing "Point still dispatches to its own impl"
    (is (= 6 (area (->Point 2 3))))))

(defprotocol Named (display [this]))
(defrecord Dog [nm] Named (display [this] (str (:nm this) " the dog")))
(defrecord FieldVisible [v] Named (display [_] (str v)))

(deftest defrecord-inline-impls
  (is (= "Rex the dog" (display (->Dog "Rex"))))
  (is (= "Rex" (:nm (->Dog "Rex")))))

(deftest defrecord-fields-are-lexically-visible-in-methods
  (is (= "field" (display (->FieldVisible "field")))))

(deftype Box [v])
(deftest deftype-map-backed
  ;; deftype fields are boxed in an atom by design (core.clj's __dt-walk doc
  ;; comment: "(:f instance) from outside yields the atom, not the value") —
  ;; unlike defrecord, so this needs a deref where a record wouldn't.
  (is (= 42 @(:v (->Box 42))))
  (is (record? (->Box 42))))

(deftest reify-anonymous-impl
  (let [s (reify Shape (area [_] 99) (describe [_] "anon"))]
    (is (= 99 (area s)))
    (is (= "anon" (describe s))))
  (testing "reify closes over lexical scope"
    (let [k 7
          s (reify Shape (area [_] (* k k)))]
      (is (= 49 (area s)))))
  (testing "records still dispatch via the type registry"
    (is (= 12 (area (->Point 3 4))))))
