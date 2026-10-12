;; clojure.walk — generic tree walkers over Clojure data structures.
;; Pure-Clojure port of clojure.core's clojure.walk, adapted to clz primitives.
(ns clojure.walk)

(defn walk [inner outer form]
  (cond
    (list? form)   (outer (apply list (map inner form)))
    (seq? form)    (outer (doall (map inner form)))
    (vector? form) (outer (mapv inner form))
    (map? form)    (outer (reduce (fn [m e] (conj m (inner e))) {} form))
    (set? form)    (outer (reduce (fn [s e] (conj s (inner e))) #{} form))
    :else          (outer form)))

(defn prewalk [f form]
  (walk (fn [x] (prewalk f x)) identity (f form)))

(defn postwalk [f form]
  (walk (fn [x] (postwalk f x)) f form))

(defn keywordize-keys [m]
  (let [f (fn [x]
            (if (map? x)
              (reduce (fn [acc e]
                        (let [k (first e) v (second e)]
                          (conj acc [(if (string? k) (keyword k) k) v])))
                      {}
                      x)
              x))]
    (postwalk f m)))

(defn stringify-keys [m]
  (let [f (fn [x]
            (if (map? x)
              (reduce (fn [acc e]
                        (let [k (first e) v (second e)]
                          (conj acc [(if (keyword? k) (name k) k) v])))
                      {}
                      x)
              x))]
    (postwalk f m)))

(defn prewalk-replace [smap form]
  (prewalk (fn [x] (if (contains? smap x) (get smap x) x)) form))

(defn postwalk-replace [smap form]
  (postwalk (fn [x] (if (contains? smap x) (get smap x) x)) form))
