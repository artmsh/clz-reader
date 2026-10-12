;; A lazy-seq body's value is seq'd at realization, as JVM `LazySeq.sval` does
;; with `RT.seq` (clz#435).
;;
;; The defect: the body's value was stored as-is, so a vector/set/string body
;; became ONE element to the printer while `count` walked it — `(cons 0
;; (lazy-seq #{1 2}))` printed (0 #{2 1}) and counted 3. The fix is at the one
;; force point (`lazy_seq.force`), so every consumer below sees the same seq.

(ns lazy-seq-body-seq-test
  (:require [clojure.test :refer [deftest is testing]]))

(defn- thrown-msg [f]
  (try (f) nil (catch Exception e (str e))))

(deftest every-body-shape-reads-as-its-elements
  (doseq [[body expected] [[[1 2] '(1 2)]
                           ['(1 2) '(1 2)]
                           [(cons 1 (lazy-seq [2])) '(1 2)]
                           [#{7} '(7)]
                           [{:a 1} '([:a 1])]
                           [(sorted-map 2 :b 1 :a) '([1 :a] [2 :b])]
                           [(sorted-set 3 1 2) '(1 2 3)]
                           ["ab" (list \a \b)]
                           [(byte-array [1 2]) '(1 2)]
                           [(with-meta [1 2] {:m true}) '(1 2)]]]
    (let [s (lazy-seq body)]
      (testing (pr-str body)
        (is (= (pr-str expected) (pr-str s)))
        (is (= (count expected) (count s)))
        (is (= (first expected) (first s)))
        (is (= (rest expected) (rest s)))
        (is (= (next expected) (next s)))
        (is (seq? (seq s)))
        (is (= (vec expected) (vec s)))
        (is (= (vec expected) (into [] s)))
        (is (= expected s))
        (is (= s expected))
        (is (= (last expected) (nth s (dec (count expected)))))
        (is (= (vec expected) (apply vector s)))))))

(deftest set-body-count-and-print-agree
  ;; The ticket's own witness: printer and counter used to disagree.
  (let [s (cons 0 (lazy-seq #{1 2}))]
    (is (= 3 (count s)))
    (is (= 3 (count (read-string (pr-str s)))))
    (is (= #{0 1 2} (set s)))))

(deftest nested-and-empty-bodies
  (is (= "(1)" (pr-str (lazy-seq (lazy-seq [1])))))
  (is (= '(1) (lazy-seq (lazy-seq (lazy-seq [1])))))
  (let [s (lazy-seq (lazy-seq [1 2]))
        [a b] s]
    (is (= 2 (count s)))
    (is (= 1 (first s)))
    (is (= '(2) (rest s)))
    (is (= [1 2] (vec s)))
    (is (= 2 (nth s 1)))
    (is (seq? (seq s)))
    (is (= [1 2] [a b]))
    (is (= "(1 2)" (pr-str s)))
    (is (= 3 (apply + s))))
  (is (= "()" (pr-str (lazy-seq nil))))
  (is (nil? (seq (lazy-seq nil))))
  (is (= 0 (count (lazy-seq nil))))
  (doseq [empty-body [[] #{} {} "" ()]]
    (let [s (lazy-seq empty-body)]
      (is (= "()" (pr-str s)))
      (is (nil? (seq s)))
      (is (= 0 (count s)))
      (is (= [] (vec s))))))

(deftest destructuring-sees-the-elements
  (let [[a b] (lazy-seq [1 2])
        [c & more] (lazy-seq "xyz")]
    (is (= [1 2] [a b]))
    (is (= \x c))
    (is (= (list \y \z) more))))

(deftest non-seqable-bodies-throw
  (is (re-find #"lazy-seq: integer is not seqable"
               (thrown-msg #(count (lazy-seq 5)))))
  (is (re-find #"not seqable" (thrown-msg #(pr-str (lazy-seq :k)))))
  (testing "transients throw, not read as empty (clz#418)"
    (is (re-find #"lazy-seq: transient_vec is not seqable"
                 (thrown-msg #(first (lazy-seq (transient [1]))))))
    (is (re-find #"not seqable"
                 (thrown-msg #(vec (lazy-seq (transient #{1}))))))))

(deftest body-runs-lazily-and-once
  (let [n (atom 0)
        s (lazy-seq (swap! n inc) [1 2 3])]
    (is (= 0 @n))
    (is (= 3 (count s)))
    (is (= 1 @n))
    (is (= "(1 2 3)" (pr-str s)))
    (is (= [1 2 3] (vec s)))
    (is (= 1 (first s)))
    (is (= 1 @n))))

(deftest cons-body-chains-unchanged
  ;; The common shape (body returns a cons/nil) passes straight through.
  (is (= (range 10) (take 10 (iterate inc 0))))
  (is (= 1500 (count (filter odd? (range 3000)))))
  (is (= '(2 3 4) (map inc [1 2 3]))))

(deftest conj-onto-any-realized-lazy-seq
  ;; conj used to return nil when the lazy seq realized to a cons or a
  ;; nested lazy seq — i.e. for every `map`/`filter` result.
  (is (= '(0 2) (conj (map inc [1]) 0)))
  (is (= '(0 1) (conj (lazy-seq [1]) 0)))
  (is (= '(0 1) (conj (lazy-seq (lazy-seq (list 1))) 0)))
  (is (= '(0) (conj (lazy-seq nil) 0))))

(deftest non-seqable-body-still-runs-once
  ;; clz keeps the body's value when seq-ing it throws; re-access re-throws
  ;; without re-running the body. (JVM answers nil on re-access — deliberate.)
  (let [n (atom 0)
        s (lazy-seq (swap! n inc) 5)]
    (is (re-find #"not seqable" (thrown-msg #(count s))))
    (is (re-find #"not seqable" (thrown-msg #(first s))))
    (is (= 1 @n))))

;; clz#449: `realized?` on a lazy seq answers whether its head node has been
;; forced. Before the fix every lazy seq answered false, so a
;; `(not (realized? …))` laziness assertion passed vacuously.

(deftest lazy-seq-realized-after-forcing
  (let [l (lazy-seq [1])]
    (is (false? (realized? l)))
    (doall l)
    (is (true? (realized? l))))
  (let [l (lazy-seq [1])]
    (first l)
    (is (true? (realized? l))))
  (let [l (lazy-seq [1])]
    (seq l)
    (is (true? (realized? l)))))

(deftest unforced-lazy-seq-did-not-run-its-body
  ;; The counter proves `false` means "body not run", not a blanket answer.
  (let [runs (atom 0)
        l (lazy-seq (swap! runs inc) [1 2])]
    (is (false? (realized? l)))
    (is (= 0 @runs))
    (first l)
    (is (= 1 @runs))
    (is (true? (realized? l)))))

(deftest map-realized-after-doall
  (let [m (map inc [1])]
    (is (false? (realized? m)))
    (doall m)
    (is (true? (realized? m)))))

(deftest empty-lazy-seq-realized-after-forcing
  (let [l (lazy-seq nil)]
    (is (false? (realized? l)))
    (is (nil? (seq l)))
    (is (true? (realized? l)))))

(deftest rest-of-forced-head-is-still-unforced
  ;; Only the head node is forced; the tail is its own lazy seq.
  (let [l (lazy-seq (cons 1 (lazy-seq (cons 2 nil))))]
    (first l)
    (is (true? (realized? l)))
    (is (false? (realized? (rest l))))
    (second l)
    (is (true? (realized? (rest l))))))

(deftest failed-force-is-not-realized
  ;; A body that throws resets the node; a body whose value fails to seq
  ;; caches it (clz#435). Neither is FORCED. (JVM answers true for the
  ;; second: its `fn` is already cleared.)
  (let [l (lazy-seq (throw (ex-info "boom" {})))]
    (is (thrown? Exception (first l)))
    (is (false? (realized? l))))
  (let [l (lazy-seq 5)]
    (is (thrown? Exception (first l)))
    (is (false? (realized? l)))))

(deftest metadata-is-transparent
  (let [l (with-meta (lazy-seq [1]) {:a 1})]
    (is (false? (realized? l)))
    (doall l)
    (is (true? (realized? l)))))

(deftest realized-producer-policy
  (is (true? (realized? (range))))
  (is (true? (realized? (cycle [1 2]))))
  (is (thrown? Exception (realized? (repeat 3 1))))
  (is (thrown? Exception (realized? (repeat 1))))
  (is (thrown? Exception (realized? (cons 1 nil))))
  (is (thrown? Exception (realized? (list 1 2)))))

(deftest nested-body-does-not-seq-inner-cache
  (let [inner (lazy-seq [1 2]) outer (lazy-seq inner)]
    (is (= 1 (first outer)))
    (is (true? (realized? outer)))
    (is (false? (realized? inner)))
    (is (= 1 (first inner)))
    (is (true? (realized? inner)))))

(deftest lazy-shape-contracts
  (is (sequential? (map inc [1])))
  (is (sequential? (cons 1 (lazy-seq [2]))))
  (is (= "(1 2 3)" (str (cons 1 (lazy-seq [2 3])))))
  (is (= '(1 2) (transit/parse (transit/generate (cons 1 (lazy-seq [2]))))))
  (is (= '(1 2 3) (take 3 (sequence (map inc) (range)))))
  (is (= '(1 3 5) (take 3 (eduction (comp (filter even?) (map inc)) (range)))))
  (is (= [0 1 2] (vec (sequence (fn [rf] (fn ([] (rf)) ([r] (rf r))
                  ([r x] (if (= x 2) (reduced (rf r x)) (rf r x))))) (range))))))

(deftest sequence-completes-once-and-keeps-transducer-state
  (let [steps (atom 0) completes (atom 0)
        xf (fn [rf] (fn ([] (rf))
                        ([r] (swap! completes inc) (rf r))
                        ([r x] (swap! steps inc) (rf r x))))
        s (sequence xf (range 4))]
    (is (= 0 @steps))
    (is (= 0 (first s)))
    (is (= 1 @steps))
    (is (= [0 1 2 3] (vec s)))
    (is (= 4 @steps))
    (is (= 1 @completes))
    (is (= [0 1 2 3] (vec s)))
    (is (= 1 @completes))))

(deftest nested-body-failure-clears-forcing-state
  (let [effects (atom 0)
        inner (lazy-seq (swap! effects inc) (throw "nested failure"))
        outer (lazy-seq inner)]
    (is (= "nested failure" (try (first outer) (catch Exception e e))))
    (is (= "nested failure" (try (first outer) (catch Exception e e))))
    (is (= 2 @effects))))

(deftest nested-body-cycle-is-catchable-on-every-force
  (let [a (atom nil) b (atom nil)
        one (lazy-seq @b) two (lazy-seq @a)]
    (reset! a one)
    (reset! b two)
    (is (thrown? Exception (first one)))
    (is (thrown? Exception (first one)))))

(deftest str-atom-releases-lock-before-realizing-nested-values
  (let [a (atom nil)]
    (reset! a [(lazy-seq (reset! a 42) (list 1 2))])
    (is (= "#<Atom [(1 2)]>" (str a)))
    (is (= 42 @a))))
