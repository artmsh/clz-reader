;; Regression tests for the clz regex engine (src/zig/data/regex.zig +
;; src/zig/stdlib/regex_builtins.zig) and its wiring into re-* and clojure.string. The vendor
;; regex tests are mostly Java-error-message-bound, so this file is the real
;; coverage for the engine.
(ns regex-test
  (:require [clojure.test :refer [deftest is testing]]
            [clojure.string :as s]))

(deftest re-find-basic
  (is (= "123" (re-find #"\d+" "abc123def")))
  (is (nil? (re-find #"\d+" "abcdef")))
  (is (= "ab" (re-find #"[a-z]+" "AB12ab34")))
  (is (= "fooo" (re-find #"fo+" "x fooo y"))))

(deftest re-find-groups
  (is (= ["a5" "a" "5"] (re-find #"([a-z])(\d)" "x a5 b")))
  (is (= ["12-34" "12" "34"] (re-find #"(\d+)-(\d+)" "n=12-34")))
  (testing "unmatched optional group is nil"
    (is (= ["b" nil] (re-find #"(a)?b" "b")))))

(deftest re-matches-anchored
  (is (= "abc" (re-matches #"a.c" "abc")))
  (is (nil? (re-matches #"a.c" "abcd")))
  (is (nil? (re-matches #"a.c" "xabc")))
  (is (= ["12-34" "12" "34"] (re-matches #"(\d+)-(\d+)" "12-34"))))

(deftest re-seq-all
  (is (= ["1" "22" "333"] (re-seq #"\d+" "a1b22c333")))
  (is (nil? (re-seq #"\d+" "abc")))
  (is (= ["ab" "cd"] (re-seq #"[a-z]{2}" "ab12cd"))))

;; clz#547: re-seq is a lazy seq as on the JVM, not an eager vector. Expected
;; values checked against JVM Clojure 1.12.6.
(deftest re-seq-is-a-lazy-seq
  (is (seq? (re-seq #"a" "aa")))
  (is (= '(:x "a") (conj (re-seq #"a" "ab") :x)) "conj prepends, as on a seq")
  (testing "the tail is realized on demand"
    (let [s (re-seq #"a" "aaa")]
      (is (false? (realized? (rest s))))
      (is (= ["a" "a" "a"] (vec s)))
      (is (true? (realized? (rest s))))))
  (testing "a lone match has an empty rest"
    (is (= () (rest (re-seq #"a" "a"))))
    (is (nil? (next (re-seq #"a" "a"))))
    (is (= () (rest (re-seq #"x*" ""))) "a trailing empty match ends the seq")
    (is (seq? (re-seq #"x*" "")))
    (is (not (list? (re-seq #"x*" ""))) "same cons shape as any other result"))
  (testing "groups and empty matches"
    (is (= '(["a1" "a" "1"] ["b2" "b" "2"]) (re-seq #"(\w)(\d)" "a1 b2")))
    (is (= '(["a" "a"] ["b" nil]) (re-seq #"(a)|b" "ab")))
    (is (= '("" "" "") (re-seq #"x*" "ab")))
    (is (= '("" "" "") (re-seq #"" "a€")) "empty matches step by codepoint"))
  (is (= 200000 (count (re-seq #"a" (apply str (repeat 200000 "a")))))
      "a long match stream realizes without deep recursion")
  (is (= '("a" "a") (re-seq "a" "aa")) "clz still accepts a string pattern"))

(deftest re-pattern-and-quantifiers
  (is (= "aaa" (re-find (re-pattern "a{2,3}") "aaaa")))
  (is (= "aa" (re-find #"a{2}" "aaaa")))
  (testing "lazy quantifier"
    (is (= "<a>" (re-find #"<.*?>" "<a><b>"))))
  (testing "alternation (first match left-to-right)"
    (is (= "dog" (re-find #"cat|dog" "a dog? no, cat")))
    (is (= "cat" (re-find #"cat|dog" "the cat")))))

(deftest re-classes-and-anchors
  (is (= "xy" (re-find #"[^0-9]+" "12xy34")))
  (is (= "abc" (re-matches #"^abc$" "abc")))
  (is (= "a.b" (re-find #"a\.b" "xa.b ya-b")))
  (testing "word boundary"
    (is (= "cat" (re-find #"\bcat\b" "a cat here")))
    (is (nil? (re-find #"\bcat\b" "category")))))

(deftest string-replace-regex
  (is (= "aXbXcX" (s/replace "a1b2c3" #"\d" "X")))
  (is (= "29/05/2026" (s/replace "2026-05-29" #"(\d+)-(\d+)-(\d+)" "$3/$2/$1")))
  (is (= "aXb2" (s/replace-first "a1b2" #"\d" "X")))
  (testing "escaped $ in replacement is literal"
    (is (= "a$b" (s/replace "a1b" #"\d" "\\$")))))

(deftest string-split-regex
  (is (= ["a" "b" "c"] (s/split "a1b2c3" #"\d")))
  (is (= ["a" "b" "c"] (s/split "a, b, c" #",\s*")))
  (is (= ["a" "b" "c,d"] (s/split "a,b,c,d" #"," 3)))
  (testing "trailing empties dropped at limit 0"
    (is (= ["a" "b"] (s/split "a,b,," #",")))))

(deftest re-star-argument-check-order
  ;; The pattern is the FIRST argument, so a call that is wrong in both must
  ;; blame the first. clz#260 briefly inverted this by resolving the input
  ;; before the pattern, which made a bad pattern report a string error.
  (testing "both arguments wrong reports the pattern, not the input"
    (doseq [f [re-find re-matches re-seq]]
      (is (= "re-*: first argument must be a regex pattern"
             (try (f 42 42) (catch Exception e e))))))
  (testing "each argument still reports its own error alone"
    (is (= "re-*: first argument must be a regex pattern"
           (try (re-find 42 "x") (catch Exception e e))))
    (is (= "re-*: second argument must be a string"
           (try (re-find #"a" 42) (catch Exception e e))))))

;; clz#531: anchors, line terminators and inline flags follow java.util.regex.
;; Every expectation below was checked against JVM Clojure 1.12.6. Line breaks
;; are built with `char` so no reader escape is involved.
(def ^:private nl (str (char 10)))
(def ^:private cr (str (char 13)))
(defn- rejected? [pat]
  (= (str "Invalid regex pattern: " pat)
     (try (re-pattern pat) (re-find (re-pattern pat) "x") :accepted
          (catch Exception e e))))

(deftest anchors-default-to-input-bounds
  (testing "^ and \\A match only at input start"
    (is (nil? (re-find #"^b" (str "a" nl "b"))))
    (is (nil? (re-find (re-pattern "\\Ab") (str "a" nl "b"))))
    (is (= ["a"] (vec (re-seq #"^a" "aaa"))))
    (is (= "baa" (s/replace "aaa" #"^a" "b")))
    (is (= "" (re-find #"^" ""))))
  (testing "$ and \\Z match at input end or before one final terminator"
    (is (= "a" (re-find #"a$" (str "a" nl))))
    (is (= "a" (re-find #"a$" (str "a" cr nl))))
    (is (= "a" (re-find #"a$" (str "a" cr))))
    (is (= "a" (re-find #"a$" (str "a" (char 0x2028)))))
    (is (nil? (re-find #"a$" (str "a" nl "b"))))
    (is (nil? (re-find (re-pattern "a\\Z") (str "a" nl "b"))))
    (is (= 2 (count (re-seq #"$" (str "a" nl))))))
  (testing "\\z matches only at input end"
    (is (nil? (re-find (re-pattern "a\\z") (str "a" nl))))
    (is (nil? (re-find (re-pattern "a\\z") (str "a" cr))))))

(deftest multiline-flag
  (is (= "b" (re-find #"(?m)^b" (str "a" nl "b"))))
  (is (= "b" (re-find #"(?m)^b" (str "a" cr "b"))))
  (is (= "b" (re-find #"(?m)^b" (str "a" (char 0x85) "b"))))
  (is (= "a" (re-find #"(?m)a$" (str "a" cr "b"))))
  (testing "\\r\\n is one terminator: no position between its halves"
    (is (= 2 (count (re-seq #"(?m)$" (str "a" cr nl "b")))))
    (is (= 2 (count (re-seq #"(?m)^" (str "a" cr nl "b"))))))
  (testing "^ never matches at end of input"
    (is (= 1 (count (re-seq #"(?m)^" (str "a" nl)))))
    (is (nil? (re-find #"(?m)^" ""))))
  (is (= (str ">a" nl ">b") (s/replace (str "a" nl "b") #"(?m)^" ">")))
  (is (= "a" (re-matches #"(?m)a$" "a"))))

(deftest dot-and-line-terminators
  (is (nil? (re-find #"a.b" (str "a" nl "b"))))
  (is (nil? (re-find #"a.b" (str "a" cr "b"))))
  (is (nil? (re-find #"a.b" (str "a" (char 0x85) "b"))))
  (is (nil? (re-find #"a.b" (str "a" (char 0x2028) "b"))))
  (is (= (str "a" nl "b") (re-find #"(?s)a.b" (str "a" nl "b"))))
  (testing "s is scoped to its group"
    (is (= (str nl "x") (re-find #"(?s:.)." (str nl "x"))))
    (is (nil? (re-find #"(?s:.)." (str nl nl)))))
  (testing "d: only \\n terminates a line"
    (is (= (str "a" cr "b") (re-find #"(?d)a.b" (str "a" cr "b"))))
    (is (nil? (re-find #"(?d)a$" (str "a" cr))))
    (is (nil? (re-find #"(?d)a$" (str "a" cr nl))))
    (is (nil? (re-find #"(?dm)^b" (str "a" cr "b"))))))

(deftest case-insensitive-flag
  (is (= "ab" (re-find #"(?i)AB" "xab")))
  (is (= "ABC" (re-find #"(?i)[a-c]+" "xABCd")))
  (is (= "b" (re-find #"(?i)[^a]" "Aab")) "fold before negation")
  (is (= "-" (re-find #"(?i)[\W]" "a-")))
  (is (nil? (re-find #"(?i)é" "É")) "ASCII-only, like the JVM without u")
  (testing "scoping"
    (is (= ["Ab" nil] [(re-find #"(?i:a)b" "Ab") (re-find #"(?i:a)b" "AB")]))
    (is (= [["aBc" "aB"] nil]
           [(re-find #"(a(?i)b)c" "aBc") (re-find #"(a(?i)b)c" "aBC")])
        "a bare (?i) ends with its enclosing group")
    (is (= "C" (re-find #"a(?i)b|c" "C")) "and carries into later alternatives")
    (is (= ["Ab" nil] [(re-find #"(?i)a(?-i)b" "Ab") (re-find #"(?i)a(?-i)b" "AB")]))
    (is (nil? (re-find #"(?i:a(?-i)b)" "AB")))
    (is (= "a" (re-find (re-pattern "(?i-)A") "a")))))

(deftest comments-flag
  (is (= "abc" (re-find (re-pattern "(?x) a b c # comment") "abc")))
  (is (= "ab" (re-find (re-pattern "(?ix) A  B # c") "xab")))
  (is (= "a b" (re-find (re-pattern "(?x)a\\ b") "a b")) "escaped space is literal")
  (is (nil? (re-find (re-pattern "(?x)[a b]") " ")) "whitespace ignored inside classes")
  (is (= "abc" (re-find (re-pattern "(?x)[a - c]+") "abc-")))
  (is (= "aaa" (re-find (re-pattern "(?x)a +") "aaa")))
  (is (= "aa" (re-find (re-pattern "(?x)a{1, 2}") "aaa")))
  (is (rejected? "(?x)[#]") "# starts a comment inside a class too"))

(deftest group-syntax
  (is (= ["ab" "a"] (re-find (re-pattern "(?<n>a)b") "ab")) "named group captures")
  (is (= ["b" nil "b"] (re-find (re-pattern "(?<x>a)|(?<y>b)") "b")))
  (is (= "a" (re-find (re-pattern "(?)a") "a")))
  (testing "unsupported constructs throw instead of matching literal text"
    (doseq [p ["a(?=b)" "a(?!b)" "(?<=a)b" "(?<!a)b" "(?>a)"
               "(?u)a" "(?U)a" "(?c)a" "(?z)a" "(?i"]]
      (is (rejected? p) p))))

(deftest multi-byte-terminators-stay-whole
  ;; `find` tries every byte offset; `.` must not start a match inside the
  ;; UTF-8 sequence of U+0085 / U+2028 and split it.
  (is (= ["a" "b"] (vec (re-seq #".+" (str "a" (char 0x2028) "b")))))
  (is (= (str "x" (char 0x2028) "x")
         (s/replace (str "a" (char 0x2028) "b") #"." "x")))
  (is (= "x" (re-find #".+" (str (char 0x85) "x"))))
  (is (= "a" (re-find #"(?m)a$" (str "a" (char 0x2028) "b"))))
  (is (= "a" (re-find (re-pattern "a\\Z") (str "a" cr nl))))
  (is (= "a" (re-find #"(?d)a$" (str "a" nl)))))

(deftest comments-flag-structure
  (is (= "a" (re-find (re-pattern "(?x)( ?:a)") "a")) "( ? is still a group prefix")
  (is (= "aa" (re-find (re-pattern "(?x)a {2}") "aaa")))
  (is (= "" (re-find (re-pattern "(?x)a* ?") "aaa")) "lazy marker after whitespace")
  (is (= "ab" (re-find (re-pattern (str "(?x)a#c" nl "b")) "ab")))
  (is (= "a" (re-find (re-pattern (str "(?dx)a#c" cr "b")) "ab")) "under d only \\n ends a comment")
  (testing "only a ^ directly after [ negates"
    (is (nil? (re-find (re-pattern "(?x)[ ^a]") "b")))
    (is (= "^" (re-find (re-pattern "(?x)[ ^a]") "^"))))
  (is (= "A" (re-find (re-pattern "(?x i)a") "A")) "x applies to the rest of the flag list")
  (is (rejected? "(?i x)a"))
  (is (rejected? "(?x)[a- ]]") "reversed range")
  (is (rejected? "[z-a]")))

(deftest case-insensitive-literals
  (is (= "HeLLo WoRLD" (re-find #"(?i)hello world" "HeLLo WoRLD")))
  (is (= "aA" (re-find #"(?i)a{2}" "aA"))))

;; clz#548: invalid syntax throws, as on the JVM (PatternSyntaxException),
;; instead of quietly matching something else. Checked against JVM 1.12.6.
(deftest invalid-syntax-is-rejected
  (testing "malformed or reversed {n,m}"
    (doseq [p ["a{" "a{x}" "{" "a{1" "a{1," "a{1,x}" "a{,2}" "a{2,1}"
               "(?x)a{ 2}" "a{1}{x}" "a{2147483648}"]]
      (is (rejected? p) p)))
  (testing "a quantifier with nothing to repeat"
    (doseq [p ["*a" "+a" "?a" "(?i)*a" "(?i)?" "a**" "a*?*" "a+*" "a{1}*"
               "(*a)" "a|*b" "|*" "(?x) *a" "a*{2}*"]]
      (is (rejected? p) p)))
  (testing "possessive quantifiers need atomic matching, like (?>"
    (doseq [p ["a*+" "a++" "a?+" "a{2}+" "a{1}{2}+"]]
      (is (rejected? p) p)))
  (testing "a repeated group name"
    (is (rejected? "(?<a>x)(?<a>y)"))
    (is (rejected? "(?<a>x)|(?<a>y)")))
  (testing "forms the JVM still accepts"
    (is (= "}" (re-find #"}" "}")))
    (is (= "]" (re-find #"]" "]")))
    (is (= "a}" (re-find #"a}" "a}")))
    (is (= "a" (re-find (re-pattern "(?x)a{1, 2}") "a")))
    (is (= "aa" (re-find (re-pattern "(?x)a{2 }") "aaa")))
    (is (= "" (re-find #"x{0}" "x")))
    (is (= "" (re-find #"a{0,0}" "a")))
    (is (= "aa" (re-find #"a{2,}" "aa")))
    (is (= "a" (re-find #"a+?" "aa")) "lazy is the one modifier allowed")
    (is (= "a" (re-find #"^*a" "a")) "anchors take quantifiers")
    (is (= "a" (re-find #"\b*a" "a")))
    (is (= ["xy" "x" "y"] (re-find #"(?<a>x)(?<b>y)" "xy")))
    (is (= "" (re-find #"(?:)*" "a"))))
  (testing "a stacked {n} repeats the empty string"
    (is (= "a" (re-find #"a{1}{2}" "aa")))
    (is (= "aa" (re-find #"a{2}{3}" "aaaaaa")))
    (is (= "aa" (re-find #"a*{2}" "aa")))
    (is (= "a" (re-find #"{2}a" "a")))
    (is (= "a" (re-find (re-pattern "(?i){2}a") "a")))))
