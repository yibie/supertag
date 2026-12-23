;;; supertag-view-query.el --- Build a query on a page -*- lexical-binding: t; -*-

;;; Commentary:

;; The Query page builds a query the way a filter dialog does: conditions sit
;; in groups, a group needs all of its conditions, and groups are
;; alternatives.  Each condition can be turned around with NOT.  The page
;; shows how many notes the whole query and each group find, and the first
;; of them, and it redraws after every edit.
;;
;; The model is a list of groups, each a list of rows (:sexp SEXP :negated
;; BOOL).  It turns into the ordinary query language and back:
;;
;;   ((A B) (C))  <->  (or (and A B) C)
;;
;; Only the top-level `or' and the `and' inside it are taken apart.  Any
;; other expression, such as an `or' inside a group, a `link' with its
;; endpoint query or a `not' of several conditions, stays one row and is
;; edited as text.  So every query opens on the page.
;;
;; A page opened from a Stream keeps that Stream's tag as its scope: every
;; group stays inside it, and OPEN STREAM hands it back unchanged.
;;
;; Commands: supertag-view-query, supertag-view-query-edit-stream,
;; supertag-view-query-add, supertag-view-query-add-group,
;; supertag-view-query-toggle-not, supertag-view-query-delete,
;; supertag-view-query-edit-row, supertag-view-query-edit-text,
;; supertag-view-query-open-stream, supertag-view-query-insert-block,
;; supertag-view-query-copy, supertag-view-query-reset,
;; supertag-view-query-recount, supertag-view-query-drop-scope,
;; supertag-view-query-quit, supertag-view-query-mode.
;; Dependencies: cl-lib, subr-x, transient, textui, textui-widgets,
;; supertag-query, supertag-view-framework, supertag-view-stream.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'transient)
(require 'textui)
(require 'textui-widgets)
(require 'supertag-query)
(require 'supertag-view-framework)
(require 'supertag-view-stream)

(declare-function supertag-view-node-open "supertag-view-node" (node-id &optional no-focus))

(defgroup supertag-view-query nil
  "The Query page: build a query from groups of conditions."
  :group 'supertag)

(defcustom supertag-view-query-preview-count 8
  "How many of the notes found the Query page lists under the groups."
  :type 'integer
  :group 'supertag-view-query)

(defconst supertag-view-query--buffer-name "*Supertag Query*"
  "Name of the Query page buffer.")

(defconst supertag-view-query--block-template
  "#+BEGIN_SRC supertag-query-block :results raw\n%s\n#+END_SRC\n"
  "The Org block `supertag-view-query-insert-block' writes.")

;;; --- Model: groups <-> query sexp ---

(defun supertag-view-query--combinator-p (sexp)
  "Return non-nil when SEXP is an `and', `or' or `not' expression."
  (memq (car-safe sexp) '(and or not)))

(defun supertag-view-query--row (sexp)
  "Return the row for condition SEXP.
`(not X)' with one condition X that is no combination becomes X negated;
anything else is kept whole."
  (if (and (eq (car-safe sexp) 'not)
           (= (length sexp) 2)
           (not (supertag-view-query--combinator-p (cadr sexp))))
      (list :sexp (cadr sexp) :negated t)
    (list :sexp sexp :negated nil)))

(defun supertag-view-query--group (sexp)
  "Return the group of rows for SEXP: its `and' children, or SEXP alone."
  (if (eq (car-safe sexp) 'and)
      (mapcar #'supertag-view-query--row (cdr sexp))
    (list (supertag-view-query--row sexp))))

(defun supertag-view-query-groups (sexp)
  "Return the groups SEXP holds.  nil gives one empty group."
  (cond
   ((null sexp) (list nil))
   ((and (eq (car-safe sexp) 'or) (cdr sexp))
    (mapcar #'supertag-view-query--group (cdr sexp)))
   (t (list (supertag-view-query--group sexp)))))

(defun supertag-view-query--row-sexp (row)
  "Return ROW as a query condition."
  (if (plist-get row :negated)
      (list 'not (plist-get row :sexp))
    (plist-get row :sexp)))

(defun supertag-view-query--group-sexp (group)
  "Return GROUP as a query, or nil when it has no condition.
One condition stands alone; several sit in one `and'."
  (let ((conditions (mapcar #'supertag-view-query--row-sexp group)))
    (cond ((null conditions) nil)
          ((null (cdr conditions)) (car conditions))
          (t (cons 'and conditions)))))

(defun supertag-view-query-sexp (groups)
  "Return GROUPS as one query, or nil when no group has a condition.
Empty groups are left out: an empty `and' would match every note."
  (let ((queries (delq nil (mapcar #'supertag-view-query--group-sexp groups))))
    (cond ((null queries) nil)
          ((null (cdr queries)) (car queries))
          (t (cons 'or queries)))))

(defun supertag-view-query--full-sexp (scope sexp)
  "Return SEXP inside SCOPE's tag, as a query that stands on its own."
  (cond ((null scope) sexp)
        ((null sexp) (list 'tag scope))
        ((eq (car-safe sexp) 'and) (append (list 'and (list 'tag scope)) (cdr sexp)))
        (t (list 'and (list 'tag scope) sexp))))

;;; --- Results ---

(defun supertag-view-query--stream-input (scope sexp &optional limit)
  "Return the Stream input that shows SEXP inside SCOPE, with LIMIT."
  (append (and scope (list :tag scope))
          (and sexp (list :query sexp))
          (and limit (list :limit limit))))

(defun supertag-view-query--count (scope sexp limit)
  "Return the Stream state for SEXP inside SCOPE, keeping LIMIT notes.
The page counts through Stream's own path, so its numbers are the ones
OPEN STREAM shows: archived notes are left out the same way."
  (let ((supertag-view-stream-arrange-function nil))
    (supertag-view-stream--build-state
     (supertag-view-query--stream-input scope sexp limit))))

(defun supertag-view-query-results (scope groups)
  "Run GROUPS inside SCOPE and return what the page shows.
The plist has :total, :nodes (the first few, newest first), :hidden (the
archived notes left out) and :counts (one per group, nil for an empty
group, or nil altogether when there is one group).  A query the engine
refuses gives :error with its message instead."
  (let ((sexp (supertag-view-query-sexp groups)))
    (condition-case err
        (progn
          (when sexp (supertag-query-validate sexp))
          (let ((state (supertag-view-query--count
                        scope sexp supertag-view-query-preview-count)))
            (list :total (plist-get state :total)
                  :nodes (plist-get state :nodes)
                  :hidden (plist-get state :archived-hidden)
                  :counts
                  (when (cdr groups)
                    (mapcar
                     (lambda (group)
                       (when-let* ((query (supertag-view-query--group-sexp group)))
                         (condition-case nil
                             (plist-get (supertag-view-query--count scope query 0)
                                        :total)
                           (error 'error))))
                     groups)))))
      (error (list :error (error-message-string err))))))

;;; --- Page state ---

(defun supertag-view-query--state (groups &optional base)
  "Return BASE, a page state, holding GROUPS and their fresh results."
  (let ((state (copy-sequence base)))
    (setq state (plist-put state :groups groups))
    (plist-put state :result
               (supertag-view-query-results (plist-get state :scope) groups))))

(defun supertag-view-query--buffer ()
  "Return the live Query page buffer, or signal `user-error'."
  (or (and (derived-mode-p 'supertag-view-query-mode) (current-buffer))
      (get-buffer supertag-view-query--buffer-name)
      (user-error "No Query page is open")))

(defun supertag-view-query--change (function &optional scope-function)
  "Replace the page's groups with FUNCTION's value on them, then count again.
SCOPE-FUNCTION, when given, maps the scope the same way first.  Queries run
here, on the edit, and never when the page is only drawn again."
  (let ((buffer (supertag-view-query--buffer)))
    (with-current-buffer buffer
      (let* ((state textui-state)
             (state (if scope-function
                        (plist-put (copy-sequence state) :scope
                                   (funcall scope-function (plist-get state :scope)))
                      state))
             (groups (funcall function (copy-tree (plist-get state :groups)))))
        (setq-local textui-state
                    (supertag-view-query--state (or groups (list nil)) state))
        (textui-refresh buffer)))))

;;; --- Row labels ---

(defconst supertag-view-query--operators
  '(and or not tag todo task priority property field under children siblings
        after before between term word link exists-link reverse-link has-link
        has-reverse-link recent-days in-month in-year sort-by sum avg min max
        first last unique-count concat count group-by)
  "Operator names the query language reserves.")

(defun supertag-view-query--show (value)
  "Return VALUE as label text: a string as itself, anything else printed."
  (if (stringp value) value (prin1-to-string value)))

(defun supertag-view-query-row-label (row)
  "Return (KIND . VALUE) naming ROW's condition for the page."
  (let* ((sexp (plist-get row :sexp))
         (op (car-safe sexp))
         (args (cdr-safe sexp))
         (show #'supertag-view-query--show)
         (label
          (pcase op
            ('tag (cons "TAG" (concat "#" (funcall show (car args)))))
            ((or 'todo 'task) (cons "TODO" (mapconcat show args " ")))
            ('priority (cons "PRIORITY" (mapconcat show args " ")))
            ((or 'property 'field)
             (cons "PROPERTY" (format "%s = %s" (funcall show (car args))
                                      (funcall show (cadr args)))))
            ('term (cons "TEXT" (funcall show (car args))))
            ('word (cons "WORD" (funcall show (car args))))
            ('recent-days (cons "CREATED" (format "last %s days" (funcall show (car args)))))
            ('after (cons "CREATED" (concat "after " (funcall show (car args)))))
            ('before (cons "CREATED" (concat "before " (funcall show (car args)))))
            ('between (cons "CREATED" (format "%s to %s" (funcall show (car args))
                                               (funcall show (cadr args)))))
            ('in-month (cons "CREATED" (concat "in " (funcall show (car args)))))
            ('in-year (cons "CREATED" (concat "in " (funcall show (car args)))))
            ('under (cons "UNDER" (funcall show (car args))))
            ('children (cons "CHILD OF" (funcall show (car args))))
            ('siblings (cons "SIBLING OF" (funcall show (car args))))
            ((or 'link 'exists-link)
             (cons "LINK" (format "%s → %s" (funcall show (car args))
                                  (prin1-to-string (cadr args)))))
            ('reverse-link
             (cons "LINKED FROM" (format "%s ← %s" (funcall show (car args))
                                         (prin1-to-string (cadr args)))))
            ('has-link (cons "HAS LINK" (funcall show (car args))))
            ('has-reverse-link (cons "LINKED BY" (funcall show (car args))))
            (_
             (if (and (symbolp op) op
                      (not (memq op supertag-view-query--operators))
                      (= (length args) 1) (stringp (car args)))
                 (cons "PROPERTY" (format "%s = %s" op (car args)))
               (cons "QUERY" (prin1-to-string sexp)))))))
    (if (plist-get row :negated)
        (cons (concat "NOT " (car label)) (cdr label))
      label)))

;;; --- Drawing helpers ---

(defun supertag-view-query--pad (text width)
  "Return TEXT clipped with `…' and padded with spaces to WIDTH columns."
  (let ((clipped (supertag-view-helper-clip text (max 1 width) "…")))
    (concat clipped (make-string (max 0 (- width (string-width clipped))) ?\s))))

(defun supertag-view-query--cell (text face width)
  "Return TEXT as a FACE cell, one space inside each edge, WIDTH wide."
  (propertize (supertag-view-query--pad (concat " " text " ") width) 'face face))

(defun supertag-view-query--chip (text face)
  "Return TEXT as a FACE fill as wide as it needs."
  (propertize (concat " " text " ") 'face face))

(defun supertag-view-query--line (value &optional face)
  "Return a TextUI paragraph showing VALUE, in FACE when given.
A paragraph wraps and drops the spaces at its edges; a fill, whose padding
is part of it, goes through `supertag-view-query--static' instead."
  (list :type :text :wrap 'greedy :align 'left
        :value (if face (propertize value 'face face) (copy-sequence value))))

(defun supertag-view-query--static-measure (widget)
  "Return the text of static WIDGET with its faces and properties."
  (copy-sequence (format "%s" (widget-get widget :value))))

(defun supertag-view-query--static-attach (widget from to)
  "Attach static WIDGET to its text between FROM and TO.
Its faces, and the group index a header carries, are put on again because
the text TextUI placed is the measured string without them."
  (widget-put widget :from (copy-marker from t))
  (widget-put widget :to (copy-marker to nil))
  (widget-put widget :delete #'widget-leave-text)
  (widget-put widget :textui-attached t)
  (let* ((value (format "%s" (widget-get widget :value)))
         (end (min (length value) (- to from)))
         (inhibit-read-only t))
    (dolist (property '(face supertag-query-group))
      (let ((position 0))
        (while (< position end)
          (let ((next (min end (next-single-property-change position property value end)))
                (item (get-text-property position property value)))
            (when item
              (put-text-property (+ from position) (+ from next) property item))
            (setq position next)))))))

(define-widget 'supertag-view-query-static 'item
  "One line of text drawn exactly as given: its spaces and faces stay."
  :format "%v"
  :textui-measure #'supertag-view-query--static-measure
  :textui-attach #'supertag-view-query--static-attach)

(defun supertag-view-query--static (value)
  "Return one line showing VALUE exactly, padding and faces included."
  (list :type 'supertag-view-query-static :value value))

(defun supertag-view-query--button (label action focus &optional help)
  "Return a `[ LABEL ]' button running ACTION, restoring point by FOCUS."
  (append (list :type 'textui-button :value label
                :action (lambda (&rest _) (funcall action))
                :layout (list :focus-id focus))
          (and help (list :help-echo help))))

(defun supertag-view-query--link-text (widget)
  "Return the bracket-free label of link WIDGET."
  (format "%s" (widget-get widget :value)))

(defun supertag-view-query--link-create (widget)
  "Insert the label of link WIDGET."
  (insert (supertag-view-query--link-text widget)))

(defun supertag-view-query--link-face (_widget)
  "Draw entry and row links in the ordinary button face."
  'widget-button)

(define-widget 'supertag-view-query-link 'push-button
  "A bracket-free link: a condition row or a note entry."
  :format "%[%v%]"
  :value-create #'supertag-view-query--link-create
  :button-face-get #'supertag-view-query--link-face
  :textui-measure #'supertag-view-query--link-text
  :textui-attach #'textui-widgets-attach-button)

(defun supertag-view-query--link (text action focus &rest properties)
  "Return a link showing TEXT that runs ACTION, restoring point by FOCUS.
PROPERTIES are put on the widget, for commands that read it at point."
  (append (list :type 'supertag-view-query-link :value text
                :action (lambda (&rest _) (funcall action))
                :layout (list :focus-id focus))
          properties))

(defun supertag-view-query--chip-face (index)
  "Return the chip face of group INDEX, rotating through the three."
  (nth (% index 3) '(supertag-view-chip1 supertag-view-chip2 supertag-view-chip3)))

;;; --- Bands ---

(defun supertag-view-query--masthead (state width)
  "Return the masthead of STATE at WIDTH: brand, count, live status."
  (let* ((result (plist-get state :result))
         (error-p (plist-get result :error))
         (available (max 3 (- width 4)))
         (third (/ available 3))
         (left (+ third (if (> (% available 3) 0) 1 0)))
         (middle (+ third (if (> (% available 3) 1) 1 0))))
    (supertag-view-query--static
     (concat (supertag-view-query--cell "SUPERTAG / QUERY" 'supertag-view-chip1 left)
             "  "
             (supertag-view-query--cell
              (if error-p "NO COUNT"
                (format "%d NOTES" (or (plist-get result :total) 0)))
              'supertag-view-mute middle)
             "  "
             (supertag-view-query--cell (if error-p "QUERY / ERROR" "QUERY / LIVE")
                                        'supertag-view-chip3 third)))))

(defun supertag-view-query--manifesto (width)
  "Return the manifesto at WIDTH."
  (list :type :flex :direction :column :gap 0
        :children
        (list (supertag-view-query--static
               (supertag-view-query--cell "FIND NOTES / WHEN ANY GROUP MATCHES."
                                          'supertag-view-panel width))
              (supertag-view-query--static
               (supertag-view-query--cell "A GROUP / NEEDS ALL ITS CONDITIONS."
                                          'supertag-view-panel width))
              (supertag-view-query--line
               "Add conditions to a group.  Groups are alternatives; NOT turns one condition around."))))

(defun supertag-view-query--actions ()
  "Return the action row."
  (list :type :flex :direction :row :gap 2
        :children
        (list (supertag-view-query--button "+ GROUP" #'supertag-view-query-add-group
                                           'add-group "Add an empty group: another alternative")
              (supertag-view-query--button "OPEN STREAM" #'supertag-view-query-open-stream
                                           'open-stream "Show every note found in a Stream")
              (supertag-view-query--button "INSERT BLOCK" #'supertag-view-query-insert-block
                                           'insert-block "Insert the query as an Org query block")
              (supertag-view-query--button "COPY" #'supertag-view-query-copy
                                           'copy "Copy the query")
              (supertag-view-query--button "EDIT AS TEXT" #'supertag-view-query-edit-text
                                           'edit-text "Edit the whole query as an expression")
              (supertag-view-query--button "RESET" #'supertag-view-query-reset
                                           'reset "Start again from one empty group"))))

(defun supertag-view-query--scope-band (scope width)
  "Return the band naming SCOPE, the tag every group stays inside, at WIDTH."
  (list :type :flex :direction :row :gap 2
        :children
        (list (supertag-view-query--static
               (concat (supertag-view-query--chip "SCOPE" 'supertag-view-chip2)
                       " "
                       (propertize
                        (supertag-view-query--pad
                         (format "#%s  every group stays inside it" scope)
                         (max 8 (- width 9 2 16)))
                        'face 'supertag-view-mute)))
              (supertag-view-query--button "DROP SCOPE" #'supertag-view-query-drop-scope
                                           'drop-scope "Search every note, not only this tag"))))

(defun supertag-view-query--row-widget (row group-index row-index inner)
  "Return ROW of group GROUP-INDEX at ROW-INDEX, INNER columns wide."
  (let* ((label (supertag-view-query-row-label row))
         (text (format "+ %-11s %s" (car label) (cdr label)))
         (buttons (+ 2 (string-width "[ NOT ]") 2 (string-width "[ × ]")))
         (text-width (if (< inner 30) inner (- inner buttons)))
         (where (list :group group-index :row row-index)))
    (list :type :flex :direction :row :gap 2
          :children
          (list (apply #'supertag-view-query--link
                       (supertag-view-query--pad text text-width)
                       (lambda () (supertag-view-query--edit-row-at group-index row-index))
                       (list 'row group-index row-index)
                       :supertag-query-where where
                       (list :help-echo (prin1-to-string
                                         (supertag-view-query--row-sexp row))))
                (append (supertag-view-query--button
                         "NOT" (lambda () (supertag-view-query--toggle-not-at group-index row-index))
                         (list 'not group-index row-index) "Turn this condition around")
                        (list :supertag-query-where where))
                (append (supertag-view-query--button
                         "×" (lambda () (supertag-view-query--delete-at group-index row-index))
                         (list 'delete group-index row-index) "Remove this condition")
                        (list :supertag-query-where where))))))

(defun supertag-view-query--group-header (index count width)
  "Return the header of group INDEX showing COUNT, WIDTH columns wide."
  (let* ((label (supertag-view-query--chip (format "GROUP / %02d" (1+ index))
                                           (supertag-view-query--chip-face index)))
         (count-text (cond ((eq count 'error) "ERROR")
                           ((integerp count) (number-to-string count))))
         (count-cell (and count-text
                          (supertag-view-query--chip count-text 'supertag-view-chip3)))
         (gap (max 1 (- width (string-width label) (string-width (or count-cell ""))))))
    (supertag-view-query--static
     (propertize (concat label (make-string gap ?\s) (or count-cell ""))
                 'supertag-query-group index))))

(defun supertag-view-query--group-widget (group index count width)
  "Return group GROUP at INDEX with its COUNT, as one surface WIDTH wide."
  (let ((inner (- width 2))
        (where (list :group index)))
    (list :type :flex :direction :column :gap 1 :padding 1
          :face 'supertag-view-surface
          :children
          (list (supertag-view-query--group-header index count inner)
                (list :type :flex :direction :column :gap 0
                      :children
                      (if group
                          (cl-loop for row in group for row-index from 0
                                   collect (supertag-view-query--row-widget
                                            row index row-index inner))
                        (list (supertag-view-query--line
                               "No condition yet.  An empty group is left out."
                               'supertag-view-mute))))
                (list :type :flex :direction :row :gap 2
                      :children
                      (append
                       (list (append (supertag-view-query--button
                                      "+ CONDITION" (lambda () (supertag-view-query-add index))
                                      (list 'add index) "Add a condition to this group")
                                     (list :supertag-query-where where)))
                       (when (> (length (plist-get textui-state :groups)) 1)
                         (list (append (supertag-view-query--button
                                        "DELETE GROUP"
                                        (lambda () (supertag-view-query--delete-at index nil))
                                        (list 'delete-group index) "Remove this group")
                                       (list :supertag-query-where where))))))))))

(defun supertag-view-query--field (state width)
  "Return the groups of STATE, OR between them, at WIDTH."
  (let* ((groups (plist-get state :groups))
         (counts (plist-get (plist-get state :result) :counts))
         children)
    (cl-loop for group in groups for index from 0
             do (when (> index 0)
                  (push (supertag-view-query--static
                         (supertag-view-query--chip "OR" 'supertag-view-chip2))
                        children))
             (push (supertag-view-query--group-widget
                    group index (nth index counts) width)
                   children))
    (list :type :flex :direction :column :gap 1 :children (nreverse children))))

(defun supertag-view-query--entry (node width)
  "Return the entry link of NODE at WIDTH: title, then its day."
  (let* ((id (plist-get node :id))
         (date (or (supertag-view-stream--node-date node) ""))
         (title (concat "→ " (supertag-view-stream--node-title node)))
         (title-width (max 8 (- width (string-width date) 2))))
    (supertag-view-query--link
     (concat (supertag-view-query--pad title title-width) "  " date)
     (lambda () (supertag-view-node-open id))
     (list 'entry id)
     :help-echo "Open this note in Node View")))

(defun supertag-view-query--results-band (state width)
  "Return the notes STATE found, at WIDTH."
  (let* ((result (plist-get state :result))
         (nodes (plist-get result :nodes))
         (total (or (plist-get result :total) 0))
         (hidden (or (plist-get result :hidden) 0)))
    (list :type :flex :direction :column :gap 0
          :children
          (append
           (list (supertag-view-query--static
                  (supertag-view-query--chip
                   (if (plist-get result :error) "RESULTS / NONE"
                     (format "RESULTS / %d NOTES" total))
                   'supertag-view-chip2)))
           (cond
            ((plist-get result :error)
             (list (supertag-view-query--line
                    (concat "The query cannot run: " (plist-get result :error))
                    'supertag-view-mute)))
            ((null nodes)
             (list (supertag-view-query--line "No note matches." 'supertag-view-mute)))
            (t (mapcar (lambda (node) (supertag-view-query--entry node width)) nodes)))
           (when (> total (length nodes))
             (list (supertag-view-query--line
                    (format "+ %d more in the Stream." (- total (length nodes)))
                    'supertag-view-mute)))
           (when (> hidden 0)
             (list (supertag-view-query--line
                    (format "%d archived notes left out." hidden)
                    'supertag-view-mute)))))))

(defun supertag-view-query--colophon (state)
  "Return the colophon of STATE: rule, the query as text, the brand."
  (let ((sexp (supertag-view-query--full-sexp
               (plist-get state :scope)
               (supertag-view-query-sexp (plist-get state :groups)))))
    (list :type :flex :direction :column :gap 0
          :children
          (list (supertag-view-query--line "+ . + . + . + . + . + ." 'supertag-view-rule)
                (supertag-view-query--line
                 (concat "01 / QUERY  " (if sexp (prin1-to-string sexp) "every note"))
                 'supertag-view-mute)
                (supertag-view-query--line "SUPERTAG / QUERY" 'supertag-view-mute)))))

(defun supertag-view-query--frame (width)
  "Return the Query page at WIDTH from the cached state.
Drawing never runs a query; `supertag-view-query--change' does."
  (let ((state textui-state))
    (list
     (list :type :flex :direction :column :gap 1
           :children
           (delq nil
                 (list (supertag-view-query--masthead state width)
                       (supertag-view-query--manifesto width)
                       (when-let* ((scope (plist-get state :scope)))
                         (supertag-view-query--scope-band scope width))
                       (supertag-view-query--actions)
                       (supertag-view-query--field state width)
                       (supertag-view-query--results-band state width)
                       (supertag-view-query--colophon state)))))))

;;; --- Point ---

(defun supertag-view-query--where ()
  "Return (:group G :row R) for point; :row is nil off a condition row."
  (or (when-let* ((widget (widget-at)))
        (widget-get widget :supertag-query-where))
      (save-excursion
        (let ((group (get-text-property (point) 'supertag-query-group)))
          (unless group
            (when-let* ((match (text-property-search-backward
                                'supertag-query-group nil
                                (lambda (_ value) value))))
              (setq group (prop-match-value match))))
          (and group (list :group group))))))

(defun supertag-view-query--group-at-point ()
  "Return the index of the group at point, or the last group."
  (or (plist-get (supertag-view-query--where) :group)
      (1- (length (plist-get textui-state :groups)))))

;;; --- Edits ---

(defun supertag-view-query--add-row (group-index sexp negated)
  "Add condition SEXP, NEGATED when non-nil, to the group at GROUP-INDEX."
  (supertag-view-query--change
   (lambda (groups)
     (let ((row (if negated
                    (list :sexp sexp :negated t)
                  (supertag-view-query--row sexp))))
       (setf (nth group-index groups)
             (append (nth group-index groups) (list row)))
       groups))))

(defun supertag-view-query--toggle-not-at (group-index row-index)
  "Turn the condition at GROUP-INDEX and ROW-INDEX around."
  (supertag-view-query--change
   (lambda (groups)
     (let ((row (nth row-index (nth group-index groups))))
       (setf (nth row-index (nth group-index groups))
             (plist-put (copy-sequence row) :negated (not (plist-get row :negated))))
       groups))))

(defun supertag-view-query--delete-at (group-index row-index)
  "Remove the condition at GROUP-INDEX and ROW-INDEX.
ROW-INDEX nil removes the whole group."
  (supertag-view-query--change
   (lambda (groups)
     (if row-index
         (progn
           (setf (nth group-index groups)
                 (append (cl-subseq (nth group-index groups) 0 row-index)
                         (nthcdr (1+ row-index) (nth group-index groups))))
           groups)
       (append (cl-subseq groups 0 group-index)
               (nthcdr (1+ group-index) groups))))))

(defun supertag-view-query--read-sexp (prompt initial)
  "Read one query expression with PROMPT, starting from INITIAL.
Signal `user-error' when it does not read or the engine refuses it."
  (let* ((text (read-from-minibuffer prompt initial nil nil nil initial))
         (sexp (condition-case nil
                   (car (read-from-string (supertag-query-expand text)))
                 (error (user-error "Not one expression: %s" text)))))
    (condition-case err
        (supertag-query-validate sexp)
      (error (user-error "%s" (error-message-string err))))
    sexp))

(defun supertag-view-query--edit-row-at (group-index row-index)
  "Edit the condition at GROUP-INDEX and ROW-INDEX as text."
  (let* ((row (nth row-index (nth group-index (plist-get textui-state :groups))))
         (sexp (supertag-view-query--read-sexp
                "Condition: "
                (prin1-to-string (supertag-view-query--row-sexp row)))))
    (supertag-view-query--change
     (lambda (groups)
       (setf (nth row-index (nth group-index groups))
             (supertag-view-query--row sexp))
       groups))))

;;; --- Adding a condition: one key per operator ---

(defun supertag-view-query--add-from-transient (op)
  "Read OP's arguments and add the condition to the transient's group."
  (let ((group (transient-scope))
        (negated (member "--not" (transient-args 'supertag-view-query-add))))
    (supertag-view-query--add-row
     group (supertag-query-block--read-condition-args op) negated)))

(defmacro supertag-view-query--define-adders (&rest ops)
  "Define one transient suffix per operator name in OPS."
  `(progn
     ,@(mapcar
        (lambda (op)
          `(transient-define-suffix
             ,(intern (format "supertag-view-query--add-%s" op)) ()
             ,(format "Add a `%s' condition to the group." op)
             (interactive)
             (supertag-view-query--add-from-transient ,op)))
        ops)))

(supertag-view-query--define-adders
 "tag" "property" "todo" "priority" "word" "term"
 "recent-days" "after" "before" "between" "in-month" "in-year"
 "under" "children" "siblings" "link" "reverse-link" "has-link" "has-reverse-link")

(defun supertag-view-query--add-description ()
  "Return the title of the add-condition menu."
  (format "Add a condition to GROUP / %02d" (1+ (or (transient-scope) 0))))

(transient-define-prefix supertag-view-query-add (group)
  "Add a condition to GROUP, choosing its kind with one key."
  [:description supertag-view-query--add-description
   ["Content"
    ("t" "tag" supertag-view-query--add-tag)
    ("p" "property" supertag-view-query--add-property)
    ("o" "todo state" supertag-view-query--add-todo)
    ("P" "priority" supertag-view-query--add-priority)
    ("w" "word anywhere" supertag-view-query--add-word)
    ("x" "text in title or body" supertag-view-query--add-term)]
   ["Created"
    ("r" "in the last N days" supertag-view-query--add-recent-days)
    ("a" "after" supertag-view-query--add-after)
    ("b" "before" supertag-view-query--add-before)
    ("B" "between" supertag-view-query--add-between)
    ("m" "in month" supertag-view-query--add-in-month)
    ("y" "in year" supertag-view-query--add-in-year)]
   ["Outline and links"
    ("u" "under a node" supertag-view-query--add-under)
    ("c" "child of a node" supertag-view-query--add-children)
    ("s" "sibling of a node" supertag-view-query--add-siblings)
    ("l" "links to" supertag-view-query--add-link)
    ("L" "linked from" supertag-view-query--add-reverse-link)
    ("h" "has a link" supertag-view-query--add-has-link)
    ("H" "has an incoming link" supertag-view-query--add-has-reverse-link)]]
  [("!" "NOT: turn the condition around" "--not")]
  (interactive (progn
                 (unless (derived-mode-p 'supertag-view-query-mode)
                   (user-error "Not on the Query page"))
                 (list (supertag-view-query--group-at-point))))
  (transient-setup 'supertag-view-query-add nil nil :scope group))

;;; --- Commands ---

(defun supertag-view-query-add-group ()
  "Add an empty group: another alternative."
  (interactive)
  (supertag-view-query--change (lambda (groups) (append groups (list nil)))))

(defun supertag-view-query-toggle-not ()
  "Turn the condition at point around."
  (interactive)
  (let ((where (supertag-view-query--where)))
    (unless (plist-get where :row) (user-error "No condition at point"))
    (supertag-view-query--toggle-not-at (plist-get where :group) (plist-get where :row))))

(defun supertag-view-query-delete ()
  "Remove the condition at point, or the group when point is on its header."
  (interactive)
  (let ((where (supertag-view-query--where)))
    (unless where (user-error "No condition or group at point"))
    (supertag-view-query--delete-at (plist-get where :group) (plist-get where :row))))

(defun supertag-view-query-edit-row ()
  "Edit the condition at point as text."
  (interactive)
  (let ((where (supertag-view-query--where)))
    (unless (plist-get where :row) (user-error "No condition at point"))
    (supertag-view-query--edit-row-at (plist-get where :group) (plist-get where :row))))

(defun supertag-view-query-edit-text ()
  "Edit the whole query as one expression; the page takes it apart again."
  (interactive)
  (let* ((current (supertag-view-query-sexp (plist-get textui-state :groups)))
         (sexp (supertag-view-query--read-sexp
                "Query: " (if current (prin1-to-string current) ""))))
    (supertag-view-query--change
     (lambda (_groups) (supertag-view-query-groups sexp)))))

(defun supertag-view-query-reset ()
  "Start again from one empty group."
  (interactive)
  (supertag-view-query--change (lambda (_groups) (list nil))))

(defun supertag-view-query-recount ()
  "Run the query again, for notes that changed since the last edit."
  (interactive)
  (supertag-view-query--change #'identity))

(defun supertag-view-query-drop-scope ()
  "Search every note, not only the scope's tag."
  (interactive)
  (supertag-view-query--change #'identity #'ignore))

(defun supertag-view-query--current-full-sexp ()
  "Return the page's query with its scope folded in."
  (supertag-view-query--full-sexp
   (plist-get textui-state :scope)
   (supertag-view-query-sexp (plist-get textui-state :groups))))

(defun supertag-view-query-copy ()
  "Copy the query, scope included, as text."
  (interactive)
  (let ((sexp (or (supertag-view-query--current-full-sexp)
                  (user-error "The query has no condition yet"))))
    (kill-new (prin1-to-string sexp))
    (message "Copied: %S" sexp)))

(defun supertag-view-query-insert-block ()
  "Insert the query as an Org query block where the page was opened."
  (interactive)
  (let ((sexp (or (supertag-view-query--current-full-sexp)
                  (user-error "The query has no condition yet")))
        (marker (plist-get textui-state :origin)))
    (unless (and (markerp marker) (buffer-live-p (marker-buffer marker))
                 (with-current-buffer (marker-buffer marker)
                   (and (derived-mode-p 'org-mode) (not buffer-read-only))))
      (user-error "Open the Query page from an Org buffer to insert a block; COPY works anywhere"))
    (with-current-buffer (marker-buffer marker)
      (save-excursion
        (goto-char marker)
        (insert (format supertag-view-query--block-template (prin1-to-string sexp)))))
    (pop-to-buffer (marker-buffer marker))
    (goto-char marker)
    (message "Inserted the query block")))

(defun supertag-view-query-open-stream ()
  "Show every note the query finds in a Stream.
A page opened from a Stream replaces that Stream."
  (interactive)
  (let* ((scope (plist-get textui-state :scope))
         (sexp (supertag-view-query-sexp (plist-get textui-state :groups)))
         (input (if (and (null scope) (eq (car-safe sexp) 'tag)
                         (stringp (cadr sexp)) (null (cddr sexp)))
                    ;; One tag is that tag's own Stream, as `find' opens it.
                    (list :tag (cadr sexp))
                  (supertag-view-query--stream-input scope sexp)))
         (stream (plist-get textui-state :stream))
         (origin (plist-get textui-state :window-configuration)))
    (when (plist-get (plist-get textui-state :result) :error)
      (user-error "Fix the query first: %s"
                  (plist-get (plist-get textui-state :result) :error)))
    (quit-window)
    ;; The edited Stream takes the place of the one the page came from.
    (when (and (buffer-live-p stream)
               (not (equal (plist-get (buffer-local-value 'supertag-view--instance stream)
                                      :input)
                           input)))
      (kill-buffer stream))
    (supertag-view-stream--open input origin)))

(defun supertag-view-query-quit ()
  "Leave the Query page and restore the windows it was opened from."
  (interactive)
  (let ((origin (plist-get textui-state :window-configuration)))
    (quit-window)
    (when (window-configuration-p origin)
      (set-window-configuration origin))))

;;; --- Opening the page ---

(defvar supertag-view-query-mode-map
  (let ((map (make-sparse-keymap)))
    (define-key map (kbd "TAB") #'widget-forward)
    (define-key map (kbd "<backtab>") #'widget-backward)
    (define-key map (kbd "n") #'widget-forward)
    (define-key map (kbd "p") #'widget-backward)
    (define-key map (kbd "a") #'supertag-view-query-add)
    (define-key map (kbd "+") #'supertag-view-query-add-group)
    (define-key map (kbd "!") #'supertag-view-query-toggle-not)
    (define-key map (kbd "d") #'supertag-view-query-delete)
    (define-key map (kbd "e") #'supertag-view-query-edit-row)
    (define-key map (kbd "E") #'supertag-view-query-edit-text)
    (define-key map (kbd "s") #'supertag-view-query-open-stream)
    (define-key map (kbd "i") #'supertag-view-query-insert-block)
    (define-key map (kbd "w") #'supertag-view-query-copy)
    (define-key map (kbd "g") #'supertag-view-query-recount)
    (define-key map (kbd "q") #'supertag-view-query-quit)
    (define-key map (kbd "?") #'describe-mode)
    map)
  "Keymap for `supertag-view-query-mode'.")

(define-derived-mode supertag-view-query-mode textui-mode "Supertag-Query"
  "The Query page: groups of conditions, alternatives to each other.

a adds a condition to the group at point (one key per kind; ! inside that
menu adds it turned around), + adds a group, ! turns the condition at point
around, d removes it (on a group header, the group), e edits it as text and
E edits the whole query as text.  s opens the Stream, i inserts an Org
query block, w copies the query, g counts again and q quits.  TAB and
S-TAB move among buttons; RET and mouse-1 activate.

\\{supertag-view-query-mode-map}"
  :group 'supertag-view-query
  (setq-local buffer-read-only t
              truncate-lines t)
  (supertag-view-apply-palette-locally 'neon))

(supertag-view-register-modal-state 'supertag-view-query-mode)
(put 'supertag-view-query-mode 'completion-predicate #'ignore)

(defun supertag-view-query--open (sexp &rest properties)
  "Open the Query page on SEXP, with PROPERTIES in its state.
PROPERTIES may name :scope, :origin (a marker where INSERT BLOCK writes),
:stream (the Stream buffer the page edits) and :window-configuration."
  (let ((buffer (get-buffer-create supertag-view-query--buffer-name)))
    (with-current-buffer buffer
      (unless (derived-mode-p 'supertag-view-query-mode)
        (supertag-view-query-mode)))
    (textui-open supertag-view-query--buffer-name #'supertag-view-query--frame
                 (supertag-view-query--state (supertag-view-query-groups sexp)
                                             properties))
    (pop-to-buffer buffer)
    (goto-char (point-min))
    (ignore-errors (widget-forward 1))
    buffer))

;;;###autoload
(defun supertag-view-query (&optional sexp)
  "Open the Query page and build a query from groups of conditions.
Called from Lisp with SEXP, start from that query."
  (interactive)
  (supertag-view-query--open
   sexp
   :origin (point-marker)
   :window-configuration (current-window-configuration)))

;;;###autoload
(defun supertag-view-query-edit-stream ()
  "Edit the current Stream's query on the Query page.
The Stream's tag stays as the page's scope; OPEN STREAM replaces this
Stream with the edited one."
  (interactive)
  (let* ((main (or (supertag-view-stream--resolve-main-buffer)
                   (user-error "Not in a Stream View")))
         (input (plist-get (buffer-local-value 'supertag-view--instance main) :input)))
    (supertag-view-query--open
     (plist-get input :query)
     :scope (plist-get input :tag)
     :stream main
     :window-configuration
     (buffer-local-value 'supertag-view-stream--origin-window-configuration main))))

(provide 'supertag-view-query)

;;; supertag-view-query.el ends here
