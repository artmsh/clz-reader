(ns sci.ctx-store)

(def ^:private !ctx (atom nil))

(defn get-ctx []
  @!ctx)

(defn reset-ctx! [ctx]
  (reset! !ctx ctx)
  ctx)
