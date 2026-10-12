(ns clojure.http)

;; `default-client-opts` and `client` live in src/clj/clz/core.clj — registered
;; eagerly under both `clojure.http/*` and the legacy bare `http/*` aliases
;; so evalWithCore-based tests can assert their shape without a (require)
;; round-trip.

;; Transport failures (refused connect, timeout, TLS) propagate as the
;; builtin's catchable "clojure.http/request: <reason>" string — never as a
;; returned map, which a caller reading :body cannot tell from a nil body (#346).
(defn- request-with-url [method url opts]
  (let [parsed   (clz.url/parse url)
        host     (:host parsed)
        proto    (:protocol parsed)
        use-tls? (= "https" proto)
        port     (or (:port parsed) (if use-tls? 443 80))
        base     (or (:path parsed) "/")
        query    (:query parsed)
        path     (if query (str base "?" query) base)
        headers  (or (:headers opts) {})
        body     (or (:body opts) "")]
    (clojure.http/request method host port path headers body use-tls?)))

(defn post [url opts]
  (request-with-url "POST" url opts))

(defn get [url opts]
  (request-with-url "GET" url opts))

(defn serve
  "Blocking accept loop: serves one request per iteration until the server is
   stopped via clojure.http/stop, then exits cleanly with nil. serve-once
   handles per-request errors internally (it writes 400/500 and returns), so a
   throw out of it is a lifecycle signal (server closed / accept failed) that
   ends the loop. Intended to run on its own thread."
  [server]
  (try
    (loop []
      (clojure.http/serve-once server)
      (recur))
    (catch Exception _ nil)))
