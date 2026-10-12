;; clojure.set — set algebra and relational operators.
;; Pure-Clojure port of clojure.core's clojure.set, adapted to clz primitives.
(ns clojure.set)

(defn union
  ([] #{})
  ([s1] s1)
  ([s1 s2]
   (if (< (count s1) (count s2))
     (reduce conj s2 s1)
     (reduce conj s1 s2)))
  ([s1 s2 & sets]
   (reduce union (union s1 s2) sets)))

(defn intersection
  ([s1] s1)
  ([s1 s2]
   (let [[small large] (if (< (count s1) (count s2)) [s1 s2] [s2 s1])]
     (reduce (fn [result item]
               (if (contains? large item) result (disj result item)))
             (set small)
             small)))
  ([s1 s2 & sets]
   (reduce intersection (intersection s1 s2) sets)))

(defn difference
  ([s1] s1)
  ([s1 s2]
   (if (< (count s1) (count s2))
     (reduce (fn [result item]
               (if (contains? s2 item) (disj result item) result))
             (set s1)
             s1)
     (reduce disj (set s1) s2)))
  ([s1 s2 & sets]
   (reduce difference (difference s1 s2) sets)))

(defn select [pred xset]
  (reduce (fn [s k] (if (pred k) s (disj s k))) (set xset) xset))

(defn project [xrel ks]
  (set (map (fn [m] (select-keys m ks)) xrel)))

(defn rename-keys [m kmap]
  (reduce (fn [acc [old new]]
            (if (contains? m old)
              (assoc acc new (get m old))
              acc))
          (apply dissoc m (keys kmap))
          kmap))

(defn rename [xrel kmap]
  (set (map (fn [tuple] (rename-keys tuple kmap)) xrel)))

(defn map-invert [m]
  (reduce (fn [acc [k v]] (assoc acc v k)) {} m))

(defn index [xrel ks]
  (reduce (fn [m x]
            (let [ik (select-keys x ks)]
              (assoc m ik (conj (get m ik #{}) x))))
          {}
          xrel))

(defn subset? [s1 s2]
  (and (<= (count s1) (count s2))
       (every? (fn [item] (contains? s2 item)) s1)))

(defn superset? [s1 s2]
  (and (>= (count s1) (count s2))
       (every? (fn [item] (contains? s1 item)) s2)))

(defn join
  ([xrel yrel]
   (if (and (seq xrel) (seq yrel))
     (let [ks (intersection (set (keys (first xrel))) (set (keys (first yrel))))
           [r s] (if (<= (count xrel) (count yrel)) [xrel yrel] [yrel xrel])
           idx (index r ks)]
       (reduce (fn [ret x]
                 (let [found (idx (select-keys x ks))]
                   (if found
                     (reduce (fn [acc m] (conj acc (merge m x))) ret found)
                     ret)))
               #{}
               s))
     #{}))
  ([xrel yrel km]
   (let [[r s k] (if (<= (count xrel) (count yrel))
                   [xrel yrel (map-invert km)]
                   [yrel xrel km])
         idx (index r (vals k))]
     (reduce (fn [ret x]
               (let [found (idx (rename-keys (select-keys x (keys k)) k))]
                 (if found
                   (reduce (fn [acc m] (conj acc (merge m x))) ret found)
                   ret)))
             #{}
             s))))
