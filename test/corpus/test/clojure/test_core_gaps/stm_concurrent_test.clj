(ns stm-concurrent-test
  (:require [clojure.test :refer [deftest is testing]]))

(deftest concurrent-transfers-preserve-sum
  (let [n-accounts 8
        per-thread 1000
        n-threads  8
        ;; `repeatedly` is not available in this clz build; mapv over range is
        ;; the equivalent (each account is an independent ref initialized to 1000).
        accounts   (mapv (fn [_] (ref 1000)) (range n-accounts))
        total0     (reduce + (map deref accounts))
        worker (fn [seed]
                 (fn []
                   (loop [i 0 s seed]
                     (if (< i per-thread)
                       (let [a (nth accounts (mod s n-accounts))
                             b (nth accounts (mod (inc s) n-accounts))]
                         (when (not= a b)
                           (dosync
                             (let [amt (mod s 7)]
                               (alter a - amt)
                               (alter b + amt))))
                         ;; Keep the seed bounded: clz `*` overflow panics (no
                         ;; bignum promotion), and (* s 31) grows past i64 within
                         ;; ~13 iterations. `mod 9973` (prime) preserves the
                         ;; pseudo-random spread of account indices.
                         (recur (inc i) (mod (+ (* s 31) 7) 9973)))
                       :done))))
        futs (mapv #(future ((worker (inc %)))) (range n-threads))]
    (doseq [f futs] (deref f))
    (testing "conserved sum after concurrent multi-ref transfers"
      (is (= total0 (reduce + (map deref accounts)))))))

(defn- hammer [op]
  ;; 8 threads x 500 updates of one shared ref via `op` (:alter or :commute).
  ;; Returns [final retries].
  (-stm-reset-retries!)
  (let [r (ref 0)
        n-threads 8 per 500
        body (fn [] (loop [i 0]
                      (when (< i per)
                        (if (= op :alter) (dosync (alter r + 1)) (dosync (commute r + 1)))
                        (recur (inc i)))))
        futs (mapv (fn [_] (future (body))) (range n-threads))]
    (doseq [f futs] (deref f))
    [@r (-stm-retry-count)]))

(deftest commute-retries-fewer-than-alter
  (let [[alter-final alter-retries]   (hammer :alter)
        [commute-final commute-retries] (hammer :commute)]
    (testing "both reach the same total" (is (= 4000 alter-final commute-final)))
    (testing "commute retries strictly fewer than alter"
      (is (< commute-retries alter-retries)))))

;; clz#162: the STM transaction-retry sentinel rides `error.Thrown` across the
;; VM boundary and must never be delivered to a user `catch` inside `dosync` --
;; it behaves like Clojure's uncatchable `RetryEx`. A naive catch-all around
;; ref ops must not be able to swallow it under real contention.
(deftest retry-sentinel-not-caught-by-user-handler
  (-stm-reset-retries!)
  (let [r (ref 0)
        ;; Counts how many times the try/catch below actually observed
        ;; :swallowed. Incremented via its own dosync so the count itself is
        ;; race-free (STM refs are serialized by the real commit lock; a
        ;; plain atom is documented as non-atomic under swap! in this build).
        swallowed (ref 0)
        n-threads 8
        per 500
        body (fn []
               (loop [i 0]
                 (when (< i per)
                   (let [result (dosync
                                  (try
                                    (alter r inc)
                                    (catch Exception e :swallowed)))]
                     (when (= result :swallowed)
                       (dosync (alter swallowed inc))))
                   (recur (inc i)))))
        futs (mapv (fn [_] (future (body))) (range n-threads))]
    (doseq [f futs] (deref f))
    (testing "contention actually exercised the retry path (test is meaningful)"
      (is (pos? (-stm-retry-count))))
    (testing "the :swallowed branch never won a real retry"
      (is (= 0 @swallowed)))
    (testing "final value is exact -- no torn/stale read ever committed"
      (is (= (* n-threads per) @r)))))

(deftest genuine-throw-inside-dosync-still-catchable
  ;; Only the STM retry marker is exempt from user `catch` -- a real user
  ;; exception thrown inside dosync must still be caught normally.
  (let [r (ref 0)]
    (testing "a real user throw inside dosync is caught by a user catch"
      (is (= :caught
             (dosync
               (alter r inc)
               (try
                 (throw (ex-info "boom" {}))
                 (catch Exception e :caught))))))
    (testing "the write before the throw still committed (catch handled it, tx completed normally)"
      (is (= 1 @r)))))
