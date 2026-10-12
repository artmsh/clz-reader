;; Source-derived contracts, separate from hand-authored fdefs.
(ns clojure.spec.infer
  (:require [clojure.spec.alpha :as s]
            [clojure.edn :as edn]))

(def cache-info (__inferred-specs))
(def contracts (edn/read-string (:data cache-info)))

(defn bytes-input? [x] (or (string? x) (= :bytes (type x))))
(defn byte-array? [x] (= :bytes (type x)))
(defn positive-int? [x] (and (int? x) (pos? x)))

(defn predicate [domain]
  (case domain
    :string string?
    :bytes_input bytes-input?
    :bytes byte-array?
    :positive_int positive-int?
    :boolean boolean?
    :map map?
    :integer int?
    :float float?
    :any any?
    (throw (ex-info "Unknown inferred domain" {:domain domain}))))

(defn var-symbol [contract]
  (let [sym (symbol (:name contract))]
    (if (namespace sym) sym (symbol "clojure.core" (:name contract)))))

(defn inferred-specs [] contracts)
(defn contract-for [sym]
  (first (filter (fn [c] (= sym (var-symbol c))) contracts)))

(defn args-spec [contract]
  (apply s/cat
    (mapcat (fn [pair] [(keyword (str "arg" (first pair)))
                        (predicate (second pair))])
            (map-indexed vector (:args contract)))))

(defn register!
  "Register high-confidence argument contracts. Preserve existing user fdefs.
   Registration does not instrument any var. Unknown return domains are any?."
  ([] (vec (remove nil? (map register! (map var-symbol contracts)))))
  ([sym]
    (let [c (contract-for sym)]
      (when (and c (= :high (get (:confidence c) :args)) (resolve sym))
        (if (s/fspec-of sym)
          nil
          (do
            (s/fdef-impl sym {:args (args-spec c) :ret (predicate (:ret c))
                             :inferred {:confidence (:confidence c)
                                        :source (:source c) :line (:line c)
                                        :implementation (:implementation c)}})
            sym))))))

(defn instrument!
  "Explicitly instrument one source-proven var. Refuse low-confidence evidence
   and refuse to replace or enforce a separately authored user fdef."
  [sym]
  (let [c (contract-for sym)]
    (when (not= :high (get (:confidence c) :args))
      (throw (ex-info "Inferred argument confidence is not high" {:symbol sym :contract c})))
    (when (s/fspec-of sym)
      (when (not (:inferred (s/fspec-of sym)))
        (throw (ex-info "Existing fdef is not an inferred contract" {:symbol sym}))))
    (register! sym)
    (s/instrument sym)))
