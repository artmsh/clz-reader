(ns clojure.ws)

(defn connect [host port path]
  (ws/connect host port path))

(defn connect-tls [host port]
  (ws/connect-tls host port))

(defn send [conn msg]
  (ws/client-send conn msg))

(defn recv [conn]
  (ws/client-recv conn))

(defn close [conn]
  (ws/close conn))

(defn close-server
  "Stop accepting connections. Parked accepts throw ServerClosed; existing
   connections remain open. Repeated calls return nil."
  [server]
  (ws/close-server server))
