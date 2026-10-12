(ns clz.cdp
  (:require [clojure.ws :as ws]
            [clojure.data.json :as json]))

(def ^:private MAX-RECV-ATTEMPTS 300)

;; --- internal helpers ---

(defn- cdp-recv-until [conn target-id target-sid]
  (loop [n 0]
    (when (> n MAX-RECV-ATTEMPTS)
      (throw (ex-info (str "CDP timeout: no response for id " target-id) {:id target-id})))
    (let [raw (ws/recv conn)]
      (when (nil? raw)
        (throw "CDP connection closed unexpectedly"))
      (let [msg (json/parse raw)]
        (if (and (= (:id msg) target-id) (= (:sessionId msg) target-sid))
          (do
            (when (:error msg)
              (throw (str "CDP error: " (:message (:error msg)))))
            (:result msg))
          (recur (inc n)))))))

(defn- cdp-recv-until-event [conn event-name target-sid]
  (loop [n 0]
    (when (> n MAX-RECV-ATTEMPTS)
      (throw (str "CDP timeout: " event-name)))
    (let [raw (ws/recv conn)]
      (when (nil? raw)
        (throw "CDP connection closed unexpectedly"))
      (let [msg (json/parse raw)]
        (if (and (= (:method msg) event-name) (= (:sessionId msg) target-sid))
          (:params msg)
          (recur (inc n)))))))

(defn- cdp-call-browser [browser method params]
  (let [conn (:conn browser)
        id   (swap! (:next-id browser) inc)]
    (ws/send conn (json/generate {:id id :method method :params params}))
    (cdp-recv-until conn id nil)))

(defn- cdp-call [page method params]
  (let [conn (:conn page)
        sid  (:sessionId page)
        id   (swap! (:next-id page) inc)]
    (ws/send conn (json/generate {:id id :method method :params params :sessionId sid}))
    (cdp-recv-until conn id sid)))

;; --- connection ---

(defn connect [host port]
  (let [conn (ws/connect host port "/")]
    {:conn    conn
     :next-id (atom 0)
     :host    host
     :port    port}))

(defn close [browser]
  (ws/close (:conn browser)))

;; --- targeting ---

(defn new-page [browser]
  (let [r1        (cdp-call-browser browser "Target.createTarget" {"url" "about:blank"})
        target-id (:targetId r1)
        r2        (cdp-call-browser browser "Target.attachToTarget" {"targetId" target-id "flatten" true})
        sid       (:sessionId r2)
        page      {:conn      (:conn browser)
                   :next-id   (atom 0)
                   :sessionId sid
                   :targetId  target-id
                   :browser   browser}]
    (cdp-call page "Runtime.enable" {})
    page))

(defn close-page [page]
  (try
    (cdp-call-browser (:browser page) "Target.closeTarget" {"targetId" (:targetId page)})
    (catch _e nil))
  (sleep 300)
  nil)

;; --- navigation ---

(defn goto [page url]
  (cdp-call page "Page.enable" {})
  (cdp-call page "Page.navigate" {"url" url})
  (cdp-recv-until-event (:conn page) "Page.loadEventFired" (:sessionId page))
  nil)

;; --- dom / js ---

(defn eval [page js]
  (let [result (cdp-call page "Runtime.evaluate"
                         {"expression" js "returnByValue" true})
        remote (:result result)
        type   (:type remote)]
    (cond
      (= type "string")  (:value remote)
      (= type "number")  (:value remote)
      (= type "boolean") (:value remote)
      :else nil)))

(defn query [page selector]
  (let [doc-result (cdp-call page "DOM.getDocument" {"depth" 0})
        root-id    (:nodeId (:root doc-result))
        result     (cdp-call page "DOM.querySelector"
                             {"nodeId" root-id "selector" selector})]
    (:nodeId result)))

(defn text [page selector]
  (eval page (str "document.querySelector('" selector "').innerText")))

(defn url [page]
  (let [result (cdp-call page "Target.getTargetInfo" {})]
    (:url (:targetInfo result))))

;; --- interaction ---

(defn click [page selector]
  (let [node-id (query page selector)
        box     (cdp-call page "DOM.getBoxModel" {"nodeId" node-id})
        content (:content (:model box))
        cx      (/ (+ (nth content 0) (nth content 4)) 2)
        cy      (/ (+ (nth content 1) (nth content 5)) 2)]
    (cdp-call page "Input.dispatchMouseEvent"
              {"type" "mousePressed" "x" cx "y" cy "button" "left" "clickCount" 1})
    (cdp-call page "Input.dispatchMouseEvent"
              {"type" "mouseReleased" "x" cx "y" cy "button" "left" "clickCount" 1})
    nil))

(defn fill [page selector text-val]
  (let [node-id (query page selector)]
    (cdp-call page "DOM.focus" {"nodeId" node-id})
    (cdp-call page "Input.insertText" {"text" text-val})
    nil))

(defn wait-for [page selector]
  (loop [n 0]
    (when (> n MAX-RECV-ATTEMPTS)
      (throw (str "cdp/wait-for: timeout waiting for " selector)))
    (let [node-id (try (query page selector) (catch _e nil))]
      (if (and node-id (> node-id 0))
        node-id
        (do
          (sleep 100)
          (recur (inc n)))))))

(defn eval-json [page js]
  (json/parse (eval page (str "JSON.stringify(" js ")"))))

(defn wait-until [page js-condition]
  (loop [n 0]
    (when (> n MAX-RECV-ATTEMPTS)
      (throw (str "cdp/wait-until timeout: " js-condition)))
    (let [v (try (eval page js-condition) (catch _ nil))]
      (if v v (do (sleep 100) (recur (inc n)))))))
