;   Copyright (c) Rich Hickey. All rights reserved.
;   The use and distribution terms for this software are covered by the
;   Eclipse Public License 1.0 (http://opensource.org/licenses/eclipse-1.0.php)
;   which can be found in the file epl-v10.html at the root of this distribution.
;   By using this software in any fashion, you are agreeing to be bound by
;   the terms of this license.
;   You must not remove this notice, or any other, from this software.

;; clz curated copy of upstream clojure/clojure
;;   test/clojure/test_clojure/atoms.clj @ dd395eaa400767e5579ccd674627664c5c3d33da
;; Adapted, not pristine: tests that require JVM interop are removed in place and
;; replaced by a `;; clz curated-suite skip:` comment naming what and why. This
;; subset runs on every push and must stay at zero failures. The complete,
;; unmodified upstream corpus is measured separately by the manual
;; .forgejo/workflows/clojure-test-suite.yml run, which is not a gate.

;;Author: Frantisek Sodomka

(ns clojure.test-clojure.atoms
  (:use clojure.test))

; http://clojure.org/atoms

; atom
; deref, @-reader-macro
; swap! reset!
; compare-and-set!

(deftest swap-vals-returns-old-value
  (let [a (atom 0)]
    (is (= [0 1] (swap-vals! a inc)))
    (is (= [1 2] (swap-vals! a inc)))
    (is (= 2 @a))))

(deftest deref-swap-arities
  (binding [*warn-on-reflection* true]
    (let [a (atom 0)]
      (is (= [0 1] (swap-vals! a + 1)))
      (is (= [1 3] (swap-vals! a + 1 1)))
      (is (= [3 6] (swap-vals! a + 1 1 1)))
      (is (= [6 10] (swap-vals! a + 1 1 1 1)))
      (is (= 10 @a)))))

(deftest deref-reset-returns-old-value
  (let [a (atom 0)]
    (is (= [0 :b] (reset-vals! a :b)))
    (is (= [:b 45M] (reset-vals! a 45M)))
    (is (= 45M @a))))

(deftest reset-on-deref-reset-equality
  (let [a (atom :usual-value)]
    (is (= :usual-value (reset! a (first (reset-vals! a :almost-never-seen-value)))))))

;; clz curated-suite skip: this test asserts atoms implement the Java
;; java.util.function.Supplier/IntSupplier/... interfaces (.get/.getAsInt/...) —
;; Java interop, excluded. The rest of atoms.clj is real coverage.
