;; A value that is, or contains, a lazy seq raises when used as a map/set key
;; (clz#351).
;;
;; The defect: `hash()` hashes a lazy seq by pointer identity while `=` forces
;; it and compares element-wise, so two `=`-equal keys hash apart. Nothing was
;; raised — lookup just missed, and insertion just made two entries. #351 was
;; found as a `conform` grammar cache with a 0% hit rate and no error.
;;
;; The decision taken was to diagnose, not to fix the keying: keys stay
;; identity-hashed, but every path that keys a persistent map or set now says
;; so out loud. What matters is that the diagnostic covers ALL of them — a
;; diagnostic on `get` alone leaves the lost-entry half silent, and one on the
;; builtins alone leaves `({k 1} k)` silent.
;;
;; Note the remedies the message names, and does not. `(seq x)` returns a cons
;; cell whose tail is still the lazy seq, and `doall` forces it but leaves it
;; identity-hashed — both still miss. `vec` / `into []` / `apply list` leave no
;; lazy seq in the value at all, and those work.

(ns lazy-key-diagnostic-test
  (:require [clojure.test :refer [deftest is]]))

(defn- lazy [] (map identity [:a 1]))
(def ^:private msg #"lazy seq")

(deftest equal-values-that-key-differently-are-the-defect
  ;; The precondition the whole ticket rests on: `=` says these are the same
  ;; value. Everything below is about the other half of that contract.
  (is (= [(lazy)] [(lazy)]))
  (is (= :lazy-seq (type (lazy))))
  (is (false? (realized? (lazy)))))

(deftest read-path-raises
  (is (thrown-with-msg? Exception msg (get {:a 1} [(lazy)])))
  (is (thrown-with-msg? Exception msg (contains? {:a 1} [(lazy)])))
  (is (thrown-with-msg? Exception msg (contains? #{:a} [(lazy)])))
  ;; a bare lazy seq, not only one nested in a vector
  (is (thrown-with-msg? Exception msg (get {:a 1} (lazy)))))

(deftest collection-as-function-raises
  ;; `({m} k)` and `(#{s} k)` key through the VM's invoke arms, not `get` /
  ;; `contains?`. A builtin-only fix would leave a cold cache reached this way
  ;; exactly as silent as before.
  (is (thrown-with-msg? Exception msg ({:a 1} [(lazy)])))
  (is (thrown-with-msg? Exception msg (#{:a} [(lazy)]))))

(deftest write-path-raises
  (is (thrown-with-msg? Exception msg (assoc {} [(lazy)] 1)))
  (is (thrown-with-msg? Exception msg (dissoc {:a 1} [(lazy)])))
  (is (thrown-with-msg? Exception msg (conj {} [[(lazy)] 1])))
  (is (thrown-with-msg? Exception msg (conj #{} [(lazy)])))
  (is (thrown-with-msg? Exception msg (disj #{:a} [(lazy)])))
  (is (thrown-with-msg? Exception msg (into {} [[[(lazy)] 1]])))
  (is (thrown-with-msg? Exception msg (into #{} [[(lazy)]]))))

(deftest literals-and-constructors-raise
  ;; The literals are the earliest point the bad key can appear, and the one
  ;; `assoc`/`conj` never sees.
  (is (thrown-with-msg? Exception msg {[(lazy)] :v}))
  (is (thrown-with-msg? Exception msg #{[(lazy)]}))
  (is (thrown-with-msg? Exception msg (hash-map [(lazy)] :v)))
  (is (thrown-with-msg? Exception msg (array-map [(lazy)] :v)))
  (is (thrown-with-msg? Exception msg (hash-set [(lazy)])))
  (is (thrown-with-msg? Exception msg (sorted-map-by compare [(lazy)] :v)))
  (is (thrown-with-msg? Exception msg (sorted-set-by compare [(lazy)])))
  (is (thrown-with-msg? Exception msg (struct (create-struct [(lazy)]) 1))))

(deftest transients-and-mutables-raise
  (is (thrown-with-msg? Exception msg (assoc! (transient {}) [(lazy)] 1)))
  (is (thrown-with-msg? Exception msg (conj! (transient #{}) [(lazy)])))
  (is (thrown-with-msg? Exception msg (dissoc! (transient {:a 1}) [(lazy)])))
  (is (thrown-with-msg? Exception msg (disj! (transient #{:a}) [(lazy)])))
  (is (thrown-with-msg? Exception msg (assoc! (mmap) [(lazy)] 1)))
  (is (thrown-with-msg? Exception msg (conj! (mset) [(lazy)])))
  ;; The mutable-set CONSTRUCTOR seeds from any seqable, conj'ing each element
  ;; straight into the set — an insertion path that bypasses conj!.
  (is (thrown-with-msg? Exception msg (mset [[(lazy)]])))
  (is (= 1 (count (mset [[:a 1]])))))

(deftest the-lazy-seq-may-be-nested-arbitrarily-deep
  ;; The pre-#351 note said "do not use an unforced lazy seq as a key", which
  ;; under-states it: the failing key in the ticket is a vector, and the lazy
  ;; seq can sit under any number of collection layers, or in a map VALUE whose
  ;; map is the key.
  (is (thrown-with-msg? Exception msg (get {} [[[(lazy)]]])))
  (is (thrown-with-msg? Exception msg (get {} {:k (lazy)})))
  (is (thrown-with-msg? Exception msg (get {} #{[(lazy)]})))
  (is (thrown-with-msg? Exception msg (get {} (list 1 [(lazy)]))))
  ;; `(seq x)` is a cons cell whose TAIL is the lazy seq — the scan has to walk
  ;; the tail, not just the heads, or the ticket's own suggested remedy passes
  ;; the check and then misses anyway.
  (is (thrown-with-msg? Exception msg (get {} (seq (lazy)))))
  (is (thrown-with-msg? Exception msg (get {} (cons :x (lazy)))))
  ;; forced is not realized-away: `doall` leaves an identity-hashed lazy seq
  (is (thrown-with-msg? Exception msg (get {} (doall (lazy))))))

(deftest lazy-free-keys-are-untouched
  ;; The check must not buy its loudness by raising on ordinary keys, and must
  ;; not fire on a lazy seq that is merely a VALUE — only keys hash.
  (is (= :hit (get {[(list :a 1)] :hit} [(list :a 1)])))
  (is (= :hit (get {[:a 1] :hit} [:a 1])))
  (is (= :hit (get {{:a [1 2]} :hit} {:a [1 2]})))
  (is (true? (contains? #{[[:a] [:b]]} [[:a] [:b]])))
  (is (= 1 (count (assoc {} [:a 1] :v))))
  (is (= [:a 1] (:v {:v (vec (lazy))})))
  ;; a lazy seq as a map VALUE, and the map is not itself a key
  (is (= 1 (count (assoc {} :k (lazy)))))
  (is (= 1 (count #{(vec (lazy))}))))

(deftest the-named-remedies-actually-work
  ;; A diagnostic that tells you to do something that does not work is the same
  ;; harm one step later. Each of these is a key built the way the message says.
  (is (= :hit (get {(vec (lazy)) :hit} (vec (lazy)))))
  (is (= :hit (get {(into [] (lazy)) :hit} (into [] (lazy)))))
  (is (= :hit (get {(apply list (lazy)) :hit} (apply list (lazy)))))
  ;; and the two-entry half: =-equal realized keys collapse to one
  (is (= 1 (count (assoc (assoc {} (vec (lazy)) 1) (vec (lazy)) 2)))))

(deftest the-diagnostic-is-catchable-and-names-the-cause
  ;; The whole value of option 3 is being noticeable. An uncatchable panic or a
  ;; wordless throw would fix "no error" and not "no way to notice".
  (let [m (try (get {} [(lazy)]) (catch Exception e (__ex-message e)))]
    (is (string? m))
    (is (clojure.string/includes? m "lazy seq"))
    ;; names the working remedy, not the broken one
    (is (clojure.string/includes? m "vec"))))
