;;; supertag-meta.el --- Fields written at the top of a heading's text -*- lexical-binding: t; -*-
;; Commands: none.
;; Lisp entrypoints: supertag-meta-from-headline, supertag-meta-block-region,
;; supertag-meta-at-point, supertag-meta-get-at-point,
;; supertag-meta-stray-items, supertag-meta-stray-items-at-point,
;; supertag-meta-set-at-point, supertag-meta-key-p, supertag-meta-key-equal-p,
;; supertag-meta-node-values, supertag-meta-node-value,
;; supertag-meta-node-with-value, supertag-meta-drawer-key-p,
;; supertag-meta-drawer-properties.
;; Dependencies: cl-lib, org, org-element, subr-x.

;;; Commentary:
;; A node's fields are the description list items that open its text:
;;
;;   * Create proposal #Task
;;   :PROPERTIES:
;;   :ID:       …
;;   :END:
;;   - when :: <2026-12-17 Thu 14:00>
;;   - project :: [[id:…][Replace the ERP]]
;;
;;   Body text.
;;
;; The field block starts at the first element after the planning line, the
;; property drawer and any other drawer or clock line, and runs over every
;; consecutive descriptive plain list.  Blank lines do not end it: Org splits
;; a list at two blank lines, but nothing stands between the halves.  The
;; first element of any other kind ends it, and a description list after
;; that is body text.  When the first element is not a descriptive list the
;; node has no fields.
;;
;; Only top-level items are fields.  An item's value is its own paragraphs,
;; whitespace collapsed to one line; a list nested under it is neither part
;; of the value nor a field.  `- key ::' with nothing after it is a field
;; with an empty value.
;;
;; Fields are body text, so a link in a value is an element of Org's tree and
;; the reference scan sees it.  Readers take the alist from
;; `supertag-meta-from-headline'; writers go through
;; `supertag-meta-set-at-point', which owns the block's position and shape.
;; See `decisions.md' for the decision this implements.
;;
;; A projected node keeps what each place says: `:properties' is the drawer,
;; `:meta' the field block.  Code that wants a node's values, wherever the
;; user wrote them, asks `supertag-meta-node-values'.  A field wins over a
;; drawer property of the same name, except that an empty field hides nothing
;; and an item named like a key Org or Supertag reads from the drawer, such as
;; EFFORT or DEADLINE, is never a value: what that program reads counts.

;;; Code:

(require 'cl-lib)
(require 'org)
(require 'org-element)
(require 'subr-x)

;;; Reading the parse tree

(defconst supertag-meta--leading-types '(planning property-drawer drawer clock)
  "Element types that may stand between a heading and its field block.")

(defun supertag-meta--section (headline)
  "Return HEADLINE's own section element, or nil."
  (let ((first (car (org-element-contents headline))))
    (and (eq (org-element-type first) 'section) first)))

(defun supertag-meta-block-lists (headline)
  "Return the descriptive plain lists forming HEADLINE's field block.
HEADLINE must be parsed with its contents, at element granularity or finer."
  (when-let* ((section (supertag-meta--section headline)))
    (let ((elements (org-element-contents section))
          lists)
      (while (memq (org-element-type (car elements)) supertag-meta--leading-types)
        (setq elements (cdr elements)))
      (while (and elements
                  (eq (org-element-type (car elements)) 'plain-list)
                  (eq (org-element-property :type (car elements)) 'descriptive))
        (push (car elements) lists)
        (setq elements (cdr elements)))
      (nreverse lists))))

(defun supertag-meta--items (headline)
  "Return the top-level items of HEADLINE's field block that carry a key."
  (cl-loop for plain-list in (supertag-meta-block-lists headline)
           append (cl-remove-if-not
                   (lambda (item)
                     (and (eq (org-element-type item) 'item)
                          (org-element-property :tag item)))
                   (org-element-contents plain-list))))

(defun supertag-meta--item-key (item)
  "Return ITEM's key as a trimmed string."
  (string-trim
   (substring-no-properties
    (org-element-interpret-data (org-element-property :tag item)))))

(defun supertag-meta--item-value-end (item)
  "Return where ITEM's own value ends: before a nested list, or its contents end."
  (or (cl-loop for child in (org-element-contents item)
               when (eq (org-element-type child) 'plain-list)
               return (org-element-property :begin child))
      (org-element-property :contents-end item)))

(defun supertag-meta--item-value (item)
  "Return ITEM's value from the current buffer, as one trimmed line."
  (let ((begin (org-element-property :contents-begin item))
        (end (supertag-meta--item-value-end item)))
    (if (and begin end (< begin end))
        (string-trim
         (replace-regexp-in-string
          "[ \t\n\r]+" " " (buffer-substring-no-properties begin end)))
      "")))

(defun supertag-meta-from-headline (headline)
  "Return HEADLINE's fields as an alist ((KEY . VALUE) ...), in written order.
KEY keeps its written spelling; a key written twice gives two entries.
HEADLINE must come from a parse of the current buffer."
  (mapcar (lambda (item)
            (cons (supertag-meta--item-key item) (supertag-meta--item-value item)))
          (supertag-meta--items headline)))

(defun supertag-meta-block-region (headline)
  "Return (BEGIN . END) of HEADLINE's field block, or nil when it has none.
END includes the blank lines after the last list."
  (when-let* ((lists (supertag-meta-block-lists headline)))
    (cons (org-element-property :begin (car lists))
          (org-element-property :end (car (last lists))))))

;;; The heading at point

(defun supertag-meta--headline-at-point ()
  "Parse the heading containing point with its own section and return it."
  (save-excursion
    (org-back-to-heading t)
    (let ((begin (point))
          (end (save-excursion (outline-next-heading) (point))))
      (save-restriction
        (narrow-to-region begin end)
        (org-element-map (org-element-parse-buffer 'element) 'headline
          #'identity nil t)))))

(defun supertag-meta-at-point ()
  "Return the fields of the heading containing point, as an alist."
  (supertag-meta-from-headline (supertag-meta--headline-at-point)))

(defun supertag-meta-end-at-point ()
  "Return where the field block of the heading at point ends, or nil."
  (cdr (supertag-meta-block-region (supertag-meta--headline-at-point))))

(defun supertag-meta-key-equal-p (a b)
  "Return non-nil when keys A and B name the same field."
  (string= (downcase a) (downcase b)))

(defun supertag-meta-get-at-point (key)
  "Return the first value of field KEY in the heading at point, or nil."
  (cdr (cl-assoc key (supertag-meta-at-point) :test #'supertag-meta-key-equal-p)))

(defun supertag-meta-stray-items (headline)
  "Return descriptive items in HEADLINE's section outside its field block.
Each entry is a plist (:key KEY :value VALUE :begin POS :own-end POS),
in document order.  Items inside blocks such as quote, src, or drawer
elements are ignored."
  (when-let* ((section (supertag-meta--section headline)))
    (let* ((block-begins (mapcar (lambda (item) (org-element-property :begin item))
                                 (supertag-meta--items headline)))
           stray)
      (org-element-map section 'item
        (lambda (item)
          (when (and (org-element-property :tag item)
                     (not (member (org-element-property :begin item) block-begins))
                     (let ((parent (org-element-property :parent item))
                           (ok t))
                       (while (and parent ok (not (eq (org-element-type parent) 'section)))
                         (unless (memq (org-element-type parent) '(plain-list item))
                           (setq ok nil))
                         (setq parent (org-element-property :parent parent)))
                       ok))
            (push (list :key (supertag-meta--item-key item)
                        :value (supertag-meta--item-value item)
                        :begin (save-excursion
                                 (goto-char (org-element-property :begin item))
                                 (line-beginning-position))
                        :own-end (supertag-meta--item-own-end item))
                  stray))))
      (nreverse stray))))

(defun supertag-meta-stray-items-at-point ()
  "Return descriptive items outside the field block of the heading at point."
  (supertag-meta-stray-items (supertag-meta--headline-at-point)))

;;; Writing

(defun supertag-meta-key-p (key)
  "Return non-nil when KEY can name a field."
  (and (stringp key)
       (not (string-empty-p (string-trim key)))
       (equal key (string-trim key))
       (not (string-match-p "[\n\r]\\|::" key))))

(defun supertag-meta--check-key (key)
  "Signal a `user-error' unless KEY can name a field."
  (unless (supertag-meta-key-p key)
    (user-error "Not a field name: %S" key)))

(defconst supertag-meta--separator-regexp "\\(?:\\`\\|[ \t]\\)::\\(?:[ \t]\\|\\'\\)"
  "Match what Org reads as the end of an item's key.
Org takes the last one on the line, so in a value it would move the rest of
the value into the key.")

(defun supertag-meta-value-p (value)
  "Return non-nil when VALUE can be written as a field: one line, no ` :: '."
  (and (stringp value)
       (not (string-match-p "[\n\r]" value))
       (not (string-match-p supertag-meta--separator-regexp value))))

(defun supertag-meta-check-value (value)
  "Signal a `user-error' unless VALUE is nil or can be written as a field."
  (unless (or (null value) (supertag-meta-value-p value))
    (user-error "A field value is one line of text without ` :: ': %S" value)))

(defun supertag-meta--line (indent bullet key value)
  "Return one field item: INDENT, BULLET, KEY and VALUE, without a newline."
  (let ((value (string-trim value)))
    (concat indent bullet " " key " ::"
            (if (string-empty-p value) "" (concat " " value)))))

(defun supertag-meta--item-indent (item)
  "Return the indentation before ITEM's bullet."
  (save-excursion
    (goto-char (org-element-property :begin item))
    (buffer-substring-no-properties (line-beginning-position) (point))))

(defun supertag-meta--item-bullet (item)
  "Return ITEM's bullet without its trailing space."
  (string-trim (or (org-element-property :bullet item) "-")))

(defun supertag-meta--item-own-end (item)
  "Return the end of ITEM's own lines: its value, without nested lists or blanks."
  (save-excursion
    (goto-char (or (supertag-meta--item-value-end item)
                   (org-element-property :begin item)))
    ;; A value ends at the start of the next line; step back onto its own.
    (when (and (bolp) (> (point) (org-element-property :begin item)))
      (backward-char))
    (line-end-position)))

(defun supertag-meta--replace-item (item key value)
  "Replace ITEM's own lines with field KEY of VALUE, keeping indent and bullet.
A list nested under ITEM stays where it is."
  (let ((indent (supertag-meta--item-indent item))
        (bullet (supertag-meta--item-bullet item))
        (begin (save-excursion
                 (goto-char (org-element-property :begin item))
                 (line-beginning-position)))
        (end (supertag-meta--item-own-end item)))
    (save-excursion
      (delete-region begin end)
      (goto-char begin)
      (insert (supertag-meta--line indent bullet key value)))))

(defun supertag-meta--delete-item (item)
  "Delete ITEM with its nested lists and the blank lines it owns."
  (delete-region (save-excursion
                   (goto-char (org-element-property :begin item))
                   (line-beginning-position))
                 (org-element-property :end item)))

(defun supertag-meta--append-position (headline)
  "Return (POSITION . INDENT) for a new field in HEADLINE.
POSITION is a line end; the caller inserts a newline and the item there."
  (if-let* ((items (supertag-meta--items headline)))
      (cons (save-excursion
              ;; After the last item and anything nested under it.
              (goto-char (org-element-property :end (car (last items))))
              (skip-chars-backward " \t\n\r")
              (point))
            (supertag-meta--item-indent (car items)))
    (cons (save-excursion
            (org-back-to-heading t)
            (org-end-of-meta-data t)
            ;; That also skips blank lines; the block goes right under the
            ;; last line of meta data, above them.
            (skip-chars-backward " \t\n\r")
            (point))
          "")))

(defun supertag-meta-set-at-point (key value)
  "Set field KEY to VALUE in the heading containing point.
VALUE is one line of text, possibly empty; nil deletes every KEY item.  An
existing KEY keeps its place, spelling and bullet, and later items with the
same key are removed.  A new key goes at the end of the field block, which
is created right under the heading's planning line and drawers when absent.
Return VALUE."
  (supertag-meta--check-key key)
  (supertag-meta-check-value value)
  (let* ((headline (supertag-meta--headline-at-point))
         (matches (cl-remove-if-not
                   (lambda (item)
                     (supertag-meta-key-equal-p (supertag-meta--item-key item) key))
                   (supertag-meta--items headline))))
    (cond
     ((null value)
      ;; Back to front, so earlier positions stay valid.
      (dolist (item (reverse matches))
        (supertag-meta--delete-item item)))
     (matches
      (dolist (item (reverse (cdr matches)))
        (supertag-meta--delete-item item))
      (let ((item (car matches)))
        (supertag-meta--replace-item item (supertag-meta--item-key item) value)))
     (t
      (pcase-let ((`(,position . ,indent) (supertag-meta--append-position headline)))
        (save-excursion
          (goto-char position)
          (insert "\n" (supertag-meta--line indent "-" key value))
          ;; A new block right above another list would join it; Org ends a
          ;; list at two blank lines.
          (when (and (not (supertag-meta--items headline))
                     (looking-at "\n[ \t]*\\([-+]\\|[0-9]+[.)]\\)[ \t]"))
            (insert "\n\n"))))))
    value))

;;; The values of a projected node

(defconst supertag-meta--drawer-key-regexp
  (concat "\\`\\(?:ID\\|CUSTOM_ID\\|REF_ID\\|CREATED\\|CATEGORY\\|EFFORT"
          "\\|STYLE\\|LAST_REPEAT\\|COOKIE_DATA\\|ORDERED\\|NOBLOCKING"
          "\\|VISIBILITY\\|COLUMNS\\|LOGGING\\|LOG_INTO_DRAWER\\|SOURCE_FILE_PATH"
          "\\|HEADER-ARGS.*\\|\\(?:ARCHIVE\\|EXPORT\\|SUPERTAG\\)\\(?:_.*\\)?"
          "\\|.*_ALL\\)\\'")
  "Match the upper-case keys Org or Supertag reads from the property drawer.")

(defun supertag-meta-drawer-key-p (name)
  "Return non-nil when the key NAME is read by a program from the drawer.
Such a key is never written as a field."
  (let ((name (upcase name))
        (case-fold-search nil))
    (or (member name org-special-properties)
        (string-match-p supertag-meta--drawer-key-regexp name))))

(defun supertag-meta-key-symbol (name)
  "Return the keyword a node's values have NAME under, such as :HOW-LONG."
  (intern (concat ":" (upcase name))))

(defun supertag-meta--blank-p (value)
  "Return non-nil when VALUE is nil or blank text."
  (or (null value) (and (stringp value) (string-blank-p value))))

(defun supertag-meta-drawer-properties (node)
  "Return the raw drawer `:properties' plist of projected NODE.
Use `supertag-meta-node-values' to read a node's values; this function is
only for inspecting what still lives in the property drawer itself."
  (plist-get node :properties))

(defun supertag-meta-node-values (node)
  "Return the values of the projected NODE as a plist (:NAME VALUE ...).
They are its drawer properties and its fields together, under upper-case
names; see the Commentary for which wins.  Of a field written twice the
first counts.  Values are as written: a link stays a link."
  (let ((properties (plist-get node :properties)))
    (if-let* ((fields (plist-get node :meta)))
        (let ((values (copy-sequence properties))
              seen)
          (pcase-dolist (`(,name . ,value) fields)
            (let* ((key (supertag-meta-key-symbol name))
                   (in-drawer (plist-member properties key)))
              (unless (or (memq key seen)
                          (supertag-meta-drawer-key-p name)
                          (and in-drawer
                               (supertag-meta--blank-p value)
                               (not (supertag-meta--blank-p (cadr in-drawer)))))
                (setq values (plist-put values key value)))
              (push key seen)))
          values)
      properties)))

(defun supertag-meta-node-value (node name)
  "Return the value NAME, a string in any case, has on the projected NODE."
  (plist-get (supertag-meta-node-values node) (supertag-meta-key-symbol name)))

(defun supertag-meta-node-with-value (node name value)
  "Return a copy of the projected NODE on which NAME reads as VALUE.
Nothing is written; this is for trying a value out."
  (let ((node (copy-sequence node)))
    (if (supertag-meta-drawer-key-p name)
        (plist-put node :properties
                   (plist-put (copy-sequence (plist-get node :properties))
                              (supertag-meta-key-symbol name) value))
      (plist-put node :meta
                 (cons (cons name value)
                       (cl-remove-if (lambda (field)
                                       (supertag-meta-key-equal-p (car field) name))
                                     (plist-get node :meta)))))))

(defun supertag-meta-plain-text (value)
  "Return VALUE as people read it: a link in it is its description."
  (if (and (stringp value) (string-search "[[" value))
      (org-link-display-format value)
    value))

(provide 'supertag-meta)

;;; supertag-meta.el ends here
