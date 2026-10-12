(ns clojure.test.qualified-core-test
  (:require [clojure.test :refer [deftest is testing]]
            [clojure.string :as str]
            [clojure.set]))

;; clz#151: explicit clojure.core/<name> in a non-user namespace must resolve to the
;; core.clj override (lazy concat), not the stale flat Zig builtin. Sibling of #134/#149,
;; which fixed only the bare-name path.

(deftest qualified-clojure-core-prefers-override
  (testing "explicit clojure.core/concat hits the lazy override (not the stale flat builtin)"
    (is (= [1 2] (vec (clojure.core/concat [1] (lazy-seq [2]))))))
  (testing "bare and user/ forms still resolve to the override"
    (is (= [1 2] (vec (concat [1] (lazy-seq [2])))))
    (is (= [1 2] (vec (user/concat [1] (lazy-seq [2])))))))

(deftest qualified-flat-only-builtins-still-resolve
  (testing "clojure.core/<name> with no core.clj override still resolves to the flat builtin"
    (is (= 3 (clojure.core/+ 1 2)))
    (is (= 3 (clojure.core/count [1 2 3])))))

;; clz#241: an explicitly ns-qualified symbol that is undefined in that namespace must
;; throw, not silently fall back to the same-named user/ (core) var. `clojure.string`
;; defines no `inc`/`reduce`/`and`; before the fix these returned 2 / 6 / an expansion.
;; The fallback is name-agnostic — macro-ness is irrelevant, plain fns fell through too.

(deftest qualified-undefined-var-throws
  (testing "qualified fn name colliding with a core fn throws instead of resolving"
    (is (= :threw (try (str/inc 1) (catch Exception e :threw))))
    (is (= :threw (try (str/reduce + [1 2 3]) (catch Exception e :threw)))))
  (testing "the error names the namespace the programmer wrote"
    (is (= "Undefined var: clojure.string/inc"
           (try (str/inc 1) (catch Exception e (str e)))))))

(deftest qualified-undefined-macro-name-throws
  (testing "qualified name colliding with a core macro throws instead of expanding"
    (is (= :threw (try (str/and 1 2) (catch Exception e :threw))))))

(deftest qualified-undefined-without-core-twin-still-throws
  (testing "control: a short name with no user/ counterpart already errored, and still does"
    (is (= "Undefined var: clojure.string/nonexistent-xyz"
           (try (str/nonexistent-xyz 1) (catch Exception e (str e)))))))

;; clz#241 guard: these all resolved correctly before the fix and must keep doing so.
;; The syntax-quote case is the one the macro-path narrowing could plausibly break —
;; syntax_quote.zig emits clojure.core/concat, and clojure.core has no namespace object,
;; so it is the sole legitimate user/ fallback the macro path still needs.

(defmacro rpers241-quote-probe [x] `(list ~x 1))

(deftest qualified-resolution-regression-guard
  (testing "core-qualified fn"
    (is (= [2 3] (vec (clojure.core/map inc [1 2])))))
  (testing "user-qualified fn"
    (is (= 2 (user/inc 1))))
  (testing "cross-ns real var"
    (is (= #{1 2} (clojure.set/union #{1} #{2}))))
  (testing "syntax-quote auto-qualification still reaches clojure.core/concat"
    (is (= '(5 1) (rpers241-quote-probe 5))))
  (testing "cross-ns real macro"
    (is (= true (do (clojure.test/is true) true)))))

;; clz#244: the runtime sibling of #151/#241. `resolve` hand-rolled its own copy of
;; the global lookup ladder and omitted the clojure.core arms, so a qualified core
;; symbol resolved to nil even though (var clojure.core/inc) worked.
(deftest resolve-finds-qualified-core-vars
  (testing "clojure.core/<name> resolves to the same var as the `var` special form"
    (is (not (nil? (resolve (quote clojure.core/inc)))))
    (is (= 2 ((resolve (quote clojure.core/inc)) 1)))
    (is (not (nil? (resolve (quote clojure.core/count))))))
  (testing "bare and user-namespace forms keep working"
    (is (not (nil? (resolve (quote inc)))))
    (is (not (nil? (resolve (quote map))))))
  (testing "an unknown symbol is still nil, not a throw"
    (is (nil? (resolve (quote clojure.core/definitely-not-a-var))))
    (is (nil? (resolve (quote no-such-var-at-all)))))
  (testing "clz#241 stands: a foreign ns does not fall back to core"
    (is (nil? (resolve (quote clojure.string/inc))))))
