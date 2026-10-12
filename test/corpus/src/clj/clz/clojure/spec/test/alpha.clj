;; Generative fdef checking (clz#245). Counterexamples are raw, never shrunk.
(ns clojure.spec.test.alpha
  (:require [clojure.spec.alpha :as s]))

(defn failure [phase message data]
  (ex-info message (assoc data :phase phase)))

(defn check-call [f fspec args]
  (let [conformed-args (s/conform (:args fspec) args)]
    (if (= s/invalid conformed-args)
      {:failure (failure :args "Generated arguments do not conform" {:args args})}
      (let [invocation (try {:ret (apply f args)}
                            (catch Exception e {:exception e}))]
        (if (contains? invocation :exception)
          {:failure (failure :exception "Function threw during generative check"
                             {:args args :exception (:exception invocation)})}
          (let [ret (:ret invocation)
                conformed-ret (if (contains? fspec :ret) (s/conform (:ret fspec) ret) ret)]
            (cond
              (if (contains? fspec :ret) (= s/invalid conformed-ret) false)
              {:failure (failure :ret "Return value does not conform" {:args args :ret ret})}
              (if (contains? fspec :fn)
                (not (s/valid? (:fn fspec) {:args conformed-args :ret conformed-ret})) false)
              {:failure (failure :fn "Argument/return relation does not conform" {:args args :ret ret})}
              :else {:ret ret})))))))

(defn check-one [sym options]
  (let [qualified (s/qualify-sym sym)
        fspec (s/fspec-of qualified)
        var (resolve qualified)
        n (:num-tests options)
        seed (:seed options)
        run (try
              (cond
                (nil? fspec) {:failure (failure :spec "No fdef registered" {:sym qualified})}
                (nil? var) {:failure (failure :resolve "Function var not found" {:sym qualified})}
                (not (contains? fspec :args)) {:failure (failure :args "fdef has no :args spec" {:sym qualified})}
                :else
                (let [g (s/gen (:args fspec) (:gen options))
                      rng (atom (mod seed 2147483648))
                      ;; Use the saved function without changing instrumentation.
                      f (if (contains? @s/instrumented qualified)
                          (get @s/instrumented qualified) (var-get var))]
                  (loop [i 0]
                    (if (= i n)
                      {:result true :pass? true :num-tests n :seed seed}
                      (let [size (mod i (inc (:max-size options)))
                            outcome (try
                                      (let [args (g rng size)
                                            checked (check-call f fspec args)]
                                        (assoc checked :args args))
                                      (catch Exception e
                                        {:failure (failure :generation "Generator or spec check threw"
                                                           {:exception e})}))]
                        (if (contains? outcome :failure)
                          {:result false :pass? false :num-tests (inc i) :seed seed
                           :fail (:args outcome) :failing-iteration i :failure (:failure outcome)}
                          (recur (inc i))))))))
              (catch Exception e {:failure e}))
        result (if (contains? run :failure)
                 (merge {:result false :pass? false :num-tests 0 :seed seed} run) run)]
    (cond-> {:sym qualified :spec fspec :clojure.spec.test.check/ret result}
      (contains? result :failure) (assoc :failure (:failure result)))))

(defn check
  ([] (check (clojure.core/keys @s/fdef-registry) {}))
  ([syms] (check syms {}))
  ([syms opts]
   (if (not (map? opts)) (throw (ex-info "check: options must be a map" {})))
   (let [options (merge {:num-tests 100 :seed 42 :max-size 30 :gen {}}
                        (:clojure.spec.test.check/opts opts)
                        (dissoc opts :clojure.spec.test.check/opts))
         symbols (if (symbol? syms) [syms] (vec syms))]
     (doseq [key [:num-tests :max-size]]
       (if (not (nat-int? (get options key)))
         (throw (ex-info "check: count/size must be nonnegative integers" {:option key}))))
     (if (not (int? (:seed options))) (throw (ex-info "check: seed must be an integer" {})))
     (mapv (fn [sym]
             (if (not (symbol? sym)) (throw (ex-info "check: expected function symbol" {:value sym})))
             (check-one sym options))
           symbols))))
