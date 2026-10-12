(ns update-test
  (:require [clojure.test :refer [deftest is]]))

(deftest update-4-arity
  (is (= {:a 5} (update {:a 2} :a + 3)))
  (is (= {:x "hello world"} (update {:x "hello"} :x str " world")))
  (is (= {:n 10} (update {:n 1} :n * 10))))
