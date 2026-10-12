;; clojure.test.check.clojure-test — minimal `quick-check` + `defspec` for clz.
;;
;; `quick-check` runs a property (a fn `(fn [rng size] result-map)`, as produced
;; by `prop/for-all`) num-tests times against a deterministic seeded LCG source,
;; growing `size` each iteration. It stops at the first failing iteration.
;; Returns:
;;   {:result true  :pass? true  :num-tests n :seed s}
;;   {:result false :pass? false :num-tests n :seed s :fail args :failing-iteration i}
;; `:result` mirrors `:pass?` for JVM test.check parity — code written against the
;; real library (e.g. the vendored clojure.test-clojure.parse) reads `:result`.
;;
;; `defspec` is a macro that wraps a property into a clojure.test deftest:
;;   (defspec my-spec 100 (prop/for-all [x gen/int] (= x x)))
;; expands to
;;   (clojure.test/deftest my-spec
;;     (clojure.test/is (get (quick-check 100 the-prop) :pass?)))
;; Macro output is built with explicit (list ...) and hand-qualified cross-ns
;; symbols (no syntax-quote).

(ns clojure.test.check.clojure-test
  (:require [clojure.test]))

(defn quick-check [num-tests prop]
  (let [seed 42
        rng (atom seed)]
    (loop [i 0]
      (if (>= i num-tests)
        (hash-map :result true :pass? true :num-tests num-tests :seed seed)
        (let [size (+ 1 (mod i 100))
              res (prop rng size)]
          (if (get res :result)
            (recur (+ i 1))
            (hash-map :result false
                      :pass? false
                      :num-tests num-tests
                      :seed seed
                      :fail (get res :args)
                      :failing-iteration i)))))))

(defmacro defspec [name num-tests prop]
  (list (quote clojure.test/deftest) name
        (list (quote clojure.test/is)
              (list (quote get)
                    (list (quote clojure.test.check.clojure-test/quick-check) num-tests prop)
                    :pass?))))
