(in-package #:swank-lsp/tests)

;;;; Unit tests for the in-memory document store and the symbol /
;;;; prefix extraction helpers.

(in-suite document-suite)

(test store-and-lookup
  (swank-lsp:reset-document-store)
  (let ((d (swank-lsp::make-document
            :uri "file:///tmp/x.lisp"
            :text "hello"
            :version 1
            :language-id "lisp")))
    (swank-lsp::store-document d)
    (is (= 1 (swank-lsp:document-count)))
    (is (eq d (swank-lsp::lookup-document "file:///tmp/x.lisp")))
    (is (swank-lsp::remove-document "file:///tmp/x.lisp"))
    (is (= 0 (swank-lsp:document-count)))))

(test extract-symbol-at-basics
  ;; cursor on each char of "list"
  (let ((s "(list 1 2)"))
    (loop for off from 1 to 4 do
      (is (string= "list" (swank-lsp::extract-symbol-at s off))
          "off=~A" off))
    ;; cursor exactly at offset 5 (just past 't') still considered "at" the symbol
    (is (string= "list" (swank-lsp::extract-symbol-at s 5)))
    ;; cursor at the open paren
    (is (null (swank-lsp::extract-symbol-at s 0)))))

(test extract-symbol-package-qualified
  (let ((s "(swank-lsp:start-server)"))
    (is (string= "swank-lsp:start-server"
                 (swank-lsp::extract-symbol-at s 5)))
    (is (string= "swank-lsp:start-server"
                 (swank-lsp::extract-symbol-at s 15)))))

(test extract-prefix-at
  (let ((s "(forma"))
    ;; offset 6 is end of buffer; prefix is "forma"
    (is (string= "forma" (swank-lsp::extract-prefix-at s 6)))
    ;; offset 1 is just after the (
    (is (string= "" (swank-lsp::extract-prefix-at s 1)))))

(test parse-in-package-keyword
  (is (string-equal "MY-PKG"
                    (swank-lsp::parse-in-package "(in-package :my-pkg)"))))

(test parse-in-package-uninterned
  (is (string-equal "MY-PKG"
                    (swank-lsp::parse-in-package "(in-package #:my-pkg)"))))

(test parse-in-package-string
  (is (string= "FOO"
               (swank-lsp::parse-in-package "(in-package \"FOO\")"))))

(test parse-in-package-with-leading-comment-form
  ;; The simple scanner doesn't truly skip comments -- but if the
  ;; in-package is the first paren-form we hit, it should still find it.
  (is (string-equal "BAR"
                    (swank-lsp::parse-in-package
                     (format nil ";; preface~%(in-package :bar)")))))

(defun %doc-via-pipeline (uri text)
  "Build a document the way did-open does -- through the translator
pipeline -- so per-extension prefix translators apply."
  (swank-lsp::make-document
   :uri uri
   :buffer (swank-lsp::build-source-buffer-for uri text)
   :version 1
   :language-id "lisp"))

(test use-default-package-for-extension-falls-back
  ;; Per-extension default applies when the doc has no (in-package ...).
  (let ((swank-lsp::*default-package-for-extension* (make-hash-table :test 'equal))
        (swank-lsp::*byte-stream-translators*       (make-hash-table :test 'equal)))
    (swank-lsp:use-default-package-for-extension "elp" "mediaserver")
    (let ((doc (%doc-via-pipeline "file:///x/foo.elp" "(some-form 1 2)")))
      (is (string= "mediaserver"
                   (swank-lsp::current-package-for-document doc))))))

(test use-default-package-for-extension-accepts-leading-dot
  (let ((swank-lsp::*default-package-for-extension* (make-hash-table :test 'equal))
        (swank-lsp::*byte-stream-translators*       (make-hash-table :test 'equal)))
    (swank-lsp:use-default-package-for-extension ".ELP" "foo")
    (let ((doc (%doc-via-pipeline "file:///x/y.elp" "")))
      (is (string= "foo" (swank-lsp::current-package-for-document doc))))))

(test explicit-in-package-beats-extension-default
  ;; If the doc has (in-package ...), the per-extension default is ignored.
  (let ((swank-lsp::*default-package-for-extension* (make-hash-table :test 'equal))
        (swank-lsp::*byte-stream-translators*       (make-hash-table :test 'equal)))
    (swank-lsp:use-default-package-for-extension "elp" "mediaserver")
    (let ((doc (%doc-via-pipeline "file:///x/foo.elp" "(in-package :explicit-pkg)")))
      (is (string-equal "EXPLICIT-PKG"
                        (swank-lsp::current-package-for-document doc))))))

(test source-buffer-identity-roundtrip
  (let ((b (swank-lsp::make-source-buffer "hello")))
    (is (eq (swank-lsp::source-buffer-source-text b)
            (swank-lsp::source-buffer-doc-text b))
        "identity buffer shares one string")
    (is (= 3 (swank-lsp::doc-offset->source-byte b 3)))
    (is (= 4 (swank-lsp::source-byte->doc-offset b 4)))))

(test position-helpers-round-trip-through-prefix-translator
  ;; Use the prefix translator (use-default-package-for-extension) as a
  ;; stand-in for a real non-identity translator. Source-text is the
  ;; user's file; doc-text has "(in-package :tt-pkg)\n" prepended.
  ;; LSP coordinates live in source-text space; analysis lives in
  ;; doc-text space. The helpers must bridge the two cleanly.
  (let ((swank-lsp::*default-package-for-extension* (make-hash-table :test 'equal))
        (swank-lsp::*byte-stream-translators*       (make-hash-table :test 'equal)))
    (swank-lsp:use-default-package-for-extension "tt" "tt-pkg")
    (let* ((doc (%doc-via-pipeline "file:///x/a.tt" "(some-symbol)"))
           (prefix-len 21))  ; "(in-package :tt-pkg)\n"
      (is (string= "(some-symbol)"
                   (swank-lsp::source-buffer-source-text
                    (swank-lsp::document-buffer doc))))
      ;; Inbound: LSP {0,0} -> source byte 0 -> doc-offset 0+prefix-len.
      (is (eql prefix-len (swank-lsp::lsp-position->doc-offset doc 0 0)))
      ;; Inbound: LSP {0,1} -> source byte 1 ('s') -> doc-offset 22.
      (is (eql (1+ prefix-len) (swank-lsp::lsp-position->doc-offset doc 0 1)))
      ;; Outbound: doc-range covering 'some-symbol' (doc 22..33) maps
      ;; back to source bytes 1..12 -> LSP (0,1)..(0,12).
      (let ((range (swank-lsp::doc-range->lsp-range
                    doc (+ prefix-len 1) (+ prefix-len 12))))
        (is (hash-table-p range))
        (is (eql 0  (gethash "line"      (gethash "start" range))))
        (is (eql 1  (gethash "character" (gethash "start" range))))
        (is (eql 0  (gethash "line"      (gethash "end"   range))))
        (is (eql 12 (gethash "character" (gethash "end"   range)))))
      ;; Outbound: a range entirely inside the synthesized prefix has
      ;; no source counterpart -- NIL.
      (is (null (swank-lsp::doc-range->lsp-range doc 0 prefix-len))))))

(test source-buffer-prepend-maps-prefix-to-nil
  (let* ((base (swank-lsp::make-source-buffer "hi"))
         (p    (swank-lsp::source-buffer-prepend base "ABC")))
    (is (string= "ABChi" (swank-lsp::source-buffer-doc-text p)))
    (is (string= "hi"    (swank-lsp::source-buffer-source-text p)))
    (is (null (swank-lsp::doc-offset->source-byte p 0))
        "prefix byte 0 has no source counterpart")
    (is (null (swank-lsp::doc-offset->source-byte p 2))
        "prefix byte 2 has no source counterpart")
    (is (= 0 (swank-lsp::doc-offset->source-byte p 3))
        "doc byte just past prefix maps to source byte 0")
    (is (= 4 (swank-lsp::source-byte->doc-offset p 1))
        "source byte 1 shifts by prefix length")
    (is (= 5 (swank-lsp::source-byte->doc-offset p 2))
        "source end maps to doc end")))

(test register-byte-stream-translator-roundtrip
  ;; Translator contract: (source-buffer -> source-buffer). Re-emit a
  ;; new identity buffer whose doc-text has been case-folded. (Not
  ;; position-preserving in general -- char widths can change -- but
  ;; fine for ASCII like this test uses.)
  (let ((swank-lsp::*byte-stream-translators* (make-hash-table :test 'equal))
        (swank-lsp::*default-package-for-extension* (make-hash-table :test 'equal)))
    (swank-lsp:register-byte-stream-translator
     ".upper" (lambda (buffer)
                (swank-lsp::make-source-buffer
                 (string-upcase (swank-lsp::source-buffer-doc-text buffer)))))
    (let ((b (swank-lsp::build-source-buffer-for "file:///x/y.upper" "hello")))
      (is (string= "HELLO" (swank-lsp::source-buffer-doc-text b))))))

;;;; The public translator seam (MAKE-TRANSLATED-SOURCE-BUFFER). The
;;;; tests above only ever build identity or prepend buffers; these
;;;; cover the ELP-shaped case -- a translator carrying its own
;;;; non-trivial maps, including regions with no counterpart.

(defun %mini-elp-translator (buffer)
  "Stand-in for the real ELP translator. Source is \"hi <%(foo)%>\";
the extracted doc-text is just \"(foo)\", living at source chars 5..9.
Everything outside the <% %> is template literal with no doc image."
  (let ((source (swank-lsp::source-buffer-source-text buffer))
        (start 5) (end 10))
    (swank-lsp:make-translated-source-buffer
     source
     (subseq source start end)
     (lambda (doc-offset)
       (and (<= 0 doc-offset (- end start)) (+ start doc-offset)))
     (lambda (source-offset)
       (and (<= start source-offset) (< source-offset end)
            (- source-offset start))))))

(test translated-source-buffer-maps-both-directions
  (let ((b (%mini-elp-translator
            (swank-lsp::make-source-buffer "hi <%(foo)%>"))))
    (is (string= "(foo)" (swank-lsp::source-buffer-doc-text b)))
    (is (string= "hi <%(foo)%>" (swank-lsp::source-buffer-source-text b)))
    (is (= 5 (swank-lsp::doc-offset->source-byte b 0))
        "doc start lands at the open of the embedded form")
    (is (= 9 (swank-lsp::doc-offset->source-byte b 4)))
    (is (= 0 (swank-lsp::source-byte->doc-offset b 5)))
    (is (null (swank-lsp::source-byte->doc-offset b 0))
        "template literal before <% has no doc image")
    (is (null (swank-lsp::source-byte->doc-offset b 11))
        "template literal after %> has no doc image")))

(test translated-source-buffer-composes-with-prefix
  ;; The language translator runs first, the in-package prefix second
  ;; (see BUILD-SOURCE-BUFFER-FOR). The composed maps must account for
  ;; both hops -- this is the arrangement home-media-server uses.
  (let ((swank-lsp::*byte-stream-translators*       (make-hash-table :test 'equal))
        (swank-lsp::*default-package-for-extension* (make-hash-table :test 'equal)))
    (swank-lsp:register-byte-stream-translator "mini" #'%mini-elp-translator)
    (swank-lsp:use-default-package-for-extension "mini" "mini-pkg")
    (let* ((b (swank-lsp::build-source-buffer-for
               "file:///x/y.mini" "hi <%(foo)%>"))
           (prefix-len 23))  ; "(in-package :mini-pkg)\n"
      (is (string= "(in-package :mini-pkg)
(foo)" (swank-lsp::source-buffer-doc-text b)))
      (is (null (swank-lsp::doc-offset->source-byte b 0))
          "synthesized in-package prefix has no source counterpart")
      (is (= 5 (swank-lsp::doc-offset->source-byte b prefix-len))
          "past the prefix, doc maps through to the embedded form")
      (is (= prefix-len (swank-lsp::source-byte->doc-offset b 5))
          "source side of the embedded form shifts by the prefix"))))

