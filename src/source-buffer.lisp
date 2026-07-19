(in-package #:swank-lsp)

;;;; source-buffer: in-memory representation of one file the editor
;;;; has open. Holds the raw source text (what the editor sees on
;;;; disk) plus a translated *doc-text* (what the analyzer / handlers
;;;; operate on) and the bidirectional position map between them.
;;;;
;;;; Today the only two translator shapes the codebase produces are
;;;; identity (for .lisp files) and prepend-prefix (for the
;;;; per-extension default-package hook -- see USE-DEFAULT-PACKAGE-FOR-EXTENSION).
;;;; The struct is general enough for ELP-style translators whose
;;;; doc-text contains synthesized regions with no source counterpart;
;;;; those land via REGISTER-BYTE-STREAM-TRANSLATOR.
;;;;
;;;; Position-map semantics:
;;;;   - doc-offset->source-byte: NIL for synthesized doc bytes
;;;;     (e.g. an injected prefix or ELP's lambda wrapper).
;;;;   - source-byte->doc-offset: NIL for source bytes that don't
;;;;     surface in doc-text (e.g. inside <%# comments %>).
;;;;
;;;; A translator is a function (SOURCE-BUFFER -> SOURCE-BUFFER) --
;;;; composition is funcall, identity is MAKE-SOURCE-BUFFER. The
;;;; document store holds the final, fully-composed source-buffer.

(defstruct (source-buffer (:conc-name source-buffer-)
                          (:constructor %make-source-buffer))
  (source-text "" :type string :read-only t)
  (doc-text    "" :type string :read-only t)
  ;; Position maps. Each is a function (INTEGER -> (OR INTEGER NULL))
  ;; mapping a valid offset in one coordinate space to its counterpart,
  ;; or NIL for offsets that don't surface in the other space.
  (doc->source #'identity :type function :read-only t)
  (source->doc #'identity :type function :read-only t))

(declaim (ftype (function (string) source-buffer) make-source-buffer))
(defun make-source-buffer (text)
  "Build an identity source-buffer where DOC-TEXT is EQ to SOURCE-TEXT
and both position maps are identity. The base of every translator
chain."
  (%make-source-buffer :source-text text :doc-text text
                       :doc->source #'identity
                       :source->doc #'identity))

(declaim (ftype (function (source-buffer) (integer 0 *)) source-buffer-length))
(defun source-buffer-length (buffer)
  "Length of the doc-text -- the space handlers and the analyzer
operate in."
  (length (source-buffer-doc-text buffer)))

(declaim (ftype (function (source-buffer integer) (or null integer))
                doc-offset->source-byte))
(defun doc-offset->source-byte (buffer offset)
  "Translate a doc-offset to the corresponding source-byte. Returns
NIL if OFFSET is inside a synthesized region with no source counterpart."
  (funcall (source-buffer-doc->source buffer) offset))

(declaim (ftype (function (source-buffer integer) (or null integer))
                source-byte->doc-offset))
(defun source-byte->doc-offset (buffer offset)
  "Translate a source-byte to the corresponding doc-offset. Returns
NIL if the byte doesn't surface in the doc text."
  (funcall (source-buffer-source->doc buffer) offset))

(declaim (ftype (function (string string function function) source-buffer)
                make-translated-source-buffer))
(defun make-translated-source-buffer (source-text doc-text doc->source source->doc)
  "Build a source-buffer for an embedded-language translator (see
REGISTER-BYTE-STREAM-TRANSLATOR). SOURCE-TEXT is the file as the editor
sees it; DOC-TEXT is the translated form handlers analyze.

DOC->SOURCE and SOURCE->DOC are functions (INTEGER -> (OR INTEGER NULL))
mapping between the two coordinate spaces, both in *character* offsets.
Return NIL from DOC->SOURCE for synthesized doc regions with no source
counterpart (ELP's lambda wrapper), and from SOURCE->DOC for source
that doesn't surface in the doc text (the insides of <%# … %>).

A translator whose upstream reports offsets in some other unit (bytes,
say) is responsible for converting before it gets here.

Maps are taken relative to SOURCE-TEXT, not to the doc-text of the
buffer handed to the translator. That matches how translators actually
run: BUILD-SOURCE-BUFFER-FOR applies the language translator to the
identity base buffer, where doc-text and source-text coincide. A
translator that wanted to compose on top of another translator's output
would need to compose the maps itself."
  (%make-source-buffer :source-text source-text
                       :doc-text doc-text
                       :doc->source doc->source
                       :source->doc source->doc))

(declaim (ftype (function (source-buffer string) source-buffer)
                source-buffer-prepend))
(defun source-buffer-prepend (buffer prefix)
  "Return a new source-buffer whose DOC-TEXT is PREFIX followed by
BUFFER's doc-text. SOURCE-TEXT is unchanged. Used to implement the
per-extension default-package translator (USE-DEFAULT-PACKAGE-FOR-EXTENSION):
the prepended bytes are synthesized -- doc->source returns NIL for
offsets inside PREFIX -- and source->doc shifts by (LENGTH PREFIX)."
  (let* ((plen (length prefix))
         (prev-d->s (source-buffer-doc->source buffer))
         (prev-s->d (source-buffer-source->doc buffer))
         (new-doc (concatenate 'string prefix (source-buffer-doc-text buffer))))
    (%make-source-buffer
     :source-text (source-buffer-source-text buffer)
     :doc-text new-doc
     :doc->source (lambda (offset)
                    (cond
                      ((< offset plen) nil)
                      (t (funcall prev-d->s (- offset plen)))))
     :source->doc (lambda (offset)
                    (let ((d (funcall prev-s->d offset)))
                      (and d (+ d plen)))))))
