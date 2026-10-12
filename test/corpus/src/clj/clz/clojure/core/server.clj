(ns clojure.core.server
  "Socket REPL server functions. Phase 1b: repl-init/repl-read/repl;
   start-server/stop-server land in Phase 2."
  (:require [clojure.main]))

(defn repl-init
  "Initialize repl in user namespace and make standard repl requires."
  []
  (in-ns 'user)
  (apply require clojure.main/repl-requires))

(defn repl-read-from
  "Core read logic: skip whitespace, read one form from `in`, handle :repl/quit."
  [in request-prompt request-exit]
  (or (get {:line-start request-prompt :stream-end request-exit}
           (clojure.main/skip-whitespace in))
      (let [form (read {:read-cond :allow} in)]
        (clojure.main/skip-if-eol in)
        (case form :repl/quit request-exit form))))

(defn repl-read
  "Enhanced :read hook for repl supporting :repl/quit."
  [request-prompt request-exit]
  (repl-read-from *in* request-prompt request-exit))

(defn repl
  "REPL with predefined hooks for attachable socket server."
  []
  (clojure.main/repl
   :init repl-init
   :read repl-read))

(defn- emit-captured
  "If `buf` (atom holding a string) has captured output, emit a {:tag :val} map via out-fn."
  [out-fn tag buf]
  (let [s (deref buf)]
    (when (pos? (count s))
      (out-fn {:tag tag :val s}))))

(defn prepl
  "Programmatic REPL. Reads forms from in-reader, evaluates each, and calls
   out-fn with a structured EDN map per output event. Never prints to *out*.

   out-fn receives maps with :tag one of:
     :ret  — eval result: {:tag :ret :val <pr-str> :ns <str> :ms <long> :form <pr-str>}
             On exception: same but :exception true, no :form, :ms 0.
     :out  — stdout captured during eval: {:tag :out :val <str>}
     :err  — stderr captured during eval: {:tag :err :val <str>}

   Exits on EOF on in-reader or :repl/quit form."
  [in-reader out-fn]
  (let [out-buf (atom "")
        err-buf (atom "")
        flush-captured (fn []
                         (emit-captured out-fn :out out-buf)
                         (emit-captured out-fn :err err-buf))]
    (clojure.main/repl
     :init   repl-init
     :prompt (fn [])
     :flush  (fn [])
     :read   (fn [request-prompt request-exit]
               (reset! out-buf "")
               (reset! err-buf "")
               (repl-read-from in-reader request-prompt request-exit))
     :eval   (fn [form]
               (reset! out-buf "")
               (reset! err-buf "")
               (let [start (System/currentTimeMillis)
                     v     (binding [*out* out-buf *err* err-buf]
                             (eval form))
                     ms    (- (System/currentTimeMillis) start)]
                 (flush-captured)
                 (out-fn {:tag :ret
                          :val  (pr-str v)
                          :ns   (str (ns-name *ns*))
                          :ms   ms
                          :form (pr-str form)})
                 v))
     :print  (fn [_])
     :caught (fn [e]
               (flush-captured)
               (out-fn {:tag :ret
                        :val       (pr-str e)
                        :ns        (str (ns-name *ns*))
                        :ms        0
                        :exception true})))))

(defn io-prepl
  "prepl bound to *in* and *out*. Use as :accept fn for start-server.
   Each output map is prn'd to *out*; *out* is flushed after :ret."
  []
  (prepl *in*
         (fn [m]
           (prn m)
           (when (= :ret (:tag m))
             (flush)))))

(defn remote-prepl
  "Connect to a prepl server at host:port. Reads forms from *in*, sends
   to server, and calls out-fn with each response map.

   Options:
     :valf — fn applied to :val of :ret messages (default read-string).
             Use identity to get the raw pr-str string."
  [host port out-fn & opts]
  (let [m    (apply hash-map opts)
        valf (:valf m read-string)
        sock   (net/connect host port)
        reader (clz/socket-reader sock)]
    (loop []
      (let [form (read {:read-cond :allow} *in*)]
        (when-not (nil? form)
          (binding [*out* sock]
            (prn form))
          (loop []
            (let [msg (read {:read-cond :allow} reader)]
              (when-not (nil? msg)
                (let [msg' (if (or (= :ret (:tag msg)) (= :tap (:tag msg)))
                             (update msg :val valf)
                             msg)]
                  (out-fn msg'))
                (when-not (= :ret (:tag msg))
                  (recur)))))
          (recur))))))

(def ^:dynamic *session* nil)

(def servers (atom {}))

(defn start-server
  "Start a socket-attachable REPL server.
   Opts (map):
     :name     — server name (keyword/symbol/string; coerced to string)
     :port     — TCP port (integer; 0 chooses an available port)
     :accept   — fn or var ref invoked per connection
   Returns a record map {:name :port} with the actual bound port. Registers in `servers`."
  [opts]
  (let [raw    (:name opts)
        chosen (if (nil? raw) (gensym "server-") raw)
        name   (str chosen)
        port   (:port opts)
        accept (:accept opts)
        record (clz/start-server! name port accept)]
    (swap! servers assoc name record)
    record))

(defn stop-server
  "Stop the server with the given name. Returns nil."
  [name]
  (let [name-str (str name)]
    (when (get (deref servers) name-str)
      (clz/stop-server! name-str)
      (swap! servers dissoc name-str))
    nil))

(defn stop-servers
  "Stop all running servers. Returns nil."
  []
  (clz/stop-servers!)
  (reset! servers {})
  nil)
