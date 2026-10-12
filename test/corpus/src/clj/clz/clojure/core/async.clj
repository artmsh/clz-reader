(ns clojure.core.async)

(defn thread-call [f]
  (__thread-call f))

(defn <!! [ch]
  (__chan-take ch))

(defmacro thread [& body]
  `(thread-call (fn [] ~@body)))
