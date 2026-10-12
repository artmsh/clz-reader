(ns imap-test
  (:require [clojure.test :refer [deftest is testing]]
            [clojure.mail.imap :as imap]))

(deftest read-validates-options
  (testing "opts must be a map"
    (is (thrown? Exception (imap/read nil))))
  (testing "account is required"
    (is (thrown? Exception (imap/read {})))))
