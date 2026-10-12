;; Regression tests for threading-macro metadata preservation + the supporting
;; fixes (core.clj ->/->>, runtime metadata-transparency, macroexpand-1 cross-ns
;; macro resolution, constantly). Mirrors vendor test_clojure/macros.clj's
;; ->metadata-test/->>metadata-test but is self-contained so the proof survives
;; even if the vendor file is later trimmed.
(ns macros-metadata-test
  (:require [clojure.test :refer [deftest is testing]]))

(deftest metadata-is-transparent-to-type-checks
  (testing "with-meta on a list is still a list/seq/coll"
    (let [l (with-meta '(a b c) {:k 1})]
      (is (list? l))
      (is (seq? l))
      (is (coll? l))
      (is (= {:k 1} (meta l)))))
  (testing "seq accessors see through the meta wrapper"
    (let [l (with-meta '(a b c) {:k 1})]
      (is (= 'a (first l)))
      (is (= '(b c) (rest l)))
      (is (= 'b (second l)))
      (is (= 3 (count l)))))
  (testing "with-meta on vector/map keeps its type"
    (is (vector? (with-meta [1 2] {:k 1})))
    (is (map? (with-meta {:a 1} {:k 1})))))

(deftest thread-first-preserves-step-metadata
  (let [a (with-meta 'a {:foo :bar})
        b (with-meta '(b c d) {:bar :baz})
        e (with-meta 'e {:baz :quux})
        expanded (macroexpand-1 (list '-> a b e))]
    (is (= expanded '(e (b a c d))))
    (is (= {:baz :quux} (meta (first expanded))))
    (is (= {:bar :baz} (meta (second expanded))))
    (is (= {:foo :bar} (meta (second (second expanded)))))))

(deftest thread-last-preserves-step-metadata
  (let [a (with-meta 'a {:foo :bar})
        b (with-meta '(b c d) {:bar :baz})
        e (with-meta 'e {:baz :quux})
        expanded (macroexpand-1 (list '->> a b e))]
    (is (= expanded '(e (b c d a))))
    (is (= {:baz :quux} (meta (first expanded))))
    (is (= {:bar :baz} (meta (second expanded))))
    (is (= {:foo :bar} (meta (last (second expanded)))))))

(deftest trivial-single-arg-thread-keeps-metadata
  (let [m {:hardy :har :har :-D}]
    (is (= m (meta (macroexpand-1 (list '-> (with-meta 'quoted-symbol m))))))
    (is (= m (meta (macroexpand-1 (list '->> (with-meta 'quoted-symbol m))))))))

(deftest macroexpand-resolves-syntax-quoted-core-macro
  ;; `-> auto-qualifies to the current ns; macroexpand-1 must still resolve it
  ;; to the core -> macro (it falls back to user/clz.core).
  (is (= '(b a) (macroexpand-1 (list `-> 'a 'b)))))

(deftest threading-still-compiles-and-runs
  (is (= -1 (-> 1 (- 2))))
  (is (= 1 (->> 1 (- 2))))
  (is (= {:a 1 :b 2} (-> {} (assoc :a 1) (assoc :b 2)))))

(deftest constantly-is-defined
  (is (= 42 ((constantly 42))))
  (is (= 42 ((constantly 42) 1 2 3))))

(deftest conditional-threading-evaluates-once
  (let [events (atom [])]
    (is (= 2 (cond-> (do (swap! events conj :value) 1)
                    (do (swap! events conj :false) false) inc
                    (do (swap! events conj :true) true) inc)))
    (is (= [:value :false :true] @events)))
  (let [events (atom [])]
    (is (= [2 1] (cond->> (do (swap! events conj :value) [1])
                         (do (swap! events conj :false) false) (concat [0])
                         (do (swap! events conj :true) true) (concat [2]))))
    (is (= [:value :false :true] @events))))
(deftest threading-siblings-evaluate-once
  (let [n (atom 0)]
    (is (= 2 (some-> (do (swap! n inc) 1) inc)))
    (is (= 1 @n))
    (is (= 3 (some->> (do (swap! n inc) 1) (+ 2))))
    (is (= 2 @n))
    (is (= 4 (as-> (do (swap! n inc) 1) x (+ x x) (+ x x))))
    (is (= 3 @n))
    (is (= n (doto n (swap! inc))))
    (is (= 4 @n))))
(deftest nested-conditional-threading-expansion
  (let [form (reduce (fn [acc _] (list 'cond-> acc true 'inc)) 1 (range 16))]
    (is (= 17 (eval form)))
    (is (< (count (pr-str (macroexpand form))) 1500))))
