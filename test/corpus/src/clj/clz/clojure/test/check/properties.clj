;; clojure.test.check.properties — minimal `for-all` for clz.
;;
;; (prop/for-all [sym1 gen1 sym2 gen2 ...] body...) expands to a property: a fn
;; `(fn [rng__ size__] result-map)` that draws one value per binding from its
;; generator, evaluates the body, and returns:
;;   {:result true|false  :args [v1 v2 ...]}            on normal completion
;;   {:result false :args [...] :error e__}             if the body threw
;;
;; (prop/for-all* [gen1 gen2 ...] f) is the function-level equivalent: it draws
;; one value per generator and applies `f` to them.
;;
;; Macro forms are built with explicit (list ...)/(cons ...)/(vector ...) rather
;; than syntax-quote (clz auto-qualification is unreliable) and use fixed symbol
;; names (rng__ size__ e__) rather than gensym. Map literals are emitted via
;; hash-map. Cross-ns symbols are hand-qualified.

(ns clojure.test.check.properties)

(defn for-all*
  "Property from a collection of generators and a fn of that many arguments.
  Returns a fn (fn [rng size] result-map) with the same result shape as `for-all`."
  [gens f]
  (fn [rng size]
    (let [args (loop [gs gens acc []]
                 (if (seq gs)
                   (recur (rest gs) (conj acc ((first gs) rng size)))
                   acc))]
      (try
        (hash-map :result (if (apply f args) true false) :args args)
        (catch Exception e
          (hash-map :result false :args args :error e))))))

;; Build the let-binding seq [sym1 (gen1 rng__ size__) sym2 (gen2 rng__ size__) ...]
;; from the flat binding vector [sym1 gen1 sym2 gen2 ...].
(defn for-all-build-bindings [pairs]
  (if (empty? pairs)
    (quote ())
    (let [sym (first pairs)
          gen (first (rest pairs))]
      (cons sym
            (cons (list gen (quote rng__) (quote size__))
                  (for-all-build-bindings (rest (rest pairs))))))))

;; Build the arg-symbol seq [sym1 sym2 ...] from the flat binding vector.
(defn for-all-build-args [pairs]
  (if (empty? pairs)
    (quote ())
    (cons (first pairs)
          (for-all-build-args (rest (rest pairs))))))

(defmacro for-all [bindings & body]
  ;; Expands to:
  ;; (fn [rng__ size__]
  ;;   (let [sym1 (gen1 rng__ size__) ...]
  ;;     (try (hash-map :result (if (do body...) true false)
  ;;                    :args (vector sym1 ...))
  ;;          (catch Exception e__
  ;;            (hash-map :result false :args (vector sym1 ...) :error e__)))))
  (let [arg-syms (for-all-build-args bindings)
        args-form (cons (quote vector) arg-syms)]
    (list (quote fn) [(quote rng__) (quote size__)]
          (list (quote let) (vec (for-all-build-bindings bindings))
                (list (quote try)
                      (list (quote hash-map)
                            :result (list (quote if) (cons (quote do) body) true false)
                            :args args-form)
                      (list (quote catch) (quote Exception) (quote e__)
                            (list (quote hash-map)
                                  :result false
                                  :args args-form
                                  :error (quote e__))))))))
