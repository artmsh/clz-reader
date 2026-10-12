;; Intentionally fails — verifies non-zero exit code.
(ns smoke-fail-test
  (:require [clojure.test :refer [deftest is]]))

(deftest this-fails
  (is (= 1 2)))
