(ns relational-test
  (:require [clojure.test :refer [deftest is]]
            [clojure.set :as set]
            [corevector.relational :as r]
            [corevector.relational.durability :as d]))

(deftest store-skeleton
  (let [s (r/create-store)]
    (is (= {} (r/snapshot s)))
    (is (= #{} (r/relation s :offer)))
    (is (= {} (:hints (deref s))))))

(deftest store-has-internal-keys
  (let [s (r/create-store)]
    (is (= nil (r/get-index s :any)))
    (is (= false (:_firing (deref s))))))

(deftest realize-deep
  ;; lazy/seq nested values become vectors so set/= compares structurally
  (is (= {:id 1 :tags [2 3]} (r/realize {:id 1 :tags (map inc [1 2])})))
  (is (= {:a [[1] [2]]} (r/realize {:a (map (fn [x] (list x)) [1 2])}))))

(deftest realize-map-keys
  ;; clz#351 changed the ground rules under this test. A map whose KEY is (or
  ;; contains) a lazy seq can no longer be built at all: the literal raises,
  ;; instead of quietly producing a key that `=` finds and `get` does not. So
  ;; `r/realize`'s realize-the-keys branch is unreachable from clz — you realize
  ;; before you construct, not after — and what is worth asserting here is that
  ;; the trap is now loud rather than that the library digs you out of it.
  (is (thrown-with-msg? Exception #"lazy seq" {(range 2) :v}))
  (is (thrown-with-msg? Exception #"lazy seq"
                        (r/insert :cfg {:id 1 :config {(range 2) "dark"}})))
  ;; Realized up front, the dedup this test has always been about still holds:
  ;; two inserts differing only in how the nested key was built are one tuple.
  (let [s (r/create-store)]
    (r/transact! s (r/insert :cfg {:id 1 :config {(vec (range 2)) "dark"}}))
    (r/transact! s (r/insert :cfg {:id 1 :config {[0 1] "dark"}}))
    (is (= 1 (count (r/relation s :cfg))))))

(deftest op-constructors
  (is (= {:op :insert :relvar :offer :tuple {:id 1 :tags [2 3]}}
         (r/insert :offer {:id 1 :tags (map inc [1 2])})))
  (is (= {:op :delete :relvar :offer :match {:id 3}}
         (r/delete :offer {:id 3}))))

(deftest apply-ops
  (let [d0 {}
        d1 (r/apply-op d0 (r/insert :offer {:id 1 :x 9}))
        d2 (r/apply-op d1 (r/insert :offer {:id 2 :x 8}))
        d3 (r/apply-op d2 (r/delete :offer {:id 1}))]
    (is (= #{{:id 1 :x 9}} (:offer d1)))
    (is (= #{{:id 1 :x 9} {:id 2 :x 8}} (:offer d2)))
    (is (= #{{:id 2 :x 8}} (:offer d3)))))

(deftest delete-empty-match-removes-all
  (let [s (r/create-store)]
    (r/transact! s (r/insert :rv {:id 1}) (r/insert :rv {:id 2}))
    (is (= 2 (count (r/relation s :rv))))
    (r/transact! s (r/delete :rv {}))                ; empty match is submap of every tuple
    (is (= #{} (r/relation s :rv)))))

(deftest delete-match-distinguishes-missing-from-nil
  (let [s (r/create-store)]
    (r/transact! s (r/insert :rv {:id 1})
                   (r/insert :rv {:id 2 :flag nil}))
    (r/transact! s (r/delete :rv {:flag nil}))
    (is (= #{{:id 1}} (r/relation s :rv)))))

(deftest delete-partial-match-removes-all-agreeing
  (let [s (r/create-store)]
    (r/transact! s (r/insert :rv {:id 1 :grp "x"})
                   (r/insert :rv {:id 2 :grp "x"})
                   (r/insert :rv {:id 3 :grp "y"}))
    (r/transact! s (r/delete :rv {:grp "x"}))         ; drops every row that agrees on :grp
    (is (= #{{:id 3 :grp "y"}} (r/relation s :rv)))))

(deftest transact-insert-and-read
  (let [s (r/create-store)]
    (r/transact! s (r/insert :agent {:id 1 :name "a"})
                   (r/insert :agent {:id 2 :name "b"}))
    (is (= #{{:id 1 :name "a"} {:id 2 :name "b"}} (r/relation s :agent)))))

(deftest transact-constraint-blocks
  (let [s (r/create-store)]
    (r/register-constraint! s :no-dupe-id
      (fn [d] (= (count (:agent d)) (count (set/project (:agent d) [:id])))))
    (r/transact! s (r/insert :agent {:id 1 :name "a"}))
    (is (= 1 (count (r/relation s :agent))))
    ;; inserting a second tuple with the same :id but different name keeps 2 rows
    ;; and distinct :id projection count 2 -> ok; now violate by duplicate full id collapse:
    (let [threw (try (r/transact! s (r/insert :agent {:id 1 :name "c"}))
                     false
                     (catch Exception e true))]
      (is (= true threw)))
    (is (= 1 (count (r/relation s :agent))))))

(deftest observer-fires-on-change
  (let [s (r/create-store)
        seen (atom [])]
    (r/register-observer! s :count-watch
      (fn [d] (count (:agent d)))
      (fn [old new diff] (swap! seen conj [old new])))
    (r/transact! s (r/insert :agent {:id 1}))
    (r/transact! s (r/insert :agent {:id 1}))   ; no change (dup) -> no fire
    (is (= [[0 1]] (deref seen)))))

(deftest golden-real-estate
  (let [s (r/create-store)
        alerts (atom [])]
    (r/defrelvar s property {:key [:id]})
    (r/defrelvar s offer {:key [:id]})
    ;; constraint: an offer's bidder may not be the property's owner (no self-bid)
    (r/defconstraint s no-self-bid
      (fn [d] (empty? (set/join (:offer d)
                                (set/project (set/select (fn [_] true) (:property d)) [:owner])
                                {:bidder :owner}))))
    ;; derived: offers above asking; rename property :id -> :pid to avoid collision with offer :id
    (r/defderived s over-asking [d]
      (set/select (fn [o] (> (:amount o) (:asking o)))
                  (set/join (:offer d) (set/rename (:property d) {:id :pid}))))
    ;; observer: alert when the over-asking set changes
    (r/observe s asking-watch
      (fn [d] ((get (:derived (deref s)) :over-asking) d))
      (fn [old new diff] (swap! alerts conj (count new))))
    ;; feeder = plain fn that validates+transacts external input
    (let [feed-property (fn [raw] (r/transact! s (r/insert :property raw)))
          feed-offer    (fn [raw] (r/transact! s (r/insert :offer raw)))]
      (feed-property {:id 1 :owner "alice" :asking 100})
      (feed-offer {:id 10 :pid 1 :bidder "bob" :amount 150})
      (is (= #{{:id 10 :pid 1 :bidder "bob" :amount 150 :owner "alice" :asking 100}}
             (r/query s :over-asking)))
      (is (= [1] (deref alerts)))
      ;; self-bid is rejected (alice bids on her own property)
      (let [threw (try (feed-offer {:id 11 :pid 1 :bidder "alice" :amount 200})
                       false (catch Exception e true))]
        (is (= true threw)))
      (is (= 1 (count (r/relation s :offer)))))))

(deftest lazy-seq-realization
  (let [s (r/create-store)]
    ;; insert the "same" tuple twice, one built from a lazy seq, one from a vector
    (r/transact! s (r/insert :t {:id 1 :tags (map inc [0 1 2])}))
    (r/transact! s (r/insert :t {:id 1 :tags [1 2 3]}))
    (is (= 1 (count (r/relation s :t))))                  ; deduped despite lazy origin
    (is (= #{{:id 1 :tags [1 2 3]}} (r/relation s :t)))
    ;; join across a lazy-valued key works
    (r/transact! s (r/insert :u {:tags [1 2 3] :ok true}))
    (is (= #{{:id 1 :tags [1 2 3] :ok true}}
           (set/join (r/relation s :t) (r/relation s :u))))))

(deftest empty-hints-invariant
  (let [s (r/create-store)]
    (r/transact! s (r/insert :agent {:id 1 :rid 7})
                   (r/insert :listing {:rid 7 :addr "x"}))
    (r/defderived s awl [d] (set/join (:agent d) (:listing d)))
    (is (= {} (:hints (deref s))))                         ; accidental layer empty
    (is (= #{{:id 1 :rid 7 :addr "x"}} (r/query s :awl))))) ; derived correct anyway

(deftest rollback-is-identical
  (let [s (r/create-store)]
    (r/transact! s (r/insert :offer {:id 1 :bidder "a" :owner "b"}))
    (r/register-constraint! s :no-self-bid
      (fn [d] (empty? (set/select (fn [o] (= (:bidder o) (:owner o))) (:offer d)))))
    (let [before (deref s)
          threw (try (r/transact! s (r/insert :offer {:id 2 :bidder "x" :owner "x"}))
                     false (catch Exception e true))
          after (deref s)]
      (is (= true threw))
      (is (identical? before after))                 ; atom value object unchanged
      (is (= 1 (count (r/relation s :offer)))))))

(deftest extend-op
  (is (= #{{:a 2 :double 4} {:a 3 :double 6}}
         (r/extend #{{:a 2} {:a 3}} :double (fn [t] (* 2 (:a t))))))
  ;; computed seq value is realized so results dedup
  (is (= #{{:a 1 :pair [1 1]}}
         (r/extend #{{:a 1}} :pair (fn [t] (list (:a t) (:a t)))))))

(deftest summarize-op
  (let [offers #{{:item "a" :amt 10} {:item "a" :amt 5} {:item "b" :amt 3}}]
    (is (= #{{:item "a" :total 15} {:item "b" :total 3}}
           (r/summarize offers [:item]
                        {:total (fn [rows] (reduce + (map :amt rows)))}))))
  ;; empty group-ks aggregates the whole relation -> one {} group
  (is (= #{{:total 3}}
         (r/summarize #{{:amt 1} {:amt 2}} []
                      {:total (fn [rows] (reduce + (map :amt rows)))}))))

(deftest summarize-realizes-rows
  ;; a collection-valued aggregate must be deep-realized so set =/contains? work
  (let [agg (fn [rows] (map :x rows))   ; raw LAZY seq — the value that must be realized
        a   (r/summarize #{{:x 1} {:x 2}} [] {:lst agg})
        b   (r/summarize #{{:x 1} {:x 2}} [] {:lst agg})]
    (is (= a b))                        ; lazy seqs compare by identity -> false without fix
    (is (vector? (:lst (first a))))))   ; order-agnostic: the value is a realized vector

(deftest divide-op
  ;; classic: enrollments ÷ required-courses = students taking ALL required
  (let [r1 #{{:s "ann" :c "m"} {:s "ann" :c "p"} {:s "bob" :c "m"}}
        r2 #{{:c "m"} {:c "p"}}]
    (is (= #{{:s "ann"}} (r/divide r1 r2))))
  (is (= #{} (r/divide #{} #{{:c "m"}})))
  ;; empty divisor is underivable without a schema -> throws
  (is (= true (try (r/divide #{{:s "x" :c "m"}} #{}) false (catch Exception e true)))))

(deftest product-op
  (is (= #{{:a 1 :b 3} {:a 1 :b 4} {:a 2 :b 3} {:a 2 :b 4}}
         (r/product #{{:a 1} {:a 2}} #{{:b 3} {:b 4}})))
  (is (= #{} (r/product #{} #{{:b 3}}))))

(deftest def-forms
  (let [s (r/create-store)]
    (r/defrelvar s property {:key [:id]})
    (is (= {:key [:id]} (get (:schema (deref s)) :property)))
    (is (= #{} (r/relation s :property)))
    (r/transact! s (r/insert :agent {:id 1 :rid 7})
                   (r/insert :listing {:rid 7 :addr "x"}))
    (r/defderived s agents-with-listings [d] (set/join (:agent d) (:listing d)))
    (is (= #{{:id 1 :rid 7 :addr "x"}} (r/query s :agents-with-listings)))
    (is (= #{{:id 1 :rid 7 :addr "x"}} (agents-with-listings (r/snapshot s))))
    (r/defconstraint s nonempty-agent (fn [d] (seq (:agent d))))
    (is (fn? (get (:constraints (deref s)) :nonempty-agent)))
    (r/observe s agent-count (fn [d] (count (:agent d))) (fn [o n diff] n))
    (is (= :agent-count (first (keys (:observers (deref s))))))))

(deftest key-violation-blocks-insert
  (let [s (r/create-store)]
    (r/defrelvar s users {:key [:id]})
    (r/transact! s (r/insert :users {:id 1 :name "alice"}))
    (let [threw (try (r/transact! s (r/insert :users {:id 1 :name "bob"}))
                     false (catch Exception e true))]
      (is (= true threw)))
    (is (= #{{:id 1 :name "alice"}} (r/relation s :users)))))

(deftest key-index-maintained
  (let [s (r/create-store)]
    (r/defrelvar s users {:key [:id]})
    (r/transact! s (r/insert :users {:id 1 :name "alice"})
                   (r/insert :users {:id 2 :name "bob"}))
    (let [idx (r/get-index s :users)]
      (is (= #{{:id 1 :name "alice"}} (get idx {:id 1})))
      (is (= #{{:id 2 :name "bob"}} (get idx {:id 2}))))))

(deftest fk-insert-violation
  (let [s (r/create-store)]
    (r/defrelvar s users {:key [:id]})
    (r/defrelvar s posts {:key [:id] :fk [[:author-id :users :id]]})
    (r/transact! s (r/insert :users {:id 1 :name "alice"}))
    (r/transact! s (r/insert :posts {:id 10 :author-id 1 :title "hi"}))
    (is (= 1 (count (r/relation s :posts))))
    (let [threw (try (r/transact! s (r/insert :posts {:id 11 :author-id 99 :title "x"}))
                     false (catch Exception e true))]
      (is (= true threw)))
    (is (= 1 (count (r/relation s :posts))))))

(deftest false-foreign-key-still-requires-parent
  (let [s (r/create-store)]
    (r/defrelvar s users {:key [:id]})
    (r/defrelvar s posts {:key [:id] :fk [[:author-id :users :id]]})
    (is (thrown? Exception
          (r/transact! s (r/insert :posts {:id 1 :author-id false}))))
    (r/transact! s (r/insert :users {:id false}))
    (r/transact! s (r/insert :posts {:id 1 :author-id false}))
    (is (= #{{:id 1 :author-id false}} (r/relation s :posts)))))

(deftest fk-delete-parent-violation
  (let [s (r/create-store)]
    (r/defrelvar s users {:key [:id]})
    (r/defrelvar s posts {:key [:id] :fk [[:author-id :users :id]]})
    (r/transact! s (r/insert :users {:id 1 :name "alice"}))
    (r/transact! s (r/insert :posts {:id 10 :author-id 1 :title "hi"}))
    (let [threw (try (r/transact! s (r/delete :users {:id 1}))
                     false (catch Exception e true))]
      (is (= true threw)))
    (is (= #{{:id 1 :name "alice"}} (r/relation s :users)))))

(deftest observer-3arity-diff
  (let [s (r/create-store)
        diffs (atom [])]
    (r/register-observer! s :count-watch
      (fn [d] (count (:agent d)))
      (fn [old new diff]
        (swap! diffs conj diff)))
    (r/transact! s (r/insert :agent {:id 1}))
    (is (= [{:old 0 :new 1 :changed? true}] (deref diffs)))))

(deftest observer-feedback-loop
  (let [s (r/create-store)
        threw (atom false)]
    (r/register-observer! s :loop-watch
      (fn [d] (count (:x d)))
      (fn [old new diff]
        (try
          (r/transact! s (r/insert :x {:id new}))
          (catch Exception e (reset! threw true)))))
    (r/transact! s (r/insert :x {:id 1}))
    (is (= true (deref threw)))))

(deftest constraint-redef-violation
  (let [s (r/create-store)]
    (r/transact! s (r/insert :agent {:id 1 :active false}))
    (r/register-constraint! s :must-be-active
      (fn [d] (every? :active (:agent d))))
    (let [threw (try
                  (r/register-constraint! s :must-be-active
                    (fn [d] (every? #(= (:active %) true) (:agent d))))
                  false (catch Exception e true))]
      (is (= true threw)))
    (is (fn? (get (:constraints (deref s)) :must-be-active)))))

(deftest derived-redef-reruns-constraints
  (let [s (r/create-store)]
    (r/transact! s (r/insert :x {:v 1}))
    (r/register-constraint! s :x-nonempty (fn [d] (seq (:x d))))
    (r/register-derived! s :derived-x (fn [d] (:x d)))
    (is (fn? (get (:derived (deref s)) :derived-x)))))

(deftest derived-redef-constraint-fail-leaves-old-fn
  ; Verifies atomicity: if register-derived! throws on constraint check,
  ; the old fn must still be in the store (swap! did not commit).
  (let [s (r/create-store)
        old-fn (fn [d] (:x d))
        should-pass (atom true)]
    (r/transact! s (r/insert :x {:v 1}))
    (r/register-derived! s :dx old-fn)
    ; Constraint closes over should-pass atom — passes on first registration,
    ; then we flip it to false before the redef check.
    (r/register-constraint! s :controlled (fn [d] (deref should-pass)))
    (reset! should-pass false)
    (let [threw (try
                  (r/register-derived! s :dx (fn [d] nil))
                  false (catch Exception _ true))]
      (is (= true threw))
      ; Store must still have old-fn — swap! did not commit
      (is (identical? old-fn (get (:derived (deref s)) :dx))))))

(deftest hints-cache-hit
  (let [s (r/create-store)
        call-count (atom 0)]
    (r/transact! s (r/insert :x {:v 1}))
    (r/register-derived! s :dx (fn [d] (swap! call-count inc) (:x d)))
    (swap! s assoc :hints {:cache #{:dx}})
    (r/query s :dx)
    (is (= 1 (deref call-count)))
    (r/query s :dx)
    (is (= 1 (deref call-count)))))

(deftest hints-cache-invalidation
  (let [s (r/create-store)
        call-count (atom 0)]
    (r/transact! s (r/insert :x {:v 1}))
    (r/register-derived! s :dx (fn [d] (swap! call-count inc) (:x d)))
    (swap! s assoc :hints {:cache #{:dx}})
    (r/query s :dx)
    (r/transact! s (r/insert :x {:v 2}))
    (r/query s :dx)
    (is (= 2 (deref call-count)))))

(deftest hints-cache-does-not-publish-across-a-transaction
  (let [s (r/create-store)
        transact-once? (atom true)]
    (r/transact! s (r/insert :x {:v 1}))
    (r/register-derived!
      s :dx
      (fn [data]
        (let [result (:x data)]
          (when (deref transact-once?)
            (reset! transact-once? false)
            (r/transact! s (r/insert :x {:v 2})))
          result)))
    (swap! s assoc :hints {:cache #{:dx}})
    (is (= #{{:v 1}} (r/query s :dx)))
    (is (not (contains? (:corevector.relational/cache (deref s)) :dx)))
    (is (= #{{:v 1} {:v 2}} (r/query s :dx)))))

(deftest empty-hints-invariant-with-cache
  (let [s (r/create-store)]
    (r/transact! s (r/insert :agent {:id 1 :rid 7})
                   (r/insert :listing {:rid 7 :addr "x"}))
    (r/defderived s awl2 [d] (set/join (:agent d) (:listing d)))
    (swap! s assoc :hints {:cache #{:awl2}})
    (let [with-cache (r/query s :awl2)]
      (swap! s assoc :hints {})
      (let [without-cache (r/query s :awl2)]
        (is (= with-cache without-cache))
        (is (= #{{:id 1 :rid 7 :addr "x"}} without-cache))))))

;; --- Durability (issue #73) --------------------------------------------------

(defn- tmpdir [] (str "/tmp/clz-rel-dur-" (gensym)))

(deftest durable-save-load-identity
  (let [dir (tmpdir)
        ds  (d/open-store dir)]
    (d/durable-transact! ds (r/insert :users {:id 1 :name "alice"}))
    (d/durable-transact! ds (r/insert :users {:id 2 :name "bob"})
                            (r/insert :posts {:id 9 :user 1}))
    (let [before (r/snapshot (:store ds))]
      (d/close-store ds)
      (let [ds2 (d/load-store dir)]
        (is (= before (r/snapshot (:store ds2))))
        (is (= #{{:id 1 :name "alice"} {:id 2 :name "bob"}}
               (r/relation (:store ds2) :users)))
        (d/close-store ds2)))
    (fs/rm-tree dir)))

(deftest durable-survives-without-checkpoint
  ;; Simulate process kill: write, drop the handle (no checkpoint), reload from WAL.
  (let [dir (tmpdir)
        ds  (d/open-store dir)]
    (d/durable-transact! ds (r/insert :k {:id 1 :v "x"}))
    (d/close-store ds)                               ;; handle gone; only WAL on disk
    (let [ds2 (d/load-store dir)]
      (is (= #{{:id 1 :v "x"}} (r/relation (:store ds2) :k)))
      (d/close-store ds2))
    (fs/rm-tree dir)))

(deftest durable-rollback-no-trace
  (let [dir (tmpdir)
        ds  (d/open-store dir)]
    (r/register-relvar! (:store ds) :acct {:key [:id]})
    (r/register-constraint! (:store ds) :nonneg
                            (fn [data] (every? (fn [t] (>= (:bal t) 0)) (get data :acct #{}))))
    (d/durable-transact! ds (r/insert :acct {:id 1 :bal 5}))
    (is (thrown? Exception
          (d/durable-transact! ds (r/insert :acct {:id 2 :bal -1}))))  ;; constraint throws
    (d/close-store ds)
    (let [ds2 (d/load-store dir)]
      ;; constraints are closures — re-register before relying on them, but the
      ;; rejected batch must be absent from replayed :data regardless.
      (is (= #{{:id 1 :bal 5}} (r/relation (:store ds2) :acct)))
      (d/close-store ds2))
    (fs/rm-tree dir)))

(deftest durable-observer-reentry-throws-before-locking
  (let [dir (tmpdir)
        ds (d/open-store dir {:fsync :none})
        caught-type (atom nil)]
    (r/register-observer!
      (:store ds) :reenter
      (fn [data] (count (get data :k #{})))
      (fn [_ _ _]
        (try
          (d/durable-transact! ds (r/insert :k {:id 2}))
          (catch Exception e
            (reset! caught-type (:type (ex-data e)))))))
    (d/durable-transact! ds (r/insert :k {:id 1}))
    (is (= :corevector.relational/observer-feedback-loop (deref caught-type)))
    (d/close-store ds)
    (fs/rm-tree dir)))

(deftest durable-torn-tail-truncated
  (let [dir (tmpdir)
        ds  (d/open-store dir)]
    (d/durable-transact! ds (r/insert :k {:id 1 :v "a"}))
    (d/durable-transact! ds (r/insert :k {:id 2 :v "b"}))
    (d/close-store ds)
    ;; truncate the last few bytes (mid-record): chop the file's tail.
    (let [w  (str dir "/wal.log")
          tx (slurp w)]
      (spit w (subs tx 0 (- (count tx) 5))))
    (let [ds2 (d/load-store dir)]
      (is (= #{{:id 1 :v "a"}} (r/relation (:store ds2) :k)))   ;; 2nd record dropped
      ;; WAL rewritten to valid prefix → a fresh append+reload still works
      (d/durable-transact! ds2 (r/insert :k {:id 3 :v "c"}))
      (d/close-store ds2)
      (let [ds3 (d/load-store dir)]
        (is (= #{{:id 1 :v "a"} {:id 3 :v "c"}} (r/relation (:store ds3) :k)))
        (d/close-store ds3)))
    (fs/rm-tree dir)))

(deftest durable-torn-tail-corrupt
  (let [dir (tmpdir)
        ds  (d/open-store dir)]
    (d/durable-transact! ds (r/insert :k {:id 1 :v "a"}))
    (d/durable-transact! ds (r/insert :k {:id 2 :v "b"}))
    (d/close-store ds)
    ;; corrupt the 2nd record's payload into non-EDN by appending garbage that
    ;; breaks the framing of the final record: append a bad record.
    (let [w (str dir "/wal.log")]
      (spit w (str (slurp w) "7\n@@@@bad" "\n")))   ;; len=7 but payload not a vector
    (let [ds2 (d/load-store dir)]
      (is (= #{{:id 1 :v "a"} {:id 2 :v "b"}} (r/relation (:store ds2) :k))) ;; good records kept
      (d/close-store ds2))
    (fs/rm-tree dir)))

(deftest durable-checkpoint-truncates-wal
  (let [dir (tmpdir)
        ds  (d/open-store dir)]
    (d/durable-transact! ds (r/insert :k {:id 1}))
    (d/durable-transact! ds (r/insert :k {:id 2}))
    (let [wal-before (count (slurp (str dir "/wal.log")))]
      (d/checkpoint! ds)
      (is (< (count (slurp (str dir "/wal.log"))) wal-before))   ;; WAL shrank
      (is (fs/exists? (str dir "/snapshot.edn"))))
    (d/durable-transact! ds (r/insert :k {:id 3}))
    (d/close-store ds)
    (let [ds2 (d/load-store dir)]                                  ;; snapshot + WAL tail
      (is (= #{{:id 1} {:id 2} {:id 3}} (r/relation (:store ds2) :k)))
      (d/close-store ds2))
    (fs/rm-tree dir)))

(deftest durable-fsync-policies-roundtrip
  ;; fsync is durability, not correctness — all policies yield identical loaded data.
  (doseq [pol [:none :sync 2]]
    (let [dir (tmpdir)
          ds  (d/open-store dir {:fsync pol})]
      (d/durable-transact! ds (r/insert :k {:id 1}))
      (d/durable-transact! ds (r/insert :k {:id 2}))
      (d/durable-transact! ds (r/insert :k {:id 3}))
      (d/close-store ds)
      (let [ds2 (d/load-store dir)]
        (is (= #{{:id 1} {:id 2} {:id 3}} (r/relation (:store ds2) :k)))
        (d/close-store ds2))
      (fs/rm-tree dir))))

(deftest set-readable-roundtrip-157
  (is (= #{"a" "b"} (read-string (pr-str #{"a" "b"}))))
  (is (= #{{:id 1 :name "x"}} (read-string (pr-str #{{:id 1 :name "x"}}))))
  (is (= #{#{1} #{2}} (read-string (pr-str #{#{1} #{2}})))))

(deftest set-print-length-level
  ;; pr-str on a set honors *print-length* / *print-level* like vectors/maps do.
  (is (= "#{...}" (binding [*print-length* 0] (pr-str #{1 2 3}))))  ;; length 0 → all elided
  (is (= "#{1}"   (binding [*print-length* 5] (pr-str #{1}))))       ;; under limit → no ...
  (is (= "#{#}"   (binding [*print-level* 1] (pr-str #{#{:a}})))))   ;; nested set bounded to #
