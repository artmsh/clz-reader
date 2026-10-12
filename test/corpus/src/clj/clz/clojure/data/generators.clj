;; clojure.data.generators — a clz-native subset of the real library.
;;
;; A faithful-in-spirit port: scalar/collection generators driven by a single
;; rebindable pseudo-random source `*rnd*`. The real library backs `*rnd*` with a
;; java.util.Random; clz has no Java, so this uses a deterministic LCG held in an
;; atom (glibc constants: next = (1103515245*s + 12345) mod 2^31). Rebind for
;; reproducibility:  (binding [*rnd* (atom 12345)] (gen/long))
;;
;; Like the real library (and clojure.test.check.generators), this ns deliberately
;; SHADOWS core casts/constructors (int/long/vec/set/char/...). The ns body never
;; calls the shadowed core fns unqualified — where core is needed it goes through
;; `user/` (clz's core home) or `into`/`subs`. Callers use qualified `gen/...`.

(ns clojure.data.generators)

;; --- random source -----------------------------------------------------------

(def ^:dynamic *rnd*
  "LCG state atom. Rebind to a fresh (atom seed) for reproducible runs."
  (atom 42))

(defn- next-raw
  "Advance the LCG and return an integer in [0, 2^31)."
  []
  (swap! *rnd* (fn [s] (mod (+ (* 1103515245 s) 12345) 2147483648)))
  (deref *rnd*))

(defn- next-double
  "Double in [0.0, 1.0)."
  []
  (/ (next-raw) 2147483648.0))

;; --- scalars -----------------------------------------------------------------

(defn uniform
  "Long uniformly distributed in [lo, hi)."
  [lo hi]
  (+ lo (mod (next-raw) (- hi lo))))

(defn long [] (uniform -9007199254740992 9007199254740992))
(defn int [] (uniform -2147483648 2147483648))
(defn short [] (uniform -32768 32768))
(defn byte [] (uniform -128 128))
(defn boolean [] (= 0 (mod (next-raw) 2)))
(defn double [] (next-double))
(defn float [] (next-double))

(defn printable-ascii-char
  "A character in the printable ASCII range [32, 127)."
  []
  (user/char (uniform 32 127)))

(defn char [] (printable-ascii-char))

(def ^:private name-chars
  "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789")

(defn- rand-char-str
  "A single-character string drawn from `pool`."
  [pool]
  (let [i (mod (next-raw) (count pool))]
    (subs pool i (+ i 1))))

;; --- combinators -------------------------------------------------------------

(defn rand-nth
  "Random element of an indexed collection, via *rnd* (deterministic)."
  [coll]
  (nth coll (mod (next-raw) (count coll))))

(defn call-through
  "Recursively call x until it is no longer a fn (then return it)."
  [x]
  (if (fn? x) (recur (x)) x))

(defn one-of
  "Pick one of the generator specs at random and realize it."
  [& specs]
  (call-through (rand-nth specs)))

(defn geometric
  "Number of trials (>= 1) until a Bernoulli(p) success — small p ⇒ larger n."
  [p]
  (loop [n 1]
    (if (< (next-double) p) n (recur (+ n 1)))))

(defn default-sizer
  "Default collection size: 0..7."
  []
  (uniform 0 8))

(defn- sizer-count [sizer]
  (if (fn? sizer) (sizer) sizer))

(defn reps
  "Realize `f` `(sizer)` times into a vector. `sizer` may be a fn or a number."
  [sizer f]
  (into [] (map (fn [_] (f)) (range (sizer-count sizer)))))

;; --- strings / idents --------------------------------------------------------

(defn string
  "Random alphanumeric string."
  ([] (string default-sizer))
  ([sizer] (apply str (reps sizer (fn [] (rand-char-str name-chars))))))

(defn keyword
  "Random keyword with a 1..8 char name."
  []
  (user/keyword (apply str (reps (fn [] (uniform 1 9)) (fn [] (rand-char-str name-chars))))))

(defn symbol
  "Random symbol with a 1..8 char name."
  []
  (user/symbol (apply str (reps (fn [] (uniform 1 9)) (fn [] (rand-char-str name-chars))))))

;; --- collections -------------------------------------------------------------

(defn list
  "Sequence of `(sizer)` values from element-generator `f`."
  ([f] (list f default-sizer))
  ([f sizer] (seq (reps sizer f))))

(defn vec
  "Vector of `(sizer)` values from element-generator `f`."
  ([f] (vec f default-sizer))
  ([f sizer] (reps sizer f)))

(defn set
  "Set of values from element-generator `f` (size <= (sizer))."
  ([f] (set f default-sizer))
  ([f sizer] (into #{} (reps sizer f))))

(defn hash-map
  "Map of `(sizer)` keyfn/valfn pairs."
  ([keyfn valfn] (hash-map keyfn valfn default-sizer))
  ([keyfn valfn sizer]
   (into {} (map (fn [_] [(keyfn) (valfn)]) (range (sizer-count sizer))))))

(defn tuple
  "Vector of one realized value per generator in `fs`."
  [& fs]
  (into [] (map (fn [f] (f)) fs)))

;; --- composite scalar --------------------------------------------------------

(defn scalar
  "One of the basic scalar generators."
  []
  (one-of long int double boolean string keyword symbol char))
