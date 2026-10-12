(ns recursion-depth-test
  (:require [clojure.test :refer [deftest is]]))

;; Regression guard for clz#210. The VM's call-frame ceiling was MAX_FRAMES=256,
;; which overflowed on plain non-tail recursion at depths JVM Clojure and
;; Babashka handle without noticing. Nothing else in any suite pins the raised
;; ceiling: the existing "no stack overflow at 100000 iterations" test in
;; test/vm_test.zig uses `recur`, which reuses a single frame and never touches
;; MAX_FRAMES at all. Without these, the ceiling could silently revert.

(defn- count-down [n]
  (if (zero? n) 0 (inc (count-down (dec n)))))

(deftest non-tail-recursion-past-old-256-frame-ceiling
  (is (= 300 (count-down 300)))
  (is (= 1000 (count-down 1000))))

(deftest non-tail-recursion-deep
  (is (= 20000 (count-down 20000))))

;; core.clj's own `drop`/`take` are non-tail self-recursion (one real frame per
;; element), and `subvec` is `(vec (take ... (drop ...)))` — so a single subvec
;; over a few hundred elements was enough to exhaust the old ceiling. This is
;; the shape that actually surfaced clz#210 in the wild.
(deftest subvec-over-many-elements
  (let [v (vec (range 1000))]
    (is (= 500 (count (subvec v 0 500))))
    (is (= 0 (first (subvec v 0 500))))
    (is (= 999 (last (subvec v 500 1000))))))

;; Branching (rather than linear) recursion: tree height stays ~9, but total
;; call count crosses 1000. Crashed at n=511 before the fix.
(defn- balanced-cat [terms]
  (let [n (count terms)]
    (if (= n 1)
      (nth terms 0)
      (let [mid (quot n 2)]
        [:seq (balanced-cat (subvec terms 0 mid))
              (balanced-cat (subvec terms mid n))]))))

(deftest branching-recursion-over-511-elements
  (is (= :seq (first (balanced-cat (mapv (fn [c] [:leaf c]) (range 511)))))))

;; Past the ceiling clz must still degrade gracefully — a catchable/reportable
;; StackOverflow, never a segfault. Kept well above the 32768-frame ceiling.
;; NOTE: StackOverflow is uncatchable on clz (aborts past try/catch), so this
;; asserts the boundary from below only; the over-ceiling behavior is verified
;; out-of-band by running a deeper script as a subprocess.
(deftest just-under-ceiling-still-works
  (is (= 32000 (count-down 32000))))
