(ns xz-test
  (:require [clojure.test :refer [deftest is testing]]
            [clz.xz]))

;; Byte-level comparisons use sequences, including arbitrary binary payloads.
(defn- byte-seq [x] (seq x))

(deftest available-returns-boolean
  (testing "xz/available? answers without throwing"
    (is (contains? #{true false} (xz/available?)))))

(deftest namespace-is-requirable
  (testing "the clz.xz namespace resolves, not just the flat xz/ vars"
    (is (= (xz/available?) (clz.xz/available?)))))

(deftest round-trip
  (when (xz/available?)
    (testing "compress then decompress restores the input"
      (let [text "the quick brown fox jumps over the lazy dog, repeatedly and repeatedly"
            packed (xz/compress text)
            out (xz/decompress packed)]
        (is (bytes? packed))
        (is (bytes? out))
        (is (= (count text) (count out)))
        (is (= (byte-seq (xz/decompress (xz/compress text))) (byte-seq out)))))))

(deftest compresses-repetitive-input
  (when (xz/available?)
    (testing "a highly repetitive payload gets smaller"
      (let [text (apply str (repeat 500 "abcdefgh"))]
        (is (< (count (xz/compress text)) (count text)))))))

(deftest empty-input-round-trips
  (when (xz/available?)
    (testing "an empty payload survives the round trip"
      (is (= 0 (count (xz/decompress (xz/compress ""))))))))

(deftest rejects-garbage
  (when (xz/available?)
    (testing "non-xz input throws a readable message rather than a TypeError"
      (let [e (try (xz/decompress "definitely not an xz stream") (catch Exception e e))]
        (is (string? e))
        (is (re-find "xz/decompress" e))))))

(deftest accepts-byte-array-input
  (when (xz/available?)
    (testing "compress accepts the byte-array kind its own output uses"
      (let [bs (xz/decompress (xz/compress "hello hello hello hello"))]
        (is (bytes? bs))
        (is (= (count bs) (count (xz/decompress (xz/compress bs)))))))))

;; clz#277: text conversion decodes UTF-8 once, never byte-wise char mapping.
(deftest utf8-byte-conversions-round-trip
  (doseq [s ["" "ASCII" "äaäb" "Україна" "😀𝄞" "a\u0000b"]]
    (let [b (str->bytes s)]
      (is (bytes? b))
      (is (= s (bytes->str b)))
      (is (= (hex/encode s) (hex/encode b)))))
  (is (= "äaäb" (bytes->str (base64/decode "w6Rhw6Ri"))))
  (is (= 4 (count (bytes->str (base64/decode "w6Rhw6Ri")))))
  (is (= 6 (count (str->bytes "äaäb"))))
  (is (= "#bytes [-61 -92]" (pr-str (str->bytes "ä"))))
  (is (= "hello" (bytes->str "hello"))))

(deftest utf8-byte-conversions-reject-invalid-input
  ;; Leading continuation, truncation, overlong forms, surrogate, >U+10FFFF.
  (doseq [b [[128] [192 175] [224 128 128] [194] [226 130]
             [240 159 152] [237 160 128] [244 144 128 128] [255]]]
    (is (= "bytes->str: InvalidUtf8"
           (try (bytes->str (byte-array b)) (catch Exception e e)))))
  (doseq [f [bytes->str str->bytes]]
    (is (thrown? Exception (f)))
    (is (thrown? Exception (f "a" "b")))
    (is (thrown? Exception (f nil)))
    (is (thrown? Exception (f 1))))
  (is (thrown? Exception (str->bytes (byte-array [65])))))

(deftest utf8-byte-conversions-chain-with-xz
  (when (xz/available?)
    (let [s "Україна 😀 äaäb"
          restored (xz/decompress (xz/compress (str->bytes s)))]
      (is (bytes? restored))
      (is (= s (bytes->str restored))))))
