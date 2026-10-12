(ns relational-ivm-test
  (:require [clojure.test :refer [deftest is]]
            [clojure.set :as set]
            [corevector.relational :as r]
            [corevector.relational.ivm :as ivm]))

(deftest zset-core
  ;; set -> Z-set weights 1; round-trip
  (is (= {{:a 1} 1 {:a 2} 1} (ivm/zset #{{:a 1} {:a 2}})))
  (is (= #{{:a 1} {:a 2}} (ivm/to-set (ivm/zset #{{:a 1} {:a 2}}))))
  ;; to-set drops non-positive weights
  (is (= #{{:a 1}} (ivm/to-set {{:a 1} 2 {:a 2} -1})))
  ;; z+ pointwise sum, zeros dropped
  (is (= {{:a 1} 2} (ivm/z+ {{:a 1} 1} {{:a 1} 1})))
  (is (= {} (ivm/z+ {{:a 1} 1} {{:a 1} -1})))
  (is (= {{:a 1} 1 {:b 2} -1} (ivm/z+ {{:a 1} 1} {{:b 2} -1})))
  ;; zneg
  (is (= {{:a 1} -1 {:b 2} 3} (ivm/zneg {{:a 1} 1 {:b 2} -3})))
  ;; lazy tuples are realized on entry (z+ pointwise merge needs structural keys).
  ;; The input is a vector, not a set literal: since clz#351 a set cannot hold a
  ;; lazy-seq-bearing element at all, and `zset` reduces over any seqable — so
  ;; this still hands it an unrealized tuple, which is the whole point.
  (is (= {{:tags [1 2]} 1} (ivm/zset [{:tags (map inc [0 1])}]))))

(deftest ops->delta-set-semantics
  (let [data {:a #{{:k 1 :v 1} {:k 1 :v 2} {:k 2 :v 1}} :b #{}}]
    ;; plain insert
    (is (= {:a {{:k 3 :v 3} 1}}
           (ivm/ops->delta data [(r/insert :a {:k 3 :v 3})])))
    ;; insert of a present tuple -> weight 0 -> empty delta for that relvar
    (is (= {:a {}}
           (ivm/ops->delta data [(r/insert :a {:k 1 :v 1})])))
    ;; partial-match delete hits every agreeing tuple
    (is (= {:a {{:k 1 :v 1} -1 {:k 1 :v 2} -1}}
           (ivm/ops->delta data [(r/delete :a {:k 1})])))
    ;; sequential threading: insert then delete of the same tuple nets to zero
    (is (= {:a {}}
           (ivm/ops->delta data [(r/insert :a {:k 9 :v 9})
                                 (r/delete :a {:k 9})])))
    ;; multi-relvar ops split per relvar
    (is (= {:a {{:k 3 :v 3} 1} :b {{:x 1} 1}}
           (ivm/ops->delta data [(r/insert :a {:k 3 :v 3})
                                 (r/insert :b {:x 1})])))
    ;; The lazy-key trap this assertion used to exercise is gone, and not
    ;; because ops->delta changed: since clz#351 a relvar set cannot hold an
    ;; unrealized tuple at all. `apply-op` rebuilds the relvar through
    ;; `clojure.set/select`, whose `(set xset)` conj's each surviving tuple, so
    ;; unrealized data raises at the first conj rather than silently
    ;; mis-deduping — however the caller shapes it (set literal or vector).
    (is (thrown-with-msg? Exception #"lazy seq"
                          (ivm/ops->delta {:a [{:tags (map inc [0 1])}]}
                                          [(r/delete :a {})])))
    ;; So the delete path is asserted on realized data, which is the only kind a
    ;; relvar can now hold. `zset-core` still covers realize-on-entry, where an
    ;; unrealized tuple is legal because it never becomes a key unrealized.
    (is (= {:a {{:tags [1 2]} -1}}
           (ivm/ops->delta {:a #{{:tags [1 2]}}} [(r/delete :a {})])))))

(deftest delta-select-rule
  (let [pred (fn [t] (> (:v t) 2))]
    (is (= {{:k 1 :v 5} 1} (ivm/delta-select pred {{:k 1 :v 5} 1 {:k 2 :v 1} 1})))
    (is (= {{:k 1 :v 5} -1} (ivm/delta-select pred {{:k 1 :v 5} -1})))
    (is (= {} (ivm/delta-select pred {})))))

(deftest delta-project-rule
  ;; two same-projection inserts sum to count 2
  (is (= {{:k 1} 2} (ivm/delta-project {{:k 1 :v 1} 1 {:k 1 :v 2} 1} [:k])))
  ;; mixed insert+delete with same projection cancel
  (is (= {} (ivm/delta-project {{:k 1 :v 1} 1 {:k 1 :v 2} -1} [:k]))))

(deftest distinct-trap
  ;; view = project base [:a]; base has TWO tuples projecting to {:a 1}
  (let [base #{{:a 1 :b 1} {:a 1 :b 2}}
        z0 (ivm/delta-project (ivm/zset base) [:a])]   ; view-z0 per spec: count 2
    (is (= {{:a 1} 2} z0))
    ;; delete ONE base tuple -> count 1 -> tuple STAYS visible
    (let [d1 (ivm/ops->delta {:t base} [(r/delete :t {:b 1})])
          z1 (ivm/z+ z0 (ivm/delta-project (get d1 :t) [:a]))]
      (is (= {{:a 1} 1} z1))
      (is (= #{{:a 1}} (ivm/to-set z1)))
      ;; delete the second -> 0-crossing -> gone
      (let [base2 #{{:a 1 :b 2}}
            d2 (ivm/ops->delta {:t base2} [(r/delete :t {:b 2})])
            z2 (ivm/z+ z1 (ivm/delta-project (get d2 :t) [:a]))]
        (is (= {} z2))
        (is (= #{} (ivm/to-set z2)))))))

(deftest delta-union-rule
  (is (= {{:a 1} 2} (ivm/delta-union {{:a 1} 1} {{:a 1} 1})))
  (is (= {} (ivm/delta-union {{:a 1} 1} {{:a 1} -1}))))

(deftest union-wrong-init-regression
  ;; t lives in BOTH branches. Correct view-z0 carries count 2 (z+ of branch
  ;; zsets, per spec section 2.2); deleting t from one branch must keep it.
  (let [t {:k 1 :v 1}
        a #{t}
        c #{t}
        z0 (ivm/z+ (ivm/zset a) (ivm/zset c))
        da {t -1}                                  ; delete t from branch a only
        z1 (ivm/z+ z0 (ivm/delta-union da {}))]
    (is (= 2 (get z0 t)))
    (is (= #{t} (ivm/to-set z1)))                  ; survives — recompute agrees
    ;; the WRONG init — zset of the visible union — collapses the count to 1
    ;; and incorrectly drops t:
    (is (= #{} (ivm/to-set (ivm/z+ (ivm/zset (set/union a c))
                                   (ivm/delta-union da {})))))))

(deftest delta-join-rule
  (let [a #{{:k 1 :v 10} {:k 2 :v 20}}
        b #{{:k 1 :w 100} {:k 1 :w 101} {:k 3 :w 300}}]
    ;; insert into a joins the matching b bucket (2 tuples)
    (is (= {{:k 1 :v 11 :w 100} 1 {:k 1 :v 11 :w 101} 1}
           (ivm/delta-join a {{:k 1 :v 11} 1} b {})))
    ;; insert into b joins matching a side
    (is (= {{:k 2 :v 20 :w 200} 1}
           (ivm/delta-join a {} b {{:k 2 :w 200} 1})))
    ;; delete from a removes its join outputs
    (is (= {{:k 1 :v 10 :w 100} -1 {:k 1 :v 10 :w 101} -1}
           (ivm/delta-join a {{:k 1 :v 10} -1} b {})))
    ;; simultaneous insert into BOTH sides: the cross term counts the new-new pair
    (is (= {{:k 5 :v 1 :w 1} 1}
           (ivm/delta-join a {{:k 5 :v 1} 1} b {{:k 5 :w 1} 1})))
    ;; no matching keys -> empty
    (is (= {} (ivm/delta-join a {{:k 9 :v 9} 1} b {})))
    ;; both deltas empty -> empty (no-op circuit breaker)
    (is (= {} (ivm/delta-join a {} b {})))))

(deftest delta-join-bilinear-identity
  ;; delta result == recompute difference, including a delete and insert in one delta
  (let [a  #{{:k 1 :v 1} {:k 2 :v 2}}
        b  #{{:k 1 :w 1} {:k 2 :w 2}}
        da {{:k 1 :v 1} -1 {:k 2 :v 9} 1}
        a' #{{:k 2 :v 2} {:k 2 :v 9}}              ; a after applying da
        dz (ivm/delta-join a da b {})
        z0 (ivm/delta-join #{} (ivm/zset a) #{} (ivm/zset b))]  ; view-z0 per spec
    (is (= (set/join a' b) (ivm/to-set (ivm/z+ z0 dz))))))

(deftest delta-join-km
  (let [a #{{:ka 1 :v 1}}
        b #{{:kb 1 :w 1} {:kb 2 :w 2}}]
    ;; only the dA><B term fires (db={}): {:ka 1 :v 2} joins b's {:kb 1} bucket
    (is (= {{:ka 1 :v 2 :kb 1 :w 1} 1}
           (ivm/delta-join a {{:ka 1 :v 2} 1} b {} {:ka :kb})))))

(deftest delta-summarize-rule
  (let [xrel #{{:k 1 :v 10} {:k 1 :v 5} {:k 2 :v 3}}
        agg  {:total (fn [rows] (reduce + (map :v rows)))}]
    ;; insert into existing group: old row -1, new row +1
    (is (= {{:k 1 :total 15} -1 {:k 1 :total 16} 1}
           (ivm/delta-summarize xrel {{:k 1 :v 1} 1} [:k] agg)))
    ;; insert creating a NEW group: only +1
    (is (= {{:k 3 :total 7} 1}
           (ivm/delta-summarize xrel {{:k 3 :v 7} 1} [:k] agg)))
    ;; delete emptying a group: only -1
    (is (= {{:k 2 :total 3} -1}
           (ivm/delta-summarize xrel {{:k 2 :v 3} -1} [:k] agg)))
    ;; delta that leaves the aggregate unchanged nets to {} via z+ cancellation
    ;; delete v10, insert v4+v6: new-bucket={v5,v4,v6}, sum=5+4+6=15=old => cancel
    (is (= {}
           (ivm/delta-summarize xrel {{:k 1 :v 10} -1 {:k 1 :v 4} 1
                                      {:k 1 :v 6} 1} [:k] agg)))
    ;; empty group-ks: whole-relation aggregate
    (is (= {{:total 18} -1 {:total 19} 1}
           (ivm/delta-summarize xrel {{:k 9 :v 1} 1} [] agg)))))

(deftest calm-table
  (is (= true (ivm/monotone? :select)))
  (is (= true (ivm/monotone? :join)))
  (is (= false (ivm/monotone? :difference)))
  (is (= false (ivm/monotone? :summarize)))
  ;; conservative: unknown ops are non-monotone
  (is (= false (ivm/monotone? :frobnicate))))

(deftest materialize-eager-and-redef
  (let [s (r/create-store)]
    (r/register-derived! s :ks (fn [d] (set/project (get d :a #{}) [:k])))
    (r/transact! s (r/insert :a {:k 1 :v 1}))
    (r/materialize! s :ks)
    ;; eager fill at materialize! time (before any further transact)
    (is (= #{{:k 1}} (get (:corevector.relational/cache (deref s)) :ks)))
    (r/transact! s (r/insert :a {:k 2 :v 1}))
    ;; refilled inside the commit swap
    (is (= #{{:k 1} {:k 2}} (get (:corevector.relational/cache (deref s)) :ks)))
    (is (= #{{:k 1} {:k 2}} (r/query s :ks)))
    ;; redef of a materialized name must dissoc its entry (no stale serving)
    (r/register-derived! s :ks (fn [d] (set/project (get d :a #{}) [:v])))
    (is (= false (contains? (:corevector.relational/cache (deref s)) :ks)))
    (is (= #{{:v 1}} (r/query s :ks)))))

(deftest materialize-unknown-derived-throws
  (let [s (r/create-store)
        caught (try (r/materialize! s :nope) nil (catch Exception e e))]
    (is (= :corevector.relational/unknown-derived (:type (ex-data caught))))))

(deftest dematerialize-is-noop-safe-and-restores-recompute
  (let [s (r/create-store)]
    (r/register-derived! s :ks (fn [d] (set/project (get d :a #{}) [:k])))
    (r/dematerialize! s :unknown)            ; silent no-op
    (r/materialize! s :ks)
    (r/transact! s (r/insert :a {:k 1 :v 1}))
    (r/dematerialize! s :ks)
    (is (= false (contains? (:corevector.relational/cache (deref s)) :ks)))
    (is (= #{{:k 1}} (r/query s :ks)))))     ; recompute path still correct

(deftest observer-reads-fresh-materialized
  (let [s (r/create-store)
        seen (atom [])]
    (r/register-derived! s :ks (fn [d] (set/project (get d :a #{}) [:k])))
    (r/materialize! s :ks)
    (r/register-observer! s :w
      (fn [d] (count (get d :a #{})))
      (fn [old new diff] (swap! seen conj (r/query s :ks))))
    (r/transact! s (r/insert :a {:k 5 :v 0}))
    ;; cache committed in the same swap as :data -> observer sees the fresh view
    (is (= [#{{:k 5}}] (deref seen)))))

;; 31-bit LCG: products stay < 2^63 (64-bit multipliers integer-overflow PANIC in clz)
(defn- lcg [seed] (mod (+ (* 1103515245 seed) 12345) 2147483648))

;; Per-step computation extracted into a helper so the loop body has only 2 let
;; bindings instead of ~13, keeping per-iteration slot usage below the ~1k
;; MAX_STACK limit even at 100 iterations (clz#135 let-body-recur slot leak).
(def ^:private oracle-agg {:total (fn [rows] (reduce + (map :v rows)))})
(defn- oracle-pred [t] (> (:v t) 2))
(defn- oracle-step [st]
  (let [seed (:seed st) data (:data st)
        s1 (lcg seed) s2 (lcg s1) s3 (lcg s2) s4 (lcg s3)
        rv (get [:a :b :c] (mod s1 3))
        op (if (< (mod s2 10) 7)
             (if (= rv :b)
               (r/insert :b {:k (mod s3 3) :w (mod s4 6)})
               (r/insert rv {:k (mod s3 3) :v (mod s4 6)}))
             (r/delete rv {:k (mod s3 3)}))
        dzm (ivm/ops->delta data [op])
        da (get dzm :a {}) db (get dzm :b {}) dc (get dzm :c {})
        data' (r/apply-op data op)]
    {:seed s4 :data data'
     :z-sel  (ivm/z+ (:z-sel st)  (ivm/delta-select oracle-pred da))
     :z-proj (ivm/z+ (:z-proj st) (ivm/delta-project da [:k]))
     :z-join (ivm/z+ (:z-join st) (ivm/delta-join (get data :a #{}) da (get data :b #{}) db))
     :z-uni  (ivm/z+ (:z-uni st)  (ivm/delta-union da dc))
     :z-sum  (ivm/z+ (:z-sum st)  (ivm/delta-summarize (get data :a #{}) da [:k] oracle-agg))}))

(deftest consistency-oracle
  ;; Random op stream over 3 relvars; 5 maintained views, each checked against
  ;; recompute after EVERY op. view-z0 = {} == bootstrap from empty bases (spec 2.2).
  ;; 100 iterations via oracle-step helper (avoids clz#135 loop-body slot leak).
  (let [v-sel  (fn [d] (set/select oracle-pred (get d :a #{})))
        v-proj (fn [d] (set/project (get d :a #{}) [:k]))
        v-join (fn [d] (set/join (get d :a #{}) (get d :b #{})))
        v-uni  (fn [d] (set/union (get d :a #{}) (get d :c #{})))
        v-sum  (fn [d] (r/summarize (get d :a #{}) [:k] oracle-agg))]
    (loop [i 0 st {:seed 42 :data {:a #{} :b #{} :c #{}}
                   :z-sel {} :z-proj {} :z-join {} :z-uni {} :z-sum {}}]
      (when (< i 100)
        (let [s (oracle-step st) d (:data s)]
          (is (= (ivm/to-set (:z-sel s))  (v-sel d)))
          (is (= (ivm/to-set (:z-proj s)) (v-proj d)))
          (is (= (ivm/to-set (:z-join s)) (v-join d)))
          (is (= (ivm/to-set (:z-uni s))  (v-uni d)))
          (is (= (ivm/to-set (:z-sum s))  (v-sum d)))
          (recur (+ i 1) s))))))

(deftest removable-hints-invariant
  ;; identical op stream against a materialized and an unhinted store ->
  ;; identical query results at every step; dematerialize mid-flight -> still identical
  (let [dfn (fn [d] (set/project (get d :a #{}) [:k]))
        s1 (r/create-store)
        s2 (r/create-store)]
    (r/register-derived! s1 :ks dfn)
    (r/register-derived! s2 :ks dfn)
    (r/materialize! s1 :ks)
    (loop [i 0 seed 7]
      (when (< i 30)
        (let [a (lcg seed) b (lcg a) c (lcg b)
              op (if (< (mod a 10) 7)
                   (r/insert :a {:k (mod b 3) :v (mod c 5)})
                   (r/delete :a {:k (mod b 3)}))]
          (r/transact! s1 op)
          (r/transact! s2 op)
          (is (= (r/query s2 :ks) (r/query s1 :ks)))
          (recur (+ i 1) c))))
    (r/dematerialize! s1 :ks)
    (is (= #{} (get (:hints (deref s1)) :materialize #{})))   ; hint stripped
    (r/transact! s1 (r/insert :a {:k 9 :v 9}))
    (r/transact! s2 (r/insert :a {:k 9 :v 9}))
    (is (= (r/query s2 :ks) (r/query s1 :ks)))))
