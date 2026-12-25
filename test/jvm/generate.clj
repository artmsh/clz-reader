;; Writes expected.txt: what the JVM's two readers make of every case below.
;; test/jvm_reader_test.zig holds this reader to it. Run with Clojure 1.12 on
;; the class path, from the package root:
;;
;;   java -cp CLASSPATH clojure.main test/jvm/generate.clj > test/jvm/expected.txt
;;
;; A line is the case, what LispReader reads and what clojure.edn reads,
;; separated by tabs. `<U+HEX>` is that code point.
(require '[clojure.edn :as edn] '[clojure.string :as str])
(import '(java.io PushbackReader StringReader))

(def cases
  '[;; symbols and keywords: a colon, a bar and any other character are part of a name
    "{test:jvm 1}" "[test:jvm 1]" "[:http://x.y/z 1 2]" ":a:b" "a:b:c" "a/:b" ":a/:b" ":a|b" "|a" "a|" "a/b/c" "a//b" "a//" ":a//"
    "true:a" "nil?" "+:a" "-:a" "+a" "+" "-/a" "+//" "://a" ":///" ":1" ":1a/b" "a%" "a'" "a#" "a'b#c%d" "'a'" "*" "/" ":/" "x/1" "x/9"
    "a:" ":a:" "a::b" ":::a" "a:/b" ":a:/b" "nil:" ":" "a/" "/a" "//" ":a/" ":/a" "://" "a/1b" "x/0" "x/10" ":a/1" "a/b:" "a/:" "::a" "::a:b" "::" "::a:"
    ;; characters past ASCII, and control characters, are part of a name too
    "{:caf<U+E9> 1}" "[:caf<U+E9> :caf<U+E9>s]" "<U+3B1><U+3B2>" "<U+1D11E>" "a<U+1D11E>/b" "<U+1F600> 1" "a<U+0>b" "<U+1>" "a<U+7F>" "a<U+85>b" "a<U+A0>b" "a<U+2007>b" "a<U+202F>b" "a<U+200B>b" "<U+FEFF>a"
    ;; whitespace: Character.isWhitespace and the comma
    "a<U+B>b" "a<U+C>b" "a<U+1C>b" "a<U+1F>b" "a<U+1680>b" "a<U+2000>b" "a<U+2006>b" "a<U+2008>b" "a<U+200A>b" "a<U+2028>b" "a<U+2029>b" "a<U+205F>b" "a<U+3000>b" "[1<U+3000>2]" "<U+3000>" "<U+3000><U+3000>a<U+3000>" ":a<U+2003>" "nil<U+2003>true"
    ;; the token before a macro character
    "a\"s\"" "a(b)" "a[b]" "a{b 1}" "a\\b" "a^:k b" "a;c\nb" "\"s\"a" "(a)b" "[a]#{b}" "a#{b 1}" ":a\"s\""
    "a@b" "a~b" "a~@b"
    ;; characters
    "\\<U+E9>" "[\\<U+E9> \\<U+3B1>]" "\\<U+1D11E>" "\\<U+3000>" "\\<U+3000>a" "\\<U+FFFF>" "[\\a;c\n]" "\\a\"s\"" "\\a\\b" "\\a^:k []" "\\a(b)" "\\;" "\\\"" "\\(" "[\\(]" "\\\\"
    "\\a#" "\\a'" "\\a%" "\\ab" "\\<U+E9>a" "\\newline;c" "\\space\\tab" "\\o141" "\\o400" "\\o" "\\u"
    "\\a@b" "\\a~b" "\\@" "\\#" "\\'"
    ;; numbers end at any macro character
    "[1#_2]" "1.5#_2" "-1#_2" "1\"s\"" "1\\a" "1(a)" "1[a]" "1;c" "1#{2}" "1^:k []" "1N#_2" "1/2#_3" "1'a" "1%" "1.5'a" "[1' ]"
    "1:a" "1<U+E9>" "1a" "+1a" "1/a" "1+" "1.." "1<U+3000>2" "+1" "-1" "0x1F" "36rZ" "017" "08" "1e5" "1M" "1.5M" "-0N" "+9223372036854775808"
    ;; ##
    "##Inf" "##-Inf" "##NaN" "## Inf" "##;c\nInf" "###_x Inf" "##  ,-Inf" "## ^:a Inf" "[## Inf ##Inf]" "#_## Inf 1" "'## Inf" "##[1]" "## 1" "##1" "##foo" "## foo" "##:a" "##" "[##]" "##Inf#" "##{3000}Inf"
    ;; metadata
    "#^:a []" "#^{:a 1} b" "^:a []" "^a b" "^\"a\" b" "^{:a 1} []" "^#:a{:b 1} []" "^:a ^:b []" "^^:a :b []" "[1#^:a []]" "^:a 'b" "^:a ()" "^:a #{}" "^:a {}"
    "^[a] b" "^1 []" "^(a) b" "^nil b" "^#{a} b" "^\\a b" "^:a 1" "^:a :b" "^:a \"s\"" "^:a nil" "^:a \\b" "^:a 1.5" "^:a #\"r\"" "^:a" "^"
    ;; tags
    "#a 1" "#<U+E9> 1" "#a/b 1" "#a:b 1" "#a:/b 1" "#a: 1" "#a::b 1" "#a#b 1" "#nil 1" "#true 1" "#a#_x 1" "#a \"s\"" "#a\"s\"" "#a{:b 1}" "#1 2" "#a"
    ;; namespaced maps
    "#:a{:b 1}" "#:a {:b 1}" "#:a:b{:c 1}" "#:a{:_/b 1 :c/d 2 e 3}" "#:a{}" "#::{:a 1}" "#:a/b{:c 1}" "#:a:{:b 1}" "#:{:b 1}" "#:1{:b 1}" "#:'a{:b 1}" "#:nil{:b 1}" "#:a[1 2]" "#:a{:b}"
    ;; duplicate keys: by value
    "{1 :a 1N :b}" "#{1 1}" "#{1 0x1}" "#{0 -0}" "#{0N -0N}" "#{1/2 2/4}" "#{4/2 2}" "#{9223372036854775808 9223372036854775808N}" "#{9223372036854775808 +9223372036854775808}" "#{1M 1.0M}" "#{100M 1e2M}" "#{0M -0.0M}" "#{0.1M 1e-1M}" "#{1.0 1.00}" "#{0.0 -0.0}"
    "#{\\a \\o141}" "#{\"a\" \"\\141\"}" "#{a a}" "#{:a :a}" "#{nil nil}" "#{true true}" "{:a 1 :a 2}" "{:a 1 :b 2 :a 3}"
    "#{[1] (1)}" "#{[] ()}" "#{(1 2) [1N 2]}" "#{[[1]] ((1))}" "#{#{1 2} #{2 1}}" "#{{:a 1 :b 2} {:b 2 :a 1}}" "#{{[1] 1} {(1) 1N}}" "#{#{#{1 2} 3} #{3 #{2 1}}}"
    "#{^:a [] []}" "#{^:a b b}" "#{#a 1 #a 1}" "{#a 1 1 #a 1 2}" "#{#a [1] #a (1)}"
    "#:a{:b 1 :a/b 2}" "#:a{b 1 a/b 2}" "#:a{:_/b 1 :_/b 2}" "#{#:a{:b 1} {:a/b 1}}" "#{#:a{:_/b 1} {:b 1}}" "#{#:a{} {}}" "#{#:a{:b 1} #:a{:b 1}}" "#{#:a{b 1} {a/b 1}}"
    "#{'x (quote x)}" "#{'x [quote x]}" "#{'x 'x}" "#{@x (clojure.core/deref x)}" "#{#'x (var x)}" "#{~x (clojure.core/unquote x)}" "#{~@x (clojure.core/unquote-splicing x)}" "#{#() #()}" "#{#(a) (fn* [] (a))}" "#(#{% %1})"
    ;; and not one more
    "#{1 1.0}" "#{1 1M}" "#{1.0 1.0M}" "#{1/2 0.5}" "#{1M 1.1M}" "#{10M 1M}" "#{-1M 1M}" "#{9223372036854775807 9223372036854775808}" "#{a :a}" "#{\"a\" a}" "#{\"a\" \\a}" "#{nil false}" "#{:a :a/a}"
    "#{[] {}}" "#{#{} {}}" "#{#{} []}" "#{#{1 2} [1 2]}" "#{[1 2] [2 1]}" "#{{1 2} {2 1}}" "#{#{1} #{2}}" "#{{:a 1} {:a 2}}" "#{#{1 2} #{1 3}}"
    "#{#a 1 #b 1}" "#{#a 1 #a 2}" "#{#a 1 1}" "#:a{:b 1 :_/b 2}" "#:a{:b/c 1 :a.b/c 2}" "#:a{:b 1 b 2}" "#{#:a{:b 1} #:b{:b 1}}" "#{#:a{:b 1} {:b 1}}" "#:a{:_/b/c 1 :b/c 2}"
    "#{'x x}" "#{'x 'y}" "#{'x #'x}" "#{#(% 1) #(% 1)}" "#{#\"r\" #\"r\"}" "#(#{% %2})" "#(f #_x)" "#(#_x)"
    ;; the parameters of a #() count where they are read, in a form that is dropped too
    "#(f #_%2)" "#(f #_%x)" "#(#_%& 1)" "#(f #?(:cljs %3 :clj 1))" "#(f #?(:cljs %x))" "#(f ^%2 a)" "#(f #_#(g))" "#(%20)" "#(%21)"
    ;; the body of a conditional: features and forms, with what reads as nothing skipped
    "#?()" "#?(:cljs)" "#?(:cljs 1 :cljr)" "#?(#_a :clj 1)" "#?(:clj #_a 1)" "#?(:clj 1 #_a)" "#?(:cljs 1 #_a)" "#?(#?(:cljs 1) :clj 2)" "#?(:clj #?(:cljs 1) 2)" "#?(:clj #?(:cljs 1))"
    "#?(#?(:clj :clj) 2)" "#?(:clj)" "#?(:clj #_a)" "#?(:default 1 :clj 2)" "[1 #?(:cljs 2) 3]"
    ;; after the active branch any forms may stand, before it only pairs
    "#?(:clj 1 2)" "#?(:clj 1 2 3 4)" "#?(:clj 1 08)" "#?(:cljs 1 2 3)" "#?(:cljs 08 :clj 1)" "#?(:clj 1 :else)"
    ;; a feature is a keyword, and not every one
    "#?(1 2)" "#?(a 1 :clj 2)" "#?((a) 1 :clj 2)" "#?(::clj 1 :clj 2)" "#?(:a/clj 1)" "#?(:else 1)" "#?(:none 1)" "#?(:else 1 :clj 2)" "#?(:clj 1 :else 2)" "#?(^:a :clj 1)" "#?[:clj 1]"
    "#? (:clj 1)"
    ;; what a spliced branch may be
    "[#?@(:clj [1 2])]" "[#?@(:clj ^:a [1 2])]" "[#?@(:clj ^{:b 1} ^:a (1 2)) 3]" "[#?@(:cljs [1]) 2]" "[#?@(:clj 1)]" "[#?@(:clj {1 2})]" "[#?@(:clj '(1))]" "[#?@(:clj nil)]"
    "{:a #?@(:clj [1 :b 2])}"
    ;; dispatch characters that read nothing
    "#<a>" "[#<a>]" "#<" "#!" "#!a\n1" "[1 #!a\n]" "#=(+ 1 2)" "[#=a]"
    ;; how large a number may be
    "0x7FFFFFFFFFFFFFFF" "0x8000000000000000" "-0x8000000000000000" "-0x8000000000000001" "0xFFFFFFFFFFFFFFFF" "0xFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFF" "0x100000000000000000000000000000000"
    "36rZZZZZZZZZZZZZ" "-36rZZZZZZZZZZZZZ" "2r10000000000000000000000000000000000000000000000000000000000000000"
    "2r100000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000" "0777777777777777777777777" "1e2147483647M"
    "1e2147483648M" "1e2147483649M" "1e-2147483647M" "1e-2147483648M" "1.5e2147483649M" "0.1e-2147483647M" "1e99999999999M"
    ;; what ends a short octal escape in a string
    "\"\\1\"" "\"\\18\"" "\"\\1a\"" "\"\\1 \"" "\"\\1\n\"" "\"\\1;\"" "\"\\1#\"" "\"\\1'\"" "\"\\1%\"" "\"\\1\\n\"" "\"\\1@\"" "\"\\1<U+3000>\"" "\"\\1<U+2003>\"" "\"\\1<U+A0>\""
    "\"\\1<U+1C>\"" "\"\\101a\"" "\"\\0007\""])

(defn unescape [s]
  (str/replace s #"<U\+([0-9A-F]+)>" (fn [[_ hex]] (String. (Character/toChars (Integer/parseInt hex 16))))))

(defn escape [s]
  (str/join (map #(if (<= 32 % 126) (str (char %)) (format "<U+%X>" %))
                 (.toArray (.codePoints ^String s)))))

(defn text [p s] (str p (escape (str/replace s #"^([pr][a-z0-9]*)__\d+#$" "$1#"))))

(defn dump [x]
  (let [all (fn [open xs close] (str open (str/join " " xs) close))
        sorted sort]
    (cond
      (nil? x) "nil"
      (boolean? x) (str x)
      (ratio? x) (str x)
      (decimal? x) (if (zero? (.signum ^BigDecimal x)) "0M" (let [d (.stripTrailingZeros ^BigDecimal x)] (str (.unscaledValue d) "e" (- (.scale d)) "M")))
      (float? x) (if (Double/isNaN x) "NaN" (format "f%016x" (Double/doubleToRawLongBits x)))
      (integer? x) (str x)
      (char? x) (format "c%x" (int x))
      (string? x) (str "\"" (escape x) "\"")
      (instance? java.util.regex.Pattern x) (str "re" (escape (str x)))
      (symbol? x) (text "" (str x))
      (keyword? x) (text ":" (subs (str x) 1))
      (tagged-literal? x) (str "#" (escape (str (:tag x))) " " (dump (:form x)))
      (map? x) (all "{" (sorted (map (fn [[k v]] (str (dump k) " " (dump v))) x)) "}")
      (set? x) (all "#{" (sorted (map dump x)) "}")
      (vector? x) (all "[" (map dump x) "]")
      (seq? x) (all "(" (map dump x) ")"))))

(defn read-all [read-one s]
  (try (let [in (PushbackReader. (StringReader. s) 2)
             eof (Object.)]
         (str/join " " (map dump (take-while #(not (identical? eof %)) (repeatedly #(read-one eof in))))))
       (catch Exception _ "ERR")))

(binding [*default-data-reader-fn* tagged-literal
          *read-eval* false
          *ns* (create-ns 'user)]
  (doseq [s (map unescape cases)]
    (println (str (escape s) "\t"
                  (read-all #(read {:eof %1 :read-cond :allow} %2) s) "\t"
                  (read-all #(edn/read {:eof %1 :default tagged-literal} %2) s)))))
