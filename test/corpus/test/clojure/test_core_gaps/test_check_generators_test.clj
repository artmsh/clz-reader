;; clz#243 — the widened clojure.test.check.generators layer.
;;
;; Covers the generator/combinator inventory ported in from clojure.data.generators
;; and reshaped to test.check's `(fn [rng size] value)` contract. Every assertion
;; runs against a seeded rng so failures are reproducible, and each generator is
;; sampled many times rather than once — a single draw proves almost nothing about
;; a random source.
(ns test-check-generators-test
  (:require [clojure.test :refer [deftest is]]
            [clojure.test.check :as chk]
            [clojure.test.check.generators :as gen]
            [clojure.test.check.properties :as prop]))

(defn- samples
  "n values drawn from generator `g` at `size`, from a freshly seeded rng."
  [g size n]
  (let [rng (atom 20260905)]
    (map (fn [_] (g rng size)) (range n))))

;; --- the four pre-existing generators keep their contract --------------------

(deftest legacy-generators-unchanged
  (is (every? (fn [n] (and (<= -50 n) (<= n 50))) (samples gen/int 50 200)))
  (is (every? pos? (samples gen/s-pos-int 50 200)))
  (is (every? (fn [n] (not (neg? n))) (samples gen/nat 50 200)))
  (is (every? (fn [b] (or (true? b) (false? b))) (samples gen/boolean 50 200))))

;; --- integer generators ------------------------------------------------------

(deftest integer-generators-respect-their-ranges
  (is (every? (fn [n] (and (<= -30 n) (<= n 30))) (samples gen/small-integer 30 200)))
  (is (every? (fn [n] (and (<= 0 n) (<= n 30))) (samples gen/pos-int 30 200)))
  (is (every? (fn [n] (and (<= -30 n) (<= n 0))) (samples gen/neg-int 30 200)))
  (is (every? neg? (samples gen/s-neg-int 30 200))))

(deftest large-integer-escapes-the-size-bound
  ;; The point of large-integer is that it ignores `size` — a size of 3 must not
  ;; confine it to [-3, 3].
  (let [vs (samples gen/large-integer 3 200)]
    (is (every? integer? vs))
    (is (some (fn [n] (> n 4294967296)) vs))
    (is (some (fn [n] (< n -4294967296)) vs))))

(deftest double-generator-stays-in-range-and-is-fractional
  (let [vs (samples gen/double 10 200)]
    (is (every? (fn [d] (and (<= -10.0 d) (<= d 10.0))) vs))
    (is (some (fn [d] (not (= d (int d)))) vs))))

;; --- characters and strings --------------------------------------------------

(deftest char-and-string-generators
  (is (every? char? (samples gen/char 10 100)))
  (is (every? (fn [c] (and (<= 32 (int c)) (<= (int c) 126))) (samples gen/char 10 100)))
  (is (every? char? (samples gen/char-alpha 10 100)))
  (is (every? char? (samples gen/char-alphanumeric 10 100)))
  (let [ss (samples gen/string 12 200)]
    (is (every? string? ss))
    (is (every? (fn [s] (<= (count s) 12)) ss))
    (is (every? (fn [s] (re-matches #"[a-zA-Z0-9]*" s)) ss))
    ;; not vacuously all-empty
    (is (some (fn [s] (> (count s) 0)) ss))))

(deftest ident-generators
  (is (every? keyword? (samples gen/keyword 10 100)))
  (is (every? symbol? (samples gen/symbol 10 100)))
  ;; names start with a letter, so they read back as real idents
  (is (every? (fn [k] (re-matches #"[a-zA-Z][a-zA-Z0-9]*" (name k)))
              (samples gen/keyword 10 100))))

;; --- core combinators --------------------------------------------------------

(deftest return-is-constant
  (is (every? (fn [v] (= v :fixed)) (samples (gen/return :fixed) 10 20))))

(deftest fmap-maps-over-the-draw
  (is (every? odd? (samples (gen/fmap (fn [n] (+ 1 (* 2 n))) gen/nat) 20 100))))

(deftest bind-feeds-the-drawn-value-into-the-next-generator
  ;; length is drawn first, then used as the vector's exact length
  (let [g (gen/bind gen/s-pos-int (fn [n] (gen/fmap (fn [v] [n v]) (gen/vector gen/nat n))))]
    (is (every? (fn [pair] (= (nth pair 0) (count (nth pair 1))))
                (samples g 8 100)))))

(deftest such-that-filters-and-refuses-to-give-up-quietly
  (is (every? even? (samples (gen/such-that even? gen/nat) 20 100)))
  ;; An unsatisfiable predicate must throw, not return a value that fails it.
  (let [g (gen/such-that (fn [n] (< n 0)) gen/nat 5)
        rng (atom 1)]
    (is (thrown? Exception (g rng 10)))))

(deftest sized-and-resize
  (is (= [7 7 7] (into [] (samples (gen/sized (fn [s] (gen/return s))) 7 3))))
  (is (every? (fn [n] (<= n 3)) (samples (gen/resize 3 gen/nat) 1000 100))))

;; --- choice ------------------------------------------------------------------

(deftest choose-is-inclusive-on-both-ends
  (let [vs (samples (gen/choose 5 9) 100 300)]
    (is (every? (fn [n] (and (<= 5 n) (<= n 9))) vs))
    (is (contains? (set vs) 5))
    (is (contains? (set vs) 9))))

(deftest elements-picks-from-the-collection
  (let [vs (samples (gen/elements [:a :b :c]) 10 200)]
    (is (every? (fn [v] (contains? #{:a :b :c} v)) vs))
    (is (= #{:a :b :c} (set vs))))
  ;; unindexed collections work too — the coll is vectorised at construction
  (is (= #{:x :y} (set (samples (gen/elements #{:x :y}) 10 200))))
  (is (= #{1 2 3} (set (samples (gen/elements (range 1 4)) 10 200)))))

(deftest one-of-draws-from-every-branch
  (let [vs (samples (gen/one-of [(gen/return :left) (gen/return :right)]) 10 200)]
    (is (= #{:left :right} (set vs)))))

(deftest degenerate-choices-are-refused-at-construction
  ;; Each of these used to fail silently or hang: an empty `elements` returned
  ;; nil, an empty `one-of` produced a nil generator, and a zero total weight
  ;; walked `pick-weighted` off the end of the vector forever.
  (is (thrown? Exception (gen/elements [])))
  (is (thrown? Exception (gen/one-of [])))
  (is (thrown? Exception (gen/frequency [])))
  (is (thrown? Exception (gen/frequency [[0 (gen/return :a)] [0 (gen/return :b)]]))))

(deftest choose-spans-wider-than-2-30
  ;; A span above 2^30 must not truncate to the low 2^30.
  (let [vs (samples (gen/choose 0 4000000000) 10 200)]
    (is (every? (fn [n] (and (<= 0 n) (<= n 4000000000))) vs))
    (is (some (fn [n] (> n 1073741824)) vs))))

(deftest frequency-honours-the-weights
  (let [vs (samples (gen/frequency [[9 (gen/return :common)] [1 (gen/return :rare)]]) 10 400)
        commons (count (filter (fn [v] (= v :common)) vs))]
    (is (= #{:common :rare} (set vs)))
    ;; 90% expected; a very loose bound keeps this deterministic-seed-proof
    (is (> commons 280))))

;; --- collections -------------------------------------------------------------

(deftest vector-arities
  (is (every? (fn [v] (and (vector? v) (<= (count v) 6))) (samples (gen/vector gen/nat) 6 100)))
  (is (every? (fn [v] (= 4 (count v))) (samples (gen/vector gen/nat 4) 6 100)))
  (is (every? (fn [v] (and (<= 2 (count v)) (<= (count v) 5)))
              (samples (gen/vector gen/nat 2 5) 6 100))))

(deftest list-set-map-hash-map-tuple
  (is (every? seq? (samples (gen/list gen/nat) 5 50)))
  (is (every? set? (samples (gen/set gen/nat) 5 50)))
  (let [ms (samples (gen/map gen/keyword gen/nat) 5 50)]
    (is (every? map? ms))
    (is (every? (fn [m] (every? keyword? (keys m))) ms))
    (is (some (fn [m] (> (count m) 0)) ms)))
  (let [ms (samples (gen/hash-map :a gen/nat :b gen/boolean) 5 50)]
    (is (every? (fn [m] (= #{:a :b} (set (keys m)))) ms))
    (is (every? (fn [m] (integer? (:a m))) ms))
    (is (every? (fn [m] (or (true? (:b m)) (false? (:b m)))) ms)))
  (let [ts (samples (gen/tuple gen/nat gen/boolean gen/keyword) 5 50)]
    (is (every? (fn [t] (= 3 (count t))) ts))
    (is (every? (fn [t] (integer? (nth t 0))) ts))
    (is (every? (fn [t] (keyword? (nth t 2))) ts))))

(deftest not-empty-never-yields-an-empty-collection
  (is (every? (fn [v] (> (count v) 0)) (samples (gen/not-empty (gen/vector gen/nat)) 4 100))))

(deftest shuffle-produces-permutations
  (let [vs (samples (gen/shuffle [1 2 3 4 5]) 10 100)]
    (is (every? (fn [v] (= #{1 2 3 4 5} (set v))) vs))
    (is (every? (fn [v] (= 5 (count v))) vs))
    ;; and it actually shuffles — not every draw is the identity
    (is (some (fn [v] (not (= [1 2 3 4 5] v))) vs))))

;; --- composite ---------------------------------------------------------------

(deftest simple-type-and-any-cover-several-kinds
  (let [vs (samples gen/simple-type 6 300)]
    (is (some integer? vs))
    (is (some string? vs))
    (is (some keyword? vs)))
  (let [vs (samples gen/any 4 300)]
    (is (some coll? vs))
    (is (some (fn [v] (not (coll? v))) vs))))

;; --- end to end through quick-check ------------------------------------------

(deftest quick-check-drives-the-new-combinators
  ;; The example the ticket names: sorting a generated vector preserves length
  ;; and yields a non-decreasing seq.
  (let [res (chk/quick-check 200 (prop/for-all [v (gen/vector gen/small-integer)]
                                   (let [s (sort v)]
                                     (and (= (count v) (count s))
                                          (or (empty? s) (apply <= s))))))]
    (is (:pass? res))
    (is (:result res))))

(deftest quick-check-still-reports-failures-through-a-combinator
  (let [res (chk/quick-check 200 (prop/for-all [v (gen/not-empty (gen/vector gen/s-pos-int))]
                                   (empty? v)))]
    (is (not (:pass? res)))
    (is (not (:result res)))
    (is (contains? res :fail))))

(deftest for-all-star-is-a-property-too
  (let [res (chk/quick-check 200 (prop/for-all* [gen/nat gen/nat]
                                                (fn [a b] (= (+ a b) (+ b a)))))]
    (is (:pass? res)))
  (let [res (chk/quick-check 200 (prop/for-all* [gen/s-pos-int] (fn [n] (neg? n))))]
    (is (not (:pass? res)))
    (is (contains? res :fail))))

(deftest public-sampling-entry-points
  (is (= 10 (count (gen/sample gen/int))))
  (is (= [] (gen/sample gen/int 0 9)))
  (is (= (gen/sample gen/int 20 975) (gen/sample gen/int 20 975)))
  (is (= (gen/generate gen/int 30 57) (gen/generate gen/int 30 57)))
  (is (= 0 (gen/generate gen/int 0 57)))
  (is (thrown? Exception (gen/generate gen/int -1)))
  (is (thrown? Exception (gen/generate gen/int 1 "bad")))
  (is (thrown? Exception (gen/sample gen/int -1)))
  (is (thrown? Exception (gen/sample 1 1))))
