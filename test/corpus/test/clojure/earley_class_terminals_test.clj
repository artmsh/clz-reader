(ns clojure.test.earley-class-terminals-test
  "Class terminals [:range lo hi] / [:in s] / [:not-in s] in clz/earley-compile specs (clz#456)."
  (:require [clojure.test :refer [deftest is]]))

(deftest class-terminals-parse
  (let [g (clz/earley-compile {:start :S
                               :rules {:S [[:D :S] [:D]]
                                       :D [[[:range \0 \9]] [[:in "_"]]]}})]
    (is (map? (clz/earley-parse g "12_3")))
    (is (nil? (clz/earley-parse g "12a")))
    (clz/earley-release g)))

(deftest not-in-accepts-non-ascii
  (let [g (clz/earley-compile {:start :S :rules {:S [[[:not-in "\n"]]]}})]
    (is (map? (clz/earley-parse g "é")))
    (is (nil? (clz/earley-parse g "\n")))
    (clz/earley-release g)))

(deftest malformed-class-is-invalid-symbol
  (is (thrown? Exception (clz/earley-compile {:start :S :rules {:S [[[:range \9 \0]]]}}))))
