;;; supertag-schema.el --- The fields a tag declares -*- lexical-binding: t; -*-
;; Commands: supertag-schema-edit.
;; Lisp entrypoints: supertag-schema-declaration, supertag-schema-fields,
;; supertag-schema-for-tag,
;; supertag-schema-rekey-tag.
;; Dependencies: cl-lib, seq, subr-x, supertag-core-persistence,
;; supertag-meta (field names), supertag-services-sync (the vault directory),
;; supertag-tag.

;;; Commentary:
;; A schema says which fields the notes of one tag usually carry, so that
;; Supertag can ask for them and complete them.  It is a data file beside
;; the notes, schemas/NAME.eld, read and never evaluated:
;;
;;   (:format 1
;;    :tag "TAG-ID"
;;    :fields ((:key "when"     :type datetime)
;;             (:key "how-long" :type text)
;;             (:key "project"  :type node :target-tag "Project")
;;             (:key "kind"     :type choice :values ("task" "note")
;;                              :default "task")))
;;
;; :tag is the tag's ID, which a rename keeps; a hand-written file may name
;; the tag instead.  The types are `text', `number', `date', `datetime',
;; `choice' and `node'.  `date' and `datetime' are written as active
;; timestamps, which the agenda shows; `:inactive t' writes [...] instead.
;; :default is written without asking; for a date it is what `org-read-date'
;; understands, such as "." or "+1w".
;;
;; A schema never decides what a field is.  Position does, see
;; `supertag-meta.el': a field no schema names is still a field.

;;; Code:

(require 'cl-lib)
(require 'seq)
(require 'subr-x)
(require 'supertag-core-persistence)
(require 'supertag-meta)
(require 'supertag-tag)
(require 'supertag-services-sync)

(declare-function supertag-git-sync-file-written "supertag-git" (file))

(defgroup supertag-schema nil
  "The fields tags declare."
  :group 'supertag)

(defcustom supertag-schema-directory nil
  "Directory where tag schemas are kept, one NAME.eld each.
Nil means `schemas/' under the sync directory, or under
`supertag-data-directory' when no sync directory is set."
  :type '(choice (const :tag "Beside the notes" nil) directory)
  :group 'supertag-schema)

(defconst supertag-schema-types '(text number date datetime choice node)
  "The types a declared field may have.")

(defconst supertag-schema--field-keys
  '(:key :type :values :default :target-tag :inactive)
  "The properties a field declaration may carry.")

;;; Files

(defun supertag-schema--directory ()
  "Return the directory schemas are kept in."
  (file-name-as-directory
   (expand-file-name
    (or supertag-schema-directory
        (expand-file-name
         "schemas"
         (or (car (supertag-sync--effective-directories))
             supertag-data-directory))))))

(defun supertag-schema--files ()
  "Return the schema files, sorted by name."
  (let ((directory (supertag-schema--directory)))
    (and (file-directory-p directory)
         (directory-files directory t "\\`[^.].*\\.eld\\'"))))

(defun supertag-schema--field-error (field)
  "Return what is wrong with the declaration FIELD, or nil."
  (if (not (and (proper-list-p field) (cl-evenp (length field))))
      (format "%S is not a property list" field)
    (let ((key (plist-get field :key))
          (type (plist-get field :type))
          (values (plist-get field :values))
          (default (plist-get field :default))
          (target (plist-get field :target-tag))
          (unknown (cl-loop for (name) on field by #'cddr
                            unless (memq name supertag-schema--field-keys)
                            return name)))
      (cond
       ((not (supertag-meta-key-p key)) (format "%S is not a field name" key))
       ((supertag-meta-drawer-key-p key)
        (format "%s is a key Org or Supertag reads itself; pick another name" key))
       (unknown (format "%s has the unknown property %S" key unknown))
       ((not (memq type supertag-schema-types))
        (format "%s has the unknown type %S" key type))
       ((and (eq type 'choice)
             (not (and values (proper-list-p values) (seq-every-p #'stringp values))))
        (format "%s is a choice without a list of :values" key))
       ((and values (not (eq type 'choice)))
        (format "%s has :values but is not a choice" key))
       ((and default (not (stringp default)))
        (format "the :default of %s is not a string" key))
       ((seq-find (lambda (value) (and value (not (supertag-meta-value-p value))))
                  (cons default values))
        (format "a value of %s is not one line without ` :: '" key))
       ((and default (eq type 'choice) (not (member default values)))
        (format "the :default of %s is not among its :values" key))
       ((and default (eq type 'node))
        (format "%s is a node and cannot have a :default" key))
       ((and target (not (and (eq type 'node) (stringp target))))
        (format "the :target-tag of %s needs the type node and a tag" key))))))

(defun supertag-schema--error (data)
  "Return what is wrong with the schema DATA, or nil."
  (cond
   ((not (and (proper-list-p data) (cl-evenp (length data))))
    "it does not hold a property list")
   ((not (eql (plist-get data :format) 1))
    (format "its format %S is not one this version reads" (plist-get data :format)))
   ((not (stringp (plist-get data :tag))) "it names no tag")
   ((not (proper-list-p (plist-get data :fields))) "its :fields are not a list")
   (t
    (or (seq-some #'supertag-schema--field-error (plist-get data :fields))
        (let (seen)
          (seq-some (lambda (field)
                      (let ((key (downcase (plist-get field :key))))
                        (if (member key seen)
                            (format "%s is declared twice" key)
                          (push key seen)
                          nil)))
                    (plist-get data :fields)))))))

(defun supertag-schema--read (file)
  "Return (:ok DATA) for the schema in FILE, or (:failed TEXT)."
  (condition-case err
      (with-temp-buffer
        (insert-file-contents file)
        (if (re-search-forward "^\\(?:<<<<<<<\\|>>>>>>>\\) " nil t)
            (list :failed "it has unresolved Git conflict markers")
          (goto-char (point-min))
          (let* ((data (read (current-buffer)))
                 (problem (supertag-schema--error data)))
            (if problem (list :failed problem) (list :ok data)))))
    (error (list :failed (format "it cannot be read (%s)" (error-message-string err))))))

(defvar supertag-schema--cache (make-hash-table :test 'equal)
  "File name to (STAMP . RESULT) of `supertag-schema--read'.")

(defun supertag-schema--load (file)
  "Return the schema in FILE, or nil when it is broken.
A file is read again when it changed; a broken one is reported then, once."
  (let* ((attributes (file-attributes file))
         (stamp (list (file-attribute-modification-time attributes)
                      (file-attribute-size attributes)))
         (known (gethash file supertag-schema--cache)))
    (unless (equal stamp (car known))
      (setq known (cons stamp (supertag-schema--read file)))
      (puthash file known supertag-schema--cache)
      (when (eq (cadr known) :failed)
        (message "Schema %s is ignored: %s"
                 (file-name-nondirectory file) (caddr known))))
    (and (eq (cadr known) :ok) (caddr known))))

;;; Lookup

(defun supertag-schema--names-tag-p (name tag-id)
  "Return non-nil when NAME, an ID or a tag's name, means TAG-ID."
  (or (equal name tag-id)
      (equal (ignore-errors (supertag-tag-resolve-occurrence name)) tag-id)))

(defun supertag-schema--file-for-tag (tag-id)
  "Return the file holding TAG-ID's schema, or nil."
  (seq-find (lambda (file)
              (when-let* ((data (supertag-schema--load file)))
                (supertag-schema--names-tag-p (plist-get data :tag) tag-id)))
            (supertag-schema--files)))

(defun supertag-schema-for-tag (tag-id)
  "Return the fields TAG-ID declares, or nil."
  (when-let* ((file (supertag-schema--file-for-tag tag-id)))
    (plist-get (supertag-schema--load file) :fields)))

(defun supertag-schema-fields (tag-ids)
  "Return the fields TAG-IDS declare together, in order, each key once.
Signal a `user-error' when two tags give one key different types."
  (let (fields)
    (dolist (tag-id tag-ids)
      (dolist (field (supertag-schema-for-tag tag-id))
        (let ((known (seq-find (lambda (other)
                                 (supertag-meta-key-equal-p
                                  (plist-get other :key) (plist-get field :key)))
                               fields)))
          (cond
           ((not known) (push field fields))
           ((not (eq (plist-get known :type) (plist-get field :type)))
            (user-error "Two tags of this note declare %s differently: %s and %s"
                        (plist-get field :key)
                        (plist-get known :type) (plist-get field :type)))))))
    (nreverse fields)))

(defun supertag-schema-declaration (tags key)
  "Return the first declaration of the field KEY among TAGS, or nil.
TAGS are tag IDs or names.  Two tags that disagree are not an error here:
a write needs to know where a value goes, not to settle its type."
  (seq-some (lambda (tag)
              (seq-find (lambda (field)
                          (supertag-meta-key-equal-p (plist-get field :key) key))
                        (supertag-schema-for-tag
                         (or (ignore-errors (supertag-tag-resolve-occurrence tag))
                             tag))))
            tags))

;;; Keeping

(defun supertag-schema-rekey-tag (old-id new-id)
  "Point every schema made for the Tag OLD-ID at NEW-ID.
Only the tag is rewritten; the rest of the file keeps its layout."
  (dolist (file (supertag-schema--files))
    (when (equal (plist-get (supertag-schema--load file) :tag) old-id)
      (with-temp-buffer
        (insert-file-contents file)
        (when (re-search-forward
               (concat ":tag[ \t\n]+\\(" (regexp-quote (prin1-to-string old-id)) "\\)")
               nil t)
          (replace-match (prin1-to-string new-id) t t nil 1)
          (let ((coding-system-for-write 'utf-8))
            (write-region nil nil file nil 'silent))))
      (supertag-schema--written file))))

(defun supertag-schema--written (file)
  "Let Git sync know that code wrote FILE."
  (when (and (bound-and-true-p supertag-git-sync-mode)
             (fboundp 'supertag-git-sync-file-written))
    (supertag-git-sync-file-written file)))

(defun supertag-schema--report ()
  "Say whether the schema just saved in this buffer can be used."
  (pcase (supertag-schema--read buffer-file-name)
    (`(:ok ,data)
     (message "Schema saved: %d fields" (length (plist-get data :fields))))
    (`(:failed ,problem)
     (message "Schema saved but ignored: %s" problem))))

(defun supertag-schema--new-file (tag-id)
  "Return an unused file name for the schema of TAG-ID."
  (let* ((name (replace-regexp-in-string
                "[/\\:*?\"<>|[:space:]]+" "-" (supertag-tag--name tag-id)))
         (directory (supertag-schema--directory))
         (file (expand-file-name (concat name ".eld") directory))
         (number 1))
    (while (file-exists-p file)
      (setq file (expand-file-name (format "%s-%d.eld" name (cl-incf number))
                                   directory)))
    file))

(defun supertag-schema--template (tag-id)
  "Return the text a new schema of TAG-ID starts from."
  (concat ";;; Fields of #" (supertag-tag--name tag-id)
          ".  Data: read, never evaluated.  -*- mode: lisp-data; coding: utf-8 -*-\n"
          ";; Types: text number date datetime choice node.  For example:\n"
          ";;   (:key \"when\" :type date)\n"
          ";;   (:key \"kind\" :type choice :values (\"task\" \"note\") :default \"task\")\n"
          ";;   (:key \"project\" :type node :target-tag \"Project\")\n"
          "(:format 1\n :tag " (prin1-to-string tag-id) "\n :fields (\n          ))\n"))

;;;###autoload
(defun supertag-schema-edit (tag-id)
  "Open the file declaring the fields of TAG-ID, starting one when needed.
Saving it says whether the declaration can be used."
  (interactive (list (supertag-ui-read-tag "Fields of tag: ")))
  (let* ((known (supertag-schema--file-for-tag tag-id))
         (broken (and (not known)
                      (let ((file (expand-file-name
                                   (concat (supertag-tag--name tag-id) ".eld")
                                   (supertag-schema--directory))))
                        (and (file-exists-p file)
                             (not (supertag-schema--load file))
                             file))))
         (file (or known broken (supertag-schema--new-file tag-id))))
    (make-directory (file-name-directory file) t)
    (find-file file)
    (unless (or known broken (> (buffer-size) 0))
      (insert (supertag-schema--template tag-id))
      (lisp-data-mode)
      (goto-char (point-max))
      (search-backward ":fields (")
      (goto-char (match-end 0)))
    (add-hook 'after-save-hook #'supertag-schema--report nil t)))

(provide 'supertag-schema)
;;; supertag-schema.el ends here
