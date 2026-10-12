(ns clojure.java.shell)

(def ^:dynamic *sh-env* nil)
(def ^:dynamic *sh-dir* nil)

(defmacro with-sh-env [env & forms]
  (cons (quote binding)
        (cons (vector (quote clojure.java.shell/*sh-env*) env)
              forms)))

(defmacro with-sh-dir [dir & forms]
  (cons (quote binding)
        (cons (vector (quote clojure.java.shell/*sh-dir*) dir)
              forms)))
