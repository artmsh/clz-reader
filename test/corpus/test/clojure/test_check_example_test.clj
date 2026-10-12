;; The canonical test.check "sorting a vector preserves count and orders it"
;; property, kept as an executable smoke test of the generator layer
;; (clz#243). Lifted from the repo-root example-prop-test.clj so CI actually
;; asserts on it — a bare quick-check discards its result map and passes even
;; when the generators regress.
(ns test-check-example-test
  (:require [clojure.test :refer [deftest is]]
            [clojure.test.check :as tc]
            [clojure.test.check.generators :as gen]
            [clojure.test.check.properties :as prop]))

(def sort-property
  (prop/for-all [v (gen/vector gen/small-integer)]
                (let [s (sort v)]
                  (and (= (count v) (count s))
                       (or (empty? s)
                           (apply <= s))))))

(deftest quick-check-sort-property
  (let [result (tc/quick-check 100 sort-property)]
    (is (true? (:pass? result)))
    (is (= 100 (:num-tests result)))))
