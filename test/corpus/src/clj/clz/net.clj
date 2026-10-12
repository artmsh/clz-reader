(ns clz.net)

(defn ws-connect [opts]
  (let [tls? (:tls? opts)]
    (if tls?
      (ws/connect-tls-opts opts)
      (ws/connect-opts opts))))

(defn ws-recv [conn]
  (ws/client-recv-opts conn))

(defn ws-send [conn text]
  (ws/client-send conn text))

(defn ws-close [conn]
  (ws/close conn))

(defn read-line [conn]
  (ws/read-line conn))
