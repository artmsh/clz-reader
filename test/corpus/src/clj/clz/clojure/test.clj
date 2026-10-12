;; clojure.test — minimal MVP targeting fbet pure-Clojure test subset.
;; Design (removed in clz#284): git show 38d6080:docs/archive/specs/2026-04-19-test-runner-design.md

(ns clojure.test)

;; Registry: {ns-sym → {:tests {sym → fn} :each [f ...] :once [f ...]}}
(def test-registry (atom {}))

;; Counters. Plain atom for MVP (single-threaded).
;; :test counts deftest fns run; :assert counts `is` assertions;
;; :pass/:fail/:error are per assertion (an uncaught throw in a test body
;; reports one :error). Same names as clojure.test's *report-counters*,
;; plus an explicit :assert — upstream has no :assert key and derives the
;; assertion count as (+ :pass :fail :error) when printing the summary.
(def report-counters (atom {:test 0 :assert 0 :pass 0 :fail 0 :error 0}))

;; Stack of `testing` description strings (outermost last).
(def ^:dynamic *testing-contexts* '())

;; Currently-running test symbol (fully qualified) — nil outside a test.
(def ^:dynamic *current-test* nil)

(defn reset-counters []
  (reset! report-counters {:test 0 :assert 0 :pass 0 :fail 0 :error 0}))

(defn inc-counter [k]
  (swap! report-counters update k inc))

(defn register-test [ns-sym name-sym f]
  (__test-register ns-sym name-sym f)
  (swap! test-registry
         (fn [r]
           (let [entry (get r ns-sym {:tests {} :each [] :once []})]
             (assoc r ns-sym
                    (assoc entry :tests
                           (assoc (get entry :tests {}) name-sym f)))))))

(defmacro deftest [name & body]
  ;; Build manually: syntax-quote would auto-qualify `user` in (quote user)
  ;; to clojure.test/user, breaking lookup from callers that pass `'user`.
  ;; ns-sym resolved at runtime via (ns-name *ns*) so the test registers
  ;; under the caller's namespace, not `user`.
  (list (quote do)
        (list (quote defn) name [] (cons (quote do) body))
        (list (quote clojure.test/register-test)
              (list (quote ns-name) (quote *ns*))
              (list (quote quote) name)
              name)
        (list (quote var) name)))

(defn do-report [m]
  (let [t (get m :type)]
    (clojure.test/inc-counter :assert)
    (case t
      :pass  (clojure.test/inc-counter :pass)
      :fail  (do
               (clojure.test/inc-counter :fail)
               (println "FAIL in" (if *current-test* *current-test* ""))
               (println "  expected:" (get m :expected))
               (println "    actual:" (get m :actual)))
      :error (do
               (clojure.test/inc-counter :error)
               (println "ERROR in" (if *current-test* *current-test* ""))
               (println "  expected:" (get m :expected))
               (println "    actual:" (get m :actual)))
      nil)))

(defmacro is [form & msg]
  ;; Dispatch on form head. Note: all conditional logic uses nested `if` because
  ;; `cond` lives in `user/` ns and does not resolve from `clojure.test`.
  ;; NOTE: use (hash-map ...) instead of {...} literals — clz does not unquote
  ;; gensyms that appear as map-literal values inside syntax-quote.
  (if (list? form)
    (let [head (first form)]
      (if (= head (quote =))
        ;; (is (= expected actual))
        (let [args (rest form)]
          `(let [a# ~(first args)
                 b# ~(first (rest args))]
             (if (= a# b#)
               (clojure.test/do-report (hash-map :type :pass :expected (quote ~form) :actual b#))
               (clojure.test/do-report (hash-map :type :fail :expected (quote ~form) :actual b#)))))
        (if (= head (quote thrown?))
          ;; (is (thrown? _ body...))
          (let [body (rest (rest form))]
            `(try
               (do ~@body)
               (clojure.test/do-report (hash-map :type :fail :expected (quote ~form) :actual :no-throw))
               (catch e#
                 (clojure.test/do-report (hash-map :type :pass :expected (quote ~form) :actual e#)))))
          (if (= head (quote thrown-with-msg?))
            ;; (is (thrown-with-msg? _ needle body...))
            (let [needle (first (rest (rest form)))
                  body   (rest (rest (rest form)))]
              `(try
                 (do ~@body)
                 (clojure.test/do-report (hash-map :type :fail :expected (quote ~form) :actual :no-throw))
                 (catch e#
                  (let [msg# (__ex-message e#)]
                    (if (__re-find? ~needle msg#)
                      (clojure.test/do-report (hash-map :type :pass :expected (quote ~form) :actual e#))
                      (clojure.test/do-report (hash-map :type :fail :expected (quote ~form) :actual msg#)))))))
            (if (= head (quote thrown-with-cause-msg?))
              ;; (is (thrown-with-cause-msg? _ needle body...))
              (let [needle (first (rest (rest form)))
                    body   (rest (rest (rest form)))]
                `(try
                   (do ~@body)
                   (clojure.test/do-report (hash-map :type :fail :expected (quote ~form) :actual :no-throw))
                   (catch e#
                     (let [msg# (__ex-message e#)]
                       (if (__re-find? ~needle msg#)
                         (clojure.test/do-report (hash-map :type :pass :expected (quote ~form) :actual e#))
                         (clojure.test/do-report (hash-map :type :fail :expected (quote ~form) :actual msg#)))))))
              ;; Fallback: boolean predicate
              `(let [v# (try ~form (catch e# (clojure.test/do-report (hash-map :type :error :expected (quote ~form) :actual e#)) :__error))]
                 (if (= v# :__error)
                   nil
                   (if v#
                     (clojure.test/do-report (hash-map :type :pass :expected (quote ~form) :actual v#))
                     (clojure.test/do-report (hash-map :type :fail :expected (quote ~form) :actual v#))))))))))
    ;; Non-list form: just check truthiness
    `(let [v# ~form]
       (if v#
         (clojure.test/do-report (hash-map :type :pass :expected (quote ~form) :actual v#))
         (clojure.test/do-report (hash-map :type :fail :expected (quote ~form) :actual v#))))))

(defmacro testing [desc & body]
  ;; Build the `binding` form manually. We can't syntax-quote `binding` because
  ;; it's a macro in `user/` ns and syntax-quote in clojure.test ns would
  ;; qualify it to `clojure.test/binding`, which is undefined.
  (list (quote binding)
        [(quote clojure.test/*testing-contexts*)
         (list (quote cons) desc (quote clojure.test/*testing-contexts*))]
        (cons (quote do) body)))

;; with-redefs / with-redefs-fn live in clz.core (clojure.core) so the macro
;; resolves the caller's unqualified symbols correctly (a macro defined here in
;; clojure.test would auto-qualify the body's symbols to clojure.test).

;; `are` helpers — manual recursion rather than partition+interleave+map
;; because interleave is not defined in core.clj.

(defn are-build-binding-seq [argv row]
  ;; Build a seq [arg1 val1 arg2 val2 ...] by walking argv and row in parallel.
  (if (empty? argv)
    (quote ())
    (cons (first argv)
          (cons (first row)
                (are-build-binding-seq (rest argv) (rest row))))))

(defn are-drop-n [n coll]
  (if (empty? coll)
    coll
    (if (= n 0)
      coll
      (are-drop-n (- n 1) (rest coll)))))

(defn are-emit-row [argv expr row]
  (if (empty? row)
    nil
    (cons (list (quote let) (vec (are-build-binding-seq argv row))
                (list (quote clojure.test/is) expr))
          (are-emit-row argv expr (are-drop-n (count argv) row)))))

(defmacro are [argv expr & rows]
  ;; (are [x y] (= x y) 1 1 2 2 3 3) expands to
  ;;   (do (let [x 1 y 1] (clojure.test/is (= x y)))
  ;;       (let [x 2 y 2] (clojure.test/is (= x y)))
  ;;       (let [x 3 y 3] (clojure.test/is (= x y))))
  (cons (quote do) (are-emit-row argv expr rows)))

;; use-fixtures: registers fixture fns for a kind (:each | :once) in the current ns.
;; Hardcodes the `user` ns-sym because deftest registers all tests under `user` —
;; the VM has no runtime ns-tracking equivalent of Clojure's *ns*.
;; `fixtures` is a vector of (fn [test-fn] ... (test-fn) ...) functions.
;; Built via manual list construction because syntax-quote in clojure.test ns
;; would auto-qualify symbols like `swap!`, `fn`, `let`, etc.
(defmacro use-fixtures [kind fixtures]
  ;; Expands to:
  ;; (swap! clojure.test/test-registry
  ;;        (fn [r]
  ;;          (let [entry (get r (quote user) {:tests {} :each [] :once []})]
  ;;            (assoc r (quote user)
  ;;                   (assoc entry KIND (vec FIXTURES))))))
  (list (quote swap!) (quote clojure.test/test-registry)
        (list (quote fn) '[r]
              (list (quote let)
                    ['entry (list (quote get) 'r (list (quote quote) 'user)
                                  (hash-map :tests {} :each [] :once []))]
                    (list (quote assoc) 'r (list (quote quote) 'user)
                          (list (quote assoc) 'entry kind
                                (list (quote vec) fixtures)))))))

;; compose-fixtures: right-to-left composition where the first fixture is the
;; outermost wrapper. Returns a thunk that, when called, runs:
;;   (f1 (fn [] (f2 (fn [] ... (fn-last body-fn)))))
;; Recursive implementation; fixture vectors are short (typically < 10) so
;; stack depth is not a concern.
(defn compose-fixtures [fixtures body-fn]
  (if (empty? fixtures)
    body-fn
    (let [first-fix (first fixtures)
          rest-fix  (rest fixtures)]
      (fn [] (first-fix (compose-fixtures rest-fix body-fn))))))

;; test-var: runs a single deftest fn with :each fixtures applied.
;; *current-test* is not bound here — `binding` would syntax-quote to
;; clojure.test/binding (undefined), and manual list construction is unwieldy
;; inside a defn. do-report therefore prints FAIL/ERROR with an empty test name.
(defn test-var [ns-sym name-sym test-fn]
  (let [entry (get (deref test-registry) ns-sym {:each [] :once []})
        each  (get entry :each [])]
    (try
      (let [wrapped (compose-fixtures each test-fn)]
        (println "Running:" name-sym)
        (clojure.test/inc-counter :test)
        (wrapped))
      (catch e
        (do-report {:type :error :expected name-sym :actual e})))))

;; run-tests-ns: runs all tests in one namespace with :once fixtures.
;; Iterates pairs via `loop`/`recur` — named-fn self-recursion is broken
;; when the fn is defined in clojure.test ns.
(defn run-tests-ns [ns-sym]
  (let [entry (get (deref test-registry) ns-sym nil)]
    (if entry
      (let [tests (get entry :tests {})
            once  (get entry :once [])]
        (println "")
        (println "Testing" ns-sym)
        (let [run-all
              (fn []
                (loop [pairs (seq tests)]
                  (if (empty? pairs)
                    nil
                    (let [p (first pairs)]
                      (test-var ns-sym (nth p 0) (nth p 1))
                      (recur (rest pairs))))))]
          ((compose-fixtures once run-all))))
      (println "No tests found for" ns-sym))))

;; run-tests: top-level entry. Accepts any number of ns-sym args.
(defn run-tests-seq [ss]
  (loop [s ss]
    (if (empty? s)
      nil
      (do (run-tests-ns (first s))
          (recur (rest s))))))

(defn run-tests [& ns-syms]
  (reset-counters)
  (run-tests-seq ns-syms)
  (let [c (deref report-counters)]
    (println "")
    ;; clojure.test wording. The assertion count is data-dependent for tests
    ;; that loop over generated input (clz#326), so the stable regression
    ;; signal is the tests count, not assertions.
    (println "Ran" (get c :test) "tests containing" (get c :assert) "assertions.")
    (println (get c :pass) "passes," (get c :fail) "failures," (get c :error) "errors.")
    (let [out-path (sys/getenv "CLZ_TEST_COUNTERS_OUT")]
      (if out-path
        (spit out-path
              (str (get c :test) " "
                   (get c :pass) " "
                   (get c :fail) " "
                   (get c :error) " "
                   (get c :assert)))
        nil))
    c))
