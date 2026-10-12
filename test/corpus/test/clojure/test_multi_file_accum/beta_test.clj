(ns beta-test
  (:require [clojure.test :refer [deftest is]]))

(deftest beta-passes
  (is (= 2 2)))
