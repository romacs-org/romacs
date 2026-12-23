;;; read-property-keys.el --- scaling probe  -*- lexical-binding: t -*-

;; Reading a string whose one interval has N distinct properties: the
;; reader finds a repeated key by looking it up, not by comparing each
;; key with all before it.
(scaling-probe read-property-keys :n 2000 :k 4
  :setup (format "#(\"x\" 0 1 (%s 0))"
                 (mapconcat #'identity (scaling--names "scaling--read-key" n) " 0 "))
  :body (read it))
