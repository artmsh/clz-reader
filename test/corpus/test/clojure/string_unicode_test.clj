(ns clojure.test.string-unicode-test
  (:require [clojure.test :refer [deftest is testing]]))

;; clz#193: first/seq/next/rest/count/subs/reverse/str/reverse on strings
;; walk Unicode codepoints, not raw UTF-8 bytes.
;;
;; Coverage matrix: empty / ASCII / BMP (2-3 byte) / astral (4-byte) / mixed.
;; Astral expectations follow clz's own scalar-value (codepoint) semantics,
;; not JVM Clojure's UTF-16 code-unit semantics (JVM/bb count an astral
;; codepoint as 2 "characters", a surrogate pair) — see clz#193 research
;; comments for the measured Babashka numbers this deliberately diverges
;; from.

(deftest count-codepoints
  (testing "ASCII"
    (is (= 3 (count "abc"))))
  (testing "BMP codepoint counts as 1"
    (is (= 1 (count "а"))))
  (testing "astral codepoint counts as 1"
    (is (= 1 (count "😀"))))
  (testing "mixed"
    (is (= 5 (count "aаb😀c"))))
  (testing "empty"
    (is (= 0 (count "")))))

(deftest first-returns-character
  (testing "ASCII"
    (is (char? (first "abc")))
    (is (= \a (first "abc"))))
  (testing "BMP"
    (is (char? (first "аbc"))))
  (testing "astral"
    (is (char? (first "😀bc"))))
  (testing "empty is nil"
    (is (nil? (first ""))))
  (testing "int round-trips on a decoded character"
    (is (= 97 (int (first "abc"))))))

(deftest rest-and-next
  (testing "rest on ASCII"
    (is (= \b (first (rest "abc")))))
  (testing "rest doesn't split a multi-byte codepoint"
    (is (= 1 (count (rest "аb")))))
  (testing "rest on empty is empty"
    (is (= '() (rest ""))))
  (testing "next on single-codepoint string is nil"
    (is (nil? (next "а")))))

(deftest seq-on-strings
  (testing "astral codepoint yields exactly one element"
    (is (= 1 (count (seq "😀")))))
  (testing "empty is nil"
    (is (nil? (seq ""))))
  (testing "round-trips through apply str"
    (is (= "aаb😀c" (apply str (seq "aаb😀c"))))))

(deftest vec-mapv-into-inherit-seq-fix
  (testing "vec on mixed string"
    (is (= (first "а") (nth (vec "aаb") 1))))
  (testing "mapv on string round-trips via str (identity over codepoints)"
    (is (= "aаb" (apply str (mapv identity "aаb")))))
  (testing "into vector from string"
    (is (= 3 (count (into [] "aаb"))))))

(deftest subs-codepoint-slicing
  (testing "codepoint-index slice on mixed string"
    (is (= "а" (subs "aаb" 1 2))))
  (testing "full codepoint count as end is valid (regression: was byte-length bound)"
    (is (= "аб" (subs "аб" 0 2))))
  (testing "single-arg form slices to the end by codepoint"
    (is (= "аb" (subs "aаb" 1))))
  (testing "empty result at boundary"
    (is (= "" (subs "aаb" 3)))))

(deftest reverse-generic-and-str-reverse
  (testing "generic reverse on mixed string, apply str round-trip"
    (is (= "bаa" (apply str (reverse "aаb")))))
  (testing "str/reverse on mixed string"
    (is (= "bаa" (str/reverse "aаb"))))
  (testing "str/reverse preserves an astral codepoint intact"
    (is (= "b😀a" (str/reverse "a😀b"))))
  (testing "str/reverse on empty string"
    (is (= "" (str/reverse "")))))

(deftest nth-contract-unchanged
  (testing "nth still takes a byte offset, not a codepoint index"
    ;; "aаb": byte 0 = 'a', bytes 1-2 = U+0430, byte 3 = 'b'.
    (is (= \b (nth "aаb" 3)))))

;; clz#403: a byte cursor advances without rescanning the preceding prefix.
(deftest next-codepoint-cursor
  (let [s "aа😀z"
        a (str/next-codepoint s 0)
        b (str/next-codepoint s (second a))
        c (str/next-codepoint s (second b))
        d (str/next-codepoint s (second c))]
    (is (= [97 1072 128512 122] (mapv (fn [x] (int (first x))) [a b c d])))
    (is (= [1 3 7 8] (mapv second [a b c d])))
    (is (every? char? (map first [a b c d])))
    (is (nil? (str/next-codepoint s (second d))))
    ;; Cursors are values: revisiting a saved offset gives the same result.
    (is (= c (str/next-codepoint s 3)))
    (is (= a (clojure.string/next-codepoint s 0))))
  (is (nil? (str/next-codepoint "" 0)))
  (is (= [\a 1] (str/next-codepoint "a" 0)))
  (doseq [f [(fn [] (str/next-codepoint "a" -1))
             (fn [] (str/next-codepoint "a" 2))
             (fn [] (str/next-codepoint "a" 1.0))
             (fn [] (str/next-codepoint nil 0))
             (fn [] (str/next-codepoint :a 0))
             (fn [] (str/next-codepoint "a"))
             (fn [] (str/next-codepoint "a" 0 1))]]
    (is (thrown? Exception (f)))))

;; clz#447: regex atoms consume one codepoint; offsets stay byte offsets.
(deftest regex-steps-by-codepoint
  (testing "dot"
    (is (= 2 (count (re-seq #"." "€x"))))
    (is (= ["€" "x"] (re-seq #"." "€x")))
    (is (= "€" (re-find #"^.$" "€")))
    (is (= "😀" (re-matches #"." "😀"))))
  (testing "a match never starts inside a codepoint"
    (is (nil? (re-find #".{2}" "€"))))
  (testing "classes and quantifiers"
    (is (= ["€"] (re-seq #"[^x]" "€x")))
    (is (= "€€€" (re-find #"€+" "€€€a")))
    (is (= "прив" (re-find #"[а-я]+" "xпривітy")))
    (is (= ["😀"] (re-seq #"\W" "a😀b"))))
  (testing "empty matches advance one codepoint"
    (is (= ["" ""] (re-seq #"" "€")))
    (is (= "-€-" (str/replace "€" #"" "-")))
    (is (= "-a-€-" (str/replace "a€" #"x*" "-"))))
  (testing "split keeps multibyte fields whole"
    (is (= ["a" "b"] (str/split "a€b" #"€")))
    (is (= ["€" "😀"] (str/split "€,😀" #",")))))

;; clz#448: String interop indexes by codepoint, like count/subs. An astral
;; codepoint is 1 (JVM: 2 UTF-16 units) — a deliberate divergence.
(deftest interop-string-methods-by-codepoint
  (testing ".length"
    (is (= 2 (.length "€x")))
    (is (= 3 (.length "a😀b")))
    (is (= 0 (.length ""))))
  (testing ".charAt"
    (is (= 8364 (int (.charAt "€x" 0))))
    (is (= \x (.charAt "€x" 1)))
    (is (= 128512 (int (.charAt "a😀b" 1))))
    (is (thrown? Exception (.charAt "€x" 2)))
    (is (thrown? Exception (.charAt "" 0))))
  (testing ".substring"
    (is (= "xy" (.substring "€xy" 1)))
    (is (= "x" (.substring "€xy" 1 2)))
    (is (= "😀" (.substring "a😀b" 1 2)))
    (is (= "" (.substring "€" 1)))
    (is (thrown? Exception (.substring "€" 2))))
  (testing ".indexOf"
    (is (= 1 (.indexOf "€x" "x")))
    (is (= 1 (.indexOf "€x" \x)))
    (is (= 2 (.indexOf "a😀€" (int (first "€")))))
    (is (= -1 (.indexOf "€x" "y"))))
  (testing "StringBuilder"
    (is (= "xy" (str (doto (StringBuilder. "€xy") (.deleteCharAt 0)))))
    (is (= "€y" (str (doto (StringBuilder. "€xy") (.deleteCharAt 1)))))
    (is (= "€" (str (doto (StringBuilder. "€xy") (.setLength 1)))))
    (is (= 3 (.length (doto (StringBuilder. "€") (.setLength 3))))))
  (testing "Character statics accept a one-codepoint string"
    (is (= (first "€") (Character/valueOf "€")))))
