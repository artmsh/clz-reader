;; clz.core — standard library bootstrapped before user code

;; Dynamic I/O vars — bound before any user code runs
(def ^:dynamic *out* :default-stdout)
(def ^:dynamic *err* :default-stderr)
(def ^:dynamic *warn-on-reflection* false)

;; Printer control vars — read by the Zig printer (pr/prn/print/print-str) to
;; honor *print-length*, *print-level*, *print-dup*, *print-meta* and
;; *print-namespace-maps*. Defaults match a non-REPL Clojure runtime.
(def ^:dynamic *print-length* nil)
(def ^:dynamic *print-level* nil)
(def ^:dynamic *print-dup* nil)
(def ^:dynamic *print-meta* nil)
(def ^:dynamic *print-namespace-maps* nil)
(def ^:dynamic *print-readably* true)
(def ^:dynamic *data-readers* {})
(def ^:dynamic *default-data-reader-fn* nil)

;; REPL result history — rotated by clojure.main/repl after each eval.
;; Bound to nil at process start; user code that depends on them must
;; run inside a (binding [...]) frame (which the REPL provides).
(def ^:dynamic *1 nil)
(def ^:dynamic *2 nil)
(def ^:dynamic *3 nil)
(def ^:dynamic *e nil)

;; Current character input stream. Bound by clojure.main/repl and by the
;; session bootstrap (stdin-backed in future phases; string-backed in tests).
(def ^:dynamic *in* nil)

;; Current namespace — bound by (in-ns ...); read by the compiler at
;; top-level eval to qualify defs. Initial root binding is set by the
;; Zig session bootstrap to the 'user namespace after core.clj loads.
(def ^:dynamic *ns* nil)

;; ---------------------------------------------------------------------------
;; Logical macros — defined first because many definitions below use them.
;; Single-arity with `seq`-based dispatch (the `defmacro` compiler supports
;; one param list; multi-arity would require additional support).
;; ---------------------------------------------------------------------------

(defmacro and [& args]
  (if (nil? (seq args))
    true
    (let [x    (first args)
          more (rest args)]
      (if (nil? (seq more))
        x
        `(let [t# ~x] (if t# (and ~@more) t#))))))

(defmacro or [& args]
  (if (nil? (seq args))
    nil
    (let [x    (first args)
          more (rest args)]
      (if (nil? (seq more))
        x
        `(let [t# ~x] (if t# t# (or ~@more)))))))

;; Predicates
(defn not [x] (if x false true))
;; zero? pos? neg? even? odd? inc dec max min are Zig builtins
;; (core_numeric_builtins.zig) so a non-number throws under their own name.

;; ---------------------------------------------------------------------------
;; Lazy sequences
;; ---------------------------------------------------------------------------

(defmacro lazy-seq [& body]
  `(__lazy-seq-thunk (fn [] ~@body)))

(defmacro delay [& body]
  `(__delay (fn [] ~@body)))

(defn force [x] (if (delay? x) (deref x) x))

(defmacro comment [& body] nil)

(defmacro when [test & body]
  `(if ~test (do ~@body) nil))

(defmacro when-not [test & body]
  (cons (quote when) (cons (list (quote not) test) body)))

(defmacro if-not [test then & else]
  (cons (quote if) (cons (list (quote not) test) (cons then else))))

(defmacro while [test & body]
  `(loop []
     (when ~test
       ~@body
       (recur))))

;; The binding macros below check their binding vector with the builtins
;; `__assert-binding-pairs` / `__assert-binding-pair` (clz#560; see
;; `assertBindingVector` in core_predicate_var_builtins.zig).

(defmacro dotimes [binding & body]
  (__assert-binding-pair "dotimes" binding)
  (let [name (first binding)
        n-expr (second binding)]
    `(loop [~name 0 n# ~n-expr]
       (when (< ~name n#)
         ~@body
         (recur (inc ~name) n#)))))


;; Print family — `pr` and `prn` render values in readable form: strings get
;; quoted (`"..."`) and escapes (`\n`, `\t`, `\r`, `\\`, `"`) are honored.
;; Non-string/collection values fall through to the same rendering as `str`.
;; Defined after `when`/`when-not` macros — those are used in the loop bodies.
(defn pr [& args]
  (loop [xs args is-first true]
    (when (seq xs)
      (when-not is-first (print " "))
      (print (pr-str (first xs)))
      (recur (rest xs) false))))

(defn prn [& args]
  (apply pr args)
  (println))

;; binding: captures dyn-stack depth before pushing, splices all pushes into a
;; single try body, and pops back to the captured depth in finally. On throw,
;; the VM's handler-unwind already restored dyn-stack to the same depth, so the
;; finally pop is an idempotent no-op — the two paths target disjoint regions.
(defn __binding-pushes [bindings]
  ;; Use fully-qualified user/__push-thread-binding! so the emitted form resolves
  ;; correctly even when compiled from a non-user namespace (e.g. smoke-test).
  (if (nil? (seq bindings))
    (quote ())
    (cons (list (quote user/__push-thread-binding!)
                (list (quote var) (first bindings))
                (first (rest bindings)))
          (__binding-pushes (rest (rest bindings))))))

(defmacro binding [bindings & body]
  (__assert-binding-pairs "binding" bindings)
  `(let [depth# (__dyn-stack-depth)]
     (try
       (do
         ~@(__binding-pushes bindings)
         ~@body)
       (finally
         (__pop-thread-bindings-to! depth#)))))

;; Capture *out* into a string by rebinding it to an accumulating atom; the Zig
;; print path appends to a string-valued *out* atom.
(defmacro with-out-str [& body]
  `(let [a# (atom "")]
     (binding [*out* a#]
       ~@body)
     (deref a#)))

(defn print-str [& xs] (with-out-str (apply print xs)))
(defn prn-str [& xs] (with-out-str (apply prn xs)))

(defn iterate [f x]
  (cons x (lazy-seq (iterate f (f x)))))

(defn __range-bounded [start end step]
  (__seq-producer (fn []
    (if (if (pos? step) (< start end) (> start end))
      (cons start (__range-bounded (+ start step) end step))
      nil)) true))

(defn __range-unbounded [start step]
  (__seq-producer (fn []
    (cons start (__range-unbounded (+ start step) step))) true))

(defn range [& args]
  (if (empty? args)
    (__range-unbounded 0 1)
    (if (empty? (rest args))
      (__range-bounded 0 (first args) 1)
      (if (empty? (rest (rest args)))
        (__range-bounded (first args) (second args) 1)
        (if (empty? (rest (rest (rest args))))
          (let [step (first (rest (rest args)))]
            (if (zero? step)
              (throw "range: step must not be zero")
              (__range-bounded (first args) (second args) step)))
          (throw "range: expects 0 to 3 args"))))))

;; ---------------------------------------------------------------------------
;; Core sequence predicates (depend on lazy-seq being defined)
;; ---------------------------------------------------------------------------

;; `empty?` is a builtin (src/zig/stdlib/core_collection_builtins.zig): it takes the
;; O(1) count of a counted receiver instead of materialising a seq (clz#402).
(defn some? [x] (not (nil? x)))
(defn true? [x] (= x true))
(defn false? [x] (= x false))
(defn boolean [x] (if x true false))
(defn not-empty [coll] (if (seq coll) coll nil))

;; Exception info — match clojure.core/{ex-info,ex-data,ex-message,ex-cause}.
;; The map shape is the throwable: throw/catch transports it as-is. defn here
;; is single-arity, so we accept the optional cause via varargs.
(defn ex-info [msg data & more]
  {:type :clz/ex-info :message msg :data data :cause (first more)})
(defn ex-data    [e] (when (map? e) (:data e)))
(defn ex-message [e] (when (map? e) (:message e)))
(defn ex-cause   [e] (when (map? e) (:cause e)))

;; clz throwables are tagged maps (see Exception./ex-info); Throwable->map is the
;; identity on that map, and the printer renders it as #error so that
;; (= (Throwable->map e) (read-string (pr-str e))) holds via the 'error reader.
(defn Throwable->map [t] t)

(defn ident? [x] (or (keyword? x) (symbol? x)))
(defn qualified-ident? [x] (boolean (and (ident? x) (namespace x))))

;; Sequence utilities
(defn second [c] (first (rest c)))

(defmacro cond [& clauses]
  (if (nil? (seq clauses))
    nil
    (let [test (first clauses)
          expr  (first (rest clauses))
          more  (rest (rest clauses))]
      (if (= test :else)
        expr
        `(if ~test ~expr (cond ~@more))))))

(defn last [c]
  (loop [s c]
    (if (empty? (rest s)) (first s) (recur (rest s)))))
(defn next [c] (let [r (rest c)] (if (empty? r) nil r)))
(defn reverse [c] (reduce (fn [a x] (cons x a)) (quote ()) c))
(defn rand-nth [coll] (nth coll (rand-int (count coll))))
(defn take [n c]
  (lazy-seq
    (if (and (pos? n) (seq c))
      (cons (first c) (take (dec n) (rest c)))
      nil)))
(defn drop [n c] (if (or (zero? n) (nil? (seq c))) c (drop (dec n) (rest c))))

;; Compositions of first/next
(defn ffirst [x] (first (first x)))
(defn nfirst [x] (next (first x)))
(defn fnext  [x] (first (next x)))
(defn nnext  [x] (next (next x)))

;; nthrest/nthnext: drop the first n elements (rest- vs next-flavored tail)
(defn nthrest [coll n]
  (loop [n n xs coll]
    (if (and (pos? n) (seq xs)) (recur (dec n) (rest xs)) xs)))
(defn nthnext [coll n]
  (loop [n n xs (seq coll)]
    (if (and xs (pos? n)) (recur (dec n) (next xs)) xs)))

;; HOF
;; 1-arity forms return a transducer: a fn of one reducing fn returning
;; another reducing fn. See `transduce`/`into`/`sequence`/`eduction` below.
(defn map
  ([f]
   (fn [rf]
     (fn
       ([] (rf))
       ([r] (rf r))
       ([r x] (rf r (f x))))))
  ([f c]
   (lazy-seq
     (if (seq c)
       (cons (f (first c)) (map f (rest c)))
       nil)))
  ([f c1 & colls]
   (lazy-seq
     (let [ss (cons c1 colls)]
       (if (every? seq ss)
         (cons (apply f (map first ss)) (apply map f (map rest ss)))
         nil)))))
(defn filter
  ([pred]
   (fn [rf]
     (fn
       ([] (rf))
       ([r] (rf r))
       ([r x] (if (pred x) (rf r x) r)))))
  ([pred c]
   (lazy-seq
     (if (seq c)
       (if (pred (first c))
         (cons (first c) (filter pred (rest c)))
         (filter pred (rest c)))
       nil))))
(defn remove
  ([pred] (filter (fn [x] (not (pred x)))))
  ([pred c] (filter (fn [x] (not (pred x))) c)))

;; The transducer which flattens one level. `comp` in clj-kondo's analyzer
;; combines map-indexed with cat before feeding it to into.
(defn cat [rf]
  (fn
    ([] (rf))
    ([acc] (rf acc))
    ([acc x] (reduce rf acc x))))
;; reduced: wrap an accumulator to signal early termination to reduce.
;; Map-tagged (matching the ex-info idiom); NOTE divergence from JVM Clojure:
;; @(reduced x) does not unwrap here — use (unreduced x) / (reduced? x).
(defn reduced [x] {:type :clz/reduced :val x})
(defn reduced? [x] (and (map? x) (= (:type x) :clz/reduced)))
(defn unreduced [x] (if (reduced? x) (:val x) x))

(defn __reduce-impl [f init c]
  (if (reduced? init)
    (unreduced init)
    (loop [acc init s c]
      (if (empty? s)
        acc
        (let [acc2 (f acc (first s))]
          (if (reduced? acc2)
            (unreduced acc2)
            (recur acc2 (rest s))))))))

(defn reduce [f & args]
  (if (= (count args) 1)
    (let [c (first args)]
      (if (empty? c)
        (f)
        (__reduce-impl f (first c) (rest c))))
    (if (= (count args) 2)
      (__reduce-impl f (first args) (second args))
      (throw "reduce: expects 2 or 3 args"))))
(defn every? [pred c]
  (loop [s c]
    (if (empty? s)
      true
      (if (pred (first s))
        (recur (rest s))
        false))))
(defn some [pred c]
  (loop [s c]
    (if (empty? s)
      nil
      (let [v (pred (first s))]
        (if v v (recur (rest s)))))))

;; Function utilities
(defn identity [x] x)
(defn constantly [x] (fn [& args] x))
(defn complement [f] (fn [& args] (not (apply f args))))
(defn comp [& fs]
  (if (empty? fs)
    identity
    (reduce (fn [g f] (fn [& args] (g (apply f args))))
            (first fs)
            (rest fs))))

(defn partial [f & args]
  (fn [& more] (apply f (concat args more))))

;; Collection

;; The lazy concatenation engine under `concat` and `mapcat`: the elements of
;; `xs`, then of each coll in the seq `colls`. Empty colls are skipped by
;; `recur` and every element is one `(cons x (step ...))`, so forcing never
;; nests through earlier colls on the native stack — the old left fold of a
;; 2-arg concat did, and segfaulted at a few thousand args (clz#433). `colls`
;; may itself be lazy or infinite; each coll is seq'd only when reached, and
;; a non-seqable one throws instead of reading as empty.
;; `xs` is nil or the `rest` of a seq, so only a coll pulled off `colls` needs
;; the strict seqability check. The last coll is not copied: its seq is the
;; tail, as in the 2-arg JVM concat.
(defn __concat-step [xs colls]
  (lazy-seq
    (loop [s (seq xs) colls colls]
      (if s
        (cons (first s) (__concat-step (rest s) colls))
        (let [cs (seq colls)]
          (if cs
            (let [s (__seq-strict "concat" (first cs))
                  more (rest cs)]
              (if (seq more) (recur s more) s))
            nil))))))

(defn concat [& colls] (__concat-step nil colls))
;; Variadic `apply` preserves the lazy rest, so (apply concat (repeat x))
;; consumes its collections incrementally as on the JVM (clz#450).

(defn set [coll]
  (reduce conj (hash-set) (seq coll)))

(defn index-of [coll x]
  (loop [idx 0 s (seq coll)]
    (if (seq s)
      (if (= (first s) x)
        idx
        (recur (inc idx) (rest s)))
      nil)))

;; Each list step's metadata is carried onto the rewritten form (Clojure's
;; ->/->> use `(with-meta `(...) (meta form))`). We only re-attach when the
;; step actually carries metadata: a bare reader form has none, so the common
;; case stays a plain list the compiler can splice — a `.meta`-wrapped form is
;; only produced (and only observed via macroexpand-1) when metadata is present.
(defmacro -> [x & steps]
  (reduce
    (fn [v step]
      (if (list? step)
        (let [spliced (cons (first step) (cons v (rest step)))
              m (meta step)]
          (if (seq m) (with-meta spliced m) spliced))
        (list step v)))
    x steps))

;; Note: cannot use (concat step (list v)) here because defn concat returns a lazy-seq,
;; which is not a valid code form at macro-expansion time. Instead we rebuild the list
;; by reversing the step and consing items back, which produces a proper list.
(defmacro ->> [x & steps]
  (reduce
    (fn [v step]
      (if (list? step)
        (let [spliced (reduce (fn [acc item] (cons item acc)) (list v) (reverse step))
              m (meta step)]
          (if (seq m) (with-meta spliced m) spliced))
        (list step v)))
    x steps))

;; transduce: run coll through xform's reducing-fn chain. The trailing 1-arity
;; `(rf acc)` call is the completion step every transducer must forward.
(defn transduce
  ([xform f coll] (transduce xform f (f) coll))
  ([xform f init coll]
   (let [rf (xform f)]
     (rf (unreduced (reduce rf init coll))))))

(defn into [& args]
  (if (empty? args)
    []
    (if (empty? (rest args))
      (first args)
      (if (empty? (rest (rest args)))
        ;; `transient` drops the `to` collection's metadata (as on the JVM), so
        ;; `into` re-attaches it here — same as clojure.core (clz#330). The
        ;; 3-arity branch below folds with `conj`, which preserves meta itself.
        (let [to (first args)
              r (persistent! (reduce conj! (transient to) (second args)))
              m (meta to)]
          (if m (with-meta r m) r))
        ;; 3-arity (into to xform from)
        (let [to (first args) xform (second args) from (first (rest (rest args)))]
          (transduce xform conj to from))))))
(defn __map-entry-pair? [entry]
  (if (vector? entry)
    (= 2 (count entry))
    (if (seq? entry)
      (let [s (seq entry)
            tail (next s)]
        (and s tail (nil? (next tail))))
      false)))

(defn __map-entries [m operation]
  (if (or (nil? m) (map? m) (= (type m) :mutable-map)
          (vector? m) (seq? m))
    (let [entries (seq m)]
      ;; Probe one outer entry; later entries are checked only when reached.
      (when (and entries (not (__map-entry-pair? (first entries))))
        (throw (str operation " requires a map or a sequence of pairs")))
      entries)
    (throw (str operation " requires a map or a sequence of pairs"))))

(defn __map-entry-part [entry part operation]
  (if (__map-entry-pair? entry)
    (part entry)
    (throw (str operation " requires a map or a sequence of pairs"))))

(defn keys [m]
  (map (fn [entry] (__map-entry-part entry first "keys"))
       (__map-entries m "keys")))
(defn vals [m]
  (map (fn [entry] (__map-entry-part entry second "vals"))
       (__map-entries m "vals")))
(defn merge2 [a b] (reduce (fn [m kv] (assoc m (first kv) (second kv))) a (seq b)))
(defn merge [& maps] (when (some identity maps) (reduce merge2 (first maps) (rest maps))))

;; get-in: nested lookup via a sequence of keys
(defn get-in
  ([m ks] (reduce get m ks))
  ([m ks not-found]
   (loop [m m ks (seq ks)]
     (if ks
       (let [v (get m (first ks) (quote __clz-get-in-absent__))]
         (if (= v (quote __clz-get-in-absent__)) not-found (recur v (next ks))))
       m))))

;; map-indexed: like map, but f receives (index element). Like map, its
;; one-arity form is a transducer; clj-kondo's analyzer composes it with cat.
(defn map-indexed
  ([f]
   (fn [rf]
     (let [i (atom -1)]
       (fn
         ([] (rf))
         ([acc] (rf acc))
         ([acc x] (rf acc (f (swap! i inc) x)))))))
  ([f c]
   (loop [i 0 s c acc (quote ())]
     (if (empty? s)
       (reverse acc)
       (recur (+ i 1) (rest s) (cons (f i (first s)) acc))))))

;; mapcat: (apply concat (map f coll)), lazy in both the colls and their
;; elements — the colls come straight from the lazy `map` (clz#433).
(defn mapcat [f coll] (__concat-step nil (map f coll)))

(defn interpose [sep coll]
  (rest (mapcat (fn [x] (list sep x)) coll)))

;; keep: like map, but drops nil results (keeps false)
(defn keep
  ([f]
   (fn [rf]
     (fn
       ([] (rf))
       ([r] (rf r))
       ([r x] (let [v (f x)] (if (nil? v) r (rf r v)))))))
  ([f coll]
   (lazy-seq
     (if (seq coll)
       (let [v (f (first coll))]
         (if (nil? v)
           (keep f (rest coll))
           (cons v (keep f (rest coll)))))
       nil))))

;; partition: lazy seq of lists of n items; drops trailing partial partition
(defn partition [n coll]
  (lazy-seq
    (let [p (take n coll)]
      (if (>= (count p) n)
        (cons p (partition n (drop n coll)))
        nil))))

(defn sequential? [x] (or (seq? x) (vector? x)))

;; flatten: recursively flatten nested sequential structure (lists and vectors).
;; `stack` is a list of the seqs still to walk, innermost first: descending into
;; a nested coll pushes it instead of recursing, so nesting depth costs heap,
;; not native stack (clz#433).
(defn __flatten-step [stack]
  (lazy-seq
    (loop [stack stack]
      (if (seq stack)
        (let [s (seq (first stack))]
          (if s
            (let [x (first s)
                  more (cons (rest s) (rest stack))]
              (if (sequential? x)
                (recur (cons x more))
                (cons x (__flatten-step more))))
            (recur (rest stack))))
        nil))))

(defn flatten [coll] (__flatten-step (list coll)))

;; take-last: last n elements
(defn take-last [n c] (drop (- (count c) n) c))

;; repeat: list of n copies of x
(defn repeat
  ;; 1-arity is the infinite form; only safe to consume lazily (take, first, ...).
  ([x] (__seq-producer (fn [] (cons x (repeat x))) false))
  ([n x]
   (loop [i n acc (quote ())]
     (if (<= i 0)
       acc
       (recur (dec i) (cons x acc))))))

;; run!: call f on each element of coll for side effects, return nil
(defn run! [f coll]
  (loop [s coll]
    (when (seq s)
      (f (first s))
      (recur (rest s)))))

(defn assoc-in [m ks v]
  (if (empty? (rest ks))
    (assoc m (first ks) v)
    (assoc m (first ks) (assoc-in (get m (first ks) {}) (rest ks) v))))

(defn update [m k f & args]
  (assoc m k (apply f (get m k) args)))

(defn update-in [m ks f & args]
  (let [k (first ks) ks-rest (next ks)]
    (if ks-rest
      (assoc m k (apply update-in (get m k) ks-rest f args))
      (assoc m k (apply f (get m k) args)))))

(defn select-keys [m ks]
  (reduce (fn [acc k] (if (contains? m k) (assoc acc k (get m k)) acc)) {} ks))

(defn zipmap [ks vs]
  (loop [m {} ks ks vs vs]
    (if (or (empty? ks) (empty? vs))
      m
      (recur (assoc m (first ks) (first vs)) (rest ks) (rest vs)))))

(defn reduce-kv [f init m]
  (reduce (fn [acc entry] (f acc (first entry) (second entry))) init (seq m)))

(defn find [m k]
  (if (contains? m k) [k (get m k)] nil))

(defn frequencies [coll]
  (reduce (fn [m x] (assoc m x (inc (get m x 0)))) {} coll))

(defn group-by [f coll]
  (reduce (fn [m x]
    (let [k (f x)]
      (assoc m k (conj (get m k []) x))))
    {} coll))

(defn merge-with2 [f m1 m2]
  (reduce (fn [m entry]
    (let [k (first entry) v (second entry)]
      (assoc m k (if (contains? m k) (f (get m k) v) v))))
    m1 (seq m2)))

(defn merge-with [f & maps]
  (when (some identity maps)
    (reduce (fn [acc m] (merge-with2 f acc m)) (first maps) (rest maps))))

;; Set operations
(defn union [a b]
  (reduce conj a (seq b)))

(defn intersection [a b]
  (reduce (fn [acc x] (if (contains? b x) (conj acc x) acc))
          (hash-set) (seq a)))

(defn difference [a b]
  (reduce (fn [acc x] (if (contains? b x) acc (conj acc x)))
          (hash-set) (seq a)))

(defn distinct [coll]
  (loop [seen #{} out [] xs (seq coll)]
    (if xs
      (let [x (first xs)]
        (if (contains? seen x)
          (recur seen out (next xs))
          (recur (conj seen x) (conj out x) (next xs))))
      (seq out))))

;; `:user/none` spelled out: it is what `::none` resolved to (core loads in
;; `user`), and test harnesses read core.clj with no ns context for `::`.
(defn dedupe
  ([]
   (fn [rf]
     (let [prev (atom :user/none)]
       (fn ([] (rf))
           ([r] (rf r))
           ([r x] (if (= x @prev) r (do (reset! prev x) (rf r x))))))))
  ([coll]
   (loop [out [] xs (seq coll) prev :user/none]
     (if xs
       (let [x (first xs)]
         (if (= x prev)
           (recur out (next xs) prev)
           (recur (conj out x) (next xs) x)))
       (seq out)))))

(defn take-while
  ([pred]
   (fn [rf]
     (fn
       ([] (rf))
       ([r] (rf r))
       ([r x] (if (pred x) (rf r x) (reduced r))))))
  ([pred c]
   (lazy-seq
     (if (seq c)
       (if (pred (first c))
         (cons (first c) (take-while pred (rest c)))
         nil)
       nil))))

(defn drop-while
  ([pred]
   (fn [rf]
     (let [dropping? (atom true)]
       (fn
         ([] (rf))
         ([r] (rf r))
         ([r x]
          (if (and @dropping? (pred x))
            r
            (do (reset! dropping? false) (rf r x))))))))
  ([pred c]
   (lazy-seq
     (if (seq c)
       (if (pred (first c))
         (drop-while pred (rest c))
         c)
       nil))))

(defn cycle [coll]
  (__seq-producer (fn []
    (when (seq coll)
      (concat coll (cycle coll)))) true))

;; Shared by doseq/for: recursively expand a flat bindings list (sym/coll
;; pairs interspersed with :let/:when/:while modifiers) into nested code.
;; Built with plain `list`/quote rather than syntax-quote, since a
;; syntax-quoted `mapcat`/`loop`/`let` here would go through this ns's own
;; auto-qualification — and this helper is meant to be a fixed, ns-agnostic
;; expansion shared by every caller of doseq/for, not a template tied to
;; wherever it happens to be defined.
(defn __doseq-expand [bindings body]
  (if (empty? bindings)
    (cons 'do body)
    (let [k (first bindings)
          more (rest bindings)]
      (cond
        (= k :let)
        (list 'let (first more) (__doseq-expand (rest more) body))

        (or (= k :when) (= k :while))
        ;; :while is approximated as :when — it filters this combination
        ;; rather than terminating the whole loop early. Documented
        ;; divergence; upgrade if a real early-exit use case shows up.
        (list 'when (first more) (__doseq-expand (rest more) body))

        :else
        (let [coll (first more)
              rest-bindings (rest more)
              s (gensym "__doseq_s__")]
          (list 'loop [s (list 'seq coll)]
                (list 'when s
                      (list 'let [k (list 'first s)]
                            (__doseq-expand rest-bindings body))
                      (list 'recur (list 'seq (list 'rest s))))))))))

(defmacro doseq [bindings & body]
  (__assert-binding-pairs "doseq" bindings)
  (__doseq-expand bindings body))

(defn __for-expand [bindings body]
  (if (empty? bindings)
    (list 'list body)
    (let [k (first bindings)
          more (rest bindings)]
      (cond
        (= k :let)
        (list 'let (first more) (__for-expand (rest more) body))

        (or (= k :when) (= k :while))
        (list 'if (first more) (__for-expand (rest more) body) nil)

        :else
        (let [coll (first more)
              rest-bindings (rest more)]
          (list 'mapcat (list 'fn [k] (__for-expand rest-bindings body)) coll))))))

(defmacro for [bindings body]
  (__assert-binding-pairs "for" bindings)
  (__for-expand bindings body))

(defmacro defn- [name & decls]
  `(defn ~name ~@decls))

;; subseq/rsubseq: range queries over a sorted-map/sorted-set. `test` is one of
;; </<=/>/>= applied to (compare coll-key bound-key) against 0 — natural `compare`,
;; NOT the collection's own comparator. This is a semantics divergence, not merely a
;; test-coverage gap: (subseq (sorted-map-by some-reverse-cmp ...) >= x) silently
;; returns entries selected/ordered by natural compare, which can disagree with the
;; collection's actual comparator-defined ordering — no error is thrown and a caller
;; has no way to detect the mismatch (`type` doesn't distinguish `sorted-map` from
;; `sorted-map-by`). Comparator-aware bound testing (reading the collection's own
;; comparator off `coll` and using it instead of natural `compare`) is real follow-up
;; work tracked against clz#152, not implemented here.
;; NOTE: intentionally `defn`, not `defn-` — one more macro-expanded top-level def
;; in core.clj (i.e. going through `defn-`'s own syntax-quote expansion) trips an
;; undefined-var failure in test/macro_test.zig's "syntax-quote (let [x 2] ...)"
;; test (bisected: reproducible with any extra `defn-`-family top-level form
;; anywhere in core.clj, not specific to this one). Root cause: that one test
;; compiles without ever setting `comp.env` before `comp.compile()` — unlike its
;; own sibling helper `evalWithCore` 30 lines below it in the same file, which
;; sets `comp.env = &env` first with the comment "so macro expansion works". The
;; production path (ClzSession/CLI) and every other test already do this
;; correctly; only this one inlined, pre-`evalWithCore` test doesn't. Confirmed
;; harmless in production: `clz -e '(let [x 2] \`(a ~x b))'` returns the correct
;; `(user/a 2 user/b)` with this file's actual `defn-` usage. See
;; final-review-fix-report.md for the full bisection.
(defn subseq-key [coll entry] (if (map? coll) (key entry) entry))

(defn subseq
  ([coll test bound]
   (if (not (sorted? coll))
     (throw "subseq: not a sorted collection")
     (seq (filter (fn [e] (test (compare (subseq-key coll e) bound) 0)) (seq coll)))))
  ([coll start-test start-bound end-test end-bound]
   (seq (filter (fn [e] (end-test (compare (subseq-key coll e) end-bound) 0))
                (subseq coll start-test start-bound)))))

(defn rsubseq
  ([coll test bound] (reverse (subseq coll test bound)))
  ([coll start-test start-bound end-test end-bound]
   (reverse (subseq coll start-test start-bound end-test end-bound))))

;; defonce: only def if the var isn't already bound. Built with plain `list`
;; rather than syntax-quote — same reason as doseq/for above.
;;
;; clz#359: the test is *emitted*, not evaluated here. Evaluating `(resolve name)`
;; during macroexpansion asks the question at the wrong time: script and `require`
;; mode compile a whole file before running any of it, so at expansion every cell
;; in the unit is still an unbound placeholder and no `def` earlier in the same
;; file has run yet. Once `resolve` stopped reporting unbound placeholders as
;; defined (the other half of clz#359), an expansion-time test made `defonce`
;; degenerate into plain `def` within a compilation unit — `(def x 1) (defonce x 2)`
;; gave 2, and two `defonce`s of one name kept the last. JVM Clojure avoids this by
;; testing `.hasRoot` at runtime, in program order; emitting the `if` is the same
;; move with the predicate clz has. Covered by test/fixtures/defonce_unbound.clj,
;; which runs as a script — no `clz test` deftest can see this, because that mode
;; expands and runs form by form.
(defmacro defonce [name expr]
  (list 'if
        (list 'resolve (list 'quote name))
        nil
        (list 'def name expr)))

;; with-open lives in clojure.core in Clojure, so code that requires
;; clojure.java.io only for `io/file` still calls it unqualified. clz's
;; clojure.java.io defines its own copy; this is the core-visible one.
;; Built with plain `list` rather than syntax-quote — same reason as doseq/for.
(defn __with-open-expand [bindings body]
  (if (empty? bindings)
    (cons 'do body)
    (list 'let (vector (first bindings) (second bindings))
          (list 'try
                (__with-open-expand (rest (rest bindings)) body)
                (list 'finally (list 'clojure.java.io/close (first bindings)))))))

(defmacro with-open [bindings & body]
  (__assert-binding-pairs "with-open" bindings)
  (__with-open-expand bindings body))

;; proxy: JVM anonymous-subclass interop, which clz has no way to implement
;; (no reflection, no class generation). Expands to nil so files that build
;; proxies for JVM-only machinery still load; calling a method on the result
;; fails at that call site rather than at load time.
(defmacro proxy [& _] nil)

;; declare: forward-declare names so later forms can reference them before
;; their real definition. Each becomes an unbound-ish `(def name nil)`.
(defmacro declare [& names]
  (cons 'do
        (loop [ns names acc ()]
          (if (empty? ns)
            (reverse acc)
            (recur (rest ns) (cons (list 'def (first ns) nil) acc))))))

; Atom-indirection expansion: each name binds to a variadic shim that derefs
; its impl atom, so specs can forward-reference and mutually recurse. Each
; impl fn keeps its own name (not stripped) so a spec's *self*-recursive
; calls resolve via the compiler's native self-name binding (clz#136,
; `load_self`) instead of the shim — only cross-spec (mutual) calls still
; pay one deref+apply per call.
(defmacro letfn [fnspecs & body]
  (let [specs (vec fnspecs)
        holders (vec (map (fn [spec] (gensym (str (first spec) "-impl"))) specs))
        holder-binds (vec (mapcat (fn [h] [h (list (quote atom) nil)]) holders))
        shim-binds (vec (apply concat
                               (map (fn [spec h]
                                      [(first spec) `(fn [& args#] (apply (deref ~h) args#))])
                                    specs holders)))
        sets (vec (map (fn [spec h] `(reset! ~h ~(cons (quote fn) spec)))
                       specs holders))]
    `(let [~@holder-binds ~@shim-binds]
       ~@sets
       ~@body)))

(defmacro cond-> [v & pairs]
  (reduce (fn [acc pair]
    (let [s (gensym "__cond_v__") test (first pair) form (second pair)]
      (list (quote let) [s acc]
        (list (quote if) test
          (if (list? form)
            (cons (first form) (cons s (rest form)))
            (list form s)) s))))
    v (partition 2 pairs)))

(defmacro cond->> [v & pairs]
  (reduce (fn [acc pair]
    (let [s (gensym "__cond_v__") test (first pair) form (second pair)]
      (list (quote let) [s acc]
        (list (quote if) test
          (if (list? form)
            (reduce (fn [a item] (cons item a)) (list s) (reverse form))
            (list form s)) s))))
    v (partition 2 pairs)))

(defmacro some-> [v & steps]
  (reduce
    (fn [acc step]
      (let [s (gensym "__some_v__")]
        `(let [~s ~acc]
           (if (nil? ~s)
             nil
             ~(if (list? step)
                (cons (first step) (cons s (rest step)))
                (list step s))))))
    v steps))

(defmacro some->> [v & steps]
  (reduce
    (fn [acc step]
      (let [s (gensym "__some_v__")]
        `(let [~s ~acc]
           (if (nil? ~s)
             nil
             ~(if (list? step)
                (reduce (fn [a item] (cons item a)) (list s) (reverse step))
                (list step s))))))
    v steps))

(defmacro as-> [v name & steps]
  (reduce
    (fn [acc step]
      `(let [~name ~acc] ~step))
    v steps))

(defmacro if-let [bindings then & else-part]
  (__assert-binding-pair "if-let" bindings)
  (let [form (first bindings) init (second bindings)]
    `(let [temp# ~init]
       (if temp#
         (let [~form temp#] ~then)
         ~@else-part))))

(defmacro when-let [bindings & body]
  (__assert-binding-pair "when-let" bindings)
  (let [form (first bindings) init (second bindings)]
    `(let [temp# ~init]
       (when temp#
         (let [~form temp#]
           ~@body)))))

(defmacro if-some [bindings then & else-part]
  (__assert-binding-pair "if-some" bindings)
  (let [form (first bindings) init (second bindings)]
    `(let [temp# ~init]
       (if (nil? temp#)
         (do ~@else-part)
         (let [~form temp#] ~then)))))

(defmacro when-some [bindings & body]
  (__assert-binding-pair "when-some" bindings)
  (let [form (first bindings) init (second bindings)]
    `(let [temp# ~init]
       (when (not (nil? temp#))
         (let [~form temp#]
           ~@body)))))

(defmacro when-first [bindings & body]
  (__assert-binding-pair "when-first" bindings)
  (let [form (first bindings) init (second bindings)]
    `(let [xs# (seq ~init)]
       (when xs#
         (let [~form (first xs#)]
           ~@body)))))

(defn vector [& args] (into [] args))

(defn mapv [f coll]
  (if (vector? coll) (__mapv-vector f coll) (vec (map f coll))))

(defn filterv [pred coll] (vec (filter pred coll)))

(defn sorted-map [& args] (apply sorted-map-by compare args))

(defn sorted-set [& args] (apply sorted-set-by compare args))

;; --- Lazy sequence breadth (placed after the binding macros they use) ---

(defn take-nth [n coll]
  (lazy-seq
    (when-let [s (seq coll)]
      (cons (first s) (take-nth n (drop n s))))))

(defn interleave
  ([] (list))
  ([c1] (lazy-seq c1))
  ([c1 c2]
   (lazy-seq
     (let [s1 (seq c1) s2 (seq c2)]
       (when (and s1 s2)
         (cons (first s1) (cons (first s2) (interleave (rest s1) (rest s2))))))))
  ([c1 c2 & more]
   (lazy-seq
     (let [ss (map seq (cons c1 (cons c2 more)))]
       (when (every? identity ss)
         (concat (map first ss) (apply interleave (map rest ss))))))))

(defn drop-last
  ([s] (drop-last 1 s))
  ([n s] (map (fn [x _] x) s (drop n s))))

(defn partition-all
  ([n coll] (partition-all n n coll))
  ([n step coll]
   (lazy-seq
     (when-let [s (seq coll)]
       (cons (take n s) (partition-all n step (nthrest s step)))))))

(defn partition-by [f coll]
  (lazy-seq
    (when-let [s (seq coll)]
      (let [fst (first s)
            fv (f fst)
            run (cons fst (take-while (fn [x] (= fv (f x))) (next s)))]
        (cons run (partition-by f (drop (count run) s)))))))

(defn reductions
  ([f coll]
   (lazy-seq
     (if-let [s (seq coll)]
       (reductions f (first s) (rest s))
       (list (f)))))
  ([f init coll]
   (cons init
     (lazy-seq
       (when-let [s (seq coll)]
         (reductions f (f init (first s)) (rest s)))))))

;; --- Collection basics ---

;; Map entries are 2-element vectors here (no MapEntry type).
(defn key [e] (nth e 0))
(defn val [e] (nth e 1))

(defn empty [coll]
  (cond (vector? coll) []
        (map? coll) {}
        (set? coll) #{}
        (seq? coll) (list)
        :else nil))

(defn peek [coll]
  (cond (nil? coll) nil
        (vector? coll) (if (pos? (count coll)) (nth coll (dec (count coll))) nil)
        :else (first coll)))

;; subvec remains O(n) (no native persistent-vector slice). Vector pop uses
;; native O(log32 n) path-copy removal independently of this rebuilding path.
(defn subvec
  ([v start] (subvec v start (count v)))
  ([v start end]
   (if (or (< start 0) (> end (count v)) (> start end))
     (throw "subvec index out of bounds")
     (vec (take (- end start) (drop start v))))))

(defn pop [coll]
  (cond (vector? coll) (__vector-pop coll)
        (empty? coll) (throw "Can't pop empty list")
        :else (rest coll)))

(defn __condp-build [pred expr clauses default]
  (if (empty? clauses)
    default
    (if (empty? (rest clauses))
      (first clauses)
      (let [test (first clauses)
            result (second clauses)
            more (rest (rest clauses))]
        (if (= result :>>)
        (let [f (first more)
              more2 (rest more)
              p (gensym "__condp_p__")]
          (list 'let [p (list pred test expr)]
                (list 'if p (list f p) (__condp-build pred expr more2 default))))
          (list 'if (list pred test expr) result (__condp-build pred expr more default)))))))

(defmacro condp [pred expr & clauses]
  (__condp-build pred expr clauses (list 'throw "condp: no matching clause")))

(defn __case-constants [test]
  (if (list? test) test (list test)))

(defn __case-flatten-tests [pairs]
  (loop [ps pairs acc '()]
    (if (empty? ps)
      acc
      (recur (rest (rest ps)) (concat acc (__case-constants (first ps)))))))

(defn __case-seen? [x seen]
  (loop [seen seen]
    (if (empty? seen)
      false
      (if (= x (first seen))
        true
        (recur (rest seen))))))

(defn __case-find-duplicate [xs seen]
  (loop [xs xs seen seen]
    (if (empty? xs)
      nil
      (let [x (first xs)]
        (if (__case-seen? x seen)
          x
          (recur (rest xs) (cons x seen)))))))

(defmacro case [expr & pairs]
  (let [s (gensym "__case_v__")
        n (count pairs)
        has-default (odd? n)
        default (if has-default (last pairs) (list 'throw (list 'str "No matching clause: " s)))
        clauses (if has-default (take (dec n) pairs) pairs)
        duplicate (__case-find-duplicate (__case-flatten-tests clauses) '())]
    (if duplicate
      (throw (str "Duplicate case test constant: " duplicate))
      `(let [~s ~expr]
         ~(reduce
            (fn [else pair]
              (list 'if (list '__case-match s (list 'quote (first pair))) (second pair) else))
            default
            (reverse (into [] (partition 2 clauses))))))))

(defmacro future [& body]
  `(future-call (fn [] ~@body)))

(def clojure.http/default-client-opts
  {:ssl-context {:insecure false}})

(defn clojure.http/client [opts]
  (let [merged (merge clojure.http/default-client-opts opts)]
    (when (:insecure (:ssl-context merged))
      (clojure.http/insecure! true))
    merged))

;; Legacy bare-name aliases. Prefer clojure.* namespaces in new code.
(def http/default-client-opts clojure.http/default-client-opts)
(def http/client clojure.http/client)
(def json/generate clojure.data.json/generate)
(def json/parse clojure.data.json/parse)

;; Runtime `require` — callable as a fn so `(apply require [...])` works.
;; The compile-time `(require ...)` special form is intercepted earlier in
;; the compiler for the literal-spec case (where :as / :refer must be
;; honoured against the caller's compiler context). This runtime fn drives
;; the same namespace-loading machinery via the `clz/-require!` builtin
;; but does NOT apply per-caller aliasing/referring — qualified names
;; (`clojure.repl/doc`) remain reachable, bare `:refer`d names are not.
(defn require [& specs]
  (apply clz/-require! specs))

(def register-namespace! clz/register-namespace!)

(defn re-pattern [s] (clz/re-pattern s))
(defn re-find [re s] (clz/re-find re s))
(defn re-matches [re s] (clz/re-matches re s))
(defn re-seq [re s] (clz/re-seq re s))

(defn constantly [x]
  (fn [& _] x))

(defn min-key [k & xs]
  (reduce (fn [a b] (if (< (k a) (k b)) a b)) xs))

(defn max-key [k & xs]
  (reduce (fn [a b] (if (> (k a) (k b)) a b)) xs))

(defn update-keys [m f]
  (let [result (reduce (fn [acc [k v]] (assoc acc (f k) v)) {} m)]
    (if (meta m) (with-meta result (meta m)) result)))

(defn update-vals [m f]
  (let [result (reduce (fn [acc [k v]] (assoc acc k (f v))) {} m)]
    (if (meta m) (with-meta result (meta m)) result)))

;; Clojure 1.11's every-pred, shape for shape: the call order is observable
;; (a pred that throws on some args), so it must match the JVM exactly —
;; predicate-major over the first three args, then argument-major over the
;; rest for 1-3 preds, predicate-major again for 4+.
(defn every-pred
  ([p]
   (fn ep1
     ([] true)
     ([x] (boolean (p x)))
     ([x y] (boolean (and (p x) (p y))))
     ([x y z] (boolean (and (p x) (p y) (p z))))
     ([x y z & args] (boolean (and (ep1 x y z)
                                   (every? p args))))))
  ([p1 p2]
   (fn ep2
     ([] true)
     ([x] (boolean (and (p1 x) (p2 x))))
     ([x y] (boolean (and (p1 x) (p1 y) (p2 x) (p2 y))))
     ([x y z] (boolean (and (p1 x) (p1 y) (p1 z) (p2 x) (p2 y) (p2 z))))
     ([x y z & args] (boolean (and (ep2 x y z)
                                   (every? #(and (p1 %) (p2 %)) args))))))
  ([p1 p2 p3]
   (fn ep3
     ([] true)
     ([x] (boolean (and (p1 x) (p2 x) (p3 x))))
     ([x y] (boolean (and (p1 x) (p1 y) (p2 x) (p2 y) (p3 x) (p3 y))))
     ([x y z] (boolean (and (p1 x) (p1 y) (p1 z) (p2 x) (p2 y) (p2 z) (p3 x) (p3 y) (p3 z))))
     ([x y z & args] (boolean (and (ep3 x y z)
                                   (every? #(and (p1 %) (p2 %) (p3 %)) args))))))
  ([p1 p2 p3 & ps]
   (let [ps (cons p1 (cons p2 (cons p3 ps)))]
     (fn epn
       ([] true)
       ([x] (every? #(% x) ps))
       ([x y] (every? #(and (% x) (% y)) ps))
       ([x y z] (every? #(and (% x) (% y) (% z)) ps))
       ([x y z & args] (boolean (and (epn x y z)
                                     (every? #(every? % args) ps))))))))

(defn juxt [& fns]
  (fn [& args]
    (mapv #(apply % args) fns)))

;; Clojure 1.11's some-fn, shape for shape (call order: see every-pred).
(defn some-fn
  ([p]
   (fn sp1
     ([] nil)
     ([x] (p x))
     ([x y] (or (p x) (p y)))
     ([x y z] (or (p x) (p y) (p z)))
     ([x y z & args] (or (sp1 x y z)
                         (some p args)))))
  ([p1 p2]
   (fn sp2
     ([] nil)
     ([x] (or (p1 x) (p2 x)))
     ([x y] (or (p1 x) (p1 y) (p2 x) (p2 y)))
     ([x y z] (or (p1 x) (p1 y) (p1 z) (p2 x) (p2 y) (p2 z)))
     ([x y z & args] (or (sp2 x y z)
                         (some #(or (p1 %) (p2 %)) args)))))
  ([p1 p2 p3]
   (fn sp3
     ([] nil)
     ([x] (or (p1 x) (p2 x) (p3 x)))
     ([x y] (or (p1 x) (p1 y) (p2 x) (p2 y) (p3 x) (p3 y)))
     ([x y z] (or (p1 x) (p1 y) (p1 z) (p2 x) (p2 y) (p2 z) (p3 x) (p3 y) (p3 z)))
     ([x y z & args] (or (sp3 x y z)
                         (some #(or (p1 %) (p2 %) (p3 %)) args)))))
  ([p1 p2 p3 & ps]
   (let [ps (cons p1 (cons p2 (cons p3 ps)))]
     (fn spn
       ([] nil)
       ([x] (some #(% x) ps))
       ([x y] (some #(or (% x) (% y)) ps))
       ([x y z] (some #(or (% x) (% y) (% z)) ps))
       ([x y z & args] (or (spn x y z)
                           (some #(some % args) ps)))))))

(defn fnil [f & defaults]
  (fn [& args]
    (let [patched (map (fn [v d] (if (nil? v) d v)) args defaults)]
      (apply f (concat patched (drop (count defaults) args))))))

(defn dorun
  ([coll] (when (seq coll) (last coll)) nil)
  ([n coll] (dorun (take n coll))))

(defn doall
  ([coll] (dorun coll) coll)
  ([n coll] (let [ret (take n coll)] (dorun ret) ret)))

(defn pmap
  ([f coll]
   (let [futs (doall (map #(future (f %)) coll))]
     (map deref futs)))
  ([f c1 & colls]
   (apply map f c1 colls)))

(defn __sequence-step [rf input]
  (lazy-seq
    (loop [s input]
      (if (seq s)
        (let [out (rf [] (first s))]
          (if (reduced? out)
            (seq (rf (unreduced out)))
            (if (seq out)
              (concat out (__sequence-step rf (rest s)))
              (recur (rest s)))))
        (seq (rf []))))))

(defn sequence
  ([coll] (or (seq coll) ()))
  ([xf coll]
   (__sequence-step (xf (fn ([] []) ([r] r) ([r x] (conj r x)))) coll)))

(defn ->Eduction [xform coll] (sequence xform coll))
(defn eduction [xform coll] (sequence xform coll))

;; --- STM (real, commit-lock MVCC; refs/dosync/alter/commute/ref-set/ensure are builtins) -----
;; dosync wraps its body in a 0-arg fn run with bounded automatic retry. io! guards against I/O
;; inside a running transaction. NOTE: do not wrap ref ops in a catch-all inside dosync — it can
;; swallow the internal retry signal under contention (follow-up: make the marker uncatchable).
(defmacro dosync [& body] (list '-stm-run (cons 'fn (cons [] body))))
(defmacro io! [& body] (cons 'do (cons '(-stm-io-check!) body)))

(defn butlast [s]
  (loop [ret [] s (seq s)]
    (if (next s)
      (recur (conj ret (first s)) (next s))
      (seq ret))))

;; Volatiles — mutable references (not thread-safe), backed by atoms.
;; A tagged map distinguishes them from plain atoms for volatile?.
(defn volatile! [init]
  {:__clz_volatile__ true :val (atom init)})

(defn volatile? [x]
  (and (map? x) (true? (:__clz_volatile__ x))))

(defn vreset! [vol new-val]
  (reset! (:val vol) new-val)
  new-val)

(defn vswap!
  ([vol f] (swap! (:val vol) f))
  ([vol f a] (swap! (:val vol) f a))
  ([vol f a b] (swap! (:val vol) f a b))
  ([vol f a b & more] (apply swap! (:val vol) f a b more)))

;; Extend deref to handle volatiles in addition to atoms/futures/promises.
(let [deref* deref]
  (defn deref
    ([x] (if (volatile? x) (deref* (:val x)) (deref* x)))
    ([x timeout-ms timeout-val] (deref* x timeout-ms timeout-val))))

;; with-redefs: temporarily replace var ROOTS (any var, dynamic or not), restoring
;; in a finally. Defined here in clojure.core (not clojure.test) so the macro
;; resolves the caller's unqualified body symbols correctly.
(defn with-redefs-fn [binding-map func]
  (let [vars (keys binding-map)
        old-vals (mapv var-get vars)]
    (dorun (map (fn [v] (alter-var-root v (constantly (get binding-map v)))) vars))
    (try
      (func)
      (finally
        (dorun (map (fn [v ov] (alter-var-root v (constantly ov))) vars old-vals))))))

;; Expands to an INLINE let/try/finally (not a fn thunk) so the body compiles in
;; the caller's namespace. Manual list construction with gensym locals.
(defmacro with-redefs [bindings & body]
  (let [pairs (partition 2 bindings)
        var-forms (map (fn [p] (list (quote var) (first p))) pairs)
        val-forms (map (fn [p] (first (rest p))) pairs)
        vars-s (gensym "vars__")
        olds-s (gensym "olds__")
        v-s (gensym "v__")
        nv-s (gensym "nv__")
        ov-s (gensym "ov__")]
    (list (quote let)
          (vector vars-s (cons (quote list) var-forms)
                  olds-s (list (quote mapv) (quote var-get) vars-s))
          (list (quote dorun)
                (list (quote map)
                      (list (quote fn) (vector v-s nv-s)
                            (list (quote alter-var-root) v-s (list (quote constantly) nv-s)))
                      vars-s
                      (cons (quote list) val-forms)))
          (list (quote try)
                (cons (quote do) body)
                (list (quote finally)
                      (list (quote dorun)
                            (list (quote map)
                                  (list (quote fn) (vector v-s ov-s)
                                        (list (quote alter-var-root) v-s (list (quote constantly) ov-s)))
                                  vars-s
                                  olds-s)))))))

;; --- multimethods ----------------------------------------------------------
;; defmulti/defmethod backed by a global dispatch registry. Exact dispatch-value
;; match plus a :default fallback; no hierarchies (isa?/derive) or prefer-method.
(def clz-multi-registry (atom {}))

(defn clz-multi-register [id dispatch-fn]
  (swap! clz-multi-registry assoc id (hash-map :dispatch dispatch-fn :methods {}))
  nil)

;; Protocols in the wild are extended to fully-qualified JVM class names
;; (clj_kondo.impl.x.PushbackReader, java.io.Reader, String). clz has no classes:
;; clz-type-of yields the bare record marker (PushbackReader) or a type keyword
;; (:string). clz-dispatch-key normalises a registration key onto that space by
;; keeping only the last dotted segment and mapping known JVM names to clz's type
;; keywords. Divergence: same-named records in different namespaces collide.
(def clz-java-type-aliases
  {(quote String)         :string
   (quote CharSequence)   :string
   (quote Character)      :character
   (quote Long)           :int
   (quote Integer)        :int
   (quote Number)         :int
   (quote Double)         :float
   (quote Float)          :float
   (quote Boolean)        :boolean
   (quote Keyword)        :keyword
   (quote Symbol)         :symbol})

(defn __last-dot [s]
  (loop [i (dec (count s))]
    (if (< i 0)
      -1
      (if (= "." (subs s i (inc i))) i (recur (dec i))))))

(defn __jvm-class-name? [n]
  (or (= "java." (if (> (count n) 5) (subs n 0 5) ""))
      (= "javax." (if (> (count n) 6) (subs n 0 6) ""))
      (= "clojure.lang." (if (> (count n) 13) (subs n 0 13) ""))))

(defn clz-dispatch-key [t]
  (if (symbol? t)
    (let [n (name t)]
      ;; Real JVM classes keep their fully-qualified key: stripping the package
      ;; would make java.io.PushbackReader collide with a same-named deftype in
      ;; the code being loaded (tools.reader has exactly that pair). No clz value
      ;; ever reports such a type, so those keys simply never match — correct,
      ;; since clz has no JVM objects.
      (if (__jvm-class-name? n)
        t
        (let [i    (__last-dot n)
              base (symbol (if (neg? i) n (subs n (inc i))))]
          (get clz-java-type-aliases base base))))
    t))

(defn clz-multi-add [id dispatch-val impl]
  (let [k (clz-dispatch-key dispatch-val)]
    (swap! clz-multi-registry
           (fn [r]
             (let [entry   (get r id (hash-map :methods {}))
                   methods (assoc (get entry :methods {}) k impl)]
               (assoc r id (assoc entry :methods methods))))))
  nil)

;; Lookup order: exact dispatch value, then :default, then Object — the last is
;; how extend-protocol spells a catch-all on the JVM.
(defn clz-multi-invoke [id args]
  (let [entry   (get (deref clz-multi-registry) id)
        dv      (apply (get entry :dispatch) args)
        methods (get entry :methods)
        impl    (if (contains? methods dv)
                  (get methods dv)
                  (if (contains? methods :default)
                    (get methods :default)
                    (get methods (quote Object))))]
    (if impl
      (apply impl args)
      (throw (ex-info (str "No method in multimethod for dispatch value: " dv)
                      (hash-map :dispatch-value dv))))))

;; Protocol method entry point: an instance-local reify impl (stored under
;; :clz/reify) wins over the type-registry dispatch.
(defn clz-protocol-invoke [mname args]
  (let [this (first args)]
    (if (and (map? this) (contains? this :clz/reify)
             (contains? (get this :clz/reify) mname))
      (apply (get (get this :clz/reify) mname) args)
      (clz-multi-invoke mname args))))

(defmacro defmulti [name dispatch-fn]
  (list (quote do)
        (list (quote clz-multi-register) (list (quote quote) name) dispatch-fn)
        (list (quote def) name
              (list (quote fn) (vector (quote &) (quote args))
                    (list (quote clz-multi-invoke) (list (quote quote) name) (quote args))))))

(defmacro defmethod [name dispatch-val params & body]
  (list (quote clz-multi-add) (list (quote quote) name) dispatch-val
        (cons (quote fn) (cons params body))))

;; --- protocols / records ---------------------------------------------------
;; defprotocol/extend-type/extend-protocol reuse the multimethod registry: each
;; protocol method is a multimethod dispatching on the value's type. Records are
;; maps tagged with {:clz/type <Name>} metadata; clz-type-of returns that marker
;; (or (type x) for builtins). No reify, no inline defrecord protocol bodies, no
;; deftype field mutation — a pragmatic MVP for record + protocol code.
;; Records are plain maps carrying a :clz/type key (rather than metadata) so that
;; every map op — (:field r), map?, assoc, get — works without per-op unwrapping.
;; Divergence from Clojure: the tag appears in (keys r)/(count r)/printed form.
(defn clz-type-of [x]
  ;; `with-meta` wraps records in clz. `get` transparently unwraps that
  ;; metadata, whereas contains? is deliberately structural, so probe the tag
  ;; through get to keep protocol dispatch on the underlying record marker.
  (if (map? x) (get x :clz/type (type x)) (type x)))

;; Expansion-time helper: build (hash-map :f1 f1 ... :clz/type <marker>) from a
;; field vector. Eager loop/cons — clz compile-time macro expansion does not
;; realize lazy seqs (map/concat) embedded in a returned form.
(defn clz-record-map-form [fields marker-form]
  (loop [fs (reverse (vec fields)) acc (list :clz/type marker-form)]
    (if (empty? fs)
      (cons (quote hash-map) acc)
      (let [f (first fs)]
        (recur (rest fs) (cons (keyword (name f)) (cons f acc)))))))

;; {protocol-name [method-name ...]} — only consumer is satisfies?, which has no
;; other way to know which multimethods make up a protocol.
(def clz-protocol-methods (atom {}))

(defn clz-protocol-register [pname mnames]
  (swap! clz-protocol-methods assoc pname mnames)
  nil)

(defmacro defprotocol [pname & specs]
  ;; Each method spec (mname [args] ...) becomes a multimethod dispatching on the
  ;; first arg's type. Built eagerly via loop/cons (lazy map/concat do not realize
  ;; at compile-time macro expansion). Non-list specs (docstring/options) skipped.
  ;; Overall value must be `pname` itself (a resolve-able symbol) — potemkin's
  ;; defprotocol+ idiom does `(let [p# (defprotocol ...)] (resolve p#) ...)`,
  ;; so the do-form's last element is pname, not the last method registration.
  (loop [s specs acc () mnames ()]
    (if (empty? s)
      (cons (quote do)
            (cons (list (quote def) pname (list (quote quote) pname))
                  (cons (list (quote clz-protocol-register)
                              (list (quote quote) pname)
                              (list (quote quote) (reverse mnames)))
                        (reverse (cons pname acc)))))
      (let [spec (first s)]
        (if (list? spec)
          (let [mname (first spec)
                reg (list (quote clz-multi-register) (list (quote quote) mname)
                          (list (quote fn) (vector (quote this) (quote &) (quote _))
                                (list (quote clz-type-of) (quote this))))
                def-m (list (quote def) mname
                            (list (quote fn) (vector (quote &) (quote args))
                                  (list (quote clz-protocol-invoke) (list (quote quote) mname) (quote args))))]
            (recur (rest s) (cons def-m (cons reg acc)) (cons mname mnames)))
          (recur (rest s) acc mnames))))))

(defmacro extend-type [tmark & specs]
  ;; specs interleave protocol-name symbols (skipped) and method-impl lists.
  ;; Built eagerly via loop/cons (no lazy map/filter at expansion).
  (loop [s specs acc ()]
    (if (empty? s)
      (cons (quote do) (reverse acc))
      (let [x (first s)]
        (if (list? x)
          (recur (rest s)
                 (cons (list (quote clz-multi-add) (list (quote quote) (first x))
                             (list (quote quote) tmark)
                             (cons (quote fn) (rest x)))
                       acc))
          (recur (rest s) acc))))))

(defmacro extend-protocol [pname & specs]
  ;; (extend-protocol P Type1 (m [..] ..) (m2 ..) Type2 (m ..))
  ;; cur tracks the current type as we walk; method lists register under it.
  (loop [s specs cur nil acc ()]
    (if (empty? s)
      (cons (quote do) (reverse acc))
      (let [x (first s)]
        (if (list? x)
          (recur (rest s) cur
                 (cons (list (quote clz-multi-add) (list (quote quote) (first x))
                             (list (quote quote) cur)
                             (cons (quote fn) (rest x)))
                       acc))
          (recur (rest s) x acc))))))

;; (extend AType Protocol1 {:method1 fn1, :method2 fn2} Protocol2 {...})
;; A function, not a macro (matching Clojure) — the method maps are ordinary
;; runtime values. Protocol markers are ignored: clz dispatches per method
;; name, not per protocol.
(defn extend [atype & proto+mmaps]
  (loop [s proto+mmaps]
    (when (seq s)
      (let [mmap (second s)]
        (doseq [entry (seq mmap)]
          (clz-multi-add (symbol (name (key entry))) atype (val entry))))
      (recur (rest (rest s))))))

;; JVM defrecord makes every declared field a lexical local in inline protocol
;; methods. Records in clz are maps, so expose each field through the receiver
;; before registering the implementation with extend-type.
(defn __dr-wrap-method [spec fields]
  (let [params (second spec)
        this (first params)
        body (rest (rest spec))
        bindings (loop [fs fields acc []]
                   (if (empty? fs)
                     acc
                     (let [f (first fs)]
                       (recur (rest fs)
                              (conj (conj acc f)
                                    (list (keyword (name f)) this))))))]
    (list (first spec) params
          (cons (quote let) (cons bindings body)))))

(defn __dr-wrap-impls [impls fields]
  (loop [xs impls acc ()]
    (if (empty? xs)
      (reverse acc)
      (let [x (first xs)]
        (recur (rest xs)
               (cons (if (list? x) (__dr-wrap-method x fields) x) acc))))))

(defmacro defrecord [rname fields & impls]
  ;; Built with eager `list` only (no lazy concat at expansion).
  (let [ctor (symbol (str "->" (name rname)))
        mapctor (symbol (str "map->" (name rname)))
        ;; On the JVM defrecord/deftype emit a class, so `(Name. a b)` is a
        ;; legal positional constructor alongside `->Name`. clz has no classes,
        ;; so bind the dotted name to the same fn.
        dotctor (symbol (str (name rname) "."))
        marker (list (quote quote) rname)
        def-form (list (quote def) rname marker)
        ctor-form (list (quote defn) ctor (vec fields)
                        (clz-record-map-form fields marker))
        dotctor-form (list (quote def) dotctor ctor)
        mapctor-form (list (quote defn) mapctor (vector (quote m))
                           (list (quote assoc) (quote m) :clz/type marker))
        impls (__dr-wrap-impls impls fields)]
    (if (empty? impls)
      (list (quote do) def-form ctor-form dotctor-form mapctor-form)
      (list (quote do) def-form ctor-form dotctor-form mapctor-form
            (cons (quote extend-type) (cons rname impls))))))

;; deftype, unlike defrecord, has mutable fields (^:unsynchronized-mutable on the
;; JVM) that are in scope unqualified inside method bodies. clz's reader drops
;; that metadata, so every deftype field is boxed in an atom and the method
;; bodies are rewritten: a bare field symbol becomes (deref (:f this)), and
;; (set! f v) becomes (reset! (:f this) v). Rewriting each reference — rather
;; than let-binding the fields once on entry — is what lets a read that follows
;; a set! in the same body observe the new value.
;; Divergences: an inner let/fn binding that shadows a field name is NOT
;; respected, and (:f instance) from outside yields the atom, not the value.
(defn __dt-walk [form fields this-sym]
  (if (symbol? form)
    (if (contains? fields form)
      (list (quote deref) (list (keyword (name form)) this-sym))
      form)
    (if (list? form)
      ;; Expand macros before rewriting: tools.reader's (update! f inc) becomes
      ;; (set! f (inc f)) only after expansion, and a set! whose target we had
      ;; already turned into (deref (:f this)) is not a legal set!.
      (let [form (macroexpand form)]
       (if (empty? form)
        form
        (if (= (quote quote) (first form))
          form
          (if (and (= (quote set!) (first form)) (contains? fields (second form)))
            (list (quote reset!)
                  (list (keyword (name (second form))) this-sym)
                  (__dt-walk (first (rest (rest form))) fields this-sym))
            ;; siblings walked with loop, not recursion — only nesting depth
            ;; consumes frames, and MAX_FRAMES is 256.
            (loop [xs (seq form) acc ()]
              (if (nil? xs)
                (apply list (reverse acc))
                (recur (next xs) (cons (__dt-walk (first xs) fields this-sym) acc))))))))
      (if (vector? form)
        (loop [xs (seq form) acc []]
          (if (nil? xs) acc (recur (next xs) (conj acc (__dt-walk (first xs) fields this-sym)))))
        (if (map? form)
          (loop [xs (seq form) acc {}]
            (if (nil? xs)
              acc
              (let [e (first xs)]
                (recur (next xs) (assoc acc (key e) (__dt-walk (val e) fields this-sym))))))
          form)))))

(defn __dt-walk-method [spec fields]
  (if (list? spec)
    (let [params   (second spec)
          this-sym (first params)
          body     (rest (rest spec))
          walked   (loop [bs (seq body) acc ()]
                     (if (nil? bs)
                       (reverse acc)
                       (recur (next bs) (cons (__dt-walk (first bs) fields this-sym) acc))))]
      (apply list (cons (first spec) (cons params walked))))
    spec))

(defmacro deftype [tname fields & impls]
  (let [fset     (set (vec fields))
        ctor     (symbol (str "->" (name tname)))
        dotctor  (symbol (str (name tname) "."))
        marker   (list (quote quote) tname)
        ctor-map (loop [fs (reverse (vec fields)) acc (list :clz/type marker)]
                   (if (empty? fs)
                     (cons (quote hash-map) acc)
                     (let [f (first fs)]
                       (recur (rest fs)
                              (cons (keyword (name f))
                                    (cons (list (quote atom) f) acc))))))
        walked   (loop [s impls acc ()]
                   (if (empty? s)
                     (reverse acc)
                     (recur (rest s) (cons (__dt-walk-method (first s) fset) acc))))]
    (list (quote do)
          (list (quote def) tname marker)
          (list (quote defn) ctor (vec fields) ctor-map)
          (list (quote def) dotctor ctor)
          (cons (quote extend-type) (cons tname walked)))))

(defn record? [x]
  (and (map? x) (contains? x :clz/type)))

;; reify: an anonymous instance implementing protocol methods. Methods are stored
;; in the instance under :clz/reify (a {method-symbol -> fn} map); the protocol
;; dispatcher (clz-protocol-invoke) prefers them. Protocol-name symbols among the
;; specs are ignored. MVP: map-backed (so map? is true), no Java interfaces.
(defmacro reify [& specs]
  (loop [s specs acc ()]
    (if (empty? s)
      (list (quote hash-map) :clz/reify (cons (quote hash-map) (reverse acc)))
      (let [x (first s)]
        (if (list? x)
          (recur (rest s)
                 (cons (cons (quote fn) (rest x))
                       (cons (list (quote quote) (first x)) acc)))
          (recur (rest s) acc))))))

;; Ring-idiomatic router. Routes: [[method path handler] ...]; ':name' path
;; segments capture into (:params req); trailing '*' is a catch-all bound to :*.
;; Mount with (clojure.http/handle-default server (clojure.http/router routes)).
;; Compose middleware: (-> (clojure.http/router routes) (clojure.http/wrap-default-headers {...})).
(defn clojure.http/router
  ([routes] (clojure.http/router routes {}))
  ([routes opts]
   (let [r  (clojure.http/-router-new)
         hs (mapv (fn [route] (nth route 2)) routes)
         nf (or (:not-found opts) (fn [_] {:status 404 :body "Not Found"}))]
     (dotimes [i (count routes)]
       (let [route (nth routes i)]
         (clojure.http/-router-add r (name (nth route 0)) (nth route 1) i)))
     (fn [req]
       (let [res (clojure.http/-router-match r (:method req) (:path req))]
         (cond
           (nil? res)   (nf req)
           (:allow res) {:status 405 :headers {"Allow" (:allow res)} :body ""}
           :else        ((nth hs (:route res)) (assoc req :params (:params res)))))))))

(defn clojure.http/wrap-default-headers [handler headers]
  (fn [req]
    (update (handler req) :headers (fn [h] (merge headers h)))))

;; ---------------------------------------------------------------------------
;; Extra clojure.core surface needed by third-party sources (clj-kondo et al).
;;
;; Names clz cannot implement faithfully -- reflection, real Java arrays, var
;; thread-bindings -- are deliberately LOUD STUBS rather than guesses. A wrong
;; answer from a dispatch predicate like `instance?` silently reroutes the
;; caller's control flow; a throw names the gap where it happens.
(defn __clz-stub [n]
  (throw (str "clz-stub: " n " is not supported")))

(defn not-every? [pred coll] (not (every? pred coll)))
(defn not-any? [pred coll] (not (some pred coll)))

(defn char? [x] (= :character (type x)))
(defn qualified-symbol? [x] (and (symbol? x) (not (nil? (namespace x)))))
(defn qualified-keyword? [x] (and (keyword? x) (not (nil? (namespace x)))))
(defn simple-symbol? [x] (and (symbol? x) (nil? (namespace x))))
(defn simple-keyword? [x] (and (keyword? x) (nil? (namespace x))))

(defn memoize [f]
  (let [cache (atom {})]
    (fn [& args]
      (let [k (vec args)]
        (if (contains? @cache k)
          (get @cache k)
          (let [v (apply f args)]
            (swap! cache assoc k v)
            v))))))

(defn repeatedly
  ([f] (lazy-seq (cons (f) (repeatedly f))))
  ([n f] (loop [i n acc []] (if (<= i 0) (seq acc) (recur (dec i) (conj acc (f)))))))

(defn rseq [v] (seq (reverse v)))

(defn vary-meta [obj f & args] (with-meta obj (apply f (meta obj) args)))

(defn printf [fmt & args] (print (apply format fmt args)))

(defn requiring-resolve [sym] (resolve sym))

(defn future-cancel [_] false)
(defn test [_] :no-test)
(def default-data-readers {})

;; doto/assert/time built with plain `list` rather than syntax-quote -- same
;; reason as __doseq-expand: syntax-quote gensym handling is fragile this early.
(defmacro doto [x & forms]
  (let [g (gensym "doto__")]
    (list 'let (vector g x)
          (cons 'do
                (map (fn [form]
                       (if (list? form)
                         (cons (first form) (cons g (rest form)))
                         (list form g)))
                     forms))
          g)))

(defmacro assert
  ([x] (list 'if x nil (list 'throw "Assert failed")))
  ([x message] (list 'if x nil (list 'throw (list 'str "Assert failed: " message)))))

(defmacro time [expr]
  (let [s (gensym "time__") r (gensym "time__")]
    (list 'let (vector s (list 'System/currentTimeMillis)
                       r expr)
          (list 'println (list 'str "Elapsed time: "
                               (list '- (list 'System/currentTimeMillis) s)
                               " msecs"))
          r)))

;; --- loud stubs -----------------------------------------------------------
;; No classes in clz, so this is type-marker identity under the same
;; normalisation protocol dispatch uses. A JVM class_ref never matches a clz
;; record marker — which is the right answer for clz values anyway.
(defn instance? [t x] (= (clz-dispatch-key t) (clz-dispatch-key (clz-type-of x))))
;; No real Class objects in clz; return a symbol naming the JVM class a value
;; would report under real Clojure (a deftype/record's own marker, or a fixed
;; mapping for native types) — enough for callers that only need the name for
;; error messages, str, or (.getName (class x)).
(def clz-native-class-names
  {:string 'java.lang.String :int 'java.lang.Long :float 'java.lang.Double
   :boolean 'java.lang.Boolean :character 'java.lang.Character :keyword 'clojure.lang.Keyword
   :symbol 'clojure.lang.Symbol :vector 'clojure.lang.PersistentVector
   :map 'clojure.lang.PersistentArrayMap :list 'clojure.lang.PersistentList
   :set 'clojure.lang.PersistentHashSet :fn 'clojure.lang.AFunction :ratio 'clojure.lang.Ratio
   :bigint 'clojure.lang.BigInt :bigdec 'java.math.BigDecimal})
(defn class [x]
  (if (nil? x)
    nil
    (let [t (clz-type-of x)]
      (get clz-native-class-names t t))))
(defn .getClass [x] (class x))
;; True when x's dispatch key has an impl registered for every method of p.
;; An Object catch-all counts, matching extend-protocol's JVM meaning.
(defn satisfies? [p x]
  (let [mnames (get (deref clz-protocol-methods) p)
        k      (clz-dispatch-key (clz-type-of x))]
    (if (empty? mnames)
      false
      (loop [ms (seq mnames)]
        (if (nil? ms)
          true
          (let [methods (get (get (deref clz-multi-registry) (first ms)) :methods {})]
            (if (or (contains? methods k) (contains? methods (quote Object)))
              (recur (next ms))
              false)))))))
(defn bases [_] (__clz-stub "bases"))
(defn supers [_] (__clz-stub "supers"))
(defn biginteger [_] (__clz-stub "biginteger"))
(defn print-method [_ _] (__clz-stub "print-method"))
(defn tagged-literal [_ _] (__clz-stub "tagged-literal"))
(defn tagged-literal? [_] (__clz-stub "tagged-literal?"))
(defn reader-conditional [_ _] (__clz-stub "reader-conditional"))
(defn reader-conditional? [_] (__clz-stub "reader-conditional?"))
(def clz-special-symbols
  #{'if 'let* 'loop* 'fn* 'do 'recur 'throw 'try 'monitor-enter
    'monitor-exit 'new '. 'set! 'def 'quote 'var
    ;; clj-kondo's namespace resolver also queries core macros here.
    'ns 'defn})
(defn special-symbol? [x]
  ;; Reader type hints wrap symbols in metadata. `contains?` is intentionally
  ;; structural, unlike symbol?/name, so normalize the lookup key explicitly.
  (and (symbol? x) (contains? clz-special-symbols (symbol (name x)))))
;; Namespace file paths use JVM munging for hyphens. The remaining characters
;; clj-kondo uses here (letters, digits, dots, underscores) are already legal.
(defn namespace-munge [x] (str/replace (str x) "-" "_"))
(defn ns-map [_] (__clz-stub "ns-map"))
(defn thread-bound? [& _] (__clz-stub "thread-bound?"))
(defn enumeration-seq [_] (__clz-stub "enumeration-seq"))
(defn iterator-seq [_] (__clz-stub "iterator-seq"))
(defn line-seq [_] (__clz-stub "line-seq"))
(defn file-seq [_] (__clz-stub "file-seq"))
;; Java arrays: an array is an .opaque_array — a fixed-length, in-place mutable
;; buffer (see OpaqueArray in value.zig). into-array/object-array/aset are Zig
;; builtins; the rest are thin wrappers. No element-type checking, and the
;; typed constructors (long-array, int-array, …) are not provided.
(defn make-array [_ n] (object-array n))
(defn to-array [coll] (into-array coll))
(defn aclone [a] (into-array a))

(defn aget
  ([a i] (nth a i))
  ([a i & more] (apply aget (nth a i) more)))
(defn alength [a] (count a))

(defmacro amap [a idx ret expr]
  `(let [a# ~a
         ~ret (aclone a#)
         n# (alength a#)]
     (loop [~idx 0]
       (if (< ~idx n#)
         (do (aset ~ret ~idx ~expr)
             (recur (inc ~idx)))
         ~ret))))

(defmacro areduce [a idx ret init expr]
  `(let [a# ~a
         n# (alength a#)]
     (loop [~idx 0 ~ret ~init]
       (if (< ~idx n#)
         (recur (inc ~idx) ~expr)
         ~ret))))
(defmacro gen-class [& _] (list '__clz-stub "gen-class"))
(defmacro gen-interface [& _] (list '__clz-stub "gen-interface"))
(defmacro definterface [& _] (list '__clz-stub "definterface"))
(defmacro defstruct [& _] (list '__clz-stub "defstruct"))
(defmacro proxy-super [& _] (list '__clz-stub "proxy-super"))
(defmacro with-precision [& _] (list '__clz-stub "with-precision"))
(defmacro with-local-vars [& _] (list '__clz-stub "with-local-vars"))
(defmacro with-in-str [& _] (list '__clz-stub "with-in-str"))
(defmacro bound-fn [& _] (list '__clz-stub "bound-fn"))
(defmacro with-bindings [& _] (list '__clz-stub "with-bindings"))
