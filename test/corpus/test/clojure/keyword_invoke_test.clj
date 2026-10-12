;; `(:k x)` is `(get x :k)` — every shape, both forms (clz#337).
;;
;; The two forms had separate implementations: `builtinGet` in
;; core_collection_builtins.zig and the `.keyword` arm of `VM.invokeNonFrame`.
;; `get` grew arms the keyword arm never got, so the synonym silently stopped
;; being one. The filed symptom was instants:
;;
;;   (get (instant/now) :seconds)  ; => 1788157444
;;   (:seconds (instant/now))      ; => nil        — silent wrong result
;;
;; The audit for #337's second Exit bullet found four more shapes with the same
;; drift — transient maps and sets, mutable maps and sets — so this file pins
;; the *equivalence* on every shape rather than the instant symptom alone. Both
;; forms now route through `data/lookup.zig`; these assertions are what notices
;; if a future shape is added to one caller and not the other.

(ns keyword-invoke-test
  (:require [clojure.test :refer [deftest is testing]]))

(defn- both
  "Assert `(get x k)` and `(k x)` agree, and that both equal `expected`."
  [expected x k]
  (is (= expected (get x k)))
  (is (= expected (k x)))
  (is (= (get x k) (k x))))

(defn- agree
  "Assert only that the two forms answer identically — #337's actual invariant.
  Used where the shared answer is arguably wrong but is not this issue's to
  settle, so that fixing it later does not have to edit this file."
  [x k]
  (is (= (get x k) (k x))))

(deftest keyword-invoke-matches-get-on-instants
  ;; The reported defect. Read the fields off one instant, not two — `(instant/now)`
  ;; called twice can straddle a second boundary and would compare unequal for
  ;; reasons that have nothing to do with the lookup path.
  (let [inst (instant/now)]
    (is (= (get inst :seconds) (:seconds inst)))
    (is (= (get inst :nanos) (:nanos inst)))
    (is (integer? (:seconds inst)))
    (is (integer? (:nanos inst)))
    (testing "a field the instant does not have is nil from both forms"
      (is (nil? (get inst :bogus)))
      (is (nil? (:bogus inst))))
    (testing "and honours the not-found argument from both forms"
      (is (= :none (get inst :bogus :none)))
      (is (= :none (:bogus inst :none))))))

(deftest keyword-invoke-matches-get-on-maps
  (both 7 {:seconds 7} :seconds)
  (both nil {:other 7} :seconds)
  (testing "metadata is transparent to both forms"
    (both 7 (with-meta {:seconds 7} {:m true}) :seconds))
  (testing "not-found"
    (is (= :none (get {:other 7} :seconds :none)))
    (is (= :none (:seconds {:other 7} :none)))))

(deftest keyword-invoke-matches-get-on-transients
  (both 7 (transient {:seconds 7}) :seconds)
  ;; `get` on a set answers with the member, not a value — both forms must.
  (both :seconds (transient #{:seconds}) :seconds)
  (both nil (transient #{:other}) :seconds)
  (testing "a transient vector is indexed by integer, so a keyword misses in both"
    (both nil (transient [:seconds]) :seconds)))

(deftest keyword-invoke-matches-get-on-mutables
  (both 7 (mutable-map {:seconds 7}) :seconds)
  (both :seconds (mutable-set #{:seconds}) :seconds)
  (both nil (mutable-set #{:other}) :seconds)
  (testing "a mutable vector is indexed by integer, so a keyword misses in both"
    (both nil (mutable-vec [:seconds]) :seconds)))

(deftest keyword-invoke-matches-get-on-non-lookup-shapes
  ;; Not "these should work" — these are the shapes where nil is the right
  ;; answer, pinned so a future arm cannot make one form answer and not the other.
  (both nil [:seconds] :seconds)
  (both nil "abc" :seconds)
  (both nil nil :seconds)
  (both nil (local-date/now) :year)
  ;; A persistent set and a list: the two forms must agree. What they agree *on*
  ;; is deliberately not pinned — `(get #{:a} :a)` answers nil where JVM Clojure
  ;; answers `:a`, which is a real defect but not #337's (both forms are wrong
  ;; together, so the synonym holds). Asserting only the agreement lets that be
  ;; fixed without editing this file.
  (agree #{:seconds} :seconds)
  (agree (list :seconds) :seconds)
  (agree [:seconds] :seconds))

(deftest an-index-wider-than-u32-misses-rather-than-aborting
  ;; Regression for a defect this file did not catch on its first draft, found
  ;; at review (trajectory 011, finding 1). The three vector shapes have
  ;; different receiver widths — `PersistentVector.get` takes u32,
  ;; `TransientVec.nthVal` and `MutableVec.nthVal` take usize — and factoring
  ;; the `(i >= 0)` guard into one helper with a single `?u32` return narrowed
  ;; the two usize sites, turning a miss into `panic: integer does not fit in
  ;; destination type`. An out-of-range index must miss, not abort.
  (let [wide 5000000000]                         ; > u32 max, < i64 max
    (is (nil? (get (transient [:a :b]) wide)))
    (is (nil? (get (mutable-vec [:a :b]) wide)))
    (is (= :none (get (transient [:a :b]) wide :none)))
    (is (= :none (get (mutable-vec [:a :b]) wide :none)))))

(deftest get-still-indexes-vectors-by-integer
  ;; The refactor moved vector indexing into the shared lookup; `get` must not
  ;; have lost it, and a negative index must still miss.
  (is (= :a (get [:a :b] 0)))
  (is (= :b (get [:a :b] 1)))
  (is (nil? (get [:a :b] 5)))
  (is (nil? (get [:a :b] -1)))
  (is (= :none (get [:a :b] -1 :none)))
  (is (= :a (get (transient [:a :b]) 0)))
  (is (= :a (get (mutable-vec [:a :b]) 0))))
