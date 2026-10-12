(ns smoke-test
  (:require [clojure.test :refer [deftest is testing are]]))

(deftest predicates
  (is (= 2 (+ 1 1)))
  (is (not= 1 2))
  (is (nil? nil))
  (is true))

(deftest throws
  (is (thrown? _ (throw "boom")))
  (is (thrown-with-msg? _ "bo" (throw "boom"))))

(deftest nested-testing
  (testing "outer"
    (testing "inner"
      (is (= 1 1)))))

(deftest tabular
  (are [x y] (= x y)
    1 1
    2 2
    3 3))
