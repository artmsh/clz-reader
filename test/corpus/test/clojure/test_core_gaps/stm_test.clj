;; Regression tests for the real commit-lock STM (ref/dosync/alter/commute/
;; ref-set/ensure) backed by runtime/stm.zig. refs.clj in the vendor suite is a
;; comment-only skeleton, so this file is the real coverage. Concurrent isolation
;; is exercised in stm_concurrent_test.clj.
(ns stm-test
  (:require [clojure.test :refer [deftest is testing]]))

(deftest ref-basics
  (let [r (ref 10)]
    (is (= 10 @r))
    (is (= 10 (deref r)))
    (testing "ref accepts and ignores opts"
      (is (= 1 @(ref 1 :validator pos?))))))

(deftest ref-set-and-alter
  (let [r (ref 0)]
    (dosync (ref-set r 5))
    (is (= 5 @r))
    (dosync (alter r inc))
    (is (= 6 @r))
    (dosync (alter r + 4))
    (is (= 10 @r))))

(deftest commute-and-ensure
  (let [r (ref 100)]
    (dosync (commute r - 30))
    (is (= 70 @r))
    (is (= 70 (dosync (ensure r))))))

(deftest dosync-transfer
  (let [from (ref 100)
        to   (ref 0)
        transfer (fn [a b amt]
                   (dosync
                     (alter a - amt)
                     (alter b + amt)))]
    (transfer from to 40)
    (is (= 60 @from))
    (is (= 40 @to))
    (testing "dosync returns its last expression"
      (is (= 60 (dosync @from))))))

(deftest io!-runs-body
  ;; Real STM: io! runs its body when NOT inside a transaction (returns the body
  ;; value). Inside a dosync it throws — see io!-throws-in-transaction.
  (is (= 3 (io! (+ 1 2)))))

(deftest io!-throws-in-transaction
  (let [r (ref 0)]
    (is (thrown? Exception (dosync (alter r inc) (io! (println "x")))))
    (testing "ref unchanged after aborted io! tx" (is (= 0 @r))))
  (testing "io! outside a tx runs normally" (is (= 3 (io! (+ 1 2))))))

(deftest ref-validator-aborts-tx
  (let [r (ref 1 :validator pos?)]
    (is (= 1 @r))
    (testing "get-validator reports the validator set at construction"
      (is (some? (get-validator r))))
    (testing "a commit that would violate the validator aborts; ref unchanged"
      (is (thrown? Exception (dosync (ref-set r -5))))
      (is (= 1 @r)))
    (testing "a valid commit succeeds"
      (dosync (alter r + 9))
      (is (= 10 @r))))
  (testing "get-validator is nil on a ref with no validator, non-nil after set-validator!"
    (let [r (ref 0)]
      (is (nil? (get-validator r)))
      (set-validator! r pos?)
      (is (some? (get-validator r))))))

(deftest no-ref-ops-inside-validator
  ;; A validator/commute fn runs during commit, with tx.writes under iteration and
  ;; the commit lock held. Performing a ref op there must throw (not corrupt the
  ;; commit or self-deadlock), aborting the enclosing dosync with both refs unchanged.
  (testing "validator that performs a ref op aborts the commit; refs unchanged"
    (let [a (ref 0)
          b (ref 0)]
      ;; install via set-validator! so the misbehaving fn isn't invoked at construction
      (set-validator! b (fn [_] (alter a inc) true))
      (is (thrown? Exception (dosync (ref-set b 5))))
      (is (= 0 @a))
      (is (= 0 @b))))
  (testing "commute fn that performs a ref op aborts the commit; refs unchanged"
    (let [a (ref 0)
          b (ref 0)]
      (is (thrown? Exception (dosync (commute b (fn [_] (ref-set a 1) 99)))))
      (is (= 0 @a))
      (is (= 0 @b)))))

(deftest ref-watch-fires-on-commit
  (let [r (ref 0)
        log (atom [])]
    (add-watch r :k (fn [k ref old new] (swap! log conj [k old new])))
    (dosync (alter r inc))
    (dosync (alter r + 10))
    (is (= [[:k 0 1] [:k 1 11]] @log))
    (testing "remove-watch stops notifications"
      (remove-watch r :k)
      (dosync (alter r inc))
      (is (= 2 (count @log))))))
