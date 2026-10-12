(ns clojure.test.defonce-unbound-test
  (:require [clojure.test :refer [deftest is testing]]))

;; clz#359: a forward reference in an earlier function body makes the compiler
;; intern the name as an *unbound* placeholder cell (`Env.internGlobalCell`).
;; `resolve` used to hand that placeholder back on its current-`*ns*` arm — the
;; one arm of the ladder that did not filter unbound cells — so `defonce` read
;; "already defined", expanded to `nil`, and the var stayed undefined forever.
;;
;; The shape has to be built at the top level, before any `deftest`: the
;; placeholder is interned when the *compiler* sees the forward reference, and
;; the bug is whether the `defonce` that follows it defines anything.

(defn calls-it-before-it-exists [] (unbound-forward-target 1))
(defonce unbound-forward-target (fn [n] (* n 10)))

(defn calls-second-before-it-exists [] (already-bound-target 1))
(defonce already-bound-target (fn [n] (+ n 1)))
(defonce already-bound-target (fn [n] (- n 1)))

(deftest defonce-defines-over-an-interned-but-unbound-var
  (testing "clz#359 verbatim: forward reference, then defonce, then call"
    (is (= 50 (unbound-forward-target 5))))
  (testing "the forward reference itself now reaches the same definition"
    (is (= 10 (calls-it-before-it-exists)))))

(deftest defonce-still-no-ops-over-a-bound-var
  (testing "the second defonce does not overwrite the first — the whole point of defonce"
    (is (= 6 (already-bound-target 5)))
    (is (= 2 (calls-second-before-it-exists)))))

;; `resolve` reads `*ns*` at call time, and the suite runner runs every deftest
;; after every file has loaded — `*ns*` is then whatever the last file left, not
;; this one. An unqualified `resolve` here therefore measures the current-`*ns*`
;; arm only when run standalone, and measures nothing in CI. Pin `*ns*` instead:
;; a bare `(resolve 'unbound-forward-target)` passed standalone and failed under
;; `clz test test/clojure/*` in exactly this file's first draft.
;; This deftest asserts a contract for `resolve`, which is *more* than clz#359
;; literally asks for — the ticket's requirement is only that `(myvar 5)` yields
;; 50. A fix made purely in `defonce` would satisfy the ticket and turn this
;; assertion red. That is deliberate: `resolve` handing back a cell with no root
;; is a lie its other consumers see too (`requiring-resolve`, `alter-var-root`,
;; `alter-meta!`, `reset-meta!`), and `Env.internGlobalCell`'s doc comment already
;; states the filtered-ladder invariant as the reason its placeholder is harmless.
;; If someone ever moves the fix layer, this assertion is the one that must be
;; argued with rather than deleted.
(deftest resolve-does-not-report-an-unbound-placeholder-as-defined
  (binding [*ns* (the-ns (quote clojure.test.defonce-unbound-test))]
    (testing "a name only ever forward-referenced resolves to nil, not to its placeholder"
      (is (nil? (resolve (quote never-defined-forward-target)))))
    (testing "a defined name still resolves through the same arm"
      (is (not (nil? (resolve (quote unbound-forward-target))))))))

(defn only-ever-forward-referenced [] (never-defined-forward-target 1))

;; Script-mode coverage lives in test/fixtures/defonce_unbound.clj, not here.
;; `clz test` expands and runs form by form, so every `defonce` in this file sees
;; a world where earlier forms have already executed. Script and `require` mode
;; compile the whole unit first — the mode in which clz#359's other half (an
;; expansion-time `resolve` in `defonce`) turned the macro into plain `def`.
;; No deftest can reach that; do not add one here and think it is covered.
