;; clojure.test.check — base namespace.
;;
;; The real test.check exposes `quick-check` here (and clojure.test.check.clojure-test's
;; `defspec` calls it). clz's embedded implementation grew `quick-check` inside
;; clojure.test.check.clojure-test first; this base ns completes the public surface
;; so code that does `(:require [clojure.test.check :as chk])` and calls
;; `chk/quick-check` (e.g. the vendored transducers tests) resolves it. Delegates to
;; the existing implementation rather than duplicating the LCG loop.
;;
;; `quick-check` runs a property — a fn `(fn [rng size] result-map)` as produced by
;; `clojure.test.check.properties/for-all` — num-tests times and returns a result map
;; whose `:pass?` is true iff every iteration held.

(ns clojure.test.check
  (:require [clojure.test.check.clojure-test :as ct]))

(defn quick-check [num-tests prop]
  (ct/quick-check num-tests prop))
