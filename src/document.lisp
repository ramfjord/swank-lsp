(in-package #:swank-lsp)

;;;; In-memory document store keyed by URI.
;;;;
;;;; Phase 1 implements full-text didChange (textDocumentSync = 1).
;;;; Each STORE-DOCUMENT replaces the existing entry. Incremental sync
;;;; is a Phase 4 candidate; for typical dev usage on files small
;;;; enough to retype every keystroke, full-text is unproblematic.

(defstruct (document (:conc-name document-)
                     (:constructor %make-document))
  uri
  ;; SOURCE-BUFFER for this document -- holds source-text, the
  ;; (possibly translated) doc-text the analyzer sees, and the
  ;; bidirectional position map. Built from incoming text via
  ;; BUILD-SOURCE-BUFFER-FOR; see src/source-buffer.lisp.
  buffer
  version
  language-id
  ;; Cached line-starts vector over SOURCE-TEXT (not doc-text -- LSP
  ;; positions arrive in source coordinates, so every inbound /
  ;; outbound conversion wants source-text line-starts). Invalidated
  ;; whenever BUFFER changes. Built lazily by ENSURE-SOURCE-LINE-STARTS.
  (source-line-starts nil)
  ;; Cached cl-scope-resolver:analysis of doc-text. Invalidated on text
  ;; change (set to NIL in did-change-handler). Built lazily by
  ;; ENSURE-DOCUMENT-ANALYSIS so the first definition / references
  ;; query against a buffer pays for the walk and subsequent ones
  ;; reuse it. Co-located with BUFFER so the cache is correct by
  ;; construction: any code path that swaps BUFFER must nil this.
  (analysis nil))

(declaim (ftype (function (&key (:uri t) (:text t) (:buffer t)
                                (:version t) (:language-id t))
                          document)
                make-document))
(defun make-document (&key uri text buffer version language-id)
  "Construct a document. Pass exactly one of TEXT (identity buffer)
or BUFFER (already-built source-buffer)."
  (when (and text buffer)
    (error "make-document: pass either :TEXT or :BUFFER, not both"))
  (%make-document :uri uri
                  :buffer (or buffer (make-source-buffer (or text "")))
                  :version version
                  :language-id language-id))

(declaim (ftype (function (document) string) document-text))
(defun document-text (doc)
  "Doc-text the analyzer/handlers operate on. Pass-through to the
document's SOURCE-BUFFER. For .lisp files this is identical to the
on-disk text; for translated files (e.g. .elp) it is the translated form."
  (source-buffer-doc-text (document-buffer doc)))

(defun (setf document-text) (text doc)
  "Convenience setter for tests and code paths that don't yet manage
buffers directly: wraps TEXT in an identity source-buffer."
  (setf (document-buffer doc) (make-source-buffer text))
  text)

(defvar *document-store* (make-hash-table :test 'equal)
  "URI string -> DOCUMENT.")

;;;; Embedded-language translators
;;;;
;;;; A translator is a function (SOURCE-BUFFER -> SOURCE-BUFFER): it
;;;; consumes the previous buffer in the chain and returns one whose
;;;; DOC-TEXT is the translated form, with doc<->source maps composed
;;;; onto the input's. The pipeline starts from an identity buffer
;;;; built from the file's raw bytes; each registered translator
;;;; rewrites the doc-text further. The final source-buffer is what
;;;; the document store holds.
;;;;
;;;; The downstream pipeline (cl-scope-resolver, EXTRACT-SYMBOL-AT,
;;;; the indexer, handlers) operates on DOC-TEXT and remains unaware
;;;; of translation. Translation-aware code lives at the wire boundary
;;;; (position conversions, persisted index coordinates) -- not here.
;;;;
;;;; The public surface exposes two named hooks so callers don't have
;;;; to think about stack order:
;;;;   (1) REGISTER-BYTE-STREAM-TRANSLATOR for the language-shape
;;;;       translator (e.g. ELP turning a template into a lambda).
;;;;   (2) USE-DEFAULT-PACKAGE-FOR-EXTENSION for the per-extension
;;;;       default in-package, implemented as a built-in prefix
;;;;       translator (SOURCE-BUFFER-PREPEND of "(in-package :foo)\n").
;;;; BUILD-SOURCE-BUFFER-FOR composes them in the fixed order
;;;; "language then prefix" so the prefix translator sees the
;;;; language translator's already-translated doc-text.

(defvar *byte-stream-translators* (make-hash-table :test 'equal)
  "Filename-extension (lowercase, no dot) -> translator function.
Each translator is called as (TRANSLATOR SOURCE-BUFFER) and must
return a new SOURCE-BUFFER. Prefer REGISTER-BYTE-STREAM-TRANSLATOR
over direct hash mutation.")

(defvar *default-package-for-extension* (make-hash-table :test 'equal)
  "Filename-extension (lowercase, no dot) -> CL package name (string).
Used by BUILD-SOURCE-BUFFER-FOR to prepend an (in-package …) form to
the doc-text of files of that extension that have no own in-package.
Prefer USE-DEFAULT-PACKAGE-FOR-EXTENSION over direct mutation.")

(declaim (ftype (function (string) (or null string)) uri-extension))
(defun uri-extension (uri)
  "Lowercase filename extension of URI without the leading dot, or
NIL if URI has no extension. \"file:///x/y.LISP\" → \"lisp\"."
  (let ((dot (position #\. uri :from-end t)))
    (and dot (string-downcase (subseq uri (1+ dot))))))

(declaim (ftype (function (string) string) normalize-extension))
(defun normalize-extension (ext)
  "Accept extensions written with or without a leading dot, in any
case, and return the canonical form *BYTE-STREAM-TRANSLATORS* and
*DEFAULT-PACKAGE-FOR-EXTENSION* key on (lowercase, no dot)."
  (let ((s (string-downcase ext)))
    (if (and (plusp (length s)) (char= (char s 0) #\.))
        (subseq s 1)
        s)))

(defun register-byte-stream-translator (extension translator)
  "Register TRANSLATOR for files of EXTENSION (e.g. \"elp\" or
\".elp\"). TRANSLATOR is a function (SOURCE-BUFFER -> SOURCE-BUFFER):
it receives the current source-buffer (initially identity over the
file's raw bytes) and returns a new source-buffer whose DOC-TEXT is
the translated form, with composed doc<->source maps. Replaces any
prior registration for the same extension."
  (setf (gethash (normalize-extension extension) *byte-stream-translators*)
        translator))

(defun use-default-package-for-extension (extension package-name)
  "Tell swank-lsp that files of EXTENSION (e.g. \"elp\" or \".elp\")
should resolve symbols in PACKAGE-NAME by default. Implemented as a
prefix translator that prepends \"(in-package :PACKAGE-NAME)\" to
the doc-text -- but only when the file doesn't already have its own
in-package form. An explicit (in-package …) in the file still wins."
  (setf (gethash (normalize-extension extension)
                 *default-package-for-extension*)
        package-name))

(declaim (ftype (function ((or null string) (or null string)) source-buffer)
                build-source-buffer-for))
(defun build-source-buffer-for (uri text)
  "Compose the source-buffer for URI's TEXT. Starts from an identity
buffer over (OR TEXT \"\"); applies any registered language translator
for the URI's extension; then prepends an (in-package …) form if a
per-extension default is set AND the resulting doc-text has no own
in-package. Order is fixed -- language translator first, prefix
translator second -- so the prefix is added on top of translated
output."
  (let* ((ext       (and uri (uri-extension uri)))
         (lang-fn   (and ext (gethash ext *byte-stream-translators*)))
         (pkg       (and ext (gethash ext *default-package-for-extension*)))
         (buffer    (make-source-buffer (or text ""))))
    (when lang-fn
      (setf buffer (funcall lang-fn buffer)))
    (when (and pkg (not (parse-in-package (source-buffer-doc-text buffer))))
      (setf buffer (source-buffer-prepend
                    buffer (format nil "(in-package :~A)~%" pkg))))
    buffer))

(defvar *document-store-lock* (bordeaux-threads:make-lock "swank-lsp document store"))

(defun store-document (doc)
  "Insert or replace DOC keyed by its URI."
  (bordeaux-threads:with-lock-held (*document-store-lock*)
    (setf (gethash (document-uri doc) *document-store*) doc)))

(defun lookup-document (uri)
  "Return the DOCUMENT for URI, or NIL."
  (bordeaux-threads:with-lock-held (*document-store-lock*)
    (gethash uri *document-store*)))

(defun remove-document (uri)
  "Remove the DOCUMENT for URI from the store. Returns T if it existed."
  (bordeaux-threads:with-lock-held (*document-store-lock*)
    (let ((existed (gethash uri *document-store*)))
      (remhash uri *document-store*)
      (and existed t))))

(declaim (ftype (function () (integer 0 *)) document-count))
(defun document-count ()
  (bordeaux-threads:with-lock-held (*document-store-lock*)
    (hash-table-count *document-store*)))

(defun reset-document-store ()
  "Clear the document store. For tests."
  (bordeaux-threads:with-lock-held (*document-store-lock*)
    (clrhash *document-store*)))

(defun get-document (uri &key error-on-missing)
  "Public accessor -- looks up by URI. With ERROR-ON-MISSING, signals
SIMPLE-ERROR if not found. Otherwise returns NIL."
  (or (lookup-document uri)
      (and error-on-missing
           (error "No document tracked for URI ~A" uri))))

(defun ensure-source-line-starts (doc)
  "Build the line-starts vector over DOC's SOURCE-TEXT on demand,
cached on DOC. LSP positions live in source coordinates -- this is
the cache the position helpers consult."
  (or (document-source-line-starts doc)
      (setf (document-source-line-starts doc)
            (compute-line-starts
             (source-buffer-source-text (document-buffer doc))))))

;;;; Doc-aware position conversions
;;;;
;;;; LSP positions arrive in source coordinates (the editor only knows
;;;; the on-disk file). Analysis works in doc coordinates (the
;;;; translated text). These two helpers are the only place handlers
;;;; need to think about the boundary -- everything else stays in
;;;; doc-text space.

(defun lsp-position->doc-offset (doc line character
                                 &key (encoding *server-position-encoding*))
  "Convert LSP (LINE, CHARACTER), interpreted over DOC's SOURCE-TEXT,
to a doc-offset in DOC's DOC-TEXT. Returns NIL if the source position
doesn't surface in doc-text (e.g. inside a stripped comment)."
  (let* ((buffer (document-buffer doc))
         (source-text (source-buffer-source-text buffer))
         (line-starts (ensure-source-line-starts doc))
         (src-offset (lsp-position->char-offset
                      source-text line character
                      :encoding encoding :line-starts line-starts)))
    (source-byte->doc-offset buffer src-offset)))

(defun doc-range->lsp-range (doc start end
                             &key (encoding *server-position-encoding*))
  "Convert a doc-offset range [START, END] in DOC's DOC-TEXT to an
LSP Range in SOURCE-TEXT coordinates. Returns NIL if either endpoint
has no source counterpart (synthesized region)."
  (let* ((buffer (document-buffer doc))
         (source-text (source-buffer-source-text buffer))
         (line-starts (ensure-source-line-starts doc))
         (src-start (doc-offset->source-byte buffer start))
         (src-end   (doc-offset->source-byte buffer end)))
    (when (and src-start src-end)
      (char-range->lsp-range source-text src-start src-end
                             :encoding encoding :line-starts line-starts))))

;; ensure-document-analysis lives in indexer.lisp -- it uses the same
;; per-form in-package tracking the on-disk indexer does, so symbols
;; interned during analysis match what the SQLite index sees. document.lisp
;; just holds the cached slot.

;;;; Heuristics over document text -- used by handlers to extract a
;;;; symbol or completion prefix at a given character offset.

(declaim (ftype (function (t) boolean) symbol-char-p))
(defun symbol-char-p (c)
  "Conservative \"part of a Lisp symbol name\" predicate. Includes
characters commonly appearing in CL package-qualified symbols. Excludes
whitespace, parens, quote/quasiquote, comma, semicolon (comment),
backslash, and double-quote."
  (and (characterp c)
       (not (member c '(#\Space #\Tab #\Newline #\Return
                        #\( #\) #\' #\` #\, #\; #\\ #\")
                    :test #'char=))))

(declaim (ftype (function (string integer)
                          (values (or null string) &optional
                                  (or null fixnum) (or null fixnum)))
                extract-symbol-at))
(defun extract-symbol-at (text offset)
  "Return (VALUES SYMBOL-NAME START END) where SYMBOL-NAME is the
substring of TEXT containing the symbol at OFFSET, START is its
inclusive start offset, END is its exclusive end offset. If the
character at OFFSET is not part of a symbol, returns NIL.
A symbol that ends exactly at OFFSET (cursor-after-name) is still
considered to be \"at\" OFFSET -- hover/definition want this."
  (let ((len (length text)))
    (when (zerop len)
      (return-from extract-symbol-at nil))
    (let ((scan-pos (cond
                      ((and (< offset len)
                            (symbol-char-p (char text offset)))
                       offset)
                      ((and (> offset 0)
                            (symbol-char-p (char text (1- offset))))
                       (1- offset))
                      (t (return-from extract-symbol-at nil)))))
      (let ((start scan-pos)
            (end scan-pos))
        (loop while (and (> start 0)
                         (symbol-char-p (char text (1- start))))
              do (decf start))
        (loop while (and (< end len)
                         (symbol-char-p (char text end)))
              do (incf end))
        (if (= start end)
            nil
            (values (subseq text start end) start end))))))

(declaim (ftype (function (string integer) (values string fixnum &optional))
                extract-prefix-at))
(defun extract-prefix-at (text offset)
  "For completion: return the substring of TEXT immediately before
OFFSET that looks like a partial symbol. May be empty. Always returns
a string and the start offset of the prefix."
  (let ((start offset))
    (loop while (and (> start 0)
                     (symbol-char-p (char text (1- start))))
          do (decf start))
    (values (subseq text start offset) start)))

;;;; Default package selection
;;;;
;;;; When swank takes a "package name" argument, we want to give it
;;;; something sensible. Phase 2 may parse the buffer for an
;;;; (in-package ...) form; for Phase 1 we return :CL-USER unless one of
;;;; the document's first ~20 lines has a recognizable in-package form.

(declaim (ftype (function ((or null document)) string)
                current-package-for-document))
(defun current-package-for-document (doc)
  "Best-effort package name for DOC. Returns a string suitable for
swank's PACKAGE arg.

Reads from DOC's doc-text. The per-extension default-package, when
set, has been baked in by BUILD-SOURCE-BUFFER-FOR as a prepended
(in-package …) -- so parsing doc-text covers both the explicit-form
case and the per-extension-default case. Falls back to \"CL-USER\"."
  (let* ((text (and doc (document-text doc)))
         (parsed (and text (parse-in-package text))))
    (or parsed "CL-USER")))

(defun parse-in-package (text)
  "Scan TEXT for the first (in-package ...) form near the top. Returns
the package name as a string, or NIL. Conservative: only recognizes
(in-package :NAME) and (in-package #:NAME) and (in-package \"NAME\")."
  (let ((scan-start 0)
        (limit (min (length text) 4096)))
    (loop while (< scan-start limit) do
      (let ((open (position #\( text :start scan-start :end limit)))
        (unless open (return-from parse-in-package nil))
        (let ((after-open (1+ open)))
          (multiple-value-bind (head head-end)
              (read-symbolish text after-open limit)
            (cond
              ((and head (string-equal head "in-package"))
               (let ((arg-start (skip-ws text head-end limit)))
                 (return-from parse-in-package
                   (parse-in-package-arg text arg-start limit))))
              (t (setf scan-start (1+ open))))))))))

(defun skip-ws (text start limit)
  (loop while (and (< start limit)
                   (let ((c (char text start)))
                     (or (char= c #\Space) (char= c #\Tab)
                         (char= c #\Newline) (char= c #\Return))))
        do (incf start))
  start)

(defun read-symbolish (text start limit)
  "Read what looks like a leading symbol name at START. Returns
(VALUES NAME END) or (VALUES NIL START) on failure."
  (let ((p start))
    (loop while (and (< p limit) (symbol-char-p (char text p)))
          do (incf p))
    (if (= p start)
        (values nil start)
        (values (subseq text start p) p))))

(defun parse-in-package-arg (text start limit)
  (when (>= start limit) (return-from parse-in-package-arg nil))
  (let ((c (char text start)))
    (cond
      ((char= c #\:)
       (multiple-value-bind (name end) (read-symbolish text (1+ start) limit)
         (declare (ignore end))
         name))
      ((and (char= c #\#)
            (< (1+ start) limit)
            (char= (char text (1+ start)) #\:))
       (multiple-value-bind (name end) (read-symbolish text (+ start 2) limit)
         (declare (ignore end))
         name))
      ((char= c #\")
       (let ((end (position #\" text :start (1+ start) :end limit)))
         (when end (subseq text (1+ start) end))))
      (t
       (multiple-value-bind (name end) (read-symbolish text start limit)
         (declare (ignore end))
         name)))))
