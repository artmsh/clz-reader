(ns cognitect.transit)

;; clz has no write-side transit implementation. clj-kondo's on-disk
;; incremental cache (clj-kondo.impl.cache) round-trips via transit/write, but
;; that path is only reached when :cache is truthy; passing :cache false skips
;; it entirely. The SHIPPED built-in analysis cache (clojure.core etc., under
;; clj_kondo/impl/cache/built_in/**.transit.json), however, is read
;; unconditionally regardless of :cache — so reader/read must actually work.
;; `reader` just captures the stream; `read` slurps it whole and decodes with
;; clz's real (cache-aware) transit-json parser.
(defn reader [in _fmt] in)

(defn read [rdr]
  (transit/parse (slurp rdr)))

(defn writer [_out _fmt]
  (throw (ex-info "clz: cognitect.transit/write is not supported" {})))

(defn write [_writer _data]
  (throw (ex-info "clz: cognitect.transit/write is not supported" {})))
