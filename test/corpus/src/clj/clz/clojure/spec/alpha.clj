;; clojure.spec.alpha — three layers, in file order:
;;
;; 1. Regex specs (cat/alt/*/+/?) on the Brzozowski derivative engine (clz#83).
;;    Predicates are evaluated in Clojure into a boolean match-matrix before
;;    driving the Zig engine, which returns a positional parse tree that
;;    `conform` assembles against the spec AST.
;; 2. The non-regex scalar/collection walker (clz#28A) — `conform-scalar` and
;;    friends. `conform` dispatches on the SPEC, not the value, and routes here
;;    for and/or/nilable/coll-of/tuple/keys.
;; 3. The explain layer (clz#242) — `explain-data`/`explain-str`/`explain`,
;;    built on `explain*`, which mirrors layer 2's dispatch while threading
;;    :path (position in the spec), :in (position in the value) and :via (the
;;    registry-keyword chain).
;;
;; NOTE: layer 3 does NOT use the derivative engine. The engine answers only
;; "does R match exactly this input" and cannot report where a parse died, but
;; explain only ever runs after a failure, so it locates the failure with its
;; own small backtracking matcher (`re-ends`) over the spec AST. The engine
;; stays authoritative for `conform`; when the matcher disagrees with it,
;; explain degrades to a single whole-input problem rather than guess.

(ns clojure.spec.alpha
  (:require [clojure.test.check.generators :as gen]))

;; ---------------------------------------------------------------------------
;; Spec AST constructors + registry
;;
;; A spec is data: {:op :cat|:alt|:star|:plus|:opt, ...} or a bare predicate
;; (fn) / keyword ref.

(defn cat [& kvs] {:op :cat :pairs (mapv vec (partition 2 kvs))})
(defn alt [& kvs] {:op :alt :pairs (mapv vec (partition 2 kvs))})
(defn * [re] {:op :star :re re})
(defn + [re] {:op :plus :re re})
(defn ? [re] {:op :opt :re re})

;; Non-regex (scalar / collection) spec constructors — clz#28A.
;;
;; NOTE: `and`, `or` and `keys` shadow their clojure.core counterparts for the
;; REST of this file. No bare `and`/`or`/`keys` may appear below this point —
;; clz resolves vars sequentially at compile time, so such a call site becomes a
;; call to these constructors, which return an always-truthy map. Use cond/if.
;; The same already applies to `*`, `+` and `?` above: use `inc`, never `(+ i 1)`.
(defn and [& specs] {:op :and :specs (vec specs)})
(defn or [& kvs] {:op :or :pairs (mapv vec (partition 2 kvs))})
(defn nilable [spec] {:op :nilable :spec spec})
(defn coll-of [spec] {:op :coll-of :spec spec})
(defn tuple [& specs] {:op :tuple :specs (vec specs)})

;; :req / :opt match the map key exactly; :req-un / :opt-un match the
;; *unqualified* keyword while still resolving the spec by the full key.
(defn keys [& kvs]
  (let [m (apply hash-map kvs)]
    {:op :keys
     :req (vec (get m :req []))
     :opt (vec (get m :opt []))
     :req-un (vec (get m :req-un []))
     :opt-un (vec (get m :opt-un []))}))

(def registry (atom {}))

;; clz#244. Compiled grammars are cached per spec value and NEVER released:
;; grammar ids are monotonic and never recycled (src/zig/runtime/derivative_builtins.zig),
;; ADR 0001 declares compiled grammars safe for indefinite concurrent reuse, and a
;; concurrent future may be mid-parse with any live handle. The entry holds :preds
;; alongside :handle because compile-node produces both from one walk — caching the
;; grammar without its predicate vector would mis-index the match matrix.
(def grammar-cache (atom {}))

(defn def-impl [k spec]
  (swap! registry assoc k spec)
  (reset! grammar-cache {})
  k)
(defn get-spec [k] (get @registry k))
(defn spec-def [k spec] (def-impl k spec))

;; JVM-shaped name for spec-def. NOTE: this is a fn, not a macro — clz's reader
;; cannot auto-resolve ::kw, so keys are written fully qualified anyway and a
;; macro would buy nothing. Shadows the core `def` special form for the rest of
;; this ns; no bare `def` may appear below (`defn` is unaffected). Callers must
;; write the alias-qualified form `(s/def :ns/k spec)` — an unqualified
;; `(def :ns/k spec)` is claimed by the special form.
(defn def [k spec] (def-impl k spec))

(def invalid :clojure.spec.alpha/invalid)

;; ---------------------------------------------------------------------------
;; Compile spec AST -> engine grammar form (s-exprs of symbol-headed lists) +
;; a parallel `preds` vector. State atom: {:preds [] :labels {}}.
;;
;; leaf <-> compile-node are mutually recursive (recursion via fix/nt for
;; keyword refs); clz resolves forward refs at call time so order is fine.

(defn fold [op forms empty-form]
  (if (empty? forms)
    empty-form
    (reduce (fn [acc f] (list op acc f)) (first forms) (rest forms))))

(defn leaf [state pred]
  ;; pred is a fn predicate or a keyword ref into the registry.
  (if (keyword? pred)
    (let [labels (:labels @state)]
      (if (contains? labels pred)
        (list 'nt (get labels pred))
        (let [spec (get-spec pred)]
          (if (nil? spec)
            (throw {:msg (str "unknown spec ref " pred)})
            (let [lbl (count labels)]
              (swap! state assoc-in [:labels pred] lbl)
              (list 'fix lbl (compile-node state spec)))))))
    ;; A non-regex spec (a map) is not callable, so wrap it into a predicate
    ;; closure for the match matrix. Bare fn predicates pass through unchanged.
    (let [idx (count (:preds @state))
          p (if (map? pred)
              (fn [v] (not= invalid (conform pred v)))
              pred)]
      (swap! state update :preds conj p)
      (list 'pred-term idx))))

(defn capture-node [state tag node]
  (list 'capture tag (compile-node state node)))

(defn compile-pairs [state pairs]
  (map-indexed (fn [i p] (capture-node state i (second p))) pairs))

(defn compile-node [state node]
  (cond
    (keyword? node) (leaf state node)
    (fn? node) (leaf state node)
    ;; Only regex ops compile to grammar; a non-regex spec map falls through to
    ;; `leaf`, which wraps it into a predicate closure.
    (regex-spec? node)
    (case (:op node)
      :cat (fold 'cat (compile-pairs state (:pairs node)) (list 'eps))
      :alt (fold 'alt (compile-pairs state (:pairs node)) (list 'mt))
      :star (list 'star (capture-node state 0 (:re node)))
      :plus (let [b (capture-node state 0 (:re node))] (list 'cat b (list 'star b)))
      :opt (list 'alt (capture-node state 0 (:re node)) (list 'capture 1 (list 'eps))))
    :else (leaf state node)))

;; ---------------------------------------------------------------------------
;; Assemble: walk the spec AST alongside the engine's positional parse tree.
;;
;; Captures fence off each component's tree, including raw map/nil values.
;; Concatenations and derivative-created alternatives between captures are
;; implementation structure; only capture tags identify spec components.

;; Visit each structural node once. Capture nodes fence off their payloads;
;; prepending left before right preserves the engine's component order.
(defn cat-seq [t]
  (loop [pending (list t) result []]
    (if (empty? pending)
      result
      (let [node (first pending) remaining (rest pending)]
        (cond
          (nil? node) (recur remaining result)
          (contains? node :capture) (recur remaining (conj result node))
          (contains? node :cat)
          (let [pair (:cat node)]
            (recur (cons (nth pair 0) (cons (nth pair 1) remaining)) result))
          (contains? node :alt) (recur (cons (:v node) remaining) result)
          :else (recur remaining result))))))

;; A nil predicate result still contributes a cat key. Only unproductive cats,
;; repetitions and absent optionals omit their keys; an alt always contributes
;; its tag, even when its branch matches no input.
(defn empty-match? [node tree]
  (cond
    (keyword? node) (empty-match? (get-spec node) tree)
    (regex-spec? node)
    (let [children (cat-seq tree)]
      (case (:op node)
        :cat (every? (fn [c]
                       (empty-match? (second (nth (:pairs node) (:capture c))) (:v c)))
                     children)
        :alt false
        :star (every? (fn [c] (empty-match? (:re node) (:v c))) children)
        :plus (every? (fn [c] (empty-match? (:re node) (:v c))) children)
        :opt (= 1 (:capture (first children)))))
    :else false))

(defn assemble-node [node tree]
  (cond
    (fn? node) tree
    (keyword? node) (assemble-node (get-spec node) tree)
    (regex-spec? node)
    (let [children (cat-seq tree)]
      (case (:op node)
        :cat (reduce (fn [acc c]
                       (let [pair (nth (:pairs node) (:capture c))
                             sub (second pair)]
                         (if (empty-match? sub (:v c))
                           acc
                           (assoc acc (first pair) (assemble-node sub (:v c))))))
                     {} children)
        :alt (let [c (first children)
                   pair (nth (:pairs node) (:capture c))]
               [(first pair) (assemble-node (second pair) (:v c))])
        :star (mapv (fn [c] (assemble-node (:re node) (:v c)))
                    (remove (fn [c] (empty-match? (:re node) (:v c))) children))
        :plus (mapv (fn [c] (assemble-node (:re node) (:v c)))
                    (remove (fn [c] (empty-match? (:re node) (:v c))) children))
        :opt (let [c (first children)]
               (if (= 1 (:capture c)) nil (assemble-node (:re node) (:v c))))))
    (map? node) (conform node tree)
    :else tree))

;; ---------------------------------------------------------------------------
;; conform / valid?

(defn build-matrix [preds xs]
  (mapv (fn [x] (mapv (fn [p] (boolean (p x))) preds)) xs))

(def regex-ops #{:cat :alt :star :plus :opt})

;; Follow keyword refs through the registry until a non-keyword spec is reached.
;; Throws on an unregistered key, matching `leaf`'s behaviour on the regex path.
(defn resolve-spec [spec]
  (if (keyword? spec)
    (let [s (get-spec spec)]
      (if (nil? s)
        (throw {:msg (str "unknown spec ref " spec)})
        (resolve-spec s)))
    spec))

(defn regex-spec? [spec]
  (if (map? spec) (contains? regex-ops (:op spec)) false))

;; Capture the root too: a successful epsilon/nil tree must remain distinct
;; from the builtin's nil result for rejected input.
(defn cache-entry [spec]
  (let [hit (get @grammar-cache spec)]
    (if (nil? hit)
      (let [state (atom {:preds [] :labels {}})
            gform (capture-node state 0 spec)
            entry {:handle (clz/compile-grammar gform) :preds (:preds @state)}]
        (swap! grammar-cache assoc spec entry)
        entry)
      hit)))

(defn conform-seq [spec xs]
  (let [entry (cache-entry spec)
        xv (vec xs)
        matrix (build-matrix (:preds entry) xv)
        tree (clz/parse-spec-grammar (:handle entry) xv matrix)]
    (if (nil? tree)
      invalid
      (assemble-node spec (:v tree)))))

;; Each spec sees the value conformed by the previous one (JVM semantics).
(defn conform-and [specs x]
  (loop [ss specs acc x]
    (if (empty? ss)
      acc
      (let [r (conform (first ss) acc)]
        (if (= r invalid)
          invalid
          (recur (rest ss) r))))))

;; First matching branch wins; result is [key conformed-value].
(defn conform-or [pairs x]
  (loop [ps pairs]
    (if (empty? ps)
      invalid
      (let [pair (first ps)
            k (nth pair 0)
            sub (nth pair 1)
            r (conform sub x)]
        (if (= r invalid)
          (recur (rest ps))
          [k r])))))

(defn conform-coll-of [sub xs]
  (if (coll? xs)
    (loop [items (seq xs) acc []]
      (if (empty? items)
        acc
        (let [r (conform sub (first items))]
          (if (= r invalid)
            invalid
            (recur (rest items) (conj acc r))))))
    invalid))

;; NOTE `(inc i)`, never `(+ i 1)`: `+` is shadowed in this ns by the s/+ regex
;; constructor above. A later `(+ i 1)` calls that 1-arity spec constructor and
;; dies with "Wrong number of args (2) passed to: +".
(defn conform-tuple [specs xs]
  (if (coll? xs)
    (let [xv (vec xs)]
      (if (not= (count xv) (count specs))
        invalid
        (loop [i 0 acc []]
          (if (= i (count specs))
            acc
            (let [r (conform (nth specs i) (nth xv i))]
              (if (= r invalid)
                invalid
                (recur (inc i) (conj acc r))))))))
    invalid))

;; clz's `name` does NOT strip the namespace: (name :a.b/c) => "a.b/c". Strip it
;; by hand so :req-un/:opt-un can look up the unqualified key in the value map.
;; No clojure.string require — the embedded namespaces stay dependency-free.
(defn unqualify [k]
  (let [n (name k)]
    (loop [i (dec (count n))]
      (cond
        (< i 0) k
        (= "/" (subs n i (inc i))) (keyword (subs n (inc i)))
        :else (recur (dec i))))))

;; Check one declared key against the value map.
;;   spec-key  — the registry key (always fully qualified)
;;   map-key   — the key to look up in the value map
;;   required? — missing key is a failure
(defn keys-check-one [m spec-key map-key required?]
  (if (contains? m map-key)
    (let [sub (get-spec spec-key)]
      (if (nil? sub)
        true
        (not= invalid (conform sub (get m map-key)))))
    (not required?)))

(defn keys-check-group [m spec-keys unqualified? required?]
  (loop [ks spec-keys]
    (if (empty? ks)
      true
      (let [sk (first ks)
            mk (if unqualified? (unqualify sk) sk)]
        (if (keys-check-one m sk mk required?)
          (recur (rest ks))
          false)))))

;; The nested `if` ladder is deliberate — `and` is shadowed in this ns.
;; Conform returns the map unchanged (no per-value replacement), matching the JVM.
(defn conform-keys [s m]
  (if (map? m)
    (if (keys-check-group m (:req s) false true)
      (if (keys-check-group m (:opt s) false false)
        (if (keys-check-group m (:req-un s) true true)
          (if (keys-check-group m (:opt-un s) true false)
            m
            invalid)
          invalid)
        invalid)
      invalid)
    invalid))

;; Non-regex path: a single value, no engine.
(defn conform-scalar [spec x]
  (let [s (resolve-spec spec)]
    (cond
      (fn? s) (if (s x) x invalid)
      (map? s) (case (:op s)
                 :and (conform-and (:specs s) x)
                 :or (conform-or (:pairs s) x)
                 :nilable (if (nil? x) nil (conform (:spec s) x))
                 :coll-of (conform-coll-of (:spec s) x)
                 :tuple (conform-tuple (:specs s) x)
                 :keys (conform-keys s x)
                 invalid)
      :else invalid)))

;; Dispatch on the SPEC, not the value. Note the original `spec` — not the
;; resolved one — is handed to `conform-seq`: the regex path needs the keyword
;; so `leaf` can register a `fix` label for it, which is what makes recursive
;; registry specs terminate. Resolving first would re-enter compile-node forever.
(defn conform [spec x]
  (if (regex-spec? (resolve-spec spec))
    (conform-seq spec x)
    (conform-scalar spec x)))

(defn valid? [spec x] (not= invalid (conform spec x)))

;; ---------------------------------------------------------------------------
;; explain / explain-data — clz#242
;;
;; clz has no fn-value -> var reverse lookup (a builtin is a bare fn pointer),
;; so JVM's `:pred clojure.core/int?` is not reproducible. Builtin fn values ARE
;; valid map keys though — equality is pointer equality, hashing is @intFromPtr —
;; so a lookup table keyed by the fn itself recovers the name.
;;
;; EVERY symbol below must exist in clz: this is an @embedFile'd namespace, and a
;; single undefined var kills the whole compilation unit, disabling
;; clojure.spec.alpha for every user. Known absent on v45 and deliberately NOT
;; listed: any? associative? counted? future? bigdec? reversible? simple-ident?
(def pred-names
  {int? 'int?, string? 'string?, keyword? 'keyword?, symbol? 'symbol?,
   number? 'number?, float? 'float?, double? 'double?, boolean? 'boolean?,
   nil? 'nil?, some? 'some?, map? 'map?, vector? 'vector?, list? 'list?,
   set? 'set?, coll? 'coll?, seq? 'seq?, sequential? 'sequential?,
   fn? 'fn?, ifn? 'ifn?, char? 'char?, pos? 'pos?, neg? 'neg?, zero? 'zero?,
   even? 'even?, odd? 'odd?, empty? 'empty?, identity 'identity,
   true? 'true?, false? 'false?, ratio? 'ratio?, decimal? 'decimal?,
   bytes? 'bytes?, uuid? 'uuid?, inst? 'inst?,
   qualified-keyword? 'qualified-keyword?, simple-keyword? 'simple-keyword?,
   qualified-symbol? 'qualified-symbol?, simple-symbol? 'simple-symbol?,
   nat-int? 'nat-int?, pos-int? 'pos-int?, neg-int? 'neg-int?,
   indexed? 'indexed?, record? 'record?, delay? 'delay?, var? 'var?,
   class? 'class?, int 'int, rational? 'rational?, seqable? 'seqable?,
   tagged-literal? 'tagged-literal?, uri? 'uri?, sorted? 'sorted?,
   not-empty 'not-empty, ident? 'ident?, qualified-ident? 'qualified-ident?})

;; Known core predicate -> its symbol; anything else (a user fn) passes through
;; unchanged, so the printer can pr-str it as #<fn foo> rather than throwing.
(defn pred-form [p] (get pred-names p p))

(defn problem [path pred v via in]
  {:path path :pred pred :val v :via via :in in})

;; Like resolve-spec, but collects each registry keyword it walks through — that
;; collected chain is exactly what :via reports.
(defn resolve-via [spec via]
  (if (keyword? spec)
    (let [s (get-spec spec)]
      (if (nil? s)
        (throw {:msg (str "unknown spec ref " spec)})
        (resolve-via s (conj via spec))))
    [spec via]))

;; Each conjunct sees the value conformed by the previous one, mirroring
;; conform-and; the first one that fails is the one explained.
(defn explain-and [specs x path via in]
  (loop [ss specs acc x]
    (if (empty? ss)
      []
      (let [sub (first ss)
            r (conform sub acc)]
        (if (= r invalid)
          (explain* sub acc path via in)
          (recur (rest ss) r))))))

;; Only reached when every branch failed, so every branch contributes a problem.
;; :or adds the branch key to :path and nothing to :in.
(defn explain-or [pairs x path via in]
  (reduce (fn [acc pair]
            (into acc (explain* (nth pair 1) x (conj path (nth pair 0)) via in)))
          []
          pairs))

;; Two problems: the inner spec's, under the ::pred path, plus a synthetic nil?
;; failure under ::nil. Order is fixed here — the JVM's own order varies with the
;; inner spec's kind, so it is not a contract worth matching.
(defn explain-nilable [sub x path via in]
  (into (explain* sub x (conj path :clojure.spec.alpha/pred) via in)
        [(problem (conj path :clojure.spec.alpha/nil) 'nil? x via in)]))

;; :coll-of contributes the element index to :in and nothing to :path.
;; First failing element only, matching the JVM.
(defn explain-coll-of [sub xs path via in]
  (if (coll? xs)
    (loop [items (seq xs) i 0]
      (if (empty? items)
        []
        (let [item (first items)]
          (if (= invalid (conform sub item))
            (explain* sub item path via (conj in i))
            (recur (rest items) (inc i))))))
    [(problem path 'coll? xs via in)]))

;; :tuple contributes the slot index to BOTH :path and :in. A count mismatch is a
;; synthesized form, matching the JVM byte-for-byte.
(defn explain-tuple [specs xs path via in]
  (if (coll? xs)
    (let [xv (vec xs)
          n (count specs)]
      (if (not= (count xv) n)
        [(problem path (list '= (list 'count '%) n) xs via in)]
        (loop [i 0]
          (if (= i n)
            []
            (let [sub (nth specs i)
                  item (nth xv i)]
              (if (= invalid (conform sub item))
                (explain* sub item (conj path i) via (conj in i))
                (recur (inc i))))))))
    [(problem path 'coll? xs via in)]))

;; One declared-key group. `unqualified?` selects the :req-un/:opt-un behaviour:
;; the map key is the stripped keyword, but the registry lookup (and therefore
;; :via) still uses the fully-qualified spec key.
;; A missing required key is a synthesized form problem at the CURRENT path/in --
;; it describes the map, not a position inside it.
(defn explain-keys-group [m spec-keys unqualified? required? path via in]
  (reduce (fn [acc sk]
            (let [mk (if unqualified? (unqualify sk) sk)]
              (cond
                (contains? m mk)
                (let [sub (get-spec sk)]
                  (if (nil? sub)
                    acc
                    (if (= invalid (conform sub (get m mk)))
                      (into acc (explain* sk (get m mk)
                                          (conj path mk) via (conj in mk)))
                      acc)))
                required? (conj acc (problem path (list 'contains? '% mk) m via in))
                :else acc)))
          []
          spec-keys))

;; The nested `into` ladder is deliberate: `and`/`or` are shadowed in this ns.
(defn explain-keys [s m path via in]
  (if (map? m)
    (into (into (into (explain-keys-group m (:req s) false true path via in)
                      (explain-keys-group m (:opt s) false false path via in))
                (explain-keys-group m (:req-un s) true true path via in))
          (explain-keys-group m (:opt-un s) true false path via in))
    [(problem path 'map? m via in)]))

;; --- regex diagnosis --------------------------------------------------------
;; The derivative engine answers only "does R match exactly this input" and
;; cannot say where a parse died. explain runs solely on the failure path, so it
;; does not need the engine: this backtracking matcher over the spec AST finds
;; the furthest position reached and what was expected there. Spec regexes are
;; tiny and this runs only after something already failed, so the cost of
;; backtracking is irrelevant. The engine remains authoritative for conform.

;; Keep every failure at the DEEPEST index reached; a shallower one is noise, and
;; several at the same depth are real alternatives (one per alt branch).
;; Each item carries its own :i so fail-problems can index the value.
(defn note-fail [fail i path node kind]
  (let [item {:path path :node node :kind kind :i i}]
    (swap! fail (fn [cur]
                  (cond
                    (nil? cur) {:i i :items [item]}
                    (> i (:i cur)) {:i i :items [item]}
                    (= i (:i cur)) {:i (:i cur) :items (conj (:items cur) item)}
                    :else cur)))))

;; Positions reachable after matching `node` starting at index i.
;;
;; `opt?` marks this exploration as a SPECULATIVE optional repetition — the body
;; of a star/opt, or a plus beyond its first mandatory match. Running out of
;; input there is not a failure (zero-or-more is already satisfied), so an
;; :insufficient note would be pure noise: JVM reports only `[:y]` for
;; (s/cat :xs (s/* int?) :y string?) on [1 2 3], never a `[:xs]` problem.
;; A :pred failure inside a star IS real and IS reported by the JVM — e.g.
;; (s/* int?) on [1 "x"] — so only :insufficient is suppressed, never :pred.
(defn re-ends [node xv i path via fail opt?]
  (if (regex-spec? (resolve-spec node))
    (let [s (resolve-spec node)]
      (case (:op s)
        :cat (reduce (fn [ps pair]
                       (vec (distinct (mapcat
                                        (fn [p] (re-ends (nth pair 1) xv p
                                                         (conj path (nth pair 0)) via fail opt?))
                                        ps))))
                     [i]
                     (:pairs s))
        :alt (vec (distinct (mapcat
                              (fn [pair] (re-ends (nth pair 1) xv i
                                                  (conj path (nth pair 0)) via fail opt?))
                              (:pairs s))))
        :star (loop [frontier [i] seen [i]]
                (let [nxt (vec (distinct (remove (fn [p] (some (fn [q] (= q p)) seen))
                                                 (mapcat (fn [p] (re-ends (:re s) xv p path via fail true))
                                                         frontier))))]
                  (if (empty? nxt) seen (recur nxt (into seen nxt)))))
        ;; First repetition is mandatory (inherits opt?), the rest are optional.
        :plus (let [firsts (re-ends (:re s) xv i path via fail opt?)]
                (vec (distinct (mapcat
                                 (fn [p] (re-ends {:op :star :re (:re s)} xv p path via fail true))
                                 firsts))))
        :opt (vec (distinct (into [i] (re-ends (:re s) xv i path via fail true))))
        []))
    ;; A non-regex member consumes exactly one element.
    (if (>= i (count xv))
      (do (if opt? nil (note-fail fail i path node :insufficient)) [])
      (if (= invalid (conform node (nth xv i)))
        (do (note-fail fail i path node :pred) [])
        [(inc i)]))))

(defn fail-problems [items xv path via in]
  (reduce (fn [acc it]
            (if (= :insufficient (:kind it))
              (conj acc (assoc (problem (:path it)
                                        (if (fn? (:node it)) (pred-form (:node it)) (:node it))
                                        (list) via in)
                               :reason "Insufficient input"))
              (into acc (explain* (:node it) (nth xv (:i it)) (:path it) via
                                  (conj in (:i it))))))
          []
          items))

(defn explain-regex [s xs path via in]
  ;; The engine is authoritative: ask it first. Every other explain arm does its
  ;; own validity check (the fn arm calls the predicate, coll-of/tuple/keys call
  ;; conform per element/key); this is the regex arm's, and without it a VALID
  ;; input falls into the safety valve below and reports a spurious problem.
  (if (not= invalid (conform s xs))
    []
    (let [xv (vec xs)
          n (count xv)
          fail (atom nil)
          ends (re-ends s xv 0 path via fail false)
          f @fail]
      (cond
        ;; 1. Safety valve: conform already said invalid, yet the matcher thinks
        ;;    this input matches — they genuinely disagree. Never guess; emit one
        ;;    honest whole-input problem.
        (some (fn [e] (= e n)) ends) [(problem path s xs via in)]
        ;; 2. Something was expected here and did not match, or the input ran out.
        ;;    `ends` is legitimately EMPTY here, which is why this arm must not
        ;;    compare against a max over `ends`.
        (not (nil? f)) (fail-problems (:items f) xv path via in)
        ;; 3. Nothing failed anywhere: the regex matched a prefix and is complete
        ;;    (a fixed-arity cat), so the remainder is simply unconsumable.
        :else (let [stop (reduce (fn [a b] (if (> b a) b a)) 0 ends)]
                [(assoc (problem path s (drop stop xs) via (conj in stop))
                        :reason "Extra input")])))))

;; The walker. `path` is the position in the SPEC, `in` the position in the
;; VALUE, `via` the registry-keyword chain. Returns [] for a valid value.
(defn explain* [spec x path via in]
  (let [rv (resolve-via spec via)
        s (nth rv 0)
        v2 (nth rv 1)]
    (cond
      (fn? s) (if (s x) [] [(problem path (pred-form s) x v2 in)])
      (map? s) (case (:op s)
                 :and (explain-and (:specs s) x path v2 in)
                 :or (explain-or (:pairs s) x path v2 in)
                 :nilable (if (nil? x)
                            []
                            (explain-nilable (:spec s) x path v2 in))
                 :coll-of (explain-coll-of (:spec s) x path v2 in)
                 :tuple (explain-tuple (:specs s) x path v2 in)
                 :keys (explain-keys s x path v2 in)
                 :cat (explain-regex s x path v2 in)
                 :alt (explain-regex s x path v2 in)
                 :star (explain-regex s x path v2 in)
                 :plus (explain-regex s x path v2 in)
                 :opt (explain-regex s x path v2 in)
                 [(problem path s x v2 in)])
      :else [(problem path s x v2 in)])))

(defn explain-data [spec x]
  (let [ps (explain* spec x [] [] [])]
    (if (empty? ps)
      nil
      {:clojure.spec.alpha/problems ps
       :clojure.spec.alpha/spec spec
       :clojure.spec.alpha/value x})))

;; <pr-str val> - failed: <reason-or-pred>[ in: <in>][ at: <path>][ spec: <last via>]
;; The JVM abbreviates its :pred form when printing; clz stores the abbreviated
;; form directly, so this just pr-strs whatever :pred holds.
(defn problem-line [p]
  (let [head (str (pr-str (:val p)) " - failed: "
                  (if (nil? (:reason p)) (pr-str (:pred p)) (:reason p)))
        with-in (if (empty? (:in p)) head (str head " in: " (pr-str (:in p))))
        with-at (if (empty? (:path p)) with-in (str with-in " at: " (pr-str (:path p))))]
    (if (empty? (:via p))
      with-at
      (str with-at " spec: " (pr-str (last (:via p)))))))

(defn explain-str [spec x]
  (let [d (explain-data spec x)]
    (if (nil? d)
      "Success!\n"
      (reduce (fn [acc p] (str acc (problem-line p) "\n"))
              ""
              (:clojure.spec.alpha/problems d)))))

(defn explain [spec x] (print (explain-str spec x)) nil)

;; ---------------------------------------------------------------------------
;; fdef / instrument / unstrument — clz#244
;;
;; Only :args is enforced by instrument, matching the JVM: :ret and :fn are
;; stest/check's job (spec sub-project E), not instrument's.

(def fdef-registry (atom {}))

(defn qualify-sym [sym]
  ;; (ns-name *ns*), never (str *ns*) — the latter yields "#namespace[user]".
  (if (nil? (namespace sym))
    (symbol (str (ns-name *ns*)) (str sym))
    sym))

(defn fdef-impl [sym m]
  (swap! fdef-registry assoc sym m)
  sym)

(defn fspec-of [sym] (get @fdef-registry sym))

;; A macro so callers write an unquoted symbol, as on the JVM. Macro expansion
;; sees the CALLER's *ns*, so qualification happens correctly at expansion time.
(defmacro fdef [sym & kvs]
  (list 'clojure.spec.alpha/fdef-impl
        (list 'quote (qualify-sym sym))
        (cons 'hash-map kvs)))

(def instrumented (atom {}))

(defn instrument-wrapper [sym args-spec f]
  (fn [& args]
    (if (= invalid (conform args-spec args))
      (throw (ex-info (str "Call to " sym " did not conform to spec:\n"
                           (explain-str args-spec args))
                      (explain-data args-spec args)))
      (apply f args))))

(defn instrument-one [sym]
  ;; Idempotent: an already-instrumented symbol is skipped, so a second call
  ;; cannot nest wrappers around the wrapper.
  (cond
    (contains? @instrumented sym) nil
    :else
    (let [v (resolve sym)
          m (fspec-of sym)
          args-spec (get m :args)]
      (cond
        (nil? v) nil
        (nil? args-spec) nil
        :else
        (let [original (var-get v)]
          (swap! instrumented assoc sym original)
          (alter-var-root v (fn [f] (instrument-wrapper sym args-spec f)))
          sym)))))

(defn unstrument-one [sym]
  ;; Guards on `contains?`, NOT on the stashed value — a var whose value is nil
  ;; stashes nil, and a (nil? original) test would refuse to restore it forever.
  (cond
    (not (contains? @instrumented sym)) nil
    :else
    (let [original (get @instrumented sym)
          v (resolve sym)]
      (cond
        (nil? v) nil
        :else
        (do (alter-var-root v (fn [_] original))
            (swap! instrumented dissoc sym)
            sym)))))

(defn instrument
  ([] (vec (remove nil? (map instrument-one (clojure.core/keys @fdef-registry)))))
  ([sym] (vec (remove nil? [(instrument-one sym)]))))

(defn unstrument
  ([] (vec (remove nil? (map unstrument-one (clojure.core/keys @instrumented)))))
  ([sym] (vec (remove nil? [(unstrument-one sym)]))))

;; ---------------------------------------------------------------------------
;; Generator derivation / exercise — clz#245. Generators retain test.check's
;; (fn [rng size] value) ABI. Unknown predicates require an override factory.

(def predicate-generators
  {int? gen/int, nat-int? gen/nat, pos-int? gen/s-pos-int,
   neg-int? gen/s-neg-int, number? (gen/one-of [gen/int gen/double]),
   float? gen/double, double? gen/double, string? gen/string,
   boolean? gen/boolean, nil? (gen/return nil),
   true? (gen/return true), false? (gen/return false),
   keyword? gen/keyword, simple-keyword? gen/keyword,
   symbol? gen/symbol, simple-symbol? gen/symbol,
   qualified-keyword? (gen/fmap (fn [k] (keyword (str "generated/" (name k)))) gen/keyword),
   qualified-symbol? (gen/fmap (fn [s] (symbol (str "generated/" s))) gen/symbol),
   ident? (gen/one-of [gen/keyword gen/symbol]),
   qualified-ident? (gen/return :generated/value),
   char? gen/char, pos? gen/s-pos-int, neg? gen/s-neg-int,
   zero? (gen/return 0), even? (gen/fmap (fn [n] (clojure.core/* 2 n)) gen/int),
   odd? (gen/fmap (fn [n] (inc (clojure.core/* 2 n))) gen/int),
   vector? (gen/vector gen/simple-type),
   list? (gen/fmap (fn [v] (apply list v)) (gen/vector gen/simple-type)),
   seq? (gen/list gen/simple-type), sequential? (gen/vector gen/simple-type),
   set? (gen/set gen/simple-type), map? (gen/map gen/keyword gen/simple-type),
   coll? (gen/vector gen/simple-type), indexed? (gen/vector gen/simple-type),
   seqable? (gen/vector gen/simple-type), empty? (gen/return []),
   some? (gen/such-that some? gen/any), identity (gen/return true),
   fn? (gen/return identity), ifn? (gen/return identity),
   bytes? (gen/fmap byte-array (gen/vector (gen/choose 0 255))),
   ratio? (gen/return 1/2), rational? (gen/one-of [gen/int (gen/return 1/2)]),
   decimal? (gen/return 1M),
   uuid? (gen/return #uuid "00000000-0000-4000-8000-000000000001"),
   inst? (gen/return #inst "2026-01-01T00:00:00Z"),
   not-empty (gen/sized (fn [size] (gen/vector gen/simple-type 1 (max 1 size))))})

(defn generator-error [message data]
  (throw (ex-info (str "s/gen: " message) data)))

(defn generator-children [spec]
  (case (:op spec)
    :and (if (empty? (:specs spec)) [] [(first (:specs spec))])
    :or (mapv second (:pairs spec))
    :nilable [(:spec spec)]
    :coll-of [(:spec spec)]
    :tuple (:specs spec)
    :keys (vec (concat (:req spec) (:opt spec) (:req-un spec) (:opt-un spec)))
    :cat (mapv second (:pairs spec))
    :alt (mapv second (:pairs spec))
    :star [(:re spec)]
    :plus [(:re spec)]
    :opt [(:re spec)]
    (generator-error "unsupported spec form" {:spec spec})))

(defn validate-generatable [spec overrides seen]
  (cond
    (contains? overrides spec) nil
    (keyword? spec)
    (if (not (contains? seen spec))
      (let [resolved (get-spec spec)]
        (if (nil? resolved) (generator-error "unregistered spec" {:spec spec}))
        (validate-generatable resolved overrides (conj seen spec))))
    (fn? spec)
    (if (not (contains? predicate-generators spec))
      (generator-error "no generator for predicate; supply an override factory"
                       {:predicate (pred-form spec)}))
    (map? spec) (doseq [child (generator-children spec)]
                  (validate-generatable child overrides seen))
    :else (generator-error "unsupported spec" {:spec spec})))

(defn generation-choice [rng size lo hi]
  ((gen/choose lo hi) rng size))

(defn draw-regex-component [spec rng size overrides budget depth]
  (let [value (draw-spec-value spec rng size overrides budget depth)]
    (if (regex-spec? (resolve-spec spec)) value [value])))

(defn draw-components [specs rng size overrides budget depth]
  (reduce (fn [result child]
            (into result (draw-regex-component child rng size overrides budget depth)))
          [] specs))

(defn draw-repetition [spec rng size overrides budget depth minimum]
  (let [n (generation-choice rng size minimum (max minimum size))]
    (loop [i 0 result []]
      (if (= i n) result
          (recur (inc i)
                 (into result (draw-regex-component spec rng size overrides budget depth)))))))

(defn draw-key-group [result spec-keys unqualified? required? rng size overrides budget depth]
  (reduce (fn [acc key]
            (if (if required? true (= 1 (generation-choice rng size 0 1)))
              (assoc acc (if unqualified? (unqualify key) key)
                     (draw-spec-value key rng size overrides budget depth))
              acc))
          result spec-keys))

(defn draw-spec-value [spec rng size overrides budget depth]
  ;; Shared fuel bounds nested/recursive expansion, rather than silently
  ;; truncating a value to make it conform. The outer draw retries exhaustion.
  (if (>= depth 64) (throw :clojure.spec.alpha/generation-exhausted))
  (if (neg? (swap! budget dec)) (throw :clojure.spec.alpha/generation-exhausted))
  (let [next-depth (inc depth)]
    (cond
      (contains? overrides spec) ((get overrides spec) rng size)
      (keyword? spec) (draw-spec-value (get-spec spec) rng size overrides budget next-depth)
      (fn? spec) ((get predicate-generators spec) rng size)
      :else
      (case (:op spec)
        :and (if (empty? (:specs spec))
               (gen/any rng size)
               (draw-spec-value (first (:specs spec)) rng size overrides budget next-depth))
        :or (let [pairs (:pairs spec)]
              (if (empty? pairs) (generator-error "empty or" {:spec spec}))
              (draw-spec-value (second (nth pairs (generation-choice rng size 0 (dec (count pairs)))))
                               rng size overrides budget next-depth))
        :nilable (if (= 0 (generation-choice rng size 0 1)) nil
                     (draw-spec-value (:spec spec) rng size overrides budget next-depth))
        :coll-of (let [n (generation-choice rng size 0 size)]
                   (loop [i 0 result []]
                     (if (= i n) result
                         (recur (inc i) (conj result (draw-spec-value (:spec spec) rng size
                                                                   overrides budget next-depth))))))
        :tuple (mapv (fn [child] (draw-spec-value child rng size overrides budget next-depth))
                     (:specs spec))
        :keys (let [required (draw-key-group {} (:req spec) false true rng size overrides budget next-depth)
                    required-un (draw-key-group required (:req-un spec) true true rng size overrides budget next-depth)
                    optional (draw-key-group required-un (:opt spec) false false rng size overrides budget next-depth)]
                (draw-key-group optional (:opt-un spec) true false rng size overrides budget next-depth))
        :cat (draw-components (mapv second (:pairs spec)) rng size overrides budget next-depth)
        :alt (let [pairs (:pairs spec)]
               (if (empty? pairs) (generator-error "empty alt" {:spec spec}))
               (draw-regex-component
                 (second (nth pairs (generation-choice rng size 0 (dec (count pairs)))))
                 rng size overrides budget next-depth))
        :star (draw-repetition (:re spec) rng size overrides budget next-depth 0)
        :plus (draw-repetition (:re spec) rng size overrides budget next-depth 1)
        :opt (if (= 0 (generation-choice rng size 0 1)) []
                 (draw-regex-component (:re spec) rng size overrides budget next-depth))))))

(defn gen
  ([spec] (gen spec {}))
  ([spec overrides]
   (if (not (map? overrides)) (generator-error "overrides must be a map" {}))
   (let [generators (reduce (fn [acc entry]
                              (let [factory (second entry)]
                                (if (not (fn? factory))
                                  (generator-error "override must be a generator factory" {:spec (first entry)}))
                                (let [g (factory)]
                                  (if (not (fn? g)) (generator-error "factory did not return a generator" {}))
                                  (assoc acc (first entry) g))))
                            {} overrides)]
     (validate-generatable spec generators #{})
     (fn [rng size]
       (if (not (nat-int? size)) (generator-error "size must be a nonnegative integer" {:size size}))
       (loop [attempt 0]
         (if (= attempt 100)
           (generator-error "could not generate a conforming value"
                            {:spec spec :size size :max-tries 100})
           (let [draw-size (clojure.core/+ size (quot attempt 10))
                 draw (try
                        {:value (draw-spec-value spec rng draw-size generators
                                  (atom (max 128 (clojure.core/* 32 (inc draw-size)))) 0)}
                        (catch Exception e
                          (if (= e :clojure.spec.alpha/generation-exhausted) {} (throw e))))]
             (if (contains? draw :value)
               (let [value (:value draw)]
                 (if (valid? spec value) value (recur (inc attempt))))
               (recur (inc attempt))))))))))

(defn exercise
  ([spec] (exercise spec 10))
  ([spec n] (exercise spec n {}))
  ([spec n overrides]
   (mapv (fn [value] [value (conform spec value)]) (gen/sample (gen spec overrides) n))))
