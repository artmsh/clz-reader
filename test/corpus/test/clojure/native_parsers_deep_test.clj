(ns clojure.test.native-parsers-deep-test
  "Deep parse trees through the native CYK/Earley builtins — the fast path
   tools.parsers (art/clj-tools-parsers) dispatches to on clz. Tree depth is
   linear in input length for these grammars; reconstruct used to recurse and
   segfaulted near depth 4000 (clz#456)."
  (:require [clojure.test :refer [deftest is]]))

(defn- depth
  "Nesting depth of the leftmost-deepest :children chain, without recursion."
  [tree]
  (loop [node tree d 0]
    (let [kids (:children node)
          next (some #(when (seq (:children %)) %) kids)]
      (if next (recur next (inc d)) d))))

(deftest earley-deep-nesting-does-not-overflow
  (let [n 8000
        g (clz/earley-compile {:start :S :rules {:S [[] ["(" :S ")"]]}})
        input (str (apply str (repeat n "(")) (apply str (repeat n ")")))
        tree (clz/earley-parse g input)]
    (is (map? tree))
    (is (= (dec n) (depth tree)))    ; innermost ε node has no children
    (clz/earley-release g)))

(deftest cyk-right-leaning-tree-matches-shape
  ;; S -> A S | a ; A -> a  — right spine as deep as the input is long.
  (let [n 300
        g (clz/cyk-compile {:start :S
                            :rules [[:S :A :S] [:S \a] [:A \a]]})
        tree (clz/cyk-parse g (apply str (repeat n "a")))]
    (is (= (dec n) (loop [node tree d 0]
                     (if-let [r (second (:children node))] (recur r (inc d)) d))))
    (is (= {:nt :S :leaf \a}
           (loop [node tree]
             (if-let [r (second (:children node))] (recur r) node))))
    (clz/cyk-release g)))
