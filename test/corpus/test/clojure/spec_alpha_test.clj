(ns clojure.spec.alpha-test
  (:require [clojure.test :refer [deftest is testing]]
            [clojure.spec.alpha :as s]
            [clojure.test.check.generators :as gen]
            [clojure.spec.test.alpha :as stest]
            [clojure.spec.infer :as infer]))

(deftest conform-cat
  (is (= {:a 1 :b "x"} (s/conform (s/cat :a int? :b string?) [1 "x"])))
  (is (= :clojure.spec.alpha/invalid (s/conform (s/cat :a int? :b string?) [1 2]))))

;; clz#360: retain regex component boundaries and the selected alt branch.
(deftest conform-alt-regex-branches
  (is (= [:one {:a 1}] (s/conform (s/alt :one (s/cat :a int?)) [1])))
  (is (= [:c {:a 1}]
         (s/conform (s/alt :c (s/cat :a int?) :i string?) [1])))
  (is (= [:a [1]]
         (s/conform (s/alt :a (s/* int?) :b (s/* string?)) [1])))
  (is (= [:b ["x" "y"]]
         (s/conform (s/alt :a (s/* int?) :b (s/* string?)) ["x" "y"])))
  ;; Choose a branch that accepts the whole input, in declaration order.
  (is (= [:two {:a 1 :b 2}]
         (s/conform (s/alt :one (s/cat :a int?)
                           :two (s/cat :a int? :b int?)) [1 2])))
  (is (= [:first {:a 1}]
         (s/conform (s/alt :first (s/cat :a number?)
                           :second (s/cat :b int?)) [1])))
  (is (= :clojure.spec.alpha/invalid
         (s/conform (s/alt :one (s/cat :a int?)) ["x"]))))

(deftest conform-cat-repetition-boundaries
  (is (= {:xs [1 2]} (s/conform (s/cat :xs (s/* int?)) [1 2])))
  (is (= {:xs [1 2] :y "x"}
         (s/conform (s/cat :xs (s/* int?) :y string?) [1 2 "x"])))
  (is (= {:xs [1 2] :y 3}
         (s/conform (s/cat :xs (s/* int?) :y int?) [1 2 3])))
  (is (= {:xs [1 2] :ys ["x" "y"]}
         (s/conform (s/cat :xs (s/+ int?) :ys (s/* string?)) [1 2 "x" "y"])))
  (is (= [{:a 1 :b "x"} {:a 2 :b "y"}]
         (s/conform (s/* (s/cat :a int? :b string?)) [1 "x" 2 "y"])))
  (is (= {:inner {:a 1 :b 2} :c 3}
         (s/conform (s/cat :inner (s/cat :a int? :b int?) :c int?) [1 2 3])))
  (is (= :clojure.spec.alpha/invalid
         (s/conform (s/cat :xs (s/* int?)) [1 "x"]))))

(deftest conform-empty-cat
  (is (= {} (s/conform (s/cat) [])))
  (is (= :clojure.spec.alpha/invalid (s/conform (s/cat) [1])))
  (is (= :clojure.spec.alpha/invalid (s/conform (s/cat :a int?) [])))
  (is (= [:zero {}] (s/conform (s/alt :zero (s/cat) :one (s/cat :a int?)) []))))

(deftest conform-capture-empty-and-raw-values
  (is (= {} (s/conform (s/cat :xs (s/* int?) :x (s/? int?)) [])))
  (is (= {:x [:a []]} (s/conform (s/cat :x (s/alt :a (s/* int?))) [])))
  (is (= {:x {}} (s/conform (s/cat :x (s/? (s/cat))) [])))
  (is (= {:x nil} (s/conform (s/cat :x nil?) [nil])))
  (is (= {:x nil} (s/conform (s/cat :x (s/? nil?)) [nil])))
  (is (= [:n nil] (s/conform (s/alt :n nil? :i int?) [nil])))
  ;; Input maps must not be mistaken for internal tree markers.
  (is (= {:x {:cat [1 2] :capture 9 :alt 0 :star []}}
         (s/conform (s/cat :x map?) [{:cat [1 2] :capture 9 :alt 0 :star []}]))))

(s/spec-def :clojure.spec.alpha-test/regex-branch (s/cat :a int? :b string?))
(deftest conform-alt-registry-and-nesting
  (is (= [:registered {:a 1 :b "x"}]
         (s/conform (s/alt :scalar int?
                           :registered :clojure.spec.alpha-test/regex-branch
                           :strings (s/+ string?)) [1 "x"])))
  (is (= [:strings ["x" "y"]]
         (s/conform (s/alt :scalar int?
                           :registered :clojure.spec.alpha-test/regex-branch
                           :strings (s/+ string?)) ["x" "y"])))
  (is (= [[:pair {:a 1 :b "x"}] [:single 2]]
         (s/conform (s/* (s/alt :pair (s/cat :a int? :b string?) :single int?))
                    [1 "x" 2]))))

(deftest conform-star-alt
  (is (= [[:i 1] [:s "x"] [:i 2]]
         (s/conform (s/* (s/alt :i int? :s string?)) [1 "x" 2]))))

(deftest valid-basic
  (is (true? (s/valid? (s/cat :a int?) [1])))
  (is (false? (s/valid? (s/cat :a int?) ["x"])))
  (is (false? (s/valid? (s/+ int?) []))))

(deftest conform-opt
  ;; s/? absent => nil (JVM); present => the conformed element itself
  (is (= nil (s/conform (s/? int?) [])))
  (is (= 1 (s/conform (s/? int?) [1]))))

(deftest conform-cat-trailing-opt
  ;; trailing optional matched nothing => its key is omitted (JVM)
  (is (= {:i 1} (s/conform (s/cat :i int? :rest (s/? int?)) [1])))
  (is (= {:i 1 :rest 2} (s/conform (s/cat :i int? :rest (s/? int?)) [1 2]))))

;; NOTE: clz's reader does not support auto-resolved `::keyword` syntax (it
;; reads `::pair` as two tokens `:` `:pair`), so the recursive registry key
;; uses a fully-qualified single-colon keyword instead. Semantics identical.
(s/spec-def :clojure.spec.alpha-test/pair
            (s/cat :i int? :rest (s/? :clojure.spec.alpha-test/pair)))
(deftest conform-recursive
  ;; single element: trailing optional pair matched nothing => clean {:i 1}
  (is (= {:i 1} (s/conform :clojure.spec.alpha-test/pair [1])))
  (is (= {:i 1 :rest {:i 2 :rest {:i 3}}}
         (s/conform :clojure.spec.alpha-test/pair [1 2 3]))))

;; ---------------------------------------------------------------------------
;; clz#28A — non-regex (scalar / collection) spec core

(deftest scalar-predicate-spec
  (is (true? (s/valid? int? 5)))
  (is (false? (s/valid? int? "x")))
  (is (= 5 (s/conform int? 5)))
  (is (= :clojure.spec.alpha/invalid (s/conform int? "x"))))

(deftest scalar-registry-ref
  (s/spec-def :clojure.spec.alpha-test/an-int int?)
  (is (true? (s/valid? :clojure.spec.alpha-test/an-int 7)))
  (is (= 7 (s/conform :clojure.spec.alpha-test/an-int 7))))

;; BEHAVIOUR CHANGE (clz#28A): a bare predicate is now a SCALAR spec, matching
;; the JVM. Before this change it was a one-element sequence spec, so
;; (s/conform int? [1]) returned 1. It is now invalid; use (s/conform int? 1).
(deftest bare-predicate-is-scalar-not-seq
  (is (= 1 (s/conform int? 1)))
  (is (= :clojure.spec.alpha/invalid (s/conform int? [1]))))

(deftest spec-and-basic
  (is (true? (s/valid? (s/and int? pos?) 5)))
  (is (false? (s/valid? (s/and int? pos?) -5)))
  (is (false? (s/valid? (s/and int? pos?) "x")))
  (is (= 5 (s/conform (s/and int? pos?) 5))))

(deftest spec-and-threads-conformed-value
  ;; JVM semantics: each spec in s/and sees the value conformed by the previous.
  (is (= 5 (s/conform (s/and int? int?) 5))))

(deftest spec-or-basic
  (is (= [:i 5] (s/conform (s/or :i int? :s string?) 5)))
  (is (= [:s "x"] (s/conform (s/or :i int? :s string?) "x")))
  (is (= :clojure.spec.alpha/invalid (s/conform (s/or :i int? :s string?) true)))
  (is (true? (s/valid? (s/or :i int? :s string?) 5))))

(deftest spec-or-first-match-wins
  ;; both branches match 5; the first declared one wins
  (is (= :n (nth (s/conform (s/or :n number? :i int?) 5) 0)))
  (is (= :i (nth (s/conform (s/or :i int? :n number?) 5) 0))))

(deftest spec-nilable
  (is (true? (s/valid? (s/nilable int?) nil)))
  (is (true? (s/valid? (s/nilable int?) 5)))
  (is (false? (s/valid? (s/nilable int?) "x")))
  (is (= nil (s/conform (s/nilable int?) nil)))
  (is (= 5 (s/conform (s/nilable int?) 5))))

(deftest spec-coll-of
  (is (true? (s/valid? (s/coll-of int?) [1 2 3])))
  (is (true? (s/valid? (s/coll-of int?) [])))
  (is (false? (s/valid? (s/coll-of int?) [1 "x"])))
  (is (false? (s/valid? (s/coll-of int?) 5)))
  (is (= [1 2 3] (s/conform (s/coll-of int?) [1 2 3]))))

(deftest spec-tuple
  (is (true? (s/valid? (s/tuple int? string?) [1 "x"])))
  (is (false? (s/valid? (s/tuple int? string?) [1])))
  (is (false? (s/valid? (s/tuple int? string?) [1 "x" 2])))
  (is (false? (s/valid? (s/tuple int? string?) ["x" 1])))
  (is (= [1 "x"] (s/conform (s/tuple int? string?) [1 "x"]))))

(s/spec-def :clojure.spec.alpha-test/name string?)
(s/spec-def :clojure.spec.alpha-test/age int?)

(deftest spec-keys-req-un
  (let [person (s/keys :req-un [:clojure.spec.alpha-test/name
                                :clojure.spec.alpha-test/age])]
    (is (true? (s/valid? person {:name "a" :age 3})))
    (is (false? (s/valid? person {:name "a"})))
    (is (false? (s/valid? person {:name 1 :age 3})))
    (is (false? (s/valid? person 5)))
    (is (= {:name "a" :age 3} (s/conform person {:name "a" :age 3})))))

(deftest spec-keys-opt-un
  (let [person (s/keys :req-un [:clojure.spec.alpha-test/name]
                       :opt-un [:clojure.spec.alpha-test/age])]
    (is (true? (s/valid? person {:name "a"})))
    (is (true? (s/valid? person {:name "a" :age 3})))
    (is (false? (s/valid? person {:name "a" :age "x"})))))

(deftest spec-keys-req-qualified
  (let [p (s/keys :req [:clojure.spec.alpha-test/name])]
    (is (true? (s/valid? p {:clojure.spec.alpha-test/name "a"})))
    (is (false? (s/valid? p {:name "a"})))))

(deftest non-regex-spec-inside-cat
  (is (= {:a 5 :b "x"}
         (s/conform (s/cat :a (s/and int? pos?) :b string?) [5 "x"])))
  (is (= :clojure.spec.alpha/invalid
         (s/conform (s/cat :a (s/and int? pos?) :b string?) [-5 "x"]))))

(deftest non-regex-spec-inside-star
  (is (= [1 2 3] (s/conform (s/* (s/and int? pos?)) [1 2 3])))
  (is (= :clojure.spec.alpha/invalid (s/conform (s/* (s/and int? pos?)) [1 -2]))))

;; s/def is a fn alias of s/spec-def, not a macro (clz's reader has no ::kw
;; auto-resolution, so keys are written fully qualified anyway). It must always
;; be called alias-qualified — an unqualified (def :k spec) is claimed by the
;; `def` special form.
(deftest spec-def-alias
  (s/def :clojure.spec.alpha-test/score int?)
  (is (true? (s/valid? :clojure.spec.alpha-test/score 10)))
  (is (false? (s/valid? :clojure.spec.alpha-test/score "x"))))

;; ---------------------------------------------------------------------------
;; clz#242 — explain / explain-data

(deftest explain-ns-loads
  ;; Liveness guard: if pred-names contains an undefined symbol the whole
  ;; compilation unit dies and clojure.spec.alpha stops loading for everyone.
  ;; Merely reaching this assertion proves the namespace is alive.
  (is (= nil (s/explain-data int? 5))))

(deftest pred-form-names-known-builtins
  (is (= 'int? (s/pred-form int?)))
  (is (= 'string? (s/pred-form string?)))
  (is (= 'pos? (s/pred-form pos?))))

(deftest pred-form-passes-through-unknown
  (let [myp (fn [x] (= x 1))]
    (is (= myp (s/pred-form myp)))))

(s/def :clojure.spec.alpha-test/an-int int?)
(s/def :clojure.spec.alpha-test/pos-int-spec
       (s/and :clojure.spec.alpha-test/an-int pos?))

(deftest explain-data-valid-returns-nil
  (is (= nil (s/explain-data int? 5)))
  (is (= nil (s/explain-data (s/and int? pos?) 5))))

(deftest explain-data-scalar-pred
  (let [d (s/explain-data int? "x")
        ps (:clojure.spec.alpha/problems d)
        p (first ps)]
    (is (= 1 (count ps)))
    (is (= [] (:path p)))
    (is (= 'int? (:pred p)))
    (is (= "x" (:val p)))
    (is (= [] (:via p)))
    (is (= [] (:in p)))
    (is (= "x" (:clojure.spec.alpha/value d)))))

(deftest explain-data-and-reports-first-failing-conjunct
  ;; JVM: the conjunct that actually failed, :path stays []
  (is (= 'pos? (:pred (first (:clojure.spec.alpha/problems
                               (s/explain-data (s/and int? pos?) -1))))))
  (is (= 'int? (:pred (first (:clojure.spec.alpha/problems
                               (s/explain-data (s/and int? pos?) "x")))))))

(deftest explain-data-via-collects-registry-keys
  (let [p (first (:clojure.spec.alpha/problems
                   (s/explain-data :clojure.spec.alpha-test/pos-int-spec -1)))]
    (is (= 'pos? (:pred p)))
    (is (= [:clojure.spec.alpha-test/pos-int-spec] (:via p))))
  (let [p (first (:clojure.spec.alpha/problems
                   (s/explain-data :clojure.spec.alpha-test/pos-int-spec "x")))]
    (is (= 'int? (:pred p)))
    ;; clz keeps every keyword in the chain; the JVM elides intermediate
    ;; aliases via a registry implementation detail. Documented divergence.
    (is (= [:clojure.spec.alpha-test/pos-int-spec
            :clojure.spec.alpha-test/an-int] (:via p)))))

(deftest explain-data-spec-key-is-the-spec-as-passed
  (is (= :clojure.spec.alpha-test/an-int
         (:clojure.spec.alpha/spec
           (s/explain-data :clojure.spec.alpha-test/an-int "x")))))

(deftest explain-data-or-reports-every-branch
  (let [ps (:clojure.spec.alpha/problems
             (s/explain-data (s/or :i int? :s string?) :kw))]
    (is (= 2 (count ps)))
    (is (= [:i] (:path (first ps))))
    (is (= 'int? (:pred (first ps))))
    (is (= [:s] (:path (second ps))))
    (is (= 'string? (:pred (second ps))))
    ;; :or contributes to :path only, never to :in
    (is (= [] (:in (first ps))))))

(deftest explain-data-nilable-emits-two-problems
  (let [ps (:clojure.spec.alpha/problems (s/explain-data (s/nilable int?) "x"))]
    (is (= 2 (count ps)))
    ;; clz fixes this order; the JVM's is not stable across spec kinds.
    (is (= [:clojure.spec.alpha/pred] (:path (first ps))))
    (is (= 'int? (:pred (first ps))))
    (is (= [:clojure.spec.alpha/nil] (:path (second ps))))
    (is (= 'nil? (:pred (second ps))))))

(deftest explain-data-nilable-nil-is-valid
  (is (= nil (s/explain-data (s/nilable int?) nil))))

(deftest explain-data-coll-of-indexes-in-only
  (let [p (first (:clojure.spec.alpha/problems
                   (s/explain-data (s/coll-of int?) [1 "x" 3])))]
    (is (= [] (:path p)))
    (is (= [1] (:in p)))
    (is (= 'int? (:pred p)))
    (is (= "x" (:val p)))))

(deftest explain-data-coll-of-non-coll
  (let [p (first (:clojure.spec.alpha/problems (s/explain-data (s/coll-of int?) 5)))]
    (is (= 'coll? (:pred p)))
    (is (= 5 (:val p)))
    (is (= [] (:in p)))))

(deftest explain-data-tuple-indexes-path-and-in
  (let [p (first (:clojure.spec.alpha/problems
                   (s/explain-data (s/tuple int? string?) [1 2])))]
    (is (= [1] (:path p)))
    (is (= [1] (:in p)))
    (is (= 'string? (:pred p)))))

(deftest explain-data-tuple-count-mismatch-is-a-form
  (let [p (first (:clojure.spec.alpha/problems
                   (s/explain-data (s/tuple int? string?) [1])))]
    (is (= '(= (count %) 2) (:pred p)))
    (is (= [1] (:val p)))
    (is (= [] (:path p)))))

(deftest explain-data-nested-in-accumulates
  ;; the single easiest thing to get wrong: :in conj-es through every level
  (let [p (first (:clojure.spec.alpha/problems
                   (s/explain-data (s/coll-of (s/coll-of int?)) [[1] [1 "x"]])))]
    (is (= [1 1] (:in p)))
    (is (= [] (:path p))))
  (let [p (first (:clojure.spec.alpha/problems
                   (s/explain-data (s/coll-of (s/tuple int? string?))
                                   [[1 "a"] [1 2]])))]
    (is (= [1] (:path p)))
    (is (= [1 1] (:in p))))
  (let [p (first (:clojure.spec.alpha/problems
                   (s/explain-data (s/tuple (s/coll-of int?)) [[1 "x"]])))]
    (is (= [0] (:path p)))
    (is (= [0 1] (:in p)))))

(s/def :clojure.spec.alpha-test/pname string?)
(s/def :clojure.spec.alpha-test/page int?)
(s/def :clojure.spec.alpha-test/person
       (s/keys :req [:clojure.spec.alpha-test/pname
                     :clojure.spec.alpha-test/page]))

(deftest explain-data-keys-bad-value
  (let [p (first (:clojure.spec.alpha/problems
                   (s/explain-data :clojure.spec.alpha-test/person
                                   {:clojure.spec.alpha-test/pname 1
                                    :clojure.spec.alpha-test/page 2})))]
    (is (= [:clojure.spec.alpha-test/pname] (:path p)))
    (is (= [:clojure.spec.alpha-test/pname] (:in p)))
    (is (= 'string? (:pred p)))
    (is (= [:clojure.spec.alpha-test/person
            :clojure.spec.alpha-test/pname] (:via p)))))

(deftest explain-data-keys-missing-required
  (let [p (first (:clojure.spec.alpha/problems
                   (s/explain-data :clojure.spec.alpha-test/person
                                   {:clojure.spec.alpha-test/pname "a"})))]
    (is (= '(contains? % :clojure.spec.alpha-test/page) (:pred p)))
    (is (= [] (:path p)))
    (is (= [] (:in p)))
    (is (= [:clojure.spec.alpha-test/person] (:via p)))))

(deftest explain-data-keys-non-map
  (let [p (first (:clojure.spec.alpha/problems
                   (s/explain-data :clojure.spec.alpha-test/person 5)))]
    (is (= 'map? (:pred p)))
    (is (= 5 (:val p)))))

(deftest explain-data-keys-req-un-uses-unqualified-key
  (let [pu (s/keys :req-un [:clojure.spec.alpha-test/pname])
        p (first (:clojure.spec.alpha/problems (s/explain-data pu {:pname 1})))]
    (is (= [:pname] (:path p)))
    (is (= [:pname] (:in p)))
    (is (= 'string? (:pred p)))
    ;; :via still gets the QUALIFIED spec key
    (is (= [:clojure.spec.alpha-test/pname] (:via p))))
  (let [pu (s/keys :req-un [:clojure.spec.alpha-test/pname])
        p (first (:clojure.spec.alpha/problems (s/explain-data pu {})))]
    (is (= '(contains? % :pname) (:pred p)))))

(deftest explain-data-keys-nested-under-coll-of
  (let [p (first (:clojure.spec.alpha/problems
                   (s/explain-data (s/coll-of :clojure.spec.alpha-test/person)
                                   [{:clojure.spec.alpha-test/pname "a"
                                     :clojure.spec.alpha-test/page 1}
                                    {:clojure.spec.alpha-test/pname 2
                                     :clojure.spec.alpha-test/page 1}])))]
    (is (= [:clojure.spec.alpha-test/pname] (:path p)))
    (is (= [1 :clojure.spec.alpha-test/pname] (:in p)))))

(deftest explain-str-success
  (is (= "Success!\n" (s/explain-str int? 5))))

(deftest explain-str-bare-pred
  (is (= "\"x\" - failed: int?\n" (s/explain-str int? "x"))))

(deftest explain-str-includes-in-at-spec-in-that-order
  (is (= "2 - failed: string? in: [:clojure.spec.alpha-test/pname] at: [:clojure.spec.alpha-test/pname] spec: :clojure.spec.alpha-test/pname\n"
         (s/explain-str :clojure.spec.alpha-test/person
                        {:clojure.spec.alpha-test/pname 2
                         :clojure.spec.alpha-test/page 1}))))

(deftest explain-str-one-line-per-problem
  (is (= "\"x\" - failed: int? in: [1 1]\n"
         (s/explain-str (s/coll-of (s/coll-of int?)) [[1] [1 "x"]])))
  (is (= ":kw - failed: int? at: [:i]\n:kw - failed: string? at: [:s]\n"
         (s/explain-str (s/or :i int? :s string?) :kw))))

(deftest explain-prints-and-returns-nil
  (is (= nil (s/explain int? 5))))

(deftest explain-data-regex-cat-pred-failure
  (let [p (first (:clojure.spec.alpha/problems
                   (s/explain-data (s/cat :a int? :b string?) [1 2])))]
    (is (= [:b] (:path p)))
    (is (= 'string? (:pred p)))
    (is (= 2 (:val p)))
    (is (= [1] (:in p)))))

(deftest explain-data-regex-insufficient-input
  (let [p (first (:clojure.spec.alpha/problems
                   (s/explain-data (s/cat :a int? :b string?) [1])))]
    (is (= [:b] (:path p)))
    (is (= "Insufficient input" (:reason p)))
    (is (= [] (:in p)))))

(deftest explain-data-regex-extra-input
  (let [p (first (:clojure.spec.alpha/problems
                   (s/explain-data (s/cat :a int?) [1 2])))]
    (is (= [] (:path p)))
    (is (= "Extra input" (:reason p)))
    (is (= [1] (:in p)))))

(deftest explain-data-regex-star-and-plus
  (let [p (first (:clojure.spec.alpha/problems (s/explain-data (s/* int?) [1 "x"])))]
    (is (= [] (:path p)))
    (is (= 'int? (:pred p)))
    (is (= [1] (:in p))))
  (let [p (first (:clojure.spec.alpha/problems (s/explain-data (s/+ int?) [])))]
    (is (= "Insufficient input" (:reason p)))))

(deftest explain-data-regex-alt-reports-each-branch
  (let [ps (:clojure.spec.alpha/problems
             (s/explain-data (s/alt :i int? :s string?) [:kw]))]
    (is (= 2 (count ps)))
    (is (= [:i] (:path (first ps))))
    (is (= [0] (:in (first ps))))
    (is (= [:s] (:path (second ps))))))

(deftest explain-data-regex-scalar-member
  ;; a cat member that is itself a non-regex spec recurses into the scalar walker
  (let [p (first (:clojure.spec.alpha/problems
                   (s/explain-data (s/cat :a (s/and int? pos?)) [-1])))]
    (is (= [:a] (:path p)))
    (is (= 'pos? (:pred p)))
    (is (= [0] (:in p)))))

(deftest explain-data-regex-nests-with-scalar-specs
  ;; regex inside coll-of, and coll-of inside regex: :in composes both ways
  (let [p (first (:clojure.spec.alpha/problems
                   (s/explain-data (s/coll-of (s/cat :a int?)) [[1] ["x"]])))]
    (is (= [:a] (:path p)))
    (is (= [1 0] (:in p))))
  (let [p (first (:clojure.spec.alpha/problems
                   (s/explain-data (s/cat :a int? :b (s/coll-of string?))
                                   [1 ["a" 2]])))]
    (is (= [:b] (:path p)))
    (is (= [1 1] (:in p)))))

(deftest explain-data-regex-valid-is-nil
  (is (= nil (s/explain-data (s/cat :a int? :b string?) [1 "x"])))
  (is (= nil (s/explain-data (s/* int?) [1 2 3]))))

(deftest explain-data-regex-star-then-required-member
  ;; A star's speculative extra repetition running out of input is NOT a failure
  ;; (zero-or-more is already satisfied). JVM reports only the required member.
  ;; Regression: an earlier build emitted a spurious [:xs] problem alongside [:y].
  (let [ps (:clojure.spec.alpha/problems
             (s/explain-data (s/cat :xs (s/* int?) :y string?) [1 2 3]))]
    (is (= 1 (count ps)))
    (is (= [:y] (:path (first ps))))
    (is (= "Insufficient input" (:reason (first ps))))))

(deftest explain-data-regex-star-pred-failure-still-reported
  ;; ...but a :pred failure inside a star IS real and IS reported (JVM agrees).
  ;; Guards against over-suppressing in the fix above.
  (let [ps (:clojure.spec.alpha/problems
             (s/explain-data (s/* (s/alt :i int? :s string?)) [1 "x" :kw]))]
    (is (= 2 (count ps)))
    (is (= [:i] (:path (first ps))))
    (is (= [2] (:in (first ps))))
    (is (= [:s] (:path (second ps))))))

;; clz#244 Task 1: two =-equal specs must also be equal as hash-map keys. `:pairs`
;; was `(vec (partition 2 kvs))` — a vector of lazy-seqs, which hash by identity
;; while `=` forces them, so `(get {spec :hit} equal-spec)` returned nil and the
;; Task 2 grammar cache would never hit. General defect: clz#351.
(deftest spec-value-is-a-usable-map-key
  (let [a (s/cat :a int? :b string?)
        b (s/cat :a int? :b string?)]
    (is (= a b))
    (is (= :hit (get {a :hit} b))))
  (let [a (s/alt :i int? :s string?)
        b (s/alt :i int? :s string?)]
    (is (= :hit (get {a :hit} b))))
  (let [a (s/or :i int? :s string?)
        b (s/or :i int? :s string?)]
    (is (= :hit (get {a :hit} b))))
  ;; nested spec-in-spec
  (let [a (s/cat :x (s/cat :y int?))
        b (s/cat :x (s/cat :y int?))]
    (is (= :hit (get {a :hit} b)))))

;; clz#244 Task 2: the grammar handle is compiled once per spec and reused.
;; `clz test` runs deftests in registry hash order, not file order, so this
;; shared process-global atom has no reliable starting state — reset it first.
;; Resetting is always safe: the cache is a pure memo, and `def-impl` performs
;; exactly this operation on every registry write.
(deftest grammar-cache-hits-and-conforms-identically
  (reset! s/grammar-cache {})
  (let [sp (s/cat :a int? :b string?)]
    ;; repeated conforms must agree with each other and with the pre-cache answer
    (is (= {:a 1 :b "x"} (s/conform sp [1 "x"])))
    (is (= {:a 1 :b "x"} (s/conform sp [1 "x"])))
    (is (= {:a 2 :b "y"} (s/conform sp [2 "y"])))
    (is (= :clojure.spec.alpha/invalid (s/conform sp [1 2])))
    ;; a second, =-equal spec value shares the entry rather than adding one
    (is (= 1 (count @s/grammar-cache)))
    (s/conform (s/cat :a int? :b string?) [3 "z"])
    (is (= 1 (count @s/grammar-cache)))))

;; A cached grammar inlines the DEFINITIONS of every registry keyword it compiled
;; through, so re-defining any spec must invalidate the whole cache — including
;; entries whose own key did not change.
(deftest grammar-cache-invalidated-by-redef
  (s/spec-def :clojure.spec.alpha-test/cached-ref (s/cat :i int?))
  (let [outer (s/cat :r :clojure.spec.alpha-test/cached-ref)]
    (is (not= :clojure.spec.alpha/invalid (s/conform outer [1])))
    (is (= :clojure.spec.alpha/invalid (s/conform outer ["x"])))
    ;; redefine the INNER spec; the OUTER cached grammar must not be reused
    (s/spec-def :clojure.spec.alpha-test/cached-ref (s/cat :s string?))
    (is (= :clojure.spec.alpha/invalid (s/conform outer [1])))
    (is (not= :clojure.spec.alpha/invalid (s/conform outer ["x"])))))

;; clz#244 Task 3: fdef records a function spec under the fully-qualified symbol.
(defn fdef-target [x] x)
(s/fdef fdef-target :args (s/cat :x int?))

(deftest fdef-registers-under-qualified-symbol
  (let [m (s/fspec-of (quote clojure.spec.alpha-test/fdef-target))]
    (is (not (nil? m)))
    (is (= {:x 1} (s/conform (:args m) [1]))))
  ;; an already-qualified symbol passes through unchanged
  (s/fdef clojure.spec.alpha-test/other-target :args (s/cat :y string?))
  (is (not (nil? (s/fspec-of (quote clojure.spec.alpha-test/other-target))))))

;; clz#244 Task 5: instrument enforces :args through the var, unstrument restores.
;; The target is IDENTITY on purpose: after unstrument a bad arg must reach the
;; real body and come back normally. A target that computed on x (e.g. (* x 2))
;; would throw an arithmetic error there, and the assertion would then depend on
;; what `ex-data` does for a non-ex-info throw — which is not part of this ticket.
(defn instr-target [x] x)
(s/fdef instr-target :args (s/cat :x int?))

;; clz#360: canonical zero-/multi-arity args specs must accept valid calls.
(defn regex-instr-target
  ([] :zero)
  ([x] x)
  ([x y] [x y]))
(s/fdef regex-instr-target
  :args (s/alt :zero (s/cat)
               :one (s/cat :x int?)
               :two (s/cat :x int? :y string?)))

(deftest instrument-accepts-empty-and-nested-regex-args
  (s/instrument (quote clojure.spec.alpha-test/regex-instr-target))
  (try
    (is (= :zero (regex-instr-target)))
    (is (= 1 (regex-instr-target 1)))
    (is (= [1 "x"] (regex-instr-target 1 "x")))
    (is (not (nil? (try (regex-instr-target "bad") nil
                       (catch Exception e (ex-data e))))))
    (finally (s/unstrument (quote clojure.spec.alpha-test/regex-instr-target)))))

(deftest instrument-enforces-args-and-unstrument-restores
  (is (= 3 (instr-target 3)))
  (s/instrument (quote clojure.spec.alpha-test/instr-target))
  (testing "a conforming call still returns the real result"
    (is (= 3 (instr-target 3))))
  (testing "a non-conforming call throws with explain-data attached"
    (let [d (try (instr-target "x") nil (catch Exception e (ex-data e)))]
      (is (not (nil? d)))
      (is (= 1 (count (:clojure.spec.alpha/problems d))))))
  (testing "instrumenting twice does not nest wrappers"
    (s/instrument (quote clojure.spec.alpha-test/instr-target))
    (is (= 3 (instr-target 3))))
  (testing "unstrument restores the original: the bad arg now passes through"
    (s/unstrument (quote clojure.spec.alpha-test/instr-target))
    (is (= 3 (instr-target 3)))
    (is (= "x" (instr-target "x")))))

;; clz#244 review finding: the instrument/unstrument guards must agree. instrument-one
;; keys on `contains?`, so unstrument-one must too — keying it on (nil? original)
;; permanently wedges a var whose VALUE is nil: it stashes nil, refuses to restore, and
;; `contains?` then blocks re-instrumenting, leaking the entry forever.
(def nil-valued nil)
(s/fdef nil-valued :args (s/cat :x int?))

(deftest instrument-round-trips-a-nil-valued-var
  (is (= [(quote clojure.spec.alpha-test/nil-valued)]
         (s/instrument (quote clojure.spec.alpha-test/nil-valued))))
  (testing "unstrument restores it and drops the entry"
    (is (= [(quote clojure.spec.alpha-test/nil-valued)]
           (s/unstrument (quote clojure.spec.alpha-test/nil-valued))))
    (is (nil? nil-valued))
    (is (not (contains? @s/instrumented (quote clojure.spec.alpha-test/nil-valued)))))
  (testing "and it can be instrumented again afterwards"
    (is (= [(quote clojure.spec.alpha-test/nil-valued)]
           (s/instrument (quote clojure.spec.alpha-test/nil-valued))))
    (s/unstrument (quote clojure.spec.alpha-test/nil-valued))))

;; clz#387: omit captures that matched no input; tagged alts and nil remain values.
(deftest nullable-repetition-captures
  (is (= [] (s/conform (s/+ (s/cat)) [])))
  (is (= [] (s/conform (s/+ (s/cat :a (s/* int?))) [])))
  (is (= [] (s/conform (s/? (s/+ (s/cat))) [])))
  (is (= [] (s/conform (s/+ (s/cat :a (s/? int?))) [])))
  (is (= [] (s/conform (s/* (s/cat)) [])))
  (is (= [[:a {}]] (s/conform (s/+ (s/alt :a (s/cat))) [])))
  (is (true? (s/valid? (s/+ (s/cat)) [])))
  (is (nil? (s/explain-data (s/+ (s/cat)) [])))
  (is (false? (s/valid? (s/+ (s/cat :a int?)) [])))
  (is (= [{:a 1}] (s/conform (s/+ (s/cat :a (s/? int?))) [1])))
  (is (= [nil] (s/conform (s/+ nil?) [nil])))
  (is (= [nil] (s/conform (s/* nil?) [nil]))))

;; clz#388: repetition must not consume a whole-parse node budget at ~70 items.
(deftest repetition-beyond-seventy-elements
  (doseq [n [80 200 1000]]
    (let [xs (vec (range n))]
    (is (= xs (s/conform (s/* int?) xs)))
    (is (= xs (s/conform (s/+ int?) xs)))
    (is (= {:xs xs} (s/conform (s/cat :xs (s/* int?)) xs)))
    (is (s/valid? (s/* (s/alt :i int? :s string?)) xs))
    (is (not (s/valid? (s/* int?) (conj xs "bad")))))))

(deftest cat-seq-preserves-order-and-capture-boundaries
  (let [a {:capture 0 :v {:cat [nil nil]}}
        b {:capture 1 :v nil}
        c {:capture 2 :v {:alt 0 :v nil}}]
    (is (= [a b c] (s/cat-seq {:cat [{:cat [a b]} {:alt 1 :v c}]})))
    (is (= [a b c] (s/cat-seq {:cat [a {:cat [b c]}]})))
    (is (= [] (s/cat-seq {:cat [nil {:alt 0 :v nil}]}))))
  ;; The former recursive into walk copied every prefix of this tree.
  (let [n 2000
        tree (loop [i 0 t nil]
               (if (= i n) t
                   (recur (inc i) {:cat [t {:capture i :v i}]})))]
    (is (= (vec (range n)) (mapv :v (s/cat-seq tree))))))

;; clz#245 — generator derivation and fdef checking.
(s/def ::generated-number int?)
(s/def ::generated-name string?)
(s/def ::generated-flag boolean?)
(s/def ::generated-nested (s/or :end nil? :node (s/tuple int? ::generated-nested)))

(deftest spec-generators-cover-existing-forms
  (let [specs [int? string? boolean? nil? char? keyword? symbol?
               qualified-keyword? qualified-symbol? bytes? uuid? inst?
               ratio? decimal? seq? list? some? even? odd? not-empty
               ::generated-number
               (s/and int? pos?)
               (s/or :integer int? :text string?)
               (s/nilable int?) (s/coll-of int?) (s/tuple int? string?)
               (s/keys :req [::generated-number] :opt [::generated-name]
                       :req-un [::generated-flag] :opt-un [::generated-name])
               (s/cat :n int? :more (s/* string?) :flag (s/? boolean?))
               (s/alt :pair (s/cat :n int? :s string?) :number int?)
               (s/* (s/alt :n int? :s string?))
               (s/+ (s/cat :n int? :more (s/? string?)))
               (s/? (s/cat :n int?))
               (s/cat :tuple (s/tuple int? string?))
               ::generated-nested]]
    (doseq [spec specs]
      (let [g (s/gen spec) values (gen/sample g 15 8241)]
        (is (= 15 (count values)))
        (is (every? (fn [x] (s/valid? spec x)) values))))))

(deftest spec-generator-overrides-and-failures
  (let [pred (fn [x] (= x 42))
        factory (fn [] (gen/return 42))]
    (is (thrown? Exception (s/gen pred)))
    (is (= 42 (gen/generate (s/gen pred {pred factory}) 10 1)))
    (is (= [[42 42] [42 42]] (s/exercise pred 2 {pred factory})))
    (is (thrown? Exception (gen/generate (s/gen pred {pred (fn [] (gen/return 41))}) 10 1))))
  (is (thrown? Exception (s/gen ::not-registered)))
  (is (thrown? Exception (s/gen {:op :unknown})))
  (is (thrown? Exception (s/gen int? {int? 1})))
  (is (thrown? Exception (s/gen int? {int? (fn [] 1)})))
  (is (thrown? Exception (gen/generate (s/gen (s/and int? (fn [_] false))) 10 1))))

(deftest exercise-returns-conformed-values
  (let [spec (s/or :n int? :s string?) pairs (s/exercise spec 5)]
    (is (= 5 (count pairs)))
    (is (every? (fn [pair] (= (second pair) (s/conform spec (first pair)))) pairs)))
  (is (= 10 (count (s/exercise int?))))
  (is (= [] (s/exercise int? 0)))
  (is (thrown? Exception (s/exercise int? -1)))
  ;; This deliberately crosses #388's former 70-item ceiling.
  (let [spec (s/* int?) xs (vec (range 100))]
    (is (= xs (gen/generate (s/gen spec {spec (fn [] (gen/return xs))}) 100 7)))))

(defn generated-good [x] (inc x))
(defn generated-bad-ret [x] "bad")
(defn generated-bad-relation [x] x)
(defn generated-throws [x] (throw {:input x}))
(s/fdef generated-good :args (s/cat :x int?) :ret int?
        :fn (fn [m] (= (:ret m) (inc (:x (:args m))))))
(s/fdef generated-bad-ret :args (s/cat :x int?) :ret int?)
(s/fdef generated-bad-relation :args (s/cat :x int?) :ret int?
        :fn (fn [m] (= (:ret m) (inc (:x (:args m))))))
(s/fdef generated-throws :args (s/cat :x int?) :ret int?)

(deftest generative-check-fdef-results-and-raw-counterexamples
  (let [opts {:num-tests 12 :seed 571 :max-size 20}
        good (first (stest/check 'clojure.spec.alpha-test/generated-good opts))
        bad (first (stest/check 'clojure.spec.alpha-test/generated-bad-ret opts))
        relation (first (stest/check 'clojure.spec.alpha-test/generated-bad-relation opts))
        raised (first (stest/check 'clojure.spec.alpha-test/generated-throws opts))]
    (is (true? (:pass? (:clojure.spec.test.check/ret good))))
    (is (= 12 (:num-tests (:clojure.spec.test.check/ret good))))
    (is (= :ret (:phase (ex-data (:failure bad)))))
    (is (= "bad" (:ret (ex-data (:failure bad)))))
    (is (= :fn (:phase (ex-data (:failure relation)))))
    (is (= :exception (:phase (ex-data (:failure raised)))))
    (is (= (:args (ex-data (:failure bad))) (:fail (:clojure.spec.test.check/ret bad))))
    (is (= 571 (:seed (:clojure.spec.test.check/ret bad))))
    (is (= (:fail (:clojure.spec.test.check/ret bad))
           (:fail (:clojure.spec.test.check/ret
                    (first (stest/check 'clojure.spec.alpha-test/generated-bad-ret opts)))))))
  (is (= 2 (count (stest/check ['clojure.spec.alpha-test/generated-good
                               'clojure.spec.alpha-test/generated-bad-ret] {:num-tests 2}))))
  (is (= :spec (:phase (ex-data (:failure (first (stest/check 'user/no-fdef)))))))
  (is (thrown? Exception (stest/check 'clojure.spec.alpha-test/generated-good {:seed "bad"}))))

(defn generated-nil [x] nil)
(defn generated-tagged [x] x)
(s/fdef generated-nil :args (s/cat :x int?) :ret nil?
        :fn (fn [m] (nil? (:ret m))))
(s/fdef generated-tagged :args (s/cat :x int?) :ret (s/or :number int?)
        :fn (fn [m] (= [:number (:x (:args m))] (:ret m))))

(deftest generative-check-conformed-relation-and-instrumentation
  (doseq [sym ['clojure.spec.alpha-test/generated-nil
               'clojure.spec.alpha-test/generated-tagged]]
    (is (true? (:pass? (:clojure.spec.test.check/ret
                         (first (stest/check sym {:num-tests 3})))))))
  (s/instrument 'clojure.spec.alpha-test/generated-good)
  (try
    (let [root (var-get (resolve 'clojure.spec.alpha-test/generated-good))]
      (is (true? (:pass? (:clojure.spec.test.check/ret
                           (first (stest/check 'clojure.spec.alpha-test/generated-good
                                               {:num-tests 3}))))))
      (is (= root (var-get (resolve 'clojure.spec.alpha-test/generated-good))))
      (is (contains? @s/instrumented 'clojure.spec.alpha-test/generated-good)))
    (finally (s/unstrument 'clojure.spec.alpha-test/generated-good))))

(s/def ::generated-impossible ::generated-impossible)
(defn generated-unrestricted [x] s/invalid)
(s/fdef generated-unrestricted :args (s/cat :x int?)
        :fn (fn [m] (= s/invalid (:ret m))))

(deftest spec-generation-bounds-and-optional-key-selection
  (is (thrown? Exception (gen/generate (s/gen ::generated-impossible) 0 1)))
  (let [spec (s/keys :opt [::generated-number]) values (gen/sample (s/gen spec) 20 8241)]
    (is (some (fn [m] (contains? m ::generated-number)) values))
    (is (some empty? values)))
  ;; Seed 3 selects 74 repetitions: normal derivation crosses the old ceiling.
  (let [spec (s/* int?) value (gen/generate (s/gen spec) 100 3)]
    (is (= 74 (count value)))
    (is (s/valid? spec value)))
  (is (true? (:pass? (:clojure.spec.test.check/ret
                       (first (stest/check 'clojure.spec.alpha-test/generated-unrestricted
                                           {:num-tests 2})))))))


(deftest inferred-ten-var-slice
  (doseq [[sym args ret] [['base64/encode [:bytes_input] :string]
                        ['base64/decode [:string] :bytes]
                        ['url/encode [:string] :string]
                        ['url/parse [:string] :map]
                        ['hex/encode [:bytes_input] :string]
                        ['hex/decode [:string] :bytes]
                        ['crypto/hmac-sha256 [:bytes_input :bytes_input] :bytes]
                        ['crypto/blake3 [:bytes_input] :bytes]
                        ['crypto/sha256 [:bytes_input] :bytes]
                        ['crypto/eq? [:bytes_input :bytes_input] :boolean]]]
    (let [c (infer/contract-for sym)]
      (is (= args (:args c)))
      (is (= ret (:ret c)))
      (is (= {:args :high :ret :high} (:confidence c)))
      (is (string? (:source c)))
      (is (pos? (:line c))))))

(deftest inferred-contracts-register-and-explain
  (is (nil? (get @s/instrumented 'crypto/sha256)))
  (is (= 'crypto/sha256 (infer/register! 'crypto/sha256)))
  (let [spec (:args (s/fspec-of 'crypto/sha256))]
    (is (s/valid? spec ["hello"]))
    (is (s/valid? spec [(byte-array [0 255])]))
    (is (not (s/valid? spec [17])))
    (is (not (s/valid? spec [])))
    (is (not (s/valid? spec ["x" "y"])))
    (is (= [:arg0] (:path (first (:clojure.spec.alpha/problems (s/explain-data spec [17])))))))
  (try
    (is (= ['crypto/sha256] (infer/instrument! 'crypto/sha256)))
    (is (= :bytes (type (crypto/sha256 "hello"))))
    (is (map? (try (crypto/sha256 17) (catch Exception e (ex-data e)))))
    (finally (s/unstrument 'crypto/sha256))))

(deftest inferred-low-confidence-is-not-enforced
  (let [c (first (filter (fn [x] (= :low (get (:confidence x) :args))) (infer/inferred-specs)))
        sym (infer/var-symbol c)]
    (is (some? c))
    (is (nil? (infer/register! sym)))
    (is (= :rejected (try (infer/instrument! sym) (catch Exception e :rejected))))
    (is (nil? (get @s/instrumented sym)))))

(deftest inferred-preserves-hand-authored-fdef
  (let [sym 'crypto/eq? saved (s/fspec-of sym)]
    (try
      (s/fdef-impl sym {:args (s/cat :left string? :right string?)})
      (is (nil? (infer/register! sym)))
      (is (= :rejected (try (infer/instrument! sym) (catch Exception e :rejected))))
      (is (nil? (:inferred (s/fspec-of sym))))
      (finally
        (if saved (s/fdef-impl sym saved) (swap! s/fdef-registry dissoc sym))))))

(deftest inferred-canonical-namespace-registration
  (is (= [:bytes_input] (:args (infer/contract-for 'clz.crypto/sha256))))
  (is (= 'clz.crypto/sha256 (infer/register! 'clz.crypto/sha256)))
  (try
    (is (= ['clz.crypto/sha256] (infer/instrument! 'clz.crypto/sha256)))
    (is (= :bytes (type (clz.crypto/sha256 "hello"))))
    (is (map? (try (clz.crypto/sha256 17) (catch Exception e (ex-data e)))))
    (finally (s/unstrument 'clz.crypto/sha256))))
