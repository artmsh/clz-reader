;; Metadata transparency across receiver-dispatching builtins (clz#400 sweep).
;;
;; `meta` is a wrapper CljVal in clz, not a field on the collection, so any
;; builtin that `switch`es on its receiver's variant has to strip ordinary
;; metadata first (preserving Java-class carriers), or it falls to the `else` arm. That one omission has now been found by four
;; independent routes — clz#368 (five sites), #370 (transients), #400
;; (`type`/`class`), and this sweep — so the point of this file is to stop
;; finding them one at a time: it pins the transparency contract for the whole
;; surface that is known good, so a future receiver switch written without the
;; strip goes red here instead of shipping.
;;
;; `with-meta` enumerates the scalar *rejects* (nil/boolean/number/char/string/
;; keyword/uuid/ratio/bigint/bigdec/regex/class/uri/instant/local-date), so
;; every *other* type — including atoms, promises, delays, futures and fns — is
;; an accept and can reach a builtin wrapped.
;;
;; The `swap!` shape is the dangerous one and the reason for the sweep:
;;
;;   (swap! (with-meta (atom 1) {:m 1}) inc)   ; => nil, and the atom is
;;                                             ;    still 1. No throw.

(ns meta-transparency-sweep-test
  (:require [clojure.test :refer [deftest is]]))

(def M {:m 1})

;; --- the sites clz#400's sweep fixed: src/zig/stdlib/core_reference_builtins.zig

(deftest deref-strips-meta
  (is (= 1 (deref (with-meta (atom 1) M))))
  (is (= 7 (deref (with-meta (delay 7) M))))
  (is (= 5 (deref (with-meta (future 5) M))))
  (is (= 4 (deref (with-meta (volatile! 4) M))))
  (let [p (promise)]
    (deliver p 3)
    (is (= 3 (deref (with-meta p M))))))

(deftest deliver-strips-meta
  ;; `deliver` returns the value it was handed, wrapper and all, so the promise
  ;; it fulfils is asserted through the *unwrapped* binding.
  (let [p (promise)]
    (deliver (with-meta p M) 3)
    (is (= 3 (deref p)))))

(deftest reset-bang-strips-meta
  ;; Pre-fix: returned nil and left the atom at 1 — a wrong answer, no error.
  (let [a (atom 1)]
    (is (= 9 (reset! (with-meta a M) 9)))
    (is (= 9 (deref a)))))

(deftest swap-bang-strips-meta
  ;; The sharpest shape in this class: silently did not mutate.
  (let [a (atom 1)]
    (is (= 2 (swap! (with-meta a M) inc)))
    (is (= 2 (deref a))))
  ;; with extra args, which take the other `invoke_args` branch
  (let [a (atom 1)]
    (is (= 6 (swap! (with-meta a M) + 2 3)))
    (is (= 6 (deref a)))))

(deftest swap-vals-strips-meta
  (let [a (atom 1)]
    (is (= [1 2] (swap-vals! (with-meta a M) inc)))
    (is (= 2 (deref a)))))

(deftest reset-vals-strips-meta
  (let [a (atom 1)]
    (is (= [1 9] (reset-vals! (with-meta a M) 9)))
    (is (= 9 (deref a)))))

(deftest reference-predicates-strip-meta
  ;; A predicate that disagreed with the operation it guards is how
  ;; `(when (atom? x) (swap! x f))` silently skipped.
  (is (true? (atom? (with-meta (atom 1) M))))
  (is (true? (promise? (with-meta (promise) M))))
  (is (false? (atom? (with-meta [1] M)))))

;; --- the surface the sweep found already correct: pinned so it stays correct

(deftest seq-accessors-strip-meta
  (is (= (first [1 2]) (first (with-meta [1 2] M))))
  (is (= (rest [1 2]) (rest (with-meta [1 2] M))))
  (is (= (next [1 2]) (next (with-meta [1 2] M))))
  (is (= (count [1 2]) (count (with-meta [1 2] M))))
  (is (= (nth [1 2] 1) (nth (with-meta [1 2] M) 1)))
  (is (= (seq [1 2]) (seq (with-meta [1 2] M))))
  (is (= (vec (list 1 2)) (vec (with-meta (list 1 2) M)))))

(deftest lookup-strips-meta
  (is (= 1 (get (with-meta {:a 1} M) :a)))
  (is (= 1 (get (with-meta #{1 2} M) 1)))
  (is (true? (contains? (with-meta {:a 1} M) :a)))
  (is (true? (contains? (with-meta #{1} M) 1)))
  ;; the VM's keyword-invoke arm is a second implementation of `get`
  (is (= 1 (:a (with-meta {:a 1} M)))))

(deftest builders-strip-meta
  (is (= [1 2] (conj (with-meta [1] M) 2)))
  (is (= {:a 1 :b 2} (assoc (with-meta {:a 1} M) :b 2)))
  (is (= "1,2" (clojure.string/join "," (with-meta [1 2] M)))))

(deftest apply-strips-meta
  ;; `apply` has two implementations (builtin + VM spread opcode); both arms
  ;; have to see through the wrapper.
  (is (= 6 (apply + (with-meta [1 2 3] M))))
  (is (= 6 (apply + (with-meta (list 1 2 3) M)))))

(deftest type-queries-strip-meta
  ;; clz#400 proper — kept here so the sweep file states the whole contract.
  (is (= (type [1 2]) (type (with-meta [1 2] M))))
  (is (= (type {:a 1}) (type (with-meta {:a 1} M))))
  (is (= (type (list 1)) (type (with-meta (list 1) M))))
  (is (= (type #{1}) (type (with-meta #{1} M))))
  ;; and the predicates it was asymmetric with
  (is (true? (vector? (with-meta [1 2] M))))
  (is (true? (map? (with-meta {:a 1} M))))
  (is (true? (set? (with-meta #{1} M))))
  (is (true? (coll? (with-meta [1 2] M)))))

(deftest meta-itself-still-observable
  ;; Stripping everywhere else costs `meta`/`with-meta` nothing: they are the
  ;; one pair that reads the wrapper.
  (is (= M (meta (with-meta [1] M))))
  (is (nil? (meta [1])))
  (is (= {:m 1 :n 2} (meta (vary-meta (with-meta [1] M) assoc :n 2)))))

(deftest java-class-carrier-is-not-user-metadata
  ;; `.meta` is overloaded: it also carries `:clz/java-class` around a payload of
  ;; another tag for Java interop instances. `stripMeta()` cannot tell a carrier
  ;; from user metadata, so a blind strip in `type`/`class` answered for the
  ;; payload — `java.lang.String` for a BigInteger, a believable lie where the
  ;; pre-strip answer `:meta` was at least obviously broken. The carrier is
  ;; consulted before the strip and reports the pinned class, as the JVM does.
  (let [b (java.math.BigInteger. "123")]
    (is (= "java.math.BigInteger" (str (type b))))
    (is (= "java.math.BigInteger" (str (class b))))
    ;; the payload is still what prints and what `pr-str` round-trips
    (is (= "123" (pr-str b))))
  ;; and an ordinary with-meta'd value is unaffected by the carrier check
  (is (= (type [1 2]) (type (with-meta [1 2] M)))))


;; clz#416: ordinary metadata preserves IFn behavior through every VM entry
;; point. Java interop carriers remain instances, not callable payloads.
(def wrapped (with-meta (fn [x] x) M))

(deftest direct-metadata-callees
  (is (= 5 ((with-meta (fn [x] x) M) 5)))
  (is (= 3 ((with-meta inc M) 2)))
  (is (= 1 ((with-meta {:a 1} M) :a)))
  (is (= :missing ((with-meta {:a 1} M) :b :missing)))
  (is (= 20 ((with-meta [10 20] M) 1)))
  (is (= 1 ((with-meta #{1 2} M) 1)))
  (is (= nil ((with-meta #{1 2} M) 3)))
  (is (= 3 ((with-meta (fn ([x] x) ([x y] (+ x y))) M) 1 2)))
  (is (= M (meta wrapped))))

(deftest metadata-callees-through-apply-and-callbacks
  (is (= 5 (apply wrapped [5])))
  (is (= 5 (let [f apply] (f wrapped [5]))))
  (is (= 1 (apply (with-meta {:a 1} M) [:a])))
  (is (= 20 (apply (with-meta [10 20] M) [1])))
  (is (= 1 (apply (with-meta #{1 2} M) [1])))
  (is (= [2 3] (vec (map (with-meta inc M) [1 2]))))
  (is (= [2 3] (vec (map (with-meta (fn [x] (+ x 1)) M) [1 2]))))
  (is (= 2 (swap! (atom 1) (with-meta inc M)))))

(deftest metadata-on-vars-and-var-values
  (is (= 5 ((var wrapped) 5)))
  (is (= 5 ((with-meta (var wrapped) M) 5)))
  (is (= 3 ((with-meta (var inc) M) 2)))
  (is (= 5 (apply (with-meta (var wrapped) M) [5])))
  (is (= 5 (let [f apply] (f (with-meta (var wrapped) M) [5])))))

(deftest callable-metadata-keeps-errors-catchable
  (is (= 5 (try (wrapped 5) (catch Exception e :caught))))
  (is (true? (try (wrapped) false (catch Exception e true))))
  (is (true? (try (apply wrapped []) false (catch Exception e true))))
  (is (true? (try ((with-meta [10 20] M)) false (catch Exception e true)))))

(deftest java-carriers-do-not-become-callable-payloads
  (is (true? (try ((java.math.BigInteger. "123") 0) false (catch Exception e true))))
  (is (true? (try ((with-meta {:a 1} {:clz/java-class "example.Instance"}) :a)
                 false (catch Exception e true))))
  (is (true? (try (apply (with-meta {:a 1} {:clz/java-class "example.Instance"}) [:a])
                 false (catch Exception e true))))
  ;; Only a string class marker is the interop carrier convention.
  (is (= 1 ((with-meta {:a 1} {:clz/java-class :ordinary-metadata}) :a))))

;; clz#415: dispatch strips ordinary metadata, but stops at a string-valued
;; :clz/java-class carrier. A carrier is an interop instance, not its payload;
;; a non-string marker remains ordinary metadata. Keep these controls beside
;; the sweep so future strip sites inherit the rule.
(deftest realized-metadata
  (let [d (delay 1)]
    (is (false? (realized? (with-meta d M))))
    (deref d)
    (is (true? (realized? (with-meta d M))))
    (is (false? (realized? (with-meta d {:clz/java-class "example.Delay"}))))))

(deftest compare-metadata
  (is (= 1 (compare (with-meta [2] M) [1])))
  (is (= -1 (compare [1] (with-meta [2] M))))
  (is (= 0 (compare (with-meta [1] M) (with-meta [1] M))))
  (is (= [[1] [2]] (vec (sort [(with-meta [2] M) [1]]))))
  (is (= [[1] [2]] (vec (sort [[2] (with-meta [1] M)]))))
  (is (true? (try (compare (with-meta [1] {:clz/java-class "example.Vector"}) [1])
                 false (catch Exception e true)))))

(deftest diff-metadata
  (is (= [[nil 2] [nil 3] [1]] (clojure.data/diff (with-meta [1 2] M) [1 3])))
  (is (= [[nil 2] [nil 3] [1]] (clojure.data/diff [1 2] (with-meta [1 3] M))))
  (is (= [{:a [nil 2]} {:a [nil 3]} {:a [1]}]
         (clojure.data/diff {:a (with-meta [1 2] M)} {:a [1 3]})))
  (is (= [[1 2] [1 3] nil]
         (clojure.data/diff (with-meta [1 2] {:clz/java-class "example.Vector"}) [1 3]))))

(deftest json-metadata
  (is (= "{\"a\":[1,2]}" (clojure.data.json/generate {:a (with-meta [1 2] M)})))
  (is (= "[[1,2]]" (clojure.data.json/generate [(with-meta [1 2] M)])))
  (is (= "\"[1 2]\""
         (clojure.data.json/generate (with-meta [1 2] {:clz/java-class "example.Vector"})))))

(deftest dot-contains-metadata
  (is (true? (.contains (with-meta [1 2] M) 1)))
  (is (false? (.contains (with-meta [1 2] M) 3)))
  (is (false? (.contains (with-meta [1 2] {:clz/java-class "example.Vector"}) 1))))

(deftest var-metadata
  (is (true? (var? (with-meta (var map) M))))
  (is (false? (var? (with-meta [1] M))))
  (is (false? (var? (with-meta (var map) {:clz/java-class "example.Var"})))))

(deftest resolve-metadata
  (is (= (var inc) (resolve (with-meta 'inc M))))
  (is (nil? (resolve (with-meta 'missing-meta-sweep-var M))))
  (is (nil? (resolve (with-meta 'inc {:clz/java-class "example.Symbol"})))))

(deftest dot-to-string-metadata
  (let [sb (StringBuilder. "x")]
    (is (= "x" (.toString sb)))
    (is (= "x" (.toString (with-meta sb M))))
    (is (= "#<Atom \"x\">" (.toString (with-meta sb {:clz/java-class "example.Builder"}))))))

(deftest conj-entry-metadata
  (is (= {:a 1} (conj {} (with-meta [:a 1] M))))
  (is (= {:a 1} (conj {} (with-meta {:a 1} M))))
  (is (= M (meta (first (conj [] (with-meta [:a 1] M))))))
  (is (true? (try (conj {} (with-meta [:a 1] {:clz/java-class "example.Entry"}))
                 false (catch Exception e true))))
  (is (= {:a 1} (conj {} (with-meta [:a 1] {:clz/java-class :ordinary-metadata})))))

(def meta-var-target 7)
(deftest var-cell-metadata
  (is (= 8 (alter-var-root (with-meta (var meta-var-target) M) inc)))
  (is (= 8 meta-var-target))
  (is (= 7 (alter-var-root (var meta-var-target) dec)))
  (is (true? (try (alter-var-root (with-meta (var meta-var-target)
                                      {:clz/java-class "example.Var"}) inc)
                 false (catch Exception e true)))))
