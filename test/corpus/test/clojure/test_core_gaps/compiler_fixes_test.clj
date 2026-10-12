;; Regression tests for compiler/runtime fixes made while bringing the
;; clojure-test-suite up. Each `deftest` pins a specific bug that previously
;; crashed the VM ("Cannot call X as a function" / integer-overflow panic) or
;; produced a wrong result. These are exercised nowhere else in the symlinked
;; suite (the vendor files that triggered them aren't fully green), so this file
;; locks them in.
(ns compiler-fixes-test
  (:require [clojure.test :refer [deftest is testing]]
            [clojure.set :as set]
            [clojure.walk :as walk]))

;; --- loop in non-tail / argument position (operand-stack slide) ---
(deftest loop-in-argument-position
  (is (nil? (loop [x nil] nil)))
  (is (= "5" (str (loop [x 5] x))))
  (is (= 8 (+ 1 (loop [x 5] x) 2)))
  (is (= "3" (str (loop [x 0] (if (< x 3) (recur (inc x)) x)))))
  (is (= [1 2] (vector (loop [a 1] a) (loop [b 2] b))))
  ;; tail-position recur still accumulates correctly
  (is (= 10 (loop [x 0 acc 0] (if (< x 5) (recur (inc x) (+ acc x)) acc)))))

;; --- nested binding form as a let value, in argument position (slot_floor) ---
(deftest nested-binding-in-argument-position
  (is (false? (nil? (let [v1 (let [v0 1] v0)] v1))))
  (is (= "3" (str (let [a (let [b (let [c 3] c)] b)] a))))
  (is (true? (nil? (let [x (let [y 1] y) z (let [w 2] w)] (if (= x 1) nil z))))))

;; --- threading macros expanding to nested lets, in argument position ---
(deftest threading-macros-in-argument-position
  (let [cn (constantly nil)]
    (is (nil? (some-> 1 cn (- 2))))
    (is (nil? (some->> 1 cn (- 2))))
    (is (= -1 (some-> 1 (- 2))))
    (is (nil? (some-> nil)))
    (is (= 0 (some-> 0)))))

;; --- threading-loop-recur (loop body containing as->/some->/cond->) ---
(deftest threading-loop-recur
  (is (nil? (loop [] (as-> 0 x (when-not (zero? x) (recur))))))
  (is (nil? (loop [x nil] (some-> x recur))))
  (is (= 0 (loop [x 0] (cond-> x false recur)))))

;; --- recur from let body must not leak stack slots ---
(deftest recur-from-let-body-does-not-grow-stack
  (is (= 12497500
         (loop [i 0 acc 0]
           (if (< i 5000)
             (let [i2 (inc i)
                   acc2 (+ acc i)]
               (recur i2 acc2))
             acc))))
  (is (= 5000
         (loop [i 0]
           (if (< i 5000)
             (let [a (inc i)
                   b (inc a)
                   c (inc b)
                   d (inc c)]
               (recur a))
             i)))))

;; --- :syms map destructuring ---
(deftest syms-destructure
  (let [{:syms [a b]} {'a 1 'b 2}]
    (is (= [1 2] [a b]))))

;; --- arity mismatch is catchable ---
(deftest arity-mismatch-catchable
  (is (= :caught (try (set/intersection) (catch Exception e :caught))))
  (let [f (fn ([a] a))]
    (is (= :caught (try (f) (catch Exception e :caught))))))

;; --- variadic dissoc / assoc ---
(deftest variadic-assoc-dissoc
  (is (= {:c 3} (dissoc {:a 1 :b 2 :c 3} :a :b)))
  (is (= {:a 1 :b 2} (assoc {} :a 1 :b 2)))
  (is (= [:a 0 :c] (assoc [0 0 0] 0 :a 2 :c))))

;; --- keyword as a function via apply / HOFs ---
(deftest keyword-as-function
  (is (= 1 (apply :a [{:a 1}])))
  (is (= [1 2] ((juxt :a :b) {:a 1 :b 2})))
  (is (= [1 2] (mapv :a [{:a 1} {:a 2}]))))

(deftest map-indexed-transducer
  (is (= [[0 :a] [1 :b]]
         (into [] (map-indexed vector) [:a :b]))))

(deftest cat-transducer
  (is (= [1 2 3] (into [] cat [[1 2] [3]]))))

(deftest drop-while-transducer
  (is (= [2 3] (into [] (drop-while #(= 1 %)) [1 1 2 3]))))

(deftest take-while-transducer
  (is (= [1 2] (into [] (take-while #(< % 3)) [1 2 3 4]))))

(deftest into-map-merges-map-elements
  (is (= {:a 1 :b 2} (into {} [{:a 1} {:b 2}]))))

(deftest namespace-munge-path-form
  (is (= "lint_test.path" (namespace-munge "lint-test.path"))))

(deftest special-symbol-predicate
  (is (special-symbol? 'if))
  (is (special-symbol? 'let*))
  (is (special-symbol? (with-meta 'def {:tag 'String})))
  (is (not (special-symbol? 'ordinary-symbol))))

(deftest case-matches-metadata-wrapped-symbols
  (is (= :hit (case (with-meta 'defn {:tag 'String})
                defn :hit
                :other))))

(deftest assoc-preserves-metadata-wrapped-map-shape
  (let [node (with-meta {:children [1]} {:row 1})
        updated (assoc node :id :added)]
    (is (= :added (:id updated)))
    (is (= {:row 1} (meta updated)))))

(deftest dissoc-preserves-metadata-wrapped-map-shape
  (let [node (with-meta {:children [1] :id :added} {:row 1})
        updated (dissoc node :id)]
    (is (nil? (:id updated)))
    (is (= {:row 1} (meta updated)))))

(deftest contains-unpacks-metadata-wrapped-collections
  (is (contains? (with-meta #{1 2} {:row 1}) 2)))

(deftest protocol-dispatch-through-record-metadata
  (is (= 'TaggedRecord
         (clz-type-of (with-meta {:clz/type 'TaggedRecord} {:row 1})))))

;; --- metadata-carrying collections iterate (meta wrapper unwrap) ---
(deftest meta-collection-iteration
  (let [m (with-meta {:a 1 :b 2} {:has :meta})]
    (is (= 2 (count m)))
    (is (= {:a 2 :b 3} (reduce (fn [acc [k v]] (assoc acc k (inc v))) {} m)))
    (is (= {:has :meta} (meta (update-vals m inc))))))

;; --- set printing shows elements (not #{...}) ---
(deftest set-printing
  (is (= "#{1}" (pr-str #{1})))
  (is (= 3 (count (read-string (pr-str #{1 2 3}))))))

;; --- conj a pair / map onto a map ---
(deftest conj-onto-map
  (is (= {:a 1} (conj {} [:a 1])))
  (is (= {:a 1 :b 2 :c 3} (conj {:a 1} {:b 2 :c 3})))
  (is (= {:a 1} (conj {:a 1} nil))))

;; --- vec accepts any seqable ---
(deftest vec-of-seqables
  (is (= [[:a 1]] (vec {:a 1})))
  (is (= 3 (count (vec #{1 2 3})))))

;; --- clojure.set core operations ---
(deftest clojure-set-ops
  (is (= #{1 2 3} (set/union #{1} #{2 3})))
  (is (= #{2} (set/intersection #{1 2} #{2 3})))
  (is (= #{1} (set/difference #{1 2} #{2})))
  (is (set/subset? #{1} #{1 2}))
  (is (= {1 :a 2 :b} (set/map-invert {:a 1 :b 2}))))

;; --- clojure.walk behaviors (the defrecord-dependent vendor test is excluded) ---
(deftest clojure-walk-ops
  (is (= [:b {:b :b} (list 3 :c :b)]
         (walk/prewalk-replace {:a :b} [:a {:a :a} (list 3 :c :a)])))
  (is (= [:b {:b :b} (list 3 :c :b)]
         (walk/postwalk-replace {:a :b} [:a {:a :a} (list 3 :c :a)])))
  (is (= {"a" 1 nil {"b" 2 "c" 3} "d" 4}
         (walk/stringify-keys {:a 1, nil {:b 2 :c 3}, :d 4}))))

;; --- clz#121: let slot_floor leaked into nested fn contexts (macro-expanded defn) ---
;; defn- expands via syntax-quote -> legacy compileLet path. Before the fix,
;; slot_floor was a Compiler-wide field: the outer let's floor stayed set while a
;; nested lambda compiled, so the lambda's destructure binds were clamped to the
;; OUTER function's floor and landed (floor - natural-slot) slots too high.
;; With 2 params floor=2 shifts binds +1; 3 params shifts +2; 1 param coincides
;; with the natural slot and never misbehaved (kept as a control).

(defn- f121-2p [t p]
  (let [e [[1 2 3] [4 5 6]]]
    (vec (keep (fn [[a _ c]] [(p c) a]) e))))

(defn- f121-probe [t p]
  (let [e [[10 20 30]]]
    (vec (keep (fn [[a b c]] {:a a :b b :c c :p p :t t}) e))))

(defn- f121-3p [x t p]
  (let [e [[1 2 3]]]
    (vec (keep (fn [[a _ c]] [(p c) a]) e))))

(defn- f121-1p [p]
  (let [e [[1 2 3] [4 5 6]]]
    (vec (keep (fn [[a _ c]] [(p c) a]) e))))

(defmacro defn121 [name & decls] `(defn ~name ~@decls))

(defn121 f121-custom [t p]
  (let [e [[1 2 3] [4 5 6]]]
    (vec (keep (fn [[a _ c]] [(p c) a]) e))))

(def ^:private f121-schema
  {"provider_settings"
   {:columns [[:id            :integer {:pk true}]
              [:config_json   :text    {:json? true}]
              [:auth_json     :text    {:json? true}]
              [:metadata_json :text    {:json? true}]]}})

(defn- f121-cols-where [table pred]
  (let [entry (get f121-schema table)]
    (set (keep (fn [[col-kw _ opts]] (when (pred opts) col-kw))
               (:columns entry)))))

(deftest macro-expanded-defn-destructuring-lambda-in-let
  ;; 2 params: binds shifted +1 before the fix
  (is (= [["3" 1] ["6" 4]] (f121-2p "IGNORED" str)))
  ;; exact bind probe: every destructured bind and both captures
  (is (= [{:a 10 :b 20 :c 30 :p :P :t :T}] (f121-probe :T :P)))
  ;; 3 params: binds shifted +2 before the fix
  (is (= [["3" 1]] (f121-3p 0 "IGNORED" str)))
  ;; 1 param control: floor == natural slot, worked before the fix
  (is (= [["3" 1] ["6" 4]] (f121-1p str)))
  ;; any syntax-quote passthrough macro hits the same path — not defn- specific
  (is (= [["3" 1] ["6" 4]] (f121-custom "IGNORED" str))))

(deftest macro-expanded-cols-where-shape
  ;; the auto-reg schema.clj incident shape (clz#121 real-world trigger)
  (is (= #{:config_json :auth_json :metadata_json}
         (f121-cols-where "provider_settings" (fn [o] (:json? o)))))
  (is (= #{} (f121-cols-where "missing-table" (fn [o] (:json? o))))))

(defn- f121-map-destr [t p]
  (let [e [{:k 1 :v {:json? true}} {:k 2 :v {}}]]
    (vec (keep (fn [{:keys [k v]}] (when (p v) k)) e))))

(defn- f121-let-destr [t p]
  (let [{:keys [columns]} {:columns [[1 2 3] [4 5 6]]}]
    (vec (keep (fn [[a _ c]] [(p c) a]) columns))))

(defn- f121-multi-arity [t p]
  (let [e [[1 2 3] [4 5 6]]]
    (vec (keep (fn ([[a _ c]] [(p c) a])) e))))

(deftest macro-expanded-defn-destructuring-breadth
  ;; map-destructure fn params inside the macro-expanded let
  (is (= [1] (f121-map-destr "IGNORED" (fn [o] (:json? o)))))
  ;; destructuring in the let bindings themselves + nested destructuring fn
  (is (= [["3" 1] ["6" 4]] (f121-let-destr "IGNORED" str)))
  ;; multi-arity lambda goes through legacy compileMultiFn's destructure clamp
  (is (= [["3" 1] ["6" 4]] (f121-multi-arity "IGNORED" str))))
