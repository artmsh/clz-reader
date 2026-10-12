;; clojure.main — top-level REPL entry point.
;; Ported from clojure/clojure with clz adaptations:
;;   - (catch :default e ...) → (catch Throwable e ...) (clz catch shim
;;     discards the Type symbol but requires an uppercase head)
;;   - ({:k v} k) map-as-fn literal lookups → (get {:k v} k) — clz does not
;;     yet support map literals in operator position
;;   - set! of *1/*2/*3/*e wrapped in an explicit (binding [*1 nil ...])
;;     frame inside `repl` so the rotation has a thread-local home

(ns clojure.main)

(def repl-requires
  '[[clojure.repl :refer [doc source]]
    [clojure.java.javadoc :refer [javadoc]]
    [clojure.pprint :refer [pprint]]])

(defn skip-whitespace
  "Skip whitespace characters on stream s. Returns :line-start, :stream-end,
   or :body to indicate the relative location of the next character on s.
   Interprets comma as whitespace and semicolon as line-ending comment."
  [s]
  (loop [c (read-char s)]
    (cond
      (nil? c) :stream-end
      (= c "\n") :line-start
      (= c ";") (do
                  (loop [c (read-char s)]
                    (cond
                      (nil? c) nil
                      (= c "\n") nil
                      :else (recur (read-char s))))
                  :line-start)
      (or (= c " ") (= c "\t") (= c "\r") (= c ",")) (recur (read-char s))
      :else (do (unread s c) :body))))

(defn skip-if-eol
  "If the next character on stream s is a newline, consume it; returns
   :line-start. If the stream is at EOF, returns :stream-end. Otherwise
   the character is unread and :body is returned."
  [s]
  (let [c (read-char s)]
    (cond
      (nil? c) :stream-end
      (= c "\n") :line-start
      :else (do (unread s c) :body))))

(defn repl-prompt
  "Default :prompt hook — build `<ns>=> ` from the current namespace.
   When *in* is a linenoise reader, update the reader's prompt cell so the
   next `linenoise(...)` call shows the fresh prompt (nothing is printed to
   *out*). Otherwise (string-reader / socket-reader / nil) print the prompt
   directly to *out* and flush."
  []
  (let [prompt-str (str (ns-name *ns*) "=> ")]
    (if (and *in* (clz/-linenoise-reader? *in*))
      (clz/-set-linenoise-prompt! *in* prompt-str)
      (do (print prompt-str) (flush)))))

(defn root-cause
  "Walk :cause chain; return the deepest non-nil exception map."
  [e]
  (loop [e e]
    (if-let [c (and (map? e) (:cause e))]
      (recur c)
      e)))

(defn repl-exception
  "Returns the exception to be passed to :caught. Identity for now;
   exists as a hook for Phase 5+ filtering / unwrapping."
  [e] e)

(defn- ex-class-name
  "JVM-style class name for a thrown clz value."
  [e]
  (cond
    (and (map? e) (= (:type e) :clz/ex-info)) "ExceptionInfo"
    (and (map? e) (:type e))                   (str (:type e))
    :else                                       "Throwable"))

(defn err->msg
  "JVM-style summary string for the :caught hook. Two lines:

       Execution error (<ClassName>).
       <message>

   The 'at <ns>/<eval-frame> (<file>:<line>:<col>)' part of JVM Clojure's
   summary is omitted — clz throws don't yet carry source location. The
   golden-transcript normalizer strips that segment from JVM output so the
   two converge after normalization."
  [e]
  (let [root (root-cause e)
        cls  (ex-class-name root)
        msg  (if (map? root)
               (or (:message root) (str root))
               (str root))]
    (str "Execution error (" cls ").\n" msg)))

(defn repl-caught
  "Default :caught hook — print exception message to *err* and flush."
  [e]
  (binding [*out* *err*]
    (println (err->msg e))
    (flush)))

(defn default-init       "Default :init hook — no-op." [])
(defn default-need-prompt "Default :need-prompt hook — always true." [] true)

(defn default-repl-read
  "Default :read used by clojure.main/repl when no override is provided.
   Returns request-prompt at line boundaries, request-exit at EOF, and
   otherwise the next form read from *in*."
  [request-prompt request-exit]
  (or (get {:line-start request-prompt :stream-end request-exit}
           (skip-whitespace *in*))
      (let [input (read {:read-cond :allow} *in*)]
        (skip-if-eol *in*)
        input)))

(defn repl
  "REPL driver. Options keyword/value pairs:
     :init        - fn run once before the loop (default no-op)
     :read        - fn [request-prompt request-exit] → form (default
                    default-repl-read)
     :eval        - fn [form] → value (default eval)
     :print       - fn [value] (default prn)
     :prompt      - fn called before each read (default repl-prompt)
     :flush       - fn called after each print (default flush)
     :need-prompt - fn → bool (default (constantly true))
     :caught      - fn [exception] (default repl-caught)
     :read-cond   - :allow | :preserve (default :allow — accepted, ignored)"
  [& options]
  (let [opts        (apply hash-map options)
        init        (or (get opts :init) default-init)
        read-fn     (or (get opts :read) default-repl-read)
        eval-fn     (or (get opts :eval) eval)
        print-fn    (or (get opts :print) prn)
        prompt-fn   (or (get opts :prompt) repl-prompt)
        flush-fn    (or (get opts :flush) flush)
        need-prompt (or (get opts :need-prompt) default-need-prompt)
        caught-fn   (or (get opts :caught) repl-caught)
        request-prompt (Object.)
        request-exit   (Object.)]
    (binding [*1 nil *2 nil *3 nil *e nil]
      (init)
      (loop []
        (when (need-prompt)
          (prompt-fn)
          (flush-fn))
        (let [input (try
                      (read-fn request-prompt request-exit)
                      (catch Throwable e
                        (caught-fn e)
                        request-prompt))]
          (cond
            (identical? input request-exit) nil
            (identical? input request-prompt) (recur)
            :else (do
                    (try
                      (let [v (eval-fn input)]
                        (set! *3 *2)
                        (set! *2 *1)
                        (set! *1 v)
                        (print-fn v)
                        (flush-fn))
                      (catch Throwable e
                        (set! *e e)
                        (caught-fn e)))
                    (recur))))))))
