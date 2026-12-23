;;; supertag-fields.el --- Filling in a note's fields -*- lexical-binding: t; -*-
;; Commands: supertag-fields-fill, supertag-fields-mode,
;; supertag-fields-migrate-preview, supertag-fields-migrate-apply,
;; supertag-fields-move-stray-to-block.
;; Lisp entrypoints: supertag-fields-completion-at-point,
;; supertag-fields-follow-completion-mode, supertag-fields-stray-for-node.
;; Dependencies: cl-lib, org, org-element, org-list, seq, subr-x,
;; supertag-core-store, supertag-link, supertag-meta, supertag-property
;; (the tags of a heading), supertag-schema, supertag-service-org,
;; supertag-tag; optional Corfu shows the candidates.

;;; Commentary:
;; Two ways to write the fields a note's tags declare (`supertag-schema.el')
;; into its field block (`supertag-meta.el'):
;;
;; - Being asked.  Putting a tag on a heading by typing it asks for the
;;   fields that tag declares and the note does not have.  Empty input skips
;;   a field and `C-g' stops; what was answered is written, in one edit.
;;   `supertag-fields-fill' does the same for any heading.
;; - Typing.  On a `- ' line in the field block completion offers the
;;   declared keys not yet written, and after `:: ' the values of the key's
;;   type.  Every other line is left to the other completions.
;;
;; Whether a line is in the block is decided from the text, not from Org's
;; parse: a list is descriptive only once its first item has a `::', so the
;; line being typed often hides the block from the parser.

;;; Code:

(require 'cl-lib)
(require 'org)
(require 'org-element)
(require 'org-list)
(require 'seq)
(require 'subr-x)
(require 'supertag-core-store)
(require 'supertag-link)
(require 'supertag-meta)
(require 'supertag-property)
(require 'supertag-schema)
(require 'supertag-service-org)
(require 'supertag-tag)

(defvar corfu-mode)
(defvar org-time-was-given)

(defgroup supertag-fields nil
  "Filling in the fields of notes."
  :group 'supertag)

(defcustom supertag-fields-after-tag 'ask
  "What happens to the fields a tag declares when typing puts it on a heading.
`ask'     ask for each field the note lacks, in the minibuffer
`insert'  write the fields it lacks with empty values, to fill in place
nil       nothing; `supertag-fields-fill' still asks"
  :type '(choice (const :tag "Ask for each" ask)
                 (const :tag "Insert them empty" insert)
                 (const :tag "Nothing" nil))
  :group 'supertag-fields)

(defcustom supertag-fields-ask-delay 0.8
  "Idle seconds before asking after a tag ended by a space.
There you may still be typing the title, and the question would take the
next keys.  A tag chosen from completion asks at once."
  :type 'number :group 'supertag-fields)

(defcustom supertag-fields-promote-on-tag 'schema
  "When typing `#tag' on a body line or list item turns it into a heading.
`schema'  when the tag declares fields
`all'     for any registered tag
nil       never; the tag attaches to the containing heading"
  :type '(choice (const :tag "Tags with declared fields" schema)
                 (const :tag "Any registered tag" all)
                 (const :tag "Never" nil))
  :group 'supertag-fields)

(defconst supertag-fields--skip "[Skip]"
  "The row that leaves a field out.")

(defconst supertag-fields--pick-date "Pick a date…"
  "The row that opens Org's date prompt.")

;;; The heading at point

(defun supertag-fields--tag-ids ()
  "Return the IDs of the tags on the heading at point."
  (delete-dups
   (delq nil
         (mapcar (lambda (tag)
                   (if (supertag-tag-get tag)
                       tag
                     (ignore-errors (supertag-tag-resolve-occurrence tag))))
                 (supertag-property--heading-tags)))))

(defun supertag-fields--find (key fields)
  "Return the declaration of KEY among FIELDS, or nil."
  (seq-find (lambda (field) (supertag-meta-key-equal-p key (plist-get field :key)))
            fields))

(defun supertag-fields--missing (fields)
  "Return those of FIELDS the heading at point has no value for.
A value still in the property drawer counts: it is what every reader sees."
  (seq-filter (lambda (field)
                (string-blank-p (or (supertag-service-org-value-at-point
                                     (upcase (plist-get field :key)))
                                    "")))
              fields))

;;; Values

(defun supertag-fields--timestamp (text field)
  "Return TEXT, YYYY-MM-DD with an optional HH:MM, as FIELD's timestamp."
  (format-time-string
   (org-time-stamp-format (and (string-match-p " [0-9]" text) t)
                          (plist-get field :inactive))
   (org-time-string-to-time text)))

(defun supertag-fields--read-date (prompt field &optional initial)
  "Ask with PROMPT for FIELD's date and return its timestamp, or nil if empty.
INITIAL is text to start from."
  (let* ((org-time-was-given nil)
         (org-read-date-final-answer nil)
         (text (org-read-date nil nil nil prompt nil initial))
         (answer (string-trim (or org-read-date-final-answer ""))))
    ;; `org-read-date' turns empty input into today.  Without its calendar it
    ;; even answers with today's date, so only `.' means today there.
    (unless (or (string-empty-p answer)
                (and (not org-read-date-popup-calendar)
                     (equal answer (format-time-string "%Y-%m-%d"))))
      (supertag-fields--timestamp text field))))

(defun supertag-fields--default (field)
  "Return FIELD's declared default as the text to write, or nil."
  (when-let* ((default (plist-get field :default)))
    (if (memq (plist-get field :type) '(date datetime))
        (let ((org-time-was-given nil))
          (supertag-fields--timestamp (org-read-date nil nil default) field))
      default)))

(defun supertag-fields--link (node-id title)
  "Return an Org link to NODE-ID shown as TITLE.
Org would end the field's key at a ` :: ' in TITLE, so it becomes `: '."
  (org-link-make-string (concat "id:" node-id)
                        (replace-regexp-in-string "[ \t]+::\\([ \t]\\|\\'\\)" ":\\1" title)))

(defun supertag-fields--template (target-tag)
  "Return the creation preset for a new node carrying TARGET-TAG.
A preset that already has the tag is used as it is; otherwise the tag is
added to the one chosen.  Nothing is asked when there is no choice."
  (let* ((target (and target-tag
                      (or (and (supertag-tag-get target-tag) target-tag)
                          (supertag-tag-resolve-occurrence target-tag)
                          (supertag-tag-ensure-path target-tag))))
         (presets (supertag-template-list))
         (fitting (and target
                       (seq-filter
                        (lambda (preset)
                          (seq-some (lambda (tag)
                                      (equal target (supertag-tag-resolve-occurrence tag)))
                                    (plist-get preset :tags)))
                        presets)))
         (supertag-creation-templates (or fitting presets))
         (preset (if (cdr supertag-creation-templates)
                     (supertag-template-read)
                   (car supertag-creation-templates))))
    (if (or fitting (not target))
        preset
      (plist-put (copy-sequence preset) :tags
                 (append (plist-get preset :tags)
                         (list (supertag-sanitize-tag-name
                                (supertag-tag--name target))))))))

(defun supertag-fields--create-node (title field)
  "Create a node TITLE that FIELD can point at and return a link to it."
  (supertag-fields--link
   (supertag-reference--create-target
    title (supertag-fields--template (plist-get field :target-tag)))
   title))

(defun supertag-fields--node-rows (field exclude-id)
  "Return completion rows of the nodes FIELD may point at, without EXCLUDE-ID."
  (let ((rows (supertag-reference--candidate-strings exclude-id))
        (target (plist-get field :target-tag)))
    (if (not target)
        rows
      (let ((fitting (make-hash-table :test 'equal)))
        (dolist (entry (supertag-find-nodes-by-tag target t))
          (puthash (car entry) t fitting))
        (seq-filter (lambda (row)
                      (gethash (get-text-property 0 'supertag-reference-node-id row)
                               fitting))
                    rows)))))

;;; Asking

(defun supertag-fields--choose (prompt rows require-match)
  "Read one of ROWS with PROMPT, nil for none.  REQUIRE-MATCH as usual.
The skip row comes first and is the default, so a bare RET skips whether or
not the completion UI preselects a candidate."
  (let ((answer (completing-read
                 prompt
                 (supertag-property--table (cons supertag-fields--skip rows))
                 nil require-match nil nil supertag-fields--skip)))
    (unless (member answer (list "" supertag-fields--skip))
      answer)))

(defun supertag-fields--ask-node (prompt field)
  "Ask with PROMPT for the node FIELD points at; return a link, or nil.
A title no node has creates one, once confirmed."
  (let ((rows (supertag-fields--node-rows field (org-entry-get nil "ID")))
        link done)
    (while (not done)
      (let* ((answer (supertag-fields--choose prompt rows nil))
             (row (and answer (seq-find (lambda (row) (string= row answer)) rows)))
             (title (and answer (supertag-reference--normalize-title answer)))
             (known (and title (not row)
                         (supertag-reference-service-find-by-term title))))
        (cond
         ((not answer) (setq done t))
         (row (setq done t
                    link (supertag-fields--link
                          (get-text-property 0 'supertag-reference-node-id row)
                          (get-text-property 0 'supertag-reference-title row))))
         (known (setq done t
                      link (supertag-fields--link (plist-get known :node-id)
                                                  (plist-get known :title))))
         ((string-empty-p title))
         ((y-or-n-p (format "Create \"%s\"%s? " title
                            (if-let* ((tag (plist-get field :target-tag)))
                                (concat " #" tag) "")))
          (setq done t link (supertag-fields--create-node title field))))))
    link))

(defun supertag-fields--ask (field label)
  "Ask for FIELD's value, LABEL before its name.  Return its text, or nil."
  (let ((prompt (format "%s%s (empty skips): " label (plist-get field :key))))
    (pcase (plist-get field :type)
      ('choice (supertag-fields--choose prompt (plist-get field :values) t))
      ('node (supertag-fields--ask-node prompt field))
      ((or 'date 'datetime)
       (supertag-fields--read-date
        (format "%s%s (. is today, empty skips)" label (plist-get field :key)) field))
      (type
       (let ((text (string-trim (read-string prompt))))
         (while (and (eq type 'number) (not (string-empty-p text))
                     (not (string-match-p "\\`[-+]?[0-9]*\\.?[0-9]+\\'" text)))
           (setq text (string-trim (read-string (concat "A number.  " prompt) text))))
         (while (not (supertag-meta-value-p text))
           (setq text (string-trim (read-string (concat "Without ` :: '.  " prompt) text))))
         (unless (string-empty-p text) text))))))

(defun supertag-fields--write (pairs)
  "Write PAIRS, ((KEY . VALUE) ...), into the heading at point, in one edit.
A node is saved and projected; a heading Supertag does not know, or one in
a capture draft, only changes in its buffer."
  (let ((id (org-entry-get nil "ID")))
    (cond
     ((null pairs))
     ((and id (supertag-node-get id) (not (supertag-service-org--capture-draft-p)))
      (supertag-service-org-set-metas id pairs))
     (t (pcase-dolist (`(,key . ,value) pairs)
          (supertag-meta-set-at-point key value))))))

(defun supertag-fields--fill (marker fields)
  "Ask for those of FIELDS missing at the heading MARKER and write them.
A default is written without asking.  Quitting keeps what came before it.
Return the number of fields written."
  (with-current-buffer (marker-buffer marker)
    (save-excursion
      (goto-char marker)
      (let* ((missing (supertag-fields--missing fields))
             (total (seq-count (lambda (field) (not (plist-get field :default)))
                               missing))
             (number 0)
             pairs)
        (condition-case nil
            (dolist (field missing)
              (when-let* ((value
                           (or (supertag-fields--default field)
                               (supertag-fields--ask
                                field (if (> total 1)
                                          (format "[%d/%d] " (cl-incf number) total)
                                        "")))))
                (push (cons (plist-get field :key) value) pairs)))
          (quit nil))
        (goto-char marker)
        (supertag-fields--write (nreverse pairs))
        (length pairs)))))

(defun supertag-fields--insert-empty (marker fields)
  "Write those of FIELDS the heading MARKER lacks, empty or with their default."
  (with-current-buffer (marker-buffer marker)
    (save-excursion
      (goto-char marker)
      (supertag-fields--write
       (cl-loop for field in (supertag-fields--missing fields)
                for value = (or (supertag-fields--default field) "")
                collect (cons (plist-get field :key) value))))))

(defun supertag-fields--heading-marker ()
  "Return a marker at the heading containing point."
  (save-excursion
    (org-back-to-heading t)
    (point-marker)))

;;;###autoload
(defun supertag-fields-fill ()
  "Ask for the fields this note's tags declare and it has no value for.
Empty input skips a field; `C-g' stops and keeps the answers given."
  (interactive)
  (unless (derived-mode-p 'org-mode)
    (user-error "Fields are filled in at an Org heading"))
  (when (org-before-first-heading-p)
    (user-error "Point must be inside an Org heading"))
  (barf-if-buffer-read-only)
  (let ((fields (supertag-schema-fields (supertag-fields--tag-ids)))
        (marker (supertag-fields--heading-marker)))
    (unwind-protect
        (cond
         ((not fields)
          (user-error "No tag here declares fields; M-x supertag-schema-edit does that"))
         ((not (save-excursion (goto-char marker) (supertag-fields--missing fields)))
          (message "Every declared field has a value"))
         (t (supertag-fields--fill marker fields)))
      (set-marker marker nil))))

;;; Promoting a body line or list item on `#tag'

(defconst supertag-fields--bullet-regexp "[ \t]*[-+][ \t]"
  "Match the start of a list item that can be a field.")

(defconst supertag-fields--promotable-element-types
  '(paragraph item plain-list section headline org-data)
  "Org element types allowed along the lineage of a promotable line.")

(defconst supertag-fields--line-prefix-regexp
  "\\`\\([ \t]*\\)\\(?:\\([-+]\\|[0-9]+[.)]\\|\\*\\)[ \t]+\\(?:\\(\\[[ X-]\\]\\)[ \t]+\\)?\\)?"
  "Match leading indent, optional list bullet and optional checkbox on a line.")

(defun supertag-fields--in-field-block-p ()
  "Return non-nil when point is on or nested inside the heading's field block."
  (and (not (org-before-first-heading-p))
       (or (save-excursion
             (forward-line 0)
             (and (looking-at-p (concat supertag-fields--bullet-regexp
                                        "+.+[ \t]+::\\(?:[ \t]\\|$\\)"))
                  (car (supertag-fields--block-lines))))
           (let ((el (org-element-at-point))
                 (found nil))
             (while (and el (not found))
               (when (and (eq (org-element-type el) 'item)
                          (org-element-property :tag el))
                 (save-excursion
                   (goto-char (org-element-property :begin el))
                   (when (car (supertag-fields--block-lines))
                     (setq found t))))
               (setq el (org-element-property :parent el)))
             found))))

(defun supertag-fields--promotable-element-p ()
  "Return non-nil when point is on plain prose or an ordinary list item."
  (save-excursion
    (forward-line 0)
    (and (not (org-at-heading-p))
         (not (looking-at-p "[ \t]*$"))
         (not (supertag-fields--in-field-block-p))
         (let ((el (org-element-at-point))
               (ok t))
           (when (memq (org-element-type el) '(paragraph item plain-list))
             (while (and el ok)
               (unless (memq (org-element-type el)
                             supertag-fields--promotable-element-types)
                 (setq ok nil))
               (setq el (org-element-property :parent el)))
             ok)))))

(defun supertag-fields--clean-link-title (text)
  "Return TEXT ready as a link title: inline tags stripped, links flattened."
  (let* ((plain (org-link-display-format text))
         (without-tags
          (replace-regexp-in-string
           (concat "\\(" supertag-inline-tag-boundary-char-regexp "\\|\\`\\)"
                   "[#＃]" supertag-inline-tag-name-inner-regexp
                   supertag-inline-tag-name-last-regexp)
           "\\1" plain)))
    (string-trim (replace-regexp-in-string "[ \t]+" " " without-tags))))

(defun supertag-fields--dedent-block (text)
  "Remove common leading indentation from non-blank lines in TEXT."
  (let* ((lines (split-string text "\n"))
         (indents (cl-loop for line in lines
                           unless (string-blank-p line)
                           collect (progn (string-match "\\`[ \t]*" line)
                                          (length (match-string 0 line)))))
         (common (if indents (apply #'min indents) 0)))
    (if (zerop common)
        text
      (mapconcat (lambda (line)
                   (if (and (>= (length line) common)
                            (not (string-blank-p line)))
                       (substring line common)
                     line))
                 lines "\n"))))

(defun supertag-fields--checkbox-todo (checkbox)
  "Return the Org TODO keyword prefix for CHECKBOX, or the empty string."
  (pcase checkbox
    ((or "[ ]" "[-]") "TODO ")
    ("[X]" "DONE ")
    (_ "")))

(defun supertag-fields--item-content-end (line-beg line-end section-end)
  "Return the end of the item starting at LINE-BEG, without trailing blanks.
For a non-list line return LINE-END.  Never pass SECTION-END."
  (save-excursion
    (goto-char line-beg)
    (if (not (org-at-item-p))
        line-end
      (let ((raw-end (min section-end
                          (org-list-get-item-end line-beg (org-list-struct)))))
        (goto-char raw-end)
        (skip-chars-backward " \t\n")
        (end-of-line)
        (max line-end (min section-end (point)))))))

(defun supertag-fields--promote-line (tag-id tag-beg tag-end _source)
  "Promote the body line or list item holding TAG-BEG..TAG-END to a heading.
Runs on `supertag-completion-before-tag-record-functions' for TAG-ID.
At the end of a section the line becomes a heading in place; when sibling
text follows before the next heading, the new subheading is appended to the
enclosing subtree and an `id:' link stays in place."
  (when (and supertag-fields-promote-on-tag
             (or (eq supertag-fields-promote-on-tag 'all)
                 (supertag-schema-for-tag tag-id))
             (supertag-fields--promotable-element-p))
    (let* ((line-beg (line-beginning-position))
           (line-end (line-end-position))
           (after-tag (buffer-substring-no-properties tag-end line-end)))
      (when (and (>= tag-beg line-beg) (<= tag-end line-end)
                 (string-blank-p after-tag))
        (let* ((line-text (buffer-substring-no-properties line-beg line-end))
               (_ (string-match supertag-fields--line-prefix-regexp line-text))
               (indent (match-string 1 line-text))
               (bullet (match-string 2 line-text))
               (checkbox (match-string 3 line-text))
               (body-beg (+ line-beg (match-end 0)))
               (before-tag (if (< body-beg tag-beg)
                               (buffer-substring-no-properties body-beg tag-beg)
                             ""))
               (clean-title (supertag-fields--clean-link-title before-tag)))
          (unless (string-blank-p clean-title)
            (let* ((before-first (org-before-first-heading-p))
                   (parent-id (if before-first
                                  (save-excursion
                                    (goto-char (point-min))
                                    (org-id-get))
                                (save-excursion
                                  (org-back-to-heading t)
                                  (org-id-get))))
                   (level (if before-first 1 (1+ (org-current-level))))
                   (heading-prefix (concat (make-string level ?*) " "
                                           (supertag-fields--checkbox-todo checkbox)))
                   (section-end (save-excursion
                                  (goto-char line-end)
                                  (if (outline-next-heading) (point) (point-max))))
                   (item-end (supertag-fields--item-content-end
                              line-beg line-end section-end))
                   (has-trailing (save-excursion
                                   (goto-char item-end)
                                   (skip-chars-forward " \t\n" section-end)
                                   (< (point) section-end))))
              (if (not has-trailing)
                  ;; End of section: promote in place without swallowing text.
                  (progn
                    (when (> item-end line-end)
                      (let ((dedented (supertag-fields--dedent-block
                                       (buffer-substring-no-properties
                                        (1+ line-end) item-end))))
                        (save-excursion
                          (delete-region (1+ line-end) item-end)
                          (goto-char (1+ line-end))
                          (insert dedented))))
                    (save-excursion
                      (delete-region line-beg body-beg)
                      (goto-char line-beg)
                      (insert heading-prefix))
                    (list :refresh-node-id parent-id))
                ;; Middle of section: append subheading and leave an id: link.
                (let* ((new-id (supertag-node-identity-new))
                       (heading-text (buffer-substring-no-properties body-beg line-end))
                       (child-body (when (> item-end line-end)
                                     (supertag-fields--dedent-block
                                      (buffer-substring-no-properties
                                       (1+ line-end) item-end))))
                       (link-prefix (if bullet (concat indent bullet " ") indent))
                       (link-text (concat link-prefix
                                          (org-link-make-string
                                           (concat "id:" new-id) clean-title)))
                       (insert-marker
                        (save-excursion
                          (if before-first
                              (progn
                                (goto-char line-beg)
                                (copy-marker (if (outline-next-heading)
                                                 (point)
                                               (point-max))))
                            (org-back-to-heading t)
                            (org-end-of-subtree t t)
                            (copy-marker (point)))))
                       target-point)
                  (unwind-protect
                      (progn
                        (delete-region line-beg item-end)
                        (goto-char line-beg)
                        (insert link-text)
                        (push-mark (point) t)
                        (goto-char insert-marker)
                        (skip-chars-backward " \t\n")
                        (unless (bolp) (insert "\n"))
                        (insert heading-prefix heading-text)
                        (setq target-point (copy-marker (point)))
                        (insert "\n:PROPERTIES:\n:ID:       " new-id "\n:END:")
                        (when child-body
                          (insert "\n" child-body))
                        (unless (looking-at-p "\n")
                          (insert "\n"))
                        (goto-char target-point)
                        (when (fboundp 'org-reveal)
                          (org-reveal)))
                    (set-marker insert-marker nil))
                  (list :point target-point :refresh-node-id parent-id))))))))))

;;; After a tag

(defvar supertag-fields--pending nil
  "(TIMER MARKER TAG-IDS) of the heading about to be asked about, or nil.")

(defun supertag-fields--at-pending-p (marker)
  "Return non-nil when the user is still at the heading MARKER."
  (and (eq (window-buffer (selected-window)) (marker-buffer marker))
       (with-current-buffer (marker-buffer marker)
         (and (not (org-before-first-heading-p))
              (= marker (supertag-fields--heading-marker))))))

(defun supertag-fields--wait-again ()
  "Run `supertag-fields--run-pending' at the next pause, not in this one."
  (let ((timer (timer-create)))
    (timer-set-function timer #'supertag-fields--run-pending)
    (timer-set-idle-time timer supertag-fields-ask-delay)
    ;; `run-with-idle-timer' would fire at once, Emacs being idle now.
    (timer-activate-when-idle timer)
    (setcar supertag-fields--pending timer)))

(defun supertag-fields--run-pending ()
  "Handle the heading `supertag-fields--pending' names, if it still applies.
While a completion popup or the minibuffer is open the question waits for
the next pause; once the user is in another buffer or heading it is dropped."
  (pcase supertag-fields--pending
    (`(,_timer ,marker ,tag-ids)
     (if (and (eq supertag-fields-after-tag 'ask)
              (buffer-live-p (marker-buffer marker))
              (or completion-in-region-mode (> (minibuffer-depth) 0)))
         (supertag-fields--wait-again)
       (setq supertag-fields--pending nil)
       (unwind-protect
           (when (buffer-live-p (marker-buffer marker))
             (condition-case err
                 (let ((fields (supertag-schema-fields tag-ids)))
                   (cond
                    ((eq supertag-fields-after-tag 'insert)
                     (supertag-fields--insert-empty marker fields))
                    ((supertag-fields--at-pending-p marker)
                     (supertag-fields--fill marker fields))))
               (error (message "Fields not filled in: %s" (error-message-string err)))))
         (set-marker marker nil))))))

(defun supertag-fields--tag-added (_node-id tag-id source)
  "Arrange to fill in TAG-ID's fields once the command typing it is over.
SOURCE is how it was typed; see `supertag-completion-tag-added-functions'."
  (when (and supertag-fields-after-tag (supertag-schema-for-tag tag-id))
    (let ((marker (supertag-fields--heading-marker))
          (tag-ids (list tag-id)))
      (pcase supertag-fields--pending
        (`(,timer ,old ,ids)
         (cancel-timer timer)
         (when (equal old marker) (setq tag-ids (append ids tag-ids)))
         (set-marker old nil)))
      (setq supertag-fields--pending
            (list (if (and (eq supertag-fields-after-tag 'ask) (eq source 'typed))
                      (run-with-idle-timer supertag-fields-ask-delay nil
                                           #'supertag-fields--run-pending)
                    (run-at-time 0 nil #'supertag-fields--run-pending))
                  marker tag-ids)))))

;;; Typing

(defun supertag-fields--block-lines ()
  "Return (INSIDE . KEYS) for the line at point.
INSIDE is non-nil when the line is a top-level item where a field may stand:
nothing but fields, what is nested under them and blank lines is between it
and the heading's drawers.  KEYS are those the other lines of the block have."
  (save-excursion
    (forward-line 0)
    (let ((line (point)) (indent (current-indentation)) inside keys)
      (org-end-of-meta-data t)
      (when (and (<= (point) line) (= indent (current-indentation)))
        (catch 'end
          (while (not (eobp))
            (cond
             ((= (point) line) (setq inside t))
             ((looking-at-p "[ \t]*$"))
             ((> (current-indentation) indent))
             ((and (= (current-indentation) indent)
                   (looking-at (concat supertag-fields--bullet-regexp
                                       "+\\(.*?\\)[ \t]+::\\(?:[ \t]\\|$\\)")))
              (push (match-string-no-properties 1) keys))
             (t (throw 'end nil)))
            (when (/= 0 (forward-line 1)) (throw 'end nil)))))
      (cons inside keys))))

(defun supertag-fields--context ()
  "Return what is being typed on this line of the field block, or nil.
The value is (key BEG END WRITTEN-KEYS) or (value BEG END KEY)."
  (let ((pos (point)) (end (line-end-position)))
    (save-excursion
      (forward-line 0)
      (when (and (not (org-before-first-heading-p))
                 (looking-at supertag-fields--bullet-regexp)
                 (>= pos (match-end 0)))
        (let* ((key-beg (match-end 0))
               (separator (progn
                            (goto-char key-beg)
                            (re-search-forward "[ \t]*::\\(?:[ \t]+\\|$\\)" end t)))
               (key-end (if separator (match-beginning 0) end)))
          (cond
           ((= pos key-end)
            (pcase (supertag-fields--block-lines)
              (`(t . ,keys) (list 'key key-beg key-end keys))))
           ((and separator (>= pos separator) (< key-beg key-end)
                 (memq (char-before separator) '(?\s ?\t))
                 (car (supertag-fields--block-lines)))
            (list 'value separator end
                  (string-trim (buffer-substring-no-properties key-beg key-end))))))))))

(defun supertag-fields--declared ()
  "Return the fields declared for the heading at point, or nil."
  (ignore-errors (supertag-schema-fields (supertag-fields--tag-ids))))

(defun supertag-fields--key-capf (beg end written)
  "Complete the key between BEG and END, leaving out the WRITTEN ones."
  (when-let* ((fields (seq-remove
                       (lambda (field)
                         (seq-some (lambda (key)
                                     (supertag-meta-key-equal-p
                                      key (plist-get field :key)))
                                   written))
                       (supertag-fields--declared))))
    (list beg end
          (supertag-property--table
           (mapcar (lambda (field) (plist-get field :key)) fields))
          :annotation-function
          (lambda (key)
            (when-let* ((field (supertag-fields--find key fields)))
              (format "  %s" (plist-get field :type))))
          :company-prefix-length t
          :exit-function
          (lambda (_key status)
            (when (eq status 'finished)
              ;; `org-insert-item' already wrote the separator.
              (if (looking-at "[ \t]*::[ \t]*")
                  (progn (goto-char (match-end 0))
                         (unless (memq (char-before) '(?\s ?\t)) (insert " ")))
                (insert " :: "))))
          :exclusive 'no)))

(defun supertag-fields--replace (beg text)
  "Replace what stands between BEG and the end of its line with TEXT."
  (goto-char beg)
  (delete-region beg (line-end-position))
  (insert text))

(defun supertag-fields--date-rows ()
  "Return ((LABEL . YYYY-MM-DD) ...) for the coming week, then the date prompt."
  (append
   (cl-loop for days from 0 to 7
            for time = (time-add nil (days-to-time days))
            collect (cons (pcase days
                            (0 "today") (1 "tomorrow")
                            (7 "in a week")
                            (_ (format-time-string "%A" time)))
                          (format-time-string "%Y-%m-%d" time)))
   (list (cons supertag-fields--pick-date nil))))

(defun supertag-fields--date-capf (beg end field)
  "Complete the date of FIELD between BEG and END."
  (let ((rows (supertag-fields--date-rows))
        (start (copy-marker beg)))
    (list beg end
          (supertag-property--table (mapcar #'car rows))
          :annotation-function
          (lambda (label)
            (when-let* ((day (cdr (assoc label rows))))
              (concat "  " day)))
          :company-prefix-length t
          :exit-function
          (lambda (label status)
            (when-let* (((eq status 'finished))
                        (row (assoc (substring-no-properties label) rows)))
              (supertag-fields--replace start "")
              ;; A day alone does not say when, so a datetime asks on.
              (when-let* ((text (if (and (cdr row) (eq (plist-get field :type) 'date))
                                    (supertag-fields--timestamp (cdr row) field)
                                  (supertag-fields--read-date
                                   (plist-get field :key) field
                                   (and (cdr row) (concat (cdr row) " "))))))
                (supertag-fields--replace start text))))
          :exclusive 'no)))

(defun supertag-fields--node-table (beg field exclude-id)
  "Return the completion table of the nodes FIELD may point at.
BEG is where its value starts; what is typed there can be created.
EXCLUDE-ID is the node holding the field."
  (let* ((rows (supertag-fields--node-rows field exclude-id))
         (buffer (marker-buffer beg)))
    (lambda (string pred action)
      (cond
       ((eq action 'metadata)
        '(metadata (category . supertag-reference)
                   (display-sort-function . identity)
                   (cycle-sort-function . identity)))
       ((eq (car-safe action) 'boundaries) nil)
       (t
        (let* ((typed (with-current-buffer buffer
                        (save-excursion
                          (goto-char beg)
                          (buffer-substring-no-properties beg (line-end-position)))))
               (title (supertag-reference--normalize-title
                       (string-remove-suffix supertag-reference--create-suffix typed)))
               (create
                (unless (or (string-empty-p title)
                            (supertag-reference--exact-term-p title rows))
                  (list (propertize (concat title supertag-reference--create-suffix)
                                    'supertag-reference-create-title title)))))
          (if (null action)
              ;; The create row must not shorten what an existing title expands to.
              (or (try-completion string rows pred)
                  (and (test-completion string create pred) t)
                  (and create string))
            (complete-with-action action (append rows create) string pred))))))))

(defun supertag-fields--node-capf (beg end field)
  "Complete the node FIELD points at between BEG and END."
  (let* ((start (copy-marker beg))
         (table (supertag-fields--node-table
                 start field (org-entry-get nil "ID"))))
    (list beg end table
          :company-prefix-length t
          :exit-function
          (lambda (selected status)
            (when (eq status 'finished)
              ;; Some completion UIs hand back the bare text.
              (let* ((row (or (and (or (get-text-property 0 'supertag-reference-node-id selected)
                                       (get-text-property 0 'supertag-reference-create-title selected))
                                   selected)
                              (seq-find (lambda (row) (string= row selected))
                                        (funcall table "" nil t))))
                     (id (and row (get-text-property 0 'supertag-reference-node-id row)))
                     (title (and row (get-text-property
                                      0 'supertag-reference-create-title row))))
                (cond
                 (id (supertag-fields--replace
                      start (supertag-fields--link
                             id (get-text-property 0 'supertag-reference-title row))))
                 (title
                  ;; Leave the title typed if creating it is given up.
                  (supertag-fields--replace start title)
                  (supertag-fields--replace
                   start (save-excursion
                           (supertag-fields--create-node title field))))))))
          :exclusive 'no)))

(defun supertag-fields-completion-at-point ()
  "Complete a declared key, or a value of its type, in the field block.
A #tag or a [[reference being typed there belongs to its own completion."
  (when (derived-mode-p 'org-mode)
    (pcase (supertag-fields--context)
      (`(key ,beg ,end ,written) (supertag-fields--key-capf beg end written))
      ((and `(value ,beg ,end ,key)
            (guard (not (or (supertag-completion--get-prefix-bounds)
                            (supertag-tag--reference-shorthand-at-point-p)
                            ;; A finished link or timestamp is not a prefix.
                            (string-match-p "[][<>]" (buffer-substring-no-properties
                                                      beg end))))))
       (when-let* ((field (supertag-fields--find key (supertag-fields--declared))))
         (pcase (plist-get field :type)
           ('choice (list beg end (supertag-property--table (plist-get field :values))
                          :company-prefix-length t
                          :exclusive 'no))
           ((or 'date 'datetime) (supertag-fields--date-capf beg end field))
           ('node (supertag-fields--node-capf beg end field))))))))

(defconst supertag-fields--popup-commands
  '(org-meta-return org-insert-item org-return org-return-and-maybe-indent)
  "Commands that can leave point on an empty key, besides those that edit.")

(defun supertag-fields--popup ()
  "Offer candidates after an edit leaves point on an empty key or value.
This runs on `post-command-hook'."
  (when (and (or (memq this-command supertag-property-popup-commands)
                 (memq this-command supertag-fields--popup-commands))
             (bound-and-true-p corfu-mode)
             (not completion-in-region-mode)
             (save-excursion (forward-line 0)
                             (looking-at-p supertag-fields--bullet-regexp)))
    (ignore-errors
      (pcase (supertag-fields--context)
        ((and `(,_ ,beg ,end . ,_)
              (guard (string-blank-p (buffer-substring-no-properties beg end)))
              (guard (supertag-fields-completion-at-point)))
         (completion-at-point))))))

;;;###autoload
(define-minor-mode supertag-fields-mode
  "Complete the declared fields of notes, and fill them in after a tag.
See `supertag-schema-edit' for declaring the fields of a tag."
  :lighter nil
  (if supertag-fields-mode
      (progn
        (add-hook 'completion-at-point-functions
                  #'supertag-fields-completion-at-point -10 t)
        (add-hook 'post-command-hook #'supertag-fields--popup nil t)
        (add-hook 'supertag-completion-before-tag-record-functions
                  #'supertag-fields--promote-line nil t)
        (add-hook 'supertag-completion-tag-added-functions
                  #'supertag-fields--tag-added nil t))
    (remove-hook 'completion-at-point-functions
                 #'supertag-fields-completion-at-point t)
    (remove-hook 'post-command-hook #'supertag-fields--popup t)
    (remove-hook 'supertag-completion-before-tag-record-functions
                 #'supertag-fields--promote-line t)
    (remove-hook 'supertag-completion-tag-added-functions
                 #'supertag-fields--tag-added t)))

;;; Migrating declared drawer properties to the field block

(defun supertag-fields-migrate--node-candidates (node fields)
  "Return the subset of FIELDS whose drawer key is present on NODE."
  (let ((properties (supertag-meta-drawer-properties node)))
    (seq-filter (lambda (field)
                  (let ((key (plist-get field :key)))
                    (and (not (supertag-meta-drawer-key-p key))
                         (plist-member properties (supertag-meta-key-symbol key)))))
                fields)))

(defun supertag-fields-migrate--collect ()
  "Inspect declared drawer properties against live Org without modifying either.
Return a plist (:nodes :skipped :move-count :cleanup-count :node-count
:conflict-count).  Only keys declared by a node's tag schemas are considered;
undeclared drawer properties and program-owned keys are never moved."
  (let (nodes skipped
              (move-count 0) (cleanup-count 0) (node-count 0) (conflict-count 0))
    (maphash
     (lambda (id node)
       (when-let* ((tags (plist-get node :tags)))
         (let* ((file (plist-get node :file))
                (title (or (plist-get node :title) ""))
                (fields (condition-case err
                            (supertag-schema-fields tags)
                          (error
                           (push (list :id id :file file :title title
                                       :reason :schema-conflict
                                       :detail (error-message-string err))
                                 skipped)
                           nil))))
           (when-let* ((candidates
                        (and fields
                             (supertag-fields-migrate--node-candidates node fields))))
             (cond
              ((zerop (or (plist-get node :level) 1))
               (push (list :id id :file file :title title :reason :file-node
                           :keys (mapcar (lambda (f) (plist-get f :key)) candidates))
                     skipped))
              ((not (and file (file-exists-p file)))
               (push (list :id id :file file :title title :reason :unlocatable)
                     skipped))
              (t
               (let (moves cleanups conflicts)
                 (condition-case nil
                     (supertag-service-org--with-node-buffer
                      id
                      (lambda ()
                        (dolist (field candidates)
                          (let* ((key (plist-get field :key))
                                 (drawer-key (upcase key))
                                 (drawer-val (org-entry-get nil drawer-key nil))
                                 (field-val (supertag-meta-get-at-point key)))
                            (when drawer-val
                              (cond
                               ((not (supertag-meta-value-p drawer-val))
                                (push (list :type :invalid-value :key key
                                            :drawer-key drawer-key :drawer drawer-val)
                                      conflicts))
                               ((string-blank-p drawer-val)
                                (if (and field-val (not (string-blank-p field-val)))
                                    (push (list :key key :drawer-key drawer-key
                                                :value field-val)
                                          cleanups)
                                  (push (list :id id :file file :title title
                                              :key key :reason :empty-value)
                                        skipped)))
                               ((or (null field-val) (string-blank-p field-val))
                                (push (list :key key :drawer-key drawer-key
                                            :value drawer-val)
                                      moves))
                               ((equal (string-trim field-val) (string-trim drawer-val))
                                (push (list :key key :drawer-key drawer-key
                                            :value drawer-val)
                                      cleanups))
                               (t
                                (push (list :type :value-conflict :key key
                                            :drawer-key drawer-key
                                            :drawer drawer-val :field field-val)
                                      conflicts))))))))
                   (user-error
                    (setq moves nil cleanups nil conflicts nil)
                    (push (list :id id :file file :title title :reason :unlocatable)
                          skipped)))
                 (setq moves (nreverse moves)
                       cleanups (nreverse cleanups)
                       conflicts (nreverse conflicts))
                 (when (or moves cleanups conflicts)
                   (setq move-count (+ move-count (length moves))
                         cleanup-count (+ cleanup-count (length cleanups))
                         conflict-count (+ conflict-count (length conflicts)))
                   (when (or moves cleanups)
                     (cl-incf node-count))
                   (push (list :id id :file file :title title
                               :moves moves :cleanups cleanups :conflicts conflicts)
                         nodes)))))))))
     (supertag-store-get-collection :nodes))
    (list :nodes (sort nodes (lambda (a b)
                               (string< (format "%s/%s" (plist-get a :file) (plist-get a :id))
                                        (format "%s/%s" (plist-get b :file) (plist-get b :id)))))
          :skipped (nreverse skipped)
          :move-count move-count
          :cleanup-count cleanup-count
          :node-count node-count
          :conflict-count conflict-count)))

;;;###autoload
(defun supertag-fields-migrate-preview ()
  "Preview moving schema-declared drawer properties into field blocks.
Leaves every Org file and the Store untouched; return the report plist."
  (interactive)
  (let ((report (supertag-fields-migrate--collect))
        (buffer (get-buffer-create "*Supertag Fields Migration*")))
    (with-current-buffer buffer
      (let ((inhibit-read-only t) last-file)
        (erase-buffer)
        (insert "Supertag Drawer -> Field Block Migration Preview\n")
        (insert "Only schema-declared keys are moved; undeclared and program keys stay.\n")
        (dolist (node (plist-get report :nodes))
          (unless (equal last-file (plist-get node :file))
            (setq last-file (plist-get node :file))
            (insert (format "\nFile %s\n" last-file)))
          (insert (format "%s [%s]\n" (plist-get node :title) (plist-get node :id)))
          (dolist (item (plist-get node :moves))
            (insert (format "  move     :%s: %s -> - %s :: %s\n"
                            (plist-get item :drawer-key) (plist-get item :value)
                            (plist-get item :key) (plist-get item :value))))
          (dolist (item (plist-get node :cleanups))
            (insert (format "  cleanup  :%s: (same value already in - %s :: %s)\n"
                            (plist-get item :drawer-key)
                            (plist-get item :key) (plist-get item :value))))
          (dolist (conflict (plist-get node :conflicts))
            (if (eq (plist-get conflict :type) :invalid-value)
                (insert (format "  conflict %s: drawer=%S cannot be written as a field (untouched)\n"
                                (plist-get conflict :key) (plist-get conflict :drawer)))
              (insert (format "  conflict %s: drawer=%S vs field=%S (untouched)\n"
                              (plist-get conflict :key)
                              (plist-get conflict :drawer)
                              (plist-get conflict :field))))))
        (when-let* ((skipped (plist-get report :skipped)))
          (insert "\nSkipped\n")
          (dolist (item skipped)
            (insert (format "  [%s] %s %s%s\n"
                            (plist-get item :reason)
                            (or (plist-get item :file) "<no file>")
                            (plist-get item :id)
                            (cond
                             ((plist-get item :key) (format " (%s)" (plist-get item :key)))
                             ((plist-get item :detail) (format " (%s)" (plist-get item :detail)))
                             (t ""))))))
        (insert (format "\nSummary: moves=%d, cleanups=%d, nodes=%d, conflicts=%d, skipped=%d\n"
                        (plist-get report :move-count)
                        (plist-get report :cleanup-count)
                        (plist-get report :node-count)
                        (plist-get report :conflict-count)
                        (length (plist-get report :skipped))))
        (when (> (+ (plist-get report :move-count) (plist-get report :cleanup-count)) 0)
          (insert "Run M-x supertag-fields-migrate-apply to write these changes.\n")))
      (goto-char (point-min))
      (special-mode))
    (when (called-interactively-p 'interactive)
      (pop-to-buffer buffer))
    report))

;;;###autoload
(defun supertag-fields-migrate-apply ()
  "Move schema-declared drawer properties into field blocks after confirmation.
Shows the preview first, writes only non-conflicting moves and duplicate
cleanups, saves and re-projects each touched node, and refreshes the preview."
  (interactive)
  (let* ((report (supertag-fields-migrate-preview))
         (moves (plist-get report :move-count))
         (cleanups (plist-get report :cleanup-count))
         (nodes (plist-get report :node-count))
         (conflicts (plist-get report :conflict-count)))
    (when (called-interactively-p 'interactive)
      (pop-to-buffer "*Supertag Fields Migration*"))
    (if (zerop (+ moves cleanups))
        (progn
          (message "No declared drawer properties to migrate%s"
                   (if (> conflicts 0) (format " (%d conflicts untouched)" conflicts) ""))
          report)
      (when (yes-or-no-p
             (format "Move %d fields and clean up %d duplicates across %d nodes (%d conflicts untouched)? "
                     moves cleanups nodes conflicts))
        (dolist (node (plist-get report :nodes))
          (let ((id (plist-get node :id))
                (node-moves (plist-get node :moves))
                (node-cleanups (plist-get node :cleanups)))
            (when (or node-moves node-cleanups)
              (supertag-service-org--update-buffer-and-resync
               id
               (lambda ()
                 (barf-if-buffer-read-only)
                 (dolist (item node-moves)
                   (supertag-meta-set-at-point (plist-get item :key)
                                               (plist-get item :value))
                   (org-entry-delete nil (plist-get item :drawer-key)))
                 (dolist (item node-cleanups)
                   (org-entry-delete nil (plist-get item :drawer-key))))))))
        (supertag-fields-migrate-preview)))))

;;; Stray declared fields outside the field block

(defun supertag-fields--classify-stray-at-point (fields)
  "Classify stray items in the heading at point that match declared FIELDS.
Return a list of plists (:key :schema-key :value :begin :own-end :status)
where `:status' is `move', `duplicate', or `conflict'."
  (let* ((block (supertag-meta-at-point))
         (stray (supertag-meta-stray-items-at-point))
         (planned (make-hash-table :test 'equal))
         result)
    (dolist (item stray)
      (let* ((key (plist-get item :key))
             (value (plist-get item :value))
             (decl (and (not (supertag-meta-drawer-key-p key))
                        (supertag-fields--find key fields))))
        (when decl
          (let* ((schema-key (plist-get decl :key))
                 (canonical (downcase schema-key))
                 (existing (cdr (cl-assoc schema-key block
                                          :test #'supertag-meta-key-equal-p)))
                 (prior (gethash canonical planned))
                 (status
                  (cond
                   ((not (supertag-meta-value-p value)) 'conflict)
                   ((and existing (not (string-blank-p existing)))
                    (if (equal (string-trim existing) (string-trim value))
                        'duplicate
                      'conflict))
                   ((and prior (not (string-blank-p prior)))
                    (if (equal (string-trim prior) (string-trim value))
                        'duplicate
                      'conflict))
                   (t
                    (puthash canonical value planned)
                    'move))))
            (push (list :key key
                        :schema-key schema-key
                        :value value
                        :begin (plist-get item :begin)
                        :own-end (plist-get item :own-end)
                        :status status)
                  result)))))
    (nreverse result)))

(defun supertag-fields--visit-heading-readonly (node-id file fn)
  "Call FN at NODE-ID's heading in FILE without opening a new file buffer."
  (let ((existing (and file (find-buffer-visiting file))))
    (if existing
        (with-current-buffer existing
          (save-excursion
            (save-restriction
              (widen)
              (goto-char (point-min))
              (when (re-search-forward
                     (concat "^[ \t]*:ID:[ \t]*" (regexp-quote node-id) "[ \t]*$")
                     nil t)
                (org-back-to-heading t)
                (let ((end (save-excursion (outline-next-heading) (point))))
                  (when (save-excursion
                          (re-search-forward "[ \t]::\\(?:[ \t]\\|$\\)" end t))
                    (funcall fn)))))))
      (when (and file (file-readable-p file))
        (with-temp-buffer
          (insert-file-contents file)
          (goto-char (point-min))
          (when (re-search-forward
                 (concat "^[ \t]*:ID:[ \t]*" (regexp-quote node-id) "[ \t]*$")
                 nil t)
            (let* ((head (save-excursion
                           (when (re-search-backward "^\\*+ " nil t) (point))))
                   (end (save-excursion
                          (forward-line 1)
                          (if (re-search-forward "^\\*+ " nil t)
                              (line-beginning-position)
                            (point-max)))))
              (when (and head
                         (save-excursion
                           (goto-char head)
                           (re-search-forward "[ \t]::\\(?:[ \t]\\|$\\)" end t)))
                (narrow-to-region head end)
                (delay-mode-hooks (org-mode))
                (goto-char (point-min))
                (funcall fn)))))))))

(defun supertag-fields-stray-for-node (node-id)
  "Return declared fields of NODE-ID found outside its field block, or nil."
  (when-let* ((node (and (stringp node-id) (supertag-node-get node-id)))
              ((not (zerop (or (plist-get node :level) 1))))
              (tags (plist-get node :tags))
              (fields (ignore-errors (supertag-schema-fields tags)))
              (file (plist-get node :file)))
    (supertag-fields--visit-heading-readonly
     node-id file
     (lambda () (supertag-fields--classify-stray-at-point fields)))))

;;;###autoload
(defun supertag-fields-move-stray-to-block (&optional node-id)
  "Move declared fields found outside NODE-ID's field block into the block.
When NODE-ID is nil, operate on the Org heading at point.  Fields whose key
already has a different value in the block are left untouched.  Return a
plist (:moved N :cleaned M :conflicts K)."
  (interactive)
  (let* ((id (or node-id
                 (and (derived-mode-p 'org-mode)
                      (not (org-before-first-heading-p))
                      (org-entry-get nil "ID"))))
         (node (and id (supertag-node-get id)))
         (tags (plist-get node :tags))
         (fields (and tags (ignore-errors (supertag-schema-fields tags))))
         (moved 0) (cleaned 0) (conflicts 0))
    (unless node
      (user-error "Node not found: %s" (or id "<none>")))
    (when (zerop (or (plist-get node :level) 1))
      (user-error "Fields belong to a heading; a file node has none yet"))
    (unless fields
      (user-error "No tag on this node declares fields"))
    (let ((initial (supertag-fields-stray-for-node id)))
      (if (not (seq-some (lambda (item)
                           (memq (plist-get item :status) '(move duplicate)))
                         initial))
          (progn
            (setq conflicts (length initial))
            (message (if (> conflicts 0)
                         "%d stray field(s) already have values in the field block"
                       "No declared fields outside the field block")
                     conflicts))
        (supertag-service-org--update-buffer-and-resync
         id
         (lambda ()
           (barf-if-buffer-read-only)
           (let* ((items (supertag-fields--classify-stray-at-point fields))
                  (actionable (seq-filter (lambda (item)
                                            (memq (plist-get item :status)
                                                  '(move duplicate)))
                                          items))
                  (to-write (seq-filter (lambda (item)
                                          (eq (plist-get item :status) 'move))
                                        actionable)))
             (setq moved (length to-write)
                   cleaned (- (length actionable) moved)
                   conflicts (- (length items) (length actionable)))
             ;; Delete back to front so earlier line offsets stay valid.
             (dolist (item (sort (copy-sequence actionable)
                                 (lambda (a b)
                                   (> (plist-get a :begin) (plist-get b :begin)))))
               (delete-region (plist-get item :begin)
                              (min (1+ (plist-get item :own-end)) (point-max))))
             (dolist (item to-write)
               (supertag-meta-set-at-point (plist-get item :schema-key)
                                           (plist-get item :value))))))
        (message "Moved %d field(s) into the field block%s%s"
                 moved
                 (if (> cleaned 0) (format ", removed %d duplicate(s)" cleaned) "")
                 (if (> conflicts 0) (format ", %d left untouched" conflicts) ""))))
    (list :moved moved :cleaned cleaned :conflicts conflicts)))

(defun supertag-fields-follow-completion-mode ()
  "Turn `supertag-fields-mode' on or off with `supertag-ui-completion-mode'."
  (supertag-fields-mode (if (bound-and-true-p supertag-ui-completion-mode) 1 -1)))

(provide 'supertag-fields)
;;; supertag-fields.el ends here
