;; Regression tests for cross-seq-type `=` (lazy_seq vs list/cons/vector).
;; Previously clz `=` compared a lazy_seq by identity, so a lazy result never
;; equaled a list/vector literal. Fixed via CljVal.eqlWithCtx (forces lazy nodes
;; through the VM InvokeCtx); CljVal.eql/hash are unchanged.
(ns equality-test
  (:require [clojure.test :refer [deftest is testing are]]))

(deftest lazy-vs-list
  (is (= '(1 2 3) (map inc [0 1 2])))
  (is (= (list 1 2 3) (map inc [0 1 2])))
  (is (= (range 3) (list 0 1 2))))

(deftest cross-seq-types
  (is (= [1 2 3] (map inc [0 1 2])))          ; vector vs lazy
  (is (= (cons 1 (list 2 3)) [1 2 3]))        ; cons vs vector
  (is (= (cons 0 (lazy-seq (list 1 2))) '(0 1 2))))

(deftest nested-seqs
  (is (= [[1 1] [2 2] [3 3]] (partition-by odd? [1 1 2 2 3 3])))
  (is (= '((0) (1)) (map (fn [x] (list x)) (range 2))))
  (is (= [[0 1] [4 5] [8 9]] (partition-all 2 4 (range 10)))))

(deftest map-with-lazy-values
  (is (= {:a [1 2]} {:a (map inc [0 1])}))
  (is (= {:k (range 3)} {:k '(0 1 2)})))

(deftest variadic-equals
  (is (= 1 1 1))
  (is (not (= 1 1 2)))
  (is (= [1] (list 1) (range 1 2))))

(deftest not-equals-inherits
  (is (not (not= '(1 2 3) (map inc [0 1 2]))))   ; equal seqs -> not= false
  (is (not= [1 2] (map inc [0 1 2])))            ; unequal -> not= true
  (is (not= 1 2)))

(deftest inequality-and-nonseq
  (is (not (= (list 1 2 3) (map inc [0 1 3]))))  ; differ at position
  (is (not (= [1 2] (map inc [0 1 2]))))         ; length mismatch
  (is (not (= :a (range 3))))                    ; non-seq vs seq
  (is (= 1 1.0))                                 ; numeric equality intact
  (is (= {:a 1} {:a 1})))

(deftest infinite-vs-finite-terminates
  (is (not (= [1 2 3] (range))))                 ; finite shorter -> false, no hang
  (is (not (= (range) [1 2 3]))))

(deftest thunk-exception-propagates
  ;; A user exception thrown while forcing a lazy operand during `=` must
  ;; propagate, not be swallowed into a false result.
  (is (thrown? _ (= (list 1) (lazy-seq (throw "boom"))))))
