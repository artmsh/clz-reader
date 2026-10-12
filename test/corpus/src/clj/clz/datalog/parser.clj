(ns datalog.parser)

;; clz has no datalog query parser. clj-kondo only reaches this to validate
;; the shape of quoted datalog/datascript queries (:datalog-syntax linter);
;; treating every query as syntactically valid just disables that one linter.
(defn parse [query]
  query)
