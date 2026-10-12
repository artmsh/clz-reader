;; clojure.test.check.generators — the canonical generator layer for clz.
;;
;; A generator is a fn `(fn [rng size] value)` where `rng` is an atom holding
;; LCG state (a deterministic pseudo-random source) and `size` bounds the
;; magnitude of generated values. Combinators (`fmap`, `bind`, `such-that`,
;; `vector`, `one-of`, …) are plain higher-order fns that *return* such a fn, so
;; a generator expression composes exactly like the JVM library's does and drops
;; straight into `prop/for-all` / `tc/quick-check`, which call `(g rng size)`.
;;
;; Shrinking — real test.check's defining feature — is deliberately NOT here
;; (see clz#243 / #28); a failing property reports the value that failed, not a
;; minimised one.
;;
;; LCG (glibc constants): next = (a*state + c) mod m, with
;;   a = 1103515245, c = 12345, m = 2^31 = 2147483648
;; i64-safe: a*state < 2^31 * a ≈ 2.37e18 < i64 max (9.22e18).
;; The low bits of a power-of-two-modulus LCG have very short periods (bit 0
;; simply alternates), so everything except the four original generators draws
;; through `bits30`/`bits60`, which keep only high bits.
;;
;; NOTE: like the JVM library this ns deliberately SHADOWS core names — `int`,
;; `boolean`, `double`, `char`, `keyword`, `symbol`, `list`, `vector`, `set`,
;; `map`, `hash-map`, `not-empty`, `shuffle`, … The ns body therefore never
;; calls those unqualified: core constructors are reached through `user/`
;; (clz's core home) and collections are built with `conj`/`assoc`/`into`.
;; Callers use qualified `gen/…`.

(ns clojure.test.check.generators)

;; --- random source -----------------------------------------------------------

(defn next-raw
  "Advance the LCG in `rng` and return an integer in [0, 2^31)."
  [rng]
  (swap! rng (fn [s] (mod (+ (* 1103515245 s) 12345) 2147483648)))
  (deref rng))

(defn- bits30
  "Integer in [0, 2^30), built from the top 15 bits of two LCG draws."
  [rng]
  (let [a (quot (next-raw rng) 65536)
        b (quot (next-raw rng) 65536)]
    (+ (* a 32768) b)))

(defn- bits60
  "Integer in [0, 2^60)."
  [rng]
  (+ (* (bits30 rng) 1073741824) (bits30 rng)))

(defn- rand-in
  "Integer uniformly distributed in [lo, hi] (both ends inclusive). Spans up to
  2^30 draw one `bits30`; wider spans need `bits60` or they would silently
  truncate to the low 2^30. The narrow case keeps its single draw so seeded
  sequences over ordinary ranges reproduce."
  [rng lo hi]
  (if (>= lo hi)
    lo
    (let [span (+ (- hi lo) 1)]
      (if (> span 1073741824)
        (+ lo (mod (bits60 rng) span))
        (+ lo (mod (bits30 rng) span))))))

(defn- rand-double
  "Double in [0.0, 1.0)."
  [rng]
  (/ (bits30 rng) 1073741824.0))

;; --- integer generators ------------------------------------------------------

;; The four generators below predate the widening (clz#243) and keep their exact
;; original draw sequence, so existing seeded runs reproduce.

(defn int
  "Generator: integer in [-size, size]."
  [rng size]
  (let [span (+ (* 2 size) 1)
        r (next-raw rng)]
    (- (mod r span) size)))

(defn s-pos-int
  "Generator: strictly-positive integer in [1, size+1]."
  [rng size]
  (let [r (next-raw rng)]
    (+ 1 (mod r (+ size 1)))))

(defn nat
  "Generator: non-negative integer in [0, size]."
  [rng size]
  (let [r (next-raw rng)]
    (mod r (+ size 1))))

(defn boolean
  "Generator: true or false."
  [rng size]
  (let [r (next-raw rng)]
    (if (= (mod r 2) 0) true false)))

(defn small-integer
  "Generator: integer in [-size, size]. test.check's modern name for `int`."
  [rng size]
  (rand-in rng (- 0 size) size))

(defn pos-int
  "Generator: non-negative integer in [0, size]. Matches test.check, where
  `pos-int` means non-negative (use `s-pos-int` for strictly positive)."
  [rng size]
  (rand-in rng 0 size))

(defn neg-int
  "Generator: non-positive integer in [-size, 0]."
  [rng size]
  (rand-in rng (- 0 size) 0))

(defn s-neg-int
  "Generator: strictly-negative integer in [-(size+1), -1]."
  [rng size]
  (rand-in rng (- 0 (+ size 1)) -1))

(defn large-integer
  "Generator: integer spread over the whole 60-bit magnitude range, independent
  of `size` (test.check's `large-integer` is likewise size-insensitive)."
  [rng size]
  (let [magnitude (bits60 rng)]
    (if (= 0 (mod (bits30 rng) 2))
      magnitude
      (- 0 magnitude))))

(defn double
  "Generator: finite double in [-size, size]."
  [rng size]
  (let [unit (rand-double rng)]
    (- (* unit 2.0 size) size)))

;; --- character / string generators -------------------------------------------

(def ^:private alphanumeric-pool
  "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789")

(def ^:private alpha-pool
  "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ")

(defn- pool-char-str
  "A single-character string drawn from `pool`."
  [rng pool]
  (let [i (mod (bits30 rng) (count pool))]
    (subs pool i (+ i 1))))

(defn- pool-string
  "String of `len` characters drawn from `pool`."
  [rng pool len]
  (loop [i 0 acc ""]
    (if (< i len)
      (recur (+ i 1) (str acc (pool-char-str rng pool)))
      acc)))

(defn char
  "Generator: a printable ASCII character, code point in [32, 126]."
  [rng size]
  (user/char (rand-in rng 32 126)))

(defn char-alpha
  "Generator: an ASCII letter."
  [rng size]
  (first (pool-char-str rng alpha-pool)))

(defn char-alphanumeric
  "Generator: an ASCII letter or digit."
  [rng size]
  (first (pool-char-str rng alphanumeric-pool)))

(defn string
  "Generator: alphanumeric string of length in [0, size]."
  [rng size]
  (pool-string rng alphanumeric-pool (rand-in rng 0 size)))

(defn string-alphanumeric
  "Generator: alphanumeric string of length in [0, size]. Alias of `string`,
  which is already alphanumeric-only here (clz has no wide-char source)."
  [rng size]
  (string rng size))

(defn keyword
  "Generator: keyword with a 1..8 character alphanumeric name."
  [rng size]
  (user/keyword (str (pool-char-str rng alpha-pool)
                     (pool-string rng alphanumeric-pool (rand-in rng 0 7)))))

(defn symbol
  "Generator: symbol with a 1..8 character alphanumeric name."
  [rng size]
  (user/symbol (str (pool-char-str rng alpha-pool)
                    (pool-string rng alphanumeric-pool (rand-in rng 0 7)))))

;; --- core combinators --------------------------------------------------------

(defn return
  "Generator that always produces `v`."
  [v]
  (fn [rng size] v))

(defn fmap
  "Generator producing `(f x)` for each `x` drawn from `g`."
  [f g]
  (fn [rng size] (f (g rng size))))

(defn bind
  "Monadic bind: draw from `g`, pass the value to `f`, draw from the generator
  `f` returns."
  [g f]
  (fn [rng size]
    (let [inner (f (g rng size))]
      (inner rng size))))

(defn such-that
  "Generator producing values from `g` that satisfy `pred`. Retries up to
  `max-tries` times (default 100) and throws when the budget is exhausted —
  matching test.check, which refuses to silently return a value the caller
  rejected."
  ([pred g] (such-that pred g 100))
  ([pred g max-tries]
   (fn [rng size]
     (loop [tries 0]
       (if (>= tries max-tries)
         (throw (ex-info "such-that: could not find a value satisfying the predicate"
                         {:max-tries max-tries :size size}))
         (let [v (g rng size)]
           (if (pred v) v (recur (+ tries 1)))))))))

(defn sized
  "Generator built by handing the current `size` to `f`, which returns a
  generator."
  [f]
  (fn [rng size]
    (let [g (f size)]
      (g rng size))))

(defn resize
  "Generator that always draws from `g` at size `n`."
  [n g]
  (fn [rng size] (g rng n)))

;; --- choice ------------------------------------------------------------------

(defn choose
  "Generator: integer uniformly in [lo, hi], both ends inclusive. Independent of
  `size`."
  [lo hi]
  (fn [rng size] (rand-in rng lo hi)))

(defn elements
  "Generator: one element of `coll`, chosen uniformly. `coll` is indexed once at
  construction, so unindexed collections (sets, seqs) work too."
  [coll]
  (let [v (into [] coll)
        last-i (- (count v) 1)]
    (if (empty? v)
      (throw (ex-info "elements: collection must not be empty" {})))
    (fn [rng size] (nth v (rand-in rng 0 last-i)))))

(defn one-of
  "Generator: draws from one of `gens`, chosen uniformly."
  [gens]
  (if (empty? gens)
    (throw (ex-info "one-of: needs at least one generator" {})))
  (let [pick (elements gens)]
    (fn [rng size]
      (let [g (pick rng size)]
        (g rng size)))))

(defn- pick-weighted
  "The generator of the first pair whose cumulative weight passes `target`.
  `frequency` guarantees a positive total weight, so the walk always terminates."
  [pairs target]
  (loop [ps pairs acc 0]
    (let [p (first ps)
          acc2 (+ acc (nth p 0))]
      (if (< target acc2)
        (nth p 1)
        (recur (rest ps) acc2)))))

(defn frequency
  "Generator: draws from one of the generators in `pairs`, a collection of
  `[weight generator]`, with probability proportional to weight."
  [pairs]
  (let [v (into [] pairs)
        total (reduce (fn [acc p] (+ acc (nth p 0))) 0 v)]
    ;; A zero total (no pairs, or all-zero weights) would walk `pick-weighted`
    ;; off the end of the vector and loop forever. Refuse at construction.
    (if (<= total 0)
      (throw (ex-info "frequency: total weight must be positive"
                      {:total total :pairs (count v)})))
    (fn [rng size]
      (let [g (pick-weighted v (rand-in rng 0 (- total 1)))]
        (g rng size)))))

;; --- collections -------------------------------------------------------------

(defn- draw-n
  "Vector of `n` values drawn from generator `g`."
  [g rng size n]
  (loop [i 0 acc []]
    (if (< i n)
      (recur (+ i 1) (conj acc (g rng size)))
      acc)))

(defn vector
  "Generator: vector of values from `g` — of length in [0, size] (1-arity),
  exactly `n` (2-arity), or in [min-n, max-n] (3-arity)."
  ([g] (fn [rng size] (draw-n g rng size (rand-in rng 0 size))))
  ([g n] (fn [rng size] (draw-n g rng size n)))
  ([g min-n max-n] (fn [rng size] (draw-n g rng size (rand-in rng min-n max-n)))))

(defn list
  "Generator: seq of values from `g`, of length in [0, size]. Always a seq —
  `(seq [])` is nil, so the empty draw yields `()`."
  [g]
  (fn [rng size]
    (let [v (draw-n g rng size (rand-in rng 0 size))]
      (if (empty? v) (quote ()) (seq v)))))

(defn set
  "Generator: set of values from `g`. Draws up to `size` elements, so the result
  may be smaller when the generator repeats a value."
  [g]
  (fn [rng size] (into #{} (draw-n g rng size (rand-in rng 0 size)))))

(defn map
  "Generator: map of `key-gen` to `val-gen` entries, up to `size` of them."
  [key-gen val-gen]
  (fn [rng size]
    (loop [i 0 n (rand-in rng 0 size) acc {}]
      (if (< i n)
        (recur (+ i 1) n (assoc acc (key-gen rng size) (val-gen rng size)))
        acc))))

(defn tuple
  "Generator: vector holding one value per generator in `gens`, in order."
  [& gens]
  (fn [rng size]
    (loop [gs gens acc []]
      (if (seq gs)
        (recur (rest gs) (conj acc ((first gs) rng size)))
        acc))))

(defn hash-map
  "Generator: map with the fixed keys of `kvs` — alternating key and generator,
  as in `(gen/hash-map :a gen/nat :b gen/string)`."
  [& kvs]
  (fn [rng size]
    (loop [pairs kvs acc {}]
      (if (seq pairs)
        (recur (rest (rest pairs))
               (assoc acc (first pairs) ((first (rest pairs)) rng size)))
        acc))))

(defn not-empty
  "Generator: like `g`, but never produces an empty collection."
  [g]
  (such-that (fn [v] (not (empty? v))) g))

(defn shuffle
  "Generator: a permutation of `coll` (Fisher-Yates over `rng`)."
  [coll]
  (let [v (into [] coll)
        top (- (count v) 1)]
    (fn [rng size]
      (loop [i top acc v]
        (if (< i 1)
          acc
          (let [j (rand-in rng 0 i)]
            (recur (- i 1)
                   (assoc (assoc acc i (nth acc j)) j (nth acc i)))))))))

;; --- composite ---------------------------------------------------------------

(def simple-type
  "Generator: one scalar of any of the basic kinds."
  (one-of [int large-integer double boolean char string keyword symbol]))

(def any
  "Generator: a scalar, or a small collection of scalars (depth 1 — this ns does
  not build recursive generators)."
  (one-of [simple-type
           (vector simple-type)
           (list simple-type)
           (set simple-type)
           (map keyword simple-type)]))


;; Public sampling entry points (clz#245). An explicit seed reproduces a draw;
;; the default uses the core random source without changing the generator ABI.
(defn generate
  ([g] (generate g 30))
  ([g size] (generate g size (rand-int 2147483648)))
  ([g size seed]
   (if (not (fn? g)) (throw (ex-info "generate: expected generator" {})))
   (if (not (nat-int? size))
     (throw (ex-info "generate: size must be a nonnegative integer" {:size size})))
   (if (not (int? seed))
     (throw (ex-info "generate: seed must be an integer" {:seed seed})))
   (g (atom (mod seed 2147483648)) size)))

(defn sample
  ([g] (sample g 10))
  ([g n] (sample g n (rand-int 2147483648)))
  ([g n seed]
   (if (not (fn? g)) (throw (ex-info "sample: expected generator" {})))
   (if (not (nat-int? n))
     (throw (ex-info "sample: count must be a nonnegative integer" {:count n})))
   (if (not (int? seed))
     (throw (ex-info "sample: seed must be an integer" {:seed seed})))
   (let [rng (atom (mod seed 2147483648))]
     (loop [i 0 result []]
       (if (= i n) result
           (recur (inc i) (conj result (g rng i))))))))
