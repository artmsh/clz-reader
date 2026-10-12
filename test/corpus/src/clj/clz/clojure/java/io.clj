(ns clojure.java.io)

(defn __flatten-pairs [pairs]
  (if (empty? pairs)
    nil
    (let [p (first pairs)]
      (cons (first p)
            (cons (first (rest p))
                  (__flatten-pairs (rest pairs)))))))

(defn __pairs [xs]
  (if (empty? xs)
    nil
    (cons (list (first xs) (first (rest xs)))
          (__pairs (rest (rest xs))))))

(defmacro with-open [bindings & body]
  (__assert-binding-pairs "with-open" bindings)
  (let [pairs (__pairs bindings)]
    (if (empty? pairs)
      `(do ~@body)
      (let [p (first pairs)
            sym (first p)
            init (first (rest p))
            rest-pairs (rest pairs)
            rest-flat (__flatten-pairs rest-pairs)]
        `(let [~sym ~init]
           (try
             (with-open [~@rest-flat] ~@body)
             (finally
               (clojure.java.io/close ~sym))))))))
