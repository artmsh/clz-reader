(ns sci.core)

;; Minimal stand-in for babashka/sci. clz cannot host a nested interpreter,
;; so this only supports enough surface for clj-kondo's custom-hooks
;; machinery to *load*; actually invoking a custom :hooks config throws.

(def out nil)
(def err nil)
(def file nil)

(defmacro binding [_bindings & body]
  `(do ~@body))

(defn create-ns [ns-sym _exports]
  ns-sym)

(defn init [opts]
  opts)

(defn eval-string* [_ctx _code]
  (throw (ex-info "clz: sci custom hooks are not supported" {})))
