(ns babashka.fs
  (:require [clojure.string :as str]
            [clz.fs :as native-fs]))

(defn unixify [path]
  (str/replace (str path) "\\" "/"))

(defn- strip-trailing-slash [p]
  (if (and (> (count p) 1) (str/ends-with? p "/"))
    (subs p 0 (dec (count p)))
    p))

(defn file
  ([] ".")
  ([a] (str a))
  ([a & more]
   (str/join "/" (map str (remove nil? (cons a more))))))

(defn file-name [path]
  (let [p (strip-trailing-slash (unixify (str path)))
        idx (str/last-index-of p "/")]
    (if idx (subs p (inc idx)) p)))

(defn parent [path]
  (let [p (strip-trailing-slash (unixify (str path)))
        idx (str/last-index-of p "/")]
    (cond
      (nil? idx) nil
      (zero? idx) "/"
      :else (subs p 0 idx))))

(defn extension [path]
  (let [n (file-name path)
        idx (str/last-index-of n ".")]
    (when (and idx (pos? idx))
      (subs n (inc idx)))))

(defn relativize [base path]
  (let [b (unixify (str base))
        b (if (str/ends-with? b "/") b (str b "/"))
        p (unixify (str path))]
    (if (str/starts-with? p b)
      (subs p (count b))
      p)))

(defn exists? [path] (native-fs/exists? (str path)))
(defn directory? [path] (native-fs/directory? (str path)))
(defn delete [path] (native-fs/delete! (str path)))
(defn delete-tree [path] (native-fs/rm-tree (str path)))
(defn list-dir
  ([dir] (native-fs/list-dir (str dir)))
  ([dir _glob] (native-fs/list-dir (str dir))))

(defn glob
  ([dir pattern] (native-fs/glob (str dir) (str pattern)))
  ([dir pattern _opts] (native-fs/glob (str dir) (str pattern))))
