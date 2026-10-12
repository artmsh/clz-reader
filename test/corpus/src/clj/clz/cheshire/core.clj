(ns cheshire.core
  (:require [clojure.data.json :as json]))

(defn generate-string
  ([data] (json/generate data))
  ([data _opts] (json/generate data)))

(defn parse-string
  ([s] (json/parse s))
  ([s _key-fn] (json/parse s)))
