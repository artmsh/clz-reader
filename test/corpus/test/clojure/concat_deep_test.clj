;; concat over many args, laziness, and native-stack depth (clz#433).
;;
;; `concat` was a left fold of a 2-arg lazy concat, so realizing an N-arg
;; concat forced N nested lazy seqs through N native VM re-entries:
;;
;;   (count (apply concat (range 5000)))              ; SEGV
;;   (count (apply concat (map vector (range 5000)))) ; SEGV
;;   (count (apply concat (range 50)))                ; => 0, integers read as empty
;;
;; It is now one iterative lazy walk over a seq of colls, and a re-entry
;; chain too deep for the native stack throws instead of crashing.

(ns concat-deep-test
  (:require [clojure.test :refer [deftest is]]))

(deftest concat-many-args
  (is (= 5000 (count (apply concat (map vector (range 5000))))))
  (is (= (range 1000) (apply concat (map vector (range 1000)))))
  (is (= 5000 (count (apply concat (repeat 5000 [1])))))
  ;; Long runs of empty/nil args are skipped without nesting.
  (is (= [1 2] (apply concat (concat [[1]] (repeat 5000 nil) (repeat 5000 []) [[2]])))))

(deftest concat-values
  (is (= '() (concat)))
  (is (= '() (concat nil)))
  (is (= [1 2 3 4] (concat [1 2] '(3) nil [4])))
  (is (= [\a \b [:k 1]] (concat "ab" {:k 1})))
  (is (seq? (concat [1]))))

(deftest concat-non-seqable-throws
  (is (thrown? Exception (doall (concat [1] 5))))
  (is (thrown? Exception (count (apply concat (range 50)))))
  (is (thrown? Exception (count (apply concat (range 5000)))))
  (is (= "concat: integer is not seqable"
         (try (doall (concat [1] 5)) (catch Exception e e))))
  ;; Transients are not seqable (clz#418): no silent empty.
  (is (thrown? Exception (doall (concat [1] (transient [2]))))))

(defn- counting-seq
  "A lazy seq of xs that bumps `hits` when its head is realized."
  [hits xs]
  (lazy-seq (swap! hits inc) (seq xs)))

(deftest concat-is-lazy-per-arg
  (let [hits (atom 0)
        c (concat (counting-seq hits [1 2]) (counting-seq hits [3]) (counting-seq hits [4]))]
    (is (= 0 @hits))
    (is (= 1 (first c)))
    (is (= 1 @hits))
    (is (= [1 2 3] (take 3 c)))
    (is (= 2 @hits))
    (is (= [1 2 3 4] (vec c)))
    (is (= 3 @hits))))

(deftest concat-infinite
  ;; Infinite colls as direct args. (`apply` over a lazy tail: see
  ;; apply-concat-* below, clz#450.)
  (is (= [1 2 3 4 5] (take 5 (concat [1 2] (range 3 1000000000)))))
  (is (= [1 1 1 2] (take 4 (concat (repeat 3 1) (range 2 1000000000) (range)))))
  (is (= [0 1 2] (take 3 (concat (range) [:never])))))

(deftest apply-rest-stays-a-realized-list
  ;; A lazy/cons tail spreads whole: the rest param is a finished list.
  (is (= "(2 3)" (apply (fn [& r] (str r)) (map inc [1 2]))))
  (is (true? (apply (fn [& r] (sequential? r)) (range 3))))
  (is (= [1 2 3] (apply (fn [a & r] (cons a r)) (concat [1] [2 3])))))

(deftest mapcat-and-flatten-deep
  (is (= 5000 (count (mapcat vector (range 5000)))))
  (is (= [0 0 1 1] (take 4 (mapcat (fn [x] [x x]) (range)))))
  (is (= 0 (count (mapcat (fn [_] []) (range 5000)))))
  (is (= 5000 (count (flatten (reduce (fn [a x] [a x]) [] (range 5000))))))
  (is (= [1 2 3 4 5 6] (flatten [1 [2 [3 [4]] 5] (list 6)])))
  (is (= '() (flatten 5)))
  (is (= [:a 1 2] (flatten {:a [1 2]}))))

;; Left-nested concat is inherently native-recursive (JVM Clojure
;; StackOverflows on it too); past the native stack it must throw, catchably.
(deftest nested-concat-overflow-is-catchable
  (is (= 200 (count (reduce concat [] (map vector (range 200))))))
  (is (re-find #"StackOverflowError"
               (try (count (reduce concat [] (map vector (range 20000))))
                    (catch Exception e e)))))

;; clz#450: `(apply concat … tail)` hands concat a lazy/cons tail unrealized
;; (head forced, as JVM `apply` seqs it), on both `apply` dispatches: the
;; `.call_apply` opcode (apply by name) and `builtinApply` (apply as a value).
;; Counters over a long finite tail, not infinite seqs: a regression fails
;; here instead of hanging the suite. Exactly one element is realized at
;; apply; consuming adds concat's own one-coll lookahead, hence `< 10`.

(defn- counting-colls
  "A lazy seq of n one-element vectors [0] [1] …; bumps `hits` per element."
  [hits n]
  (map (fn [x] (swap! hits inc) [x]) (range n)))

(deftest apply-concat-leaves-tail-unrealized
  (let [hits (atom 0)
        c (apply concat (counting-colls hits 100000))]
    (is (<= @hits 1))
    (is (= [0 1 2] (take 3 c)))
    (is (< @hits 10)))
  ;; Leading args go in front of the unrealized tail.
  (let [hits (atom 0)
        c (apply concat [:a] [:b] (counting-colls hits 100000))]
    (is (<= @hits 1))
    (is (= [:a :b 0] (take 3 c)))
    (is (< @hits 10))))

(deftest apply-concat-as-a-value-leaves-tail-unrealized
  (let [hits (atom 0)
        ap apply
        c (ap concat (counting-colls hits 100000))]
    (is (<= @hits 1))
    (is (= [0 1] (take 2 c))))
  (let [hits (atom 0)
        c (apply apply concat [(counting-colls hits 100000)])]
    (is (<= @hits 1))
    (is (= [0 1] (take 2 c)))))

(deftest apply-concat-callee-shapes
  ;; Var and qualified callees resolve to the same fn.
  (let [hits (atom 0)]
    (is (= [0] (take 1 (apply #'concat (counting-colls hits 100000)))))
    (is (= [0] (take 1 (apply clojure.core/concat (counting-colls hits 100000)))))
    (is (< @hits 10)))
  ;; A meta-wrapped tail is still a lazy tail.
  (let [hits (atom 0)]
    (is (= [0] (take 1 (apply concat (with-meta (counting-colls hits 100000) {:m 1})))))
    (is (< @hits 10)))
  ;; A redefined concat is an ordinary variadic fn: the tail spreads whole.
  (is (= 3 (with-redefs [concat (fn [& cs] (count cs))]
             (apply concat (map vector [1 2 3]))))))

(deftest apply-concat-hook-keeps-caller-state
  ;; The opcode arm rewrites [concat lead… tail] into [hook fixed… rest]:
  ;; operands, locals and loop state around it must survive.
  (let [hits (atom 0)]
    (is (= [3 :after] [(+ 1 (count (take 2 (apply concat [:a] (counting-colls hits 100000))))) :after]))
    (is (= [[1 2 0] [9 2 0]]
           (let [f (fn [x] (let [y 2] (vec (take 3 (apply concat [x y] (counting-colls hits 100000))))))]
             [(f 1) (f 9)])))
    (is (= [0 1 2] (loop [i 0 acc []]
                     (if (= i 3) acc
                         (recur (inc i) (conj acc (first (apply concat [i] (counting-colls hits 100000)))))))))
    (is (< @hits 20)))
  ;; A throw while forcing the tail's head keeps its ex-data on both arms.
  (let [boom (map (fn [_] (throw (ex-info "boom" {:k 1}))) [1])
        ap apply]
    (is (= {:k 1} (try (apply concat boom) (catch Exception e (ex-data e)))))
    (is (= {:k 1} (try (ap concat boom) (catch Exception e (ex-data e)))))))

(deftest apply-concat-finite-tails-unchanged
  (is (= [1 2 3] (apply concat (map vector [1 2 3]))))
  (is (= [1 2 3] (apply concat [[1] [2] [3]])))
  (is (= [1 2 3] (apply concat '([1] [2 3]))))
  (is (= [:a 1] (apply concat {:a 1})))
  (is (= [1] (apply concat #{[1]})))
  (is (= [\a \b \c] (apply concat ["ab" "c"])))
  (is (= [1 2 3] (apply concat [1] (cons [2] (lazy-seq [[3]])))))
  (is (= '() (apply concat (lazy-seq nil))))
  (is (seq? (apply concat (lazy-seq nil))))
  (is (= 5000 (count (let [ap apply] (ap concat (map vector (range 5000)))))))
  ;; Errors keep their timing: a non-seqable tail at apply, a throwing first
  ;; element at apply (its head is forced), a non-seqable element on walk.
  (is (thrown? Exception (apply concat 5)))
  (is (thrown? Exception (let [ap apply] (ap concat 5))))
  (is (= :at-apply (try (apply concat (map (fn [_] (throw (ex-info "boom" {}))) [1]))
                        (catch Exception e :at-apply))))
  (is (thrown? Exception (doall (apply concat (map identity [1 2]))))))

(deftest apply-user-rest-preserves-sequence-semantics
  ;; User variadic callees receive lazy rest tails without losing sequence
  ;; behavior, destructuring, or serialization.
  (is (= [2 '(3 4)] (apply (fn [a & more] [a more]) (map inc [1 2 3]))))
  (is (= 10 (apply (fn [& r] (count r)) (map inc (range 10)))))
  (is (true? (apply (fn [& r] (seq? r)) (map inc [1 2]))))
  (is (= 1 (apply (fn [& {:keys [a]}] a) (concat [:a] [1]))))
  (is (= "[\"~#list\",[2,3]]" (apply (fn [& r] (transit/generate r)) (map inc [1 2]))))
  (is (= '([:a 1]) (apply (fn [& r] r) {:a 1})))
  (is (= '(1) (apply (fn [& r] r) #{1})))
  (is (= '(\a \b) (apply (fn [& r] r) "ab")))
  (is (= 5 (apply + (map inc [1 2]))))
  (is (= "23" (apply str (map inc [1 2])))))
