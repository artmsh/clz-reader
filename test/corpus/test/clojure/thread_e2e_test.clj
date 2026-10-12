;; End-to-end behavioral test for clojure.core.async/thread.
;; Run: clz test/clojure/thread_e2e_test.clj
;; Expected: prints OK, exits 0.

(ns user
  (:require [clojure.core.async :as a]))

(defn fail [tag got]
  (println "FAIL" tag "got" got)
  (sys/exit 1))

;; -- 1. Smoke: basic value return --
(let [v (a/<!! (a/thread 42))]
  (when (not (= v 42))
    (fail "smoke" v)))

;; -- 2. nil return --
(let [v (a/<!! (a/thread nil))]
  (when (not (= v nil))
    (fail "nil-return" v)))

;; -- 3. Idempotent take: two <!! on the same channel --
(let [ch (a/thread 99)
      v1 (a/<!! ch)
      v2 (a/<!! ch)]
  (when (not (= v1 99))
    (fail "idempotent-take-v1" v1))
  (when (not (= v2 99))
    (fail "idempotent-take-v2" v2)))

;; -- 4. Exception propagation: thrown string is rethrown by <!! --
(let [caught (try
               (a/<!! (a/thread (throw "boom")))
               nil
               (catch e e))]
  (when (not (str/includes? caught "boom"))
    (fail "exception-propagation" caught)))

;; -- 5. deref parity: (deref ch) === (<!! ch) --
(let [v (deref (a/thread 99))]
  (when (not (= v 99))
    (fail "deref-parity" v)))

;; -- 6. Dynamic binding conveyance --
(def ^:dynamic *x* 0)

(let [v (binding [*x* 11]
          (a/<!! (a/thread *x*)))]
  (when (not (= v 11))
    (fail "dyn-binding-conveyance" v)))

;; -- 7. Pool bypass / concurrency: 20 threads each increment an atom --
(let [counter (atom 0)
      chans (loop [i 0 acc []]
              (if (< i 20)
                (recur (inc i) (conj acc (a/thread (swap! counter inc))))
                acc))]
  (run! (fn [ch] (a/<!! ch)) chans)
  (when (not (= (deref counter) 20))
    (fail "concurrency" (deref counter))))

(println "OK")
