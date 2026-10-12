(ns defn-meta-test
  (:require [clojure.test :refer [deftest is]]))

(defn ^:private priv-fn [x] (+ x 1))
(defn ^{:doc "has map meta"} map-meta-fn [x] (* x 2))
(defn ^:private multi-priv
  ([x] x)
  ([x y] (+ x y)))
(defmacro ^:private priv-macro [x] `(+ ~x 10))
(defn ^:dynamic *dyn-fn* [] :root)

(deftest defn-name-meta
  (is (= 2 (priv-fn 1)))
  (is (= 6 (map-meta-fn 3)))
  (is (= 5 (multi-priv 2 3)))
  (is (= 7 (multi-priv 7)))
  (is (= 15 (priv-macro 5))))

(deftest defn-dynamic-meta
  (is (= :root (*dyn-fn*)))
  (is (= :bound (binding [*dyn-fn* (fn [] :bound)] (*dyn-fn*)))))

(defn attr-map-fn
  "doc"
  {:arglists '([m k f & args]) :added "1.1.0"}
  ([x] x)
  ([x y] (+ x y)))

(defn attr-map-no-doc
  {:added "1.0.0"}
  [x]
  (* x 10))

(deftest defn-attr-map
  (is (= 3 (attr-map-fn 1 2)))
  (is (= 4 (attr-map-fn 4)))
  (is (= 50 (attr-map-no-doc 5))))

(deftest defn-map-body-still-works
  (is (= {:r 1} ((fn [] {:r 1})))))

(defn attr-then-map-body
  {:added "x"}
  [x]
  {:v x})

(deftest defn-attr-then-map-body
  (is (= {:v 7} (attr-then-map-body 7))))

;; letfn wrapping forces macro expansion, routing the inner defn through the
;; legacy CljVal compile path (the medley map-padded pattern).
(letfn [(h [x] x)]
  (defn legacy-attr-fn
    "doc"
    {:added "1.0"}
    ([x] (h x))
    ([x y] (+ (h x) (h y)))))

(letfn [(h2 [x] x)]
  (defn ^:private legacy-meta-fn [x] (h2 (* x 2))))

(deftest legacy-path-attr-map
  (is (= 5 (legacy-attr-fn 5)))
  (is (= 7 (legacy-attr-fn 3 4))))

(deftest legacy-path-name-meta
  (is (= 8 (legacy-meta-fn 4))))

;; A macro forwarding a var's flags emits `(def <name-with-meta> value)`, which
;; reaches the compiler as a CljVal `def` carrying a `.meta` wrapper on the name
;; — not as source text, so no `(def ^:dynamic ...)` literal can cover it. The
;; legacy ladder unwrapped that metadata and discarded it, so the var came out
;; static and `binding` on it threw NotDynamic. (clz#227, clz#283)
(defmacro def-dynamic [n v]
  (list 'def (with-meta n {:dynamic true}) v))

(def-dynamic *macro-dyn* :root)

(deftest macro-emitted-def-honours-dynamic-meta
  (is (= :root *macro-dyn*))
  (is (= :bound (binding [*macro-dyn* :bound] *macro-dyn*)))
  (is (= :root *macro-dyn*)))

(defmacro def-plain [n v]
  (list 'def n v))

(def-plain macro-plain 41)

(deftest macro-emitted-def-without-meta-stays-static
  (is (= 41 macro-plain)))
