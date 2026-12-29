;;; supertag-stream-agent.el --- A Stream laid out for its kind of note -*- lexical-binding: t; -*-

;;; Commentary:

;; A Stream agent makes the Stream of one tag fit what the user keeps there.
;; The user says one sentence; a model writes the agent once; from then on it
;; runs without a model, every time the Stream is drawn.
;;
;; An agent is a data file, stream-agents/NAME.eld beside the notes:
;;
;;   (:name "contact"
;;    :sentence "the sentence it was made from"
;;    :revisions ("each change the user asked for" ...)
;;    :scope (:tag TAG-ID)
;;    :fields ((:name "LAST_CONTACT" :shape date)
;;             (:name "TIER" :shape choice :values ("核心" "亲密" "熟识")))
;;    :view "(lambda (data width) ...)"
;;    :actions ((:key "c" :label "..." :field "LAST_CONTACT" :value today)
;;              (:key "1" :label "..." :field "TIER" :value "核心")))
;;
;; Who decides what:
;;
;; - Scope.  An agent applies to every Stream whose nodes all lie in its
;;   scope, so a narrowed Stream and a query Stream over the same notes get
;;   it without any rule of inheritance.  The smallest matching scope wins.
;; - View.  Model code, run in the child Emacs of `supertag-summary-runner'
;;   with its whitelist.  It returns data only: groups, their order and one
;;   line per node.  Stream draws the titles, bodies, selection and its own
;;   keys.  Nodes the view leaves out are drawn in a last group: an agent can
;;   reorder, never hide.
;; - Fields.  Properties are made for the user's need, so the agent declares
;;   the ones it writes.  The declaration is the field's rule for every node
;;   in scope, whichever file it lives in; Org has no per-tag rule.
;; - Actions.  Data, not code: a key writes one declared field on the node
;;   at point.  The value is today, the creation day, a fixed value, one the
;;   user picks or one the user types; the values come from Org's KEY_ALL
;;   where the node lives, then the agent's declaration, then the values
;;   already in use.  SCHEDULED and DEADLINE are the exception: Org owns
;;   them, so a key may write them undeclared, as a date, when the user's
;;   words ask to put a note on a day.
;;
;; Design and revision hold a new agent to rules that code can check, and
;; refuse it, so the model writes it again, when one fails: every record
;; placed in a group, a Stream of one note drawn, no key that breaks the
;; view.  Then the model is shown what the agent draws on the real records,
;; without titles or values: logic that runs but does not do what was asked
;; is the usual failure.
;;
;; `supertag-stream-agent-manage' lists every agent, with its tag, its
;; state and its sentence; from there one is opened, shown, revised,
;; stopped, started again or deleted.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'seq)
(require 'supertag-meta)
(require 'supertag-schema)
(require 'supertag-summary)
(require 'supertag-view-stream)

(defgroup supertag-stream-agent nil
  "Streams laid out by an agent a model writes from one sentence."
  :group 'supertag)

(defcustom supertag-stream-agent-directory nil
  "Directory where Stream agents are kept, one NAME.eld each.
Nil means `stream-agents/' under the sync directory, beside summary
panels, or under `supertag-data-directory' when no sync directory is set."
  :type '(choice (const :tag "Beside the notes" nil) directory)
  :group 'supertag-stream-agent)

(defcustom supertag-stream-agent-width 100
  "Width an agent's lines are fitted to."
  :type 'integer
  :group 'supertag-stream-agent)

(defconst supertag-stream-agent-max-depth 4
  "Deepest indent a row of an agent's view may ask for.")

(defcustom supertag-stream-agent-self-check-rounds 2
  "How many times a newly written agent is shown what it draws."
  :type 'integer
  :group 'supertag-stream-agent)

(defconst supertag-stream-agent--own-keys '("R" "C")
  "Keys every agent's Stream gives to revising and showing the agent.")

(defconst supertag-stream-agent--values '(today created choose ask)
  "What an action may write besides a fixed string.")

(defconst supertag-stream-agent--shapes '(date number text choice)
  "Shapes a declared field may have.")

(defconst supertag-stream-agent--planning-fields '("SCHEDULED" "DEADLINE")
  "Org's own dates an action may write without declaring them.
Org owns their rule and their form, `<2026-10-27 Tue>', and agenda reads
them, so a date set in a Stream is the same date everywhere.")

(defvar supertag-stream-agent--last nil
  "The outcome of the last design or revision, kept for inspection.")

;;; Files

(defun supertag-stream-agent--directory ()
  "Return the directory agents are kept in."
  (file-name-as-directory
   (expand-file-name
    (or supertag-stream-agent-directory
        (expand-file-name
         "stream-agents"
         (or (car (supertag-sync--effective-directories))
             supertag-data-directory))))))

(defun supertag-stream-agent--file (name)
  "Return the file of the agent NAME."
  (expand-file-name (concat name ".eld") (supertag-stream-agent--directory)))

(defun supertag-stream-agent--read (file)
  "Return the agent kept in FILE, or nil."
  (ignore-errors
    (with-temp-buffer
      (insert-file-contents file)
      (read (current-buffer)))))

(defun supertag-stream-agent--write (agent)
  "Keep AGENT in its file and return it."
  (let ((file (supertag-stream-agent--file (plist-get agent :name))))
    (make-directory (file-name-directory file) t)
    (with-temp-file file
      (let ((print-length nil) (print-level nil))
        (prin1 agent (current-buffer))
        (insert "\n"))))
  agent)

;;; Rules

(defun supertag-stream-agent--reserved-keys ()
  "Return the keys an action may not take."
  (let (keys)
    (map-keymap (lambda (event _)
                  (when (characterp event) (push (string event) keys)))
                supertag-view-stream-mode-map)
    (append supertag-stream-agent--own-keys keys)))

(defun supertag-stream-agent--reserved-field-p (name)
  "Return non-nil when NAME is a property Org or Supertag owns."
  (let ((name (upcase name)))
    (or (member name '("ID" "CREATED" "CATEGORY" "VISIBILITY" "COLUMNS"
                       "LOGGING" "ARCHIVE" "STYLE" "ORDERED" "NOBLOCKING"))
        (member name org-special-properties)
        (string-suffix-p "_ALL" name))))

(defun supertag-stream-agent--planning-p (field)
  "Return non-nil when FIELD is SCHEDULED or DEADLINE."
  (and (stringp field)
       (member (upcase field) supertag-stream-agent--planning-fields)))

(defun supertag-stream-agent--scope-ids (scope)
  "Return the node IDs SCOPE covers, resolving a tag the way Stream does."
  (pcase scope
    (`(:tag ,tag) (supertag-view-api-nodes-by-tag tag t))
    (`(:query ,query) (supertag-query-node-ids query))
    (_ nil)))

(defun supertag-stream-agent--declared (agent field)
  "Return AGENT's declaration of FIELD, or nil."
  (seq-find (lambda (spec) (equal (plist-get spec :name) field))
            (plist-get agent :fields)))

(defun supertag-stream-agent--field-values (field ids)
  "Return the distinct values FIELD has on the nodes IDS."
  (let (values)
    (dolist (node (supertag-view-api-get-entities :nodes ids))
      (when-let* ((value (supertag-meta-node-value node field)))
        (cl-pushnew (format "%s" value) values :test #'equal)))
    (nreverse values)))

(defun supertag-stream-agent--org-allowed (id field)
  "Return the values Org declares for FIELD where node ID lives, or nil."
  (when-let* ((marker (ignore-errors (supertag-node-location-find id))))
    (prog1 (with-current-buffer (marker-buffer marker)
             (org-with-wide-buffer
              (goto-char marker)
              (mapcar #'substring-no-properties
                      (let ((org-property-allowed-value-functions nil))
                        (ignore-errors
                          (org-property-get-allowed-values (point) field))))))
      (set-marker marker nil))))

(defun supertag-stream-agent--tag-allowed (agent field id)
  "Return the values a tag declares for FIELD, or nil.
The tags are those of node ID, or without ID the one AGENT is for."
  (plist-get (supertag-schema-declaration
              (if id
                  (plist-get (supertag-node-get id) :tags)
                (pcase (plist-get agent :scope) (`(:tag ,tag) (list tag))))
              field)
             :values))

(defun supertag-stream-agent--choices (agent field ids &optional id)
  "Return the values FIELD may take on node ID among IDS.
Org's declaration where ID lives comes first, then a tag's, then AGENT's,
then the values the nodes IDS already use."
  (delete-dups
   (append (and id (supertag-stream-agent--org-allowed id field))
           (copy-sequence (supertag-stream-agent--tag-allowed agent field id))
           (copy-sequence (plist-get (supertag-stream-agent--declared agent field)
                                     :values))
           (supertag-stream-agent--field-values field ids))))

(defun supertag-stream-agent--field-refused (spec)
  "Return why the field declaration SPEC is refused, or nil."
  (let ((name (plist-get spec :name))
        (shape (plist-get spec :shape))
        (values (plist-get spec :values)))
    (cond
     ((not (and (stringp name)
                (equal name (upcase name))
                (string-match-p "\\`[[:alpha:]][[:alnum:]_-]*\\'" name)))
      (format "Field name %S must use capital letters, digits, underscores and hyphens" name))
     ((supertag-stream-agent--reserved-field-p name)
      (format "Field %s belongs to Org or Supertag; pick another name" name))
     ((not (memq shape supertag-stream-agent--shapes))
      (format "Field %s has :shape %S, which is not one of date, number, text, choice" name shape))
     ((and (eq shape 'choice)
           (not (and (consp values) (seq-every-p #'stringp values))))
      (format "Field %s is a choice; list its values in :values" name)))))

(defun supertag-stream-agent--action-refused (agent action ids reserved)
  "Return why ACTION of AGENT over IDS is refused, or nil.
RESERVED are the keys an action may not take."
  (let* ((key (plist-get action :key))
         (field (plist-get action :field))
         (value (plist-get action :value))
         (spec (and (stringp field) (supertag-stream-agent--declared agent field))))
    (cond
     ((not (and (stringp key) (= (length key) 1)))
      (format "Action key %S must be one character" key))
     ((member key reserved) (format "Action key %s is already taken by the Stream" key))
     ((not (stringp field)) (format "Action field %S must be a string" field))
     ((supertag-stream-agent--planning-p field)
      (unless (memq value '(today created ask))
        (format "%s is an Org date; the action value can only be today, created or ask" field)))
     ((supertag-stream-agent--reserved-field-p field)
      (format "Field %s belongs to Org or Supertag; an action cannot write it" field))
     ;; Declared, not merely present: a field already on some note would
     ;; otherwise make the agent fail the day that value is removed.
     ((null spec)
      (format "Field %s is not declared in :fields; every field an action writes must be declared, including existing ones"
              field))
     ((not (or (stringp value) (memq value supertag-stream-agent--values)))
      (format "Action value %S must be today, created, choose, ask or a string" value))
     ((and (eq value 'ask) spec (eq (plist-get spec :shape) 'choice))
      (format "Field %s is a choice; use choose, not ask, to let the user pick" field))
     ((and (memq value '(today created)) spec
           (not (eq (plist-get spec :shape) 'date)))
      (format "Field %s is not a date; it cannot take %s" field value))
     ((and (eq value 'choose)
           (null (supertag-stream-agent--choices agent field ids)))
      (format "Field %s has no values to pick from: declare it as a choice in :fields with :values"
              field))
     ((and (stringp value)
           (not (member value (supertag-stream-agent--choices agent field ids))))
      (format "Value %S is not among the values of field %s" value field)))))

(defun supertag-stream-agent--refused (agent)
  "Return why AGENT may not be used, or nil."
  (let ((ids (supertag-stream-agent--scope-ids (plist-get agent :scope)))
        (reserved (supertag-stream-agent--reserved-keys)))
    (cond
     ((not (stringp (plist-get agent :name))) "No :name")
     ((not (stringp (plist-get agent :view))) "No :view")
     ((null ids) (format "Scope %S has no nodes" (plist-get agent :scope)))
     ((seq-some #'supertag-stream-agent--field-refused (plist-get agent :fields)))
     (t (seq-some (lambda (action)
                    (supertag-stream-agent--action-refused agent action ids reserved))
                  (plist-get agent :actions))))))

;;; Agents and matching

(defun supertag-stream-agent--all ()
  "Return every kept agent as (AGENT . TROUBLE), by name.
TROUBLE is why the agent may not be used, or nil."
  (let ((directory (supertag-stream-agent--directory))
        agents)
    (dolist (file (and (file-directory-p directory)
                       (directory-files directory t "\\.eld\\'")))
      (if-let* ((agent (supertag-stream-agent--read file)))
          (push (cons agent (supertag-stream-agent--refused agent)) agents)
        (push (cons (list :name (file-name-base file)) "File cannot be read") agents)))
    (sort agents (lambda (a b) (string< (plist-get (car a) :name)
                                        (plist-get (car b) :name))))))

(defun supertag-stream-agent--agents ()
  "Return the kept agents that may be used and are not stopped, by name."
  (delq nil (mapcar (lambda (entry)
                      (and (null (cdr entry))
                           (not (plist-get (car entry) :disabled))
                           (car entry)))
                    (supertag-stream-agent--all))))

(defun supertag-stream-agent--match (ids)
  "Return the agent for a Stream of IDS, or nil.
The agent's scope must hold every ID; the smallest such scope wins."
  (when ids
    (let (best best-size)
      (dolist (agent (supertag-stream-agent--agents))
        (let* ((scope (supertag-stream-agent--scope-ids (plist-get agent :scope)))
               (table (make-hash-table :test 'equal :size (length scope))))
          (dolist (id scope) (puthash id t table))
          (when (and (cl-every (lambda (id) (gethash id table)) ids)
                     (or (null best-size) (< (length scope) best-size)))
            (setq best agent best-size (length scope)))))
      best)))

;;; Records and the view

(defconst supertag-stream-agent--helpers
  '((days . (lambda (from to)
              "Whole days from FROM to TO, both \"YYYY-MM-DD\"; nil if either is not."
              (when (and (stringp from) (stringp to)
                         (= (length from) 10) (= (length to) 10))
                (round (/ (- (float-time
                              (encode-time 0 0 12
                                           (string-to-number (substring to 8 10))
                                           (string-to-number (substring to 5 7))
                                           (string-to-number (substring to 0 4))))
                             (float-time
                              (encode-time 0 0 12
                                           (string-to-number (substring from 8 10))
                                           (string-to-number (substring from 5 7))
                                           (string-to-number (substring from 0 4)))))
                          86400))))))
  "Functions bound around every view.
Date arithmetic is done once here, at noon, so a time zone or daylight
saving change cannot shift a day.")

(defun supertag-stream-agent--above-p (upper node)
  "Return non-nil when heading UPPER sits above heading NODE in one outline.
Both are in the same file, UPPER's outline path is a proper prefix of
NODE's, and UPPER starts first.  `:parent-id' cannot answer this: sync
points it at the file node, not the heading above."
  (let ((upper-olp (plist-get upper :olp))
        (olp (plist-get node :olp))
        (upper-pos (plist-get upper :position))
        (pos (plist-get node :position)))
    (and upper-olp olp
         (equal (plist-get upper :file) (plist-get node :file))
         (< (length upper-olp) (length olp))
         (equal upper-olp (seq-take olp (length upper-olp)))
         (or (not (numberp upper-pos)) (not (numberp pos)) (< upper-pos pos)))))

(defun supertag-stream-agent--parent-ref (node nodes refs)
  "Return the :ref in REFS of NODE's nearest ancestor among NODES, or nil.
REFS maps node IDs to refs.  Ancestors outside the Stream are passed over,
so a task under a heading the Stream leaves out still finds its project."
  (let (best)
    (dolist (upper nodes)
      (when (and (not (eq upper node))
                 (supertag-stream-agent--above-p upper node)
                 (or (null best)
                     (> (length (plist-get upper :olp))
                        (length (plist-get best :olp)))))
        (setq best upper)))
    (and best (gethash (plist-get best :id) refs))))

(defun supertag-stream-agent--records (nodes)
  "Return (INDEX . DATA) for NODES.
DATA has the record shape summary uses, plus :touched, the day a node last
changed, and where the node sits in its outline: :level, :path (the
headings above it) and :parent (the ref of its nearest ancestor in the
Stream).  INDEX maps each record's :ref to its node."
  (let ((index (make-hash-table :test 'equal))
        (refs (make-hash-table :test 'equal))
        (number 0))
    (dolist (node nodes)
      (puthash (plist-get node :id) (format "n%d" (cl-incf number)) refs))
    (cons index
          (list
           :today (format-time-string "%Y-%m-%d")
           :total (length nodes)
           :records
           (mapcar
            (lambda (node)
              (let ((ref (gethash (plist-get node :id) refs))
                    (day (supertag-summary--node-day node)))
                (puthash ref node index)
                (list :ref ref
                      :level (or (plist-get node :level) 1)
                      :path (butlast (plist-get node :olp))
                      :parent (supertag-stream-agent--parent-ref node nodes refs)
                      :title (supertag-summary--node-title node)
                      :todo (plist-get node :todo)
                      :tags (mapcar #'supertag-tag--name (plist-get node :tags))
                      :day (and day (= (length day) 10) day)
                      :scheduled (supertag-summary--date (plist-get node :scheduled))
                      :deadline (supertag-summary--date (plist-get node :deadline))
                      :file (file-name-nondirectory (or (plist-get node :file) ""))
                      :props (supertag-summary--props node)
                      :touched (when-let* ((time (plist-get node :modified-at)))
                                 (format-time-string "%Y-%m-%d" time)))))
            nodes)))))

(defun supertag-stream-agent--call-helpers (code)
  "Return CODE with a quoted helper name after funcall or apply unquoted.
Helpers are bound as variables, so (funcall \\='days ...) would look up a
global function that does not exist.  Models write it that way often."
  (let ((case-fold-search nil))
    (dolist (name (mapcar #'car supertag-stream-agent--helpers) code)
      (setq code (replace-regexp-in-string
                  (format "(\\(funcall\\|apply\\)[ \t\n]+\\(?:'\\|#'\\)\\(%s\\)\\_>"
                          (regexp-quote (symbol-name name)))
                  "(\\1 \\2" code)))))

(defun supertag-stream-agent--run (code data width)
  "Run view CODE on DATA at WIDTH in the child Emacs.
Return (:ok FRAME) or (:failed REASON)."
  (setq code (supertag-stream-agent--call-helpers code))
  (if-let* ((why (supertag-summary--unbalanced code)))
      (list :failed why)
    (let ((files (mapcar (lambda (_) (make-temp-file "supertag-stream-agent" nil ".el"))
                         '(code data helpers out))))
      (unwind-protect
          (pcase-let ((`(,code-file ,data-file ,helpers-file ,out-file) files)
                      (print-length nil) (print-level nil)
                      (coding-system-for-write 'utf-8))
            (with-temp-file code-file (insert code))
            (with-temp-file data-file (prin1 data (current-buffer)))
            (with-temp-file helpers-file
              (prin1 supertag-stream-agent--helpers (current-buffer)))
            (pcase (supertag-summary--run-child
                    (list code-file data-file out-file (number-to-string width)
                          helpers-file))
              (`(0 . ,_) (list :ok (supertag-stream-agent--read out-file)))
              (`(nil . ,_) (list :failed "Timed out"))
              (`(,_ . ,output)
               (list :failed (string-remove-prefix "ERROR: " output)))))
        (dolist (file files)
          (when (file-exists-p file) (delete-file file)))))))

(defun supertag-stream-agent--line (value width)
  "Return VALUE as one line no wider than WIDTH, or nil."
  (when (stringp value)
    (let ((line (string-trim (car (split-string value "\n")))))
      (unless (string-empty-p line)
        (truncate-string-to-width line width nil nil "…")))))

(defun supertag-stream-agent--frame (frame index nodes width)
  "Check FRAME against INDEX and return (:header :notes :groups :omitted).
Groups are (LABEL ROW ...), a ROW being (NODE . LINE), or (NODE LINE DEPTH
BODY) when the row asked to be indented or to leave out its body.  NODES
missing from FRAME go to a last group, so none is hidden."
  (unless (and (listp frame) (listp (plist-get frame :groups)))
    (error "The view must return (:header … :notes … :groups (…))"))
  (let ((seen (make-hash-table :test 'equal))
        groups)
    (dolist (group (plist-get frame :groups))
      (let (rows)
        (dolist (row (plist-get group :rows))
          (let ((node (gethash (plist-get row :ref) index))
                (depth (plist-get row :depth)))
            (unless node (error "A row refers to a record that does not exist: %S" (plist-get row :ref)))
            (unless (or (null depth)
                        (and (natnump depth)
                             (<= depth supertag-stream-agent-max-depth)))
              (error ":depth must be an integer from 0 to %d, got %S"
                     supertag-stream-agent-max-depth depth))
            (unless (gethash (plist-get node :id) seen)
              (puthash (plist-get node :id) t seen)
              (let ((line (supertag-stream-agent--line (plist-get row :line) width))
                    (bare (and (plist-member row :body) (null (plist-get row :body)))))
                (push (if (or bare (and depth (> depth 0)))
                          (list node line (or depth 0) (not bare))
                        (cons node line))
                      rows)))))
        (when rows
          (push (cons (or (supertag-stream-agent--line (plist-get group :label) width) "")
                      (nreverse rows))
                groups))))
    (let ((omitted (cl-remove-if (lambda (node) (gethash (plist-get node :id) seen))
                                 nodes)))
      (when omitted
        (push (cons "Others" (mapcar #'list omitted)) groups))
      (list :header (supertag-stream-agent--line (plist-get frame :header) width)
            :notes (supertag-stream-agent--line (plist-get frame :notes) width)
            :groups (nreverse groups)
            :omitted (length omitted)))))

(defun supertag-stream-agent--draw (agent nodes &optional width)
  "Return AGENT's drawing of NODES at WIDTH, or (:failed REASON)."
  (let ((width (or width supertag-stream-agent-width)))
    (pcase-let ((`(,index . ,data) (supertag-stream-agent--records nodes)))
      (pcase (supertag-stream-agent--run (plist-get agent :view) data width)
        (`(:ok ,frame)
         (condition-case err
             (supertag-stream-agent--frame frame index nodes width)
           (error (list :failed (error-message-string err)))))
        (failed failed)))))

;;; Drawing in Stream

(supertag-widget-register 'supertag-stream-agent-gap
  (lambda (_props) (insert "  ")))

(defun supertag-stream-agent--fields-line (agent)
  "Return the fields AGENT declares as one line, or nil."
  (when-let* ((fields (plist-get agent :fields)))
    (concat "FIELDS / "
            (mapconcat (lambda (spec)
                         (format "%s %s" (plist-get spec :name)
                                 (pcase (plist-get spec :shape)
                                   ('choice (string-join (plist-get spec :values) ", "))
                                   ('date "date") ('number "number") (_ "text"))))
                       fields "  "))))

(defun supertag-stream-agent--buttons (agent)
  "Return the REVISE, CODE and REFRESH row of AGENT.
Buttons for the mouse and keys for the keyboard run the same commands."
  (let ((name (plist-get agent :name)))
    (list :type :stack :spacing 0
          :children
          (append
           (mapcan (lambda (button)
                     (list (list :type :button :label (format "[ %s ]" (car button))
                                 :action (cdr button) :help-echo (car button)
                                 :newline nil)
                           (list :type :supertag-stream-agent-gap)))
                   (list (cons "REVISE"
                               (lambda (&rest _)
                                 (supertag-stream-agent-revise
                                  name (read-string (format "How should %s change: " name)))))
                         (cons "CODE" (lambda (&rest _) (supertag-stream-agent-show name)))
                         (cons "REFRESH" (lambda (&rest _) (supertag-view-refresh)))))
           (list (list :type :text
                       :content (propertize "R revise  C code  g refresh"
                                            'font-lock-face
                                            'supertag-view-stream-line-face)))))))

(defun supertag-stream-agent--header (agent drawing failed)
  "Return the header widgets of AGENT's Stream.
DRAWING is what the view returned; FAILED, when non-nil, why it could not draw."
  (list
   (list :type :text
         :content
         (string-join
          (delq nil
                (list (propertize (format " AGENT / %s " (upcase (plist-get agent :name)))
                                  'font-lock-face 'supertag-view-stream-date-face)
                      (and failed (format "Cannot draw: %s" failed))
                      (plist-get drawing :header)
                      (plist-get drawing :notes)
                      (supertag-stream-agent--fields-line agent)
                      (when-let* ((actions (plist-get agent :actions)))
                        (mapconcat (lambda (action)
                                     (format "[%s] %s" (plist-get action :key)
                                             (plist-get action :label)))
                                   actions "  "))))
          "\n"))
   (supertag-stream-agent--buttons agent)))

(defun supertag-stream-agent--keymap (agent)
  "Return the Stream keymap with AGENT's keys."
  (let ((map (make-sparse-keymap)))
    (set-keymap-parent map supertag-view-stream-mode-map)
    (define-key map (kbd "R") #'supertag-stream-agent-revise)
    (define-key map (kbd "C") #'supertag-stream-agent-show)
    (dolist (action (plist-get agent :actions))
      (let ((action action))
        (define-key map (kbd (plist-get action :key))
                    (lambda ()
                      (interactive)
                      (supertag-stream-agent--act action)))))
    map))

(defun supertag-stream-agent-arrange (input state)
  "Arrange the Stream STATE built from INPUT by the agent whose scope holds it.
Return STATE unchanged when no agent matches.  This is
`supertag-view-stream-arrange-function'."
  (let ((agent (supertag-stream-agent--match (supertag-view-stream--input-ids input))))
    (if (not agent)
        state
      (let* ((nodes (plist-get state :nodes))
             (drawing (supertag-stream-agent--draw agent nodes))
             (failed (plist-get drawing :failed))
             (groups (if failed
                         (list (cons "Others" (mapcar #'list nodes)))
                       (plist-get drawing :groups))))
        (append (list :agent agent
                      :arrangement (list :header (supertag-stream-agent--header
                                                  agent drawing failed)
                                         :groups groups
                                         :keymap (supertag-stream-agent--keymap agent)))
                (plist-put (copy-sequence state) :nodes
                           (mapcan (lambda (group) (mapcar #'car (cdr group)))
                                   groups)))))))

;;; Actions

(defun supertag-stream-agent--current ()
  "Return the agent that drew this Stream, or nil."
  (and (boundp 'supertag-view--instance)
       (plist-get (plist-get supertag-view--instance :state) :agent)))

(defun supertag-stream-agent--value (agent action node ids)
  "Return the text ACTION of AGENT writes on NODE; IDS is the agent's scope."
  (let* ((field (plist-get action :field))
         (planning (supertag-stream-agent--planning-p field))
         (existing (unless planning (supertag-stream-agent--field-values field ids)))
         ;; Follow the tag's declaration, then the field's existing values; a
         ;; new field gets an Org date.
         ;; A bare day is what Org schedules from: it writes <2026-10-27 Tue>.
         (day (if planning
                  (lambda (time) (format-time-string "%Y-%m-%d" time))
                (lambda (time)
                  (supertag-service-org-date-text-for
                   (plist-get node :id) field existing time)))))
    (pcase (plist-get action :value)
      ('today (funcall day nil))
      ('created (funcall day (or (supertag-view-stream--created-time node)
                                 (user-error "This node has no creation time"))))
      ('choose (completing-read
                (format "%s: " field)
                (supertag-stream-agent--choices agent field ids (plist-get node :id))
                nil t))
      ('ask (supertag-stream-agent--ask-value
             field (if planning
                       'date
                     (plist-get (supertag-stream-agent--declared agent field) :shape))
             (plist-get action :label) day))
      ((and (pred stringp) value) value))))

(defun supertag-stream-agent--ask-value (field shape label day)
  "Ask the user for a value of FIELD, whose shape is SHAPE.
LABEL names the action; DAY formats a date as the field's values are."
  (let ((prompt (format "%s（%s）：" label field)))
    (pcase shape
      ('date (funcall day (org-read-date nil t nil prompt)))
      ('number (number-to-string (read-number prompt)))
      (_ (let ((text (string-trim (read-string prompt))))
           (when (string-empty-p text) (user-error "Nothing written"))
           (replace-regexp-in-string "[\n\r]+" " " text))))))

(defun supertag-stream-agent--act (action)
  "Do ACTION on the node at point and keep the cursor on the same row.
The node may move to another group; the cursor does not follow it."
  (let* ((main (current-buffer))
         (agent (or (supertag-stream-agent--current) (user-error "No agent here")))
         (id (or (supertag-view-stream--current-node-id) (user-error "No node at point")))
         (row (cl-position id (supertag-view-stream--node-ids main) :test #'equal)))
    (supertag-service-org-set-property
     id (plist-get action :field)
     (supertag-stream-agent--value
      agent action (supertag-node-get id)
      (supertag-stream-agent--scope-ids (plist-get agent :scope))))
    (supertag-view-refresh)
    (when-let* ((ids (supertag-view-stream--node-ids main)))
      (supertag-view-stream--select-node main (nth (min (or row 0) (1- (length ids))) ids)))))

;;; Showing an agent

(defun supertag-stream-agent--read-name ()
  "Return the agent of this Stream, or one the user picks."
  (or (plist-get (supertag-stream-agent--current) :name)
      (completing-read "Agent: "
                       (mapcar (lambda (agent) (plist-get agent :name))
                               (supertag-stream-agent--agents))
                       nil t)))

(defun supertag-stream-agent-show (name)
  "Show the agent NAME: its sentence, revisions, fields, actions and view."
  (interactive (list (supertag-stream-agent--read-name)))
  (let ((agent (or (supertag-stream-agent--read (supertag-stream-agent--file name))
                   (user-error "No agent named %s" name)))
        (print-length nil) (print-level nil))
    (with-current-buffer (get-buffer-create (format "*Supertag Stream Agent: %s*" name))
      (let ((inhibit-read-only t))
        (erase-buffer)
        (insert (format ";; %s\n" (plist-get agent :sentence)))
        (dolist (change (plist-get agent :revisions))
          (insert (format ";; Revised: %s\n" change)))
        (insert "\n:fields\n")
        (pp (plist-get agent :fields) (current-buffer))
        (insert "\n:actions\n")
        (pp (plist-get agent :actions) (current-buffer))
        (insert "\n:view\n")
        (pp (car (read-from-string (plist-get agent :view))) (current-buffer)))
      (emacs-lisp-mode)
      (goto-char (point-min))
      (view-mode 1)
      (pop-to-buffer (current-buffer)))))

(defun supertag-stream-agent--refresh-streams ()
  "Redraw every open Stream, so a new or changed agent shows."
  (dolist (buffer (buffer-list))
    (with-current-buffer buffer
      (when (derived-mode-p 'supertag-view-stream-mode)
        (supertag-view-refresh)))))

(defun supertag-stream-agent--show-stream (scope)
  "Show the Stream of SCOPE, opening one when none is open.
SCOPE is an agent scope, (:tag NAME) or (:query EXPR), or a tag name."
  (let ((input (if (stringp scope) (list :tag scope)
                 (let ((tag (plist-get scope :tag)))
                   (if tag (list :tag tag)
                     (list :query (plist-get scope :query)))))))
    (if-let* ((open (seq-find
                     (lambda (buffer)
                       (with-current-buffer buffer
                         (and (derived-mode-p 'supertag-view-stream-mode)
                              (equal (plist-get supertag-view--instance :input)
                                     input))))
                     (buffer-list))))
        (pop-to-buffer open)
      (supertag-view-stream--open input))))

;;; Design

(defconst supertag-stream-agent--system
  (concat
   "你为用户的一条 Stream 写一个嵌入式代理。Stream 是一列笔记。\
Stream 自己画每条笔记的标题、标签和正文，自己负责选中、打开和编辑；\
代理只决定：怎么分组、组内谁在前、每条笔记标题后面加一句什么，以及用户能按哪些键做什么。

只输出一个表达式，不要解释，不要代码块标记：

(:fields (字段 …)
 :actions (动作 …)
 :view (lambda (data width) …))

* data
(:today \"YYYY-MM-DD\" :total 条数 :records (记录 …))
每条记录：(:ref \"n1\" :title 标题 :todo 状态或nil :tags (标签名 …) :day \"YYYY-MM-DD\"（这条笔记属于哪天，优先用它写的 CREATED）\
 :scheduled :deadline（\"YYYY-MM-DD\" 或 nil） :file 文件名\
 :props ((\"属性名\" . 值) …) :touched \"YYYY-MM-DD\"（最后一次改动）\
 :level 大纲层级（0 是整个文件，1 是一级标题） :path (上面各级标题 …)\
 :parent 这条笔记在本 Stream 里最近的上级记录的 :ref，或 nil)

* view 返回
(:header \"一行概况\" :notes \"一句说明或 nil\"\
 :groups ((:label \"组名\" :rows ((:ref \"n1\" :line \"一句注释\") …)) …))
- 界面上的文字（:header、:notes、组名、:line、动作的 :label）都用用户那句话的语言写。\
- 每个 :ref 最多出现一次。:line 是一行，不超过 width 个字符；标题 Stream 已经画了，不要重复标题。
- 行可以加 :depth 整数（0 到 " (number-to-string supertag-stream-agent-max-depth) "），\
Stream 会把这一行往里缩进这么多级。只有用户的话要求显示层级时才用，例如\"任务挂在它的项目下面\"：\
先放上级那一行，紧接着放它下面的行，下面的行 :depth 比上级大 1，上下级靠 :parent 认。\
用户没要求就不要写 :depth；只想标出所属，可以在 :line 里写 :path 的最后一项。
- Stream 默认在每条标题下面显示几行正文。行加 :body nil 就只显示标题。\
只有用户的话要求时才用，例如\"只看标题\"\"不显示正文\"\"任务列表紧凑一点\"；\
可以只对一部分行用，比如项目显示正文、任务只显示标题。用户没要求就不要写 :body。
- 页面是 Org 的缓冲区，/ * _ = ~ + 会被当成 Org 的标记。分隔几项用逗号（,）或 ·，不要用这些符号。
- 每条记录都必须列进你的某个组；漏掉任何一条，代理会被拒绝，要你重写。\
（用户收窄 Stream 后，没列出的记录会被放进最后的\"Others\"，那只是兜底。）
- records 可能只有 1 条（用户收窄之后），view 也要能画。
- 用户的话里有做不到的部分，就在 :notes 里如实说一句，不要声称做到了，也不要悄悄删掉。

* 日期
算两个日期相差几天，一律用 (funcall days 从 到)，两个参数都是 \"YYYY-MM-DD\"，返回整数天，参数不是日期时返回 nil。\
不要自己用 float-time 或 86400 算天数。

* 能用的函数
只能用这些：" (mapconcat #'symbol-name supertag-summary-runner-allowed " ")
   "，以及 seq- 开头的函数。不能读写文件、不能联网、不能调用模型。\
变量名不要和函数同名（例如不要用 record、list、string、length、format 当变量名）。

" supertag-summary-property-guide "

* 动作要写的属性
- 用户的话需要记下什么，就为它设计一个属性。动作要写的属性都在 :fields 里声明：\
(:name \"名字\" :shape 形状)，形状是 date、number、text、choice 之一。\
choice 还要给出可选值：(:name \"TIER\" :shape choice :values (\"核心\" \"亲密\" \"熟识\"))。
- 这条声明就是这个属性在整个标签下的规则，不管笔记在哪个文件里，都按它来写。
- 新名字用大写字母、数字和下划线，说清是什么（LAST_CONTACT，不要 LC）。\
已有的属性意思相同就沿用它的名字，一字不改（HOW-LONG 不要写成 HOW_LONG），但只要动作会写它，也照样要声明。
- 不能用 TODO、PRIORITY、TAGS 这些 Org 自己的属性，也不能用 _ALL 结尾的名字。\
SCHEDULED、DEADLINE 见下面\"计划日期\"。
- 日期由 Stream 按 Org 的格式写入（如 [2026-10-24 Sat]），读的时候 data 里已经是 \"YYYY-MM-DD\"。

* 计划日期
- 只有用户的话要求给笔记排日期时（安排在某天、提醒、截止、推迟到某天），动作才写 SCHEDULED 或 DEADLINE。\
用户没提，就不要加这类动作，也不要为日期另造属性。
- 计划在某天做用 SCHEDULED，必须在某天前完成用 DEADLINE。
- 这两个不在 :fields 里声明，Org 管它们的写法；动作直接写 :field \"SCHEDULED\" 或 :field \"DEADLINE\"，\
:value 只能是 today、created 或 ask（弹出选日期，用户可以输入 +1w 这样的相对日期）。
- 写入后 Org agenda 也会看到这个日期；data 里的 :scheduled、:deadline 就是它们。

* 动作
每个动作：(:key \"c\" :label \"按钮说明\" :field \"属性名\" :value 值)
- :key 是一个字符，不能是 n p e v f u m g q . , [ ] ? R C（Stream 已经用了）。
- :value 是 today（写今天，只用于 date）、created（写这条笔记的创建日期，只用于 date）、\
choose（让用户从可选值里选一个）、ask（让用户自己输入一个值：date 弹出选日期，number 输入数字，\
text 输入一行文字；choice 不用 ask，用 choose），或者一个字符串（直接写这个值，必须是这个属性的可选值或已有的值）。
- 一组固定的选择（比如四个层级）可以每个值一个键，也可以一个键加 choose。
- :field 是 :fields 里声明过的属性，或者 SCHEDULED、DEADLINE（见\"计划日期\"）。
- 动作只会把这一个属性写到用户当前选中的那条笔记上。不能新建笔记、不能写别的东西、不能定时运行。
- 动作写完后 Stream 会重画，光标停在原来的行位置。没有需要的动作就写 :actions nil。")
  "System prompt asking for a Stream agent.")

(defun supertag-stream-agent--prompt (tag sentence)
  "Return the prompt asking for the agent of TAG from SENTENCE.
It names the properties in scope and shows six records, whose non-date
property values read …; no body is sent."
  (let* ((ids (supertag-view-api-nodes-by-tag tag t))
         (records (plist-get (cdr (supertag-stream-agent--records
                                   (supertag-view-api-get-entities :nodes ids)))
                             :records))
         (print-length nil) (print-level nil))
    (format "用户的话：%s\n\n这条 Stream 是 #%s 下的 %d 条笔记。\n\n已有的属性：\n%s\n\n今天是 %s。前 6 条记录（非日期的属性值换成了 …）：\n%s"
            sentence (supertag-tag--name tag) (length ids)
            (or (supertag-summary-property-lines records) "（没有）")
            (format-time-string "%Y-%m-%d")
            (mapconcat (lambda (entry)
                         (prin1-to-string (supertag-summary-property-mask entry)))
                       (seq-take records 6) "\n"))))

(defun supertag-stream-agent--parse (response)
  "Return (:ok FIELDS ACTIONS VIEW-CODE) from RESPONSE, or (:failed REASON)."
  (let ((text (supertag-summary--strip-fence response)))
    ;; A model often explains before the expression; start at it.
    (when (string-match "^(:" text)
      (setq text (substring text (match-beginning 0))))
    (if-let* ((why (supertag-summary--unbalanced text)))
        (list :failed why)
      (condition-case err
          (let ((form (car (read-from-string text))))
            (cond
             ((not (and (consp form) (keywordp (car form))))
              (list :failed "输出必须是一个 (:fields … :actions … :view (lambda (data width) …)) 表达式"))
             ((not (eq (car-safe (plist-get form :view)) 'lambda))
              (list :failed ":view 必须是 (lambda (data width) …)"))
             (t (list :ok (plist-get form :fields) (plist-get form :actions)
                      (let ((print-length nil) (print-level nil))
                        (prin1-to-string (plist-get form :view)))))))
        (error (list :failed (format "读不出表达式：%s" (error-message-string err))))))))

(defun supertag-stream-agent--check (agent)
  "Return nil when AGENT passes the rules code can check, or why not.
It must draw its scope at 100 and 80 columns, place every record in a
group, draw a Stream of one note, and still draw after each of its keys."
  (or (supertag-stream-agent--refused agent)
      (let* ((ids (supertag-stream-agent--scope-ids (plist-get agent :scope)))
             (nodes (supertag-view-api-get-entities :nodes ids))
             (drawing nil))
        (or (seq-some (lambda (width)
                        (let ((drawn (supertag-stream-agent--draw agent nodes width)))
                          (setq drawing (or drawing drawn))
                          (when-let* ((why (plist-get drawn :failed)))
                            (format "宽度 %d：%s" width why))))
                      '(100 80))
            (let ((omitted (or (plist-get drawing :omitted) 0)))
              (when (> omitted 0)
                (format "有 %d 条记录没有列进任何组，会掉进最后的「Others」。每条记录都要由 view 列进某个组" omitted)))
            (when-let* ((why (and nodes
                                  (plist-get (supertag-stream-agent--draw
                                              agent (list (car nodes)))
                                             :failed))))
              (format "Stream 只剩 1 条笔记时（比如用户收窄之后）画不出来：%s" why))
            (seq-some
             (lambda (action)
               (when nodes
               (let* ((id (plist-get (car nodes) :id))
                      (value (supertag-stream-agent--probe-value agent action ids id)))
                 (when value
                   (when-let* ((why (plist-get
                                     (supertag-stream-agent--draw
                                      agent (supertag-stream-agent--with-value
                                             nodes id (plist-get action :field) value))
                                     :failed)))
                     (format "按 %s 写入 %s=%s 之后画不出来：%s" (plist-get action :key)
                             (plist-get action :field) value why))))))
             (plist-get agent :actions))))))

(defun supertag-stream-agent--where (drawing id)
  "Return (LABEL POSITION GROUP) of node ID in DRAWING, or nil."
  (cl-loop for group in (plist-get drawing :groups)
           for g from 1
           for pos = (cl-position id (cdr group)
                                  :key (lambda (row) (plist-get (car row) :id))
                                  :test #'equal)
           when pos return (list (car group) (1+ pos) g)))

(defun supertag-stream-agent--probe-value (agent action ids id)
  "Return a value ACTION could write on node ID, or nil when it can't say."
  (let ((field (plist-get action :field)))
    (if (supertag-stream-agent--planning-p field)
        (and (memq (plist-get action :value) '(today ask))
             (format-time-string "<%Y-%m-%d %a>"))
      (pcase (plist-get action :value)
        ('today (format-time-string "[%Y-%m-%d %a]"))
        ('choose (car (supertag-stream-agent--choices agent field ids id)))
        ('ask (pcase (plist-get (supertag-stream-agent--declared agent field) :shape)
                ('date (format-time-string "[%Y-%m-%d %a]"))
                ('number "3")
                (_ "example")))
        ((and (pred stringp) value) value)))))

(defun supertag-stream-agent--with-value (nodes id field value)
  "Return NODES with FIELD of node ID set to VALUE, in memory only.
SCHEDULED and DEADLINE live on the node itself, not among its values."
  (mapcar (lambda (node)
            (cond
             ((not (equal (plist-get node :id) id)) node)
             ((supertag-stream-agent--planning-p field)
              (plist-put (copy-sequence node) (intern (concat ":" (downcase field))) value))
             (t (supertag-meta-node-with-value node field value))))
          nodes))

(defun supertag-stream-agent--ancestor-p (ancestor-id node)
  "Return non-nil when ANCESTOR-ID is above NODE in its outline."
  (when-let* ((upper (supertag-node-get ancestor-id)))
    (supertag-stream-agent--above-p upper node)))

(defun supertag-stream-agent--indents (groups)
  "Return (INDENTED . MISPLACED) for the rows of GROUPS.
A row is misplaced when the nearest row above it, in its group, with a
smaller depth is not one of its ancestors."
  (let ((indented 0) (misplaced 0))
    (dolist (group groups)
      (let (above)
        (dolist (row (cdr group))
          (let ((depth (if (consp (cdr row)) (nth 2 row) 0)))
            (when (> depth 0)
              (cl-incf indented)
              (let ((upper (cl-find-if (lambda (seen) (< (cdr seen) depth)) above)))
                (unless (and upper (supertag-stream-agent--ancestor-p
                                    (plist-get (car upper) :id) (car row)))
                  (cl-incf misplaced))))
            (push (cons (car row) depth) above)))))
    (cons indented misplaced)))

(defun supertag-stream-agent--report (agent)
  "Describe AGENT's drawing of its real records, without titles or values.
Give the groups and their sizes, and where a node goes when each action is
pressed: the facts a model needs to see whether it did what was asked."
  (let* ((ids (supertag-stream-agent--scope-ids (plist-get agent :scope)))
         (nodes (supertag-view-api-get-entities :nodes ids))
         (drawing (supertag-stream-agent--draw agent nodes))
         (groups (plist-get drawing :groups))
         (omitted (or (plist-get drawing :omitted) 0))
         lines)
    (push (format "共 %d 条，分成 %d 组（按页面上的顺序）：" (length nodes) (length groups))
          lines)
    (cl-loop for group in groups for g from 1
             do (push (format "  %d. %s：%d 条%s" g (car group) (length (cdr group))
                              (if (and (= g (length groups)) (> omitted 0))
                                  "（你没列出、Stream 补上的）" ""))
                      lines))
    (when (> omitted 0)
      (push (format "注意：有 %d 条你没有列出，它们排在最后。" omitted) lines))
    (pcase-let ((`(,indented . ,misplaced) (supertag-stream-agent--indents groups)))
      (when (> indented 0)
        (push (format "缩进的行 %d 条，其中 %d 条没有排在它的上级下面。"
                      indented misplaced)
              lines)))
    (let ((bare (cl-loop for group in groups
                         sum (cl-count-if (lambda (row)
                                            (and (consp (cdr row)) (not (nth 3 row))))
                                          (cdr group)))))
      (when (> bare 0)
        (push (format "只显示标题、不显示正文的行 %d 条。" bare) lines)))
    (dolist (action (plist-get agent :actions))
      ;; Press it on the first node of the first group and of the last.
      (let (tried)
        (dolist (group (delete-dups (list (car groups) (car (last groups)))))
          (let* ((id (plist-get (car (cadr group)) :id))
                 (value (and id (not (member id tried))
                             (supertag-stream-agent--probe-value agent action ids id))))
            (when value
              (push id tried)
              (let* ((before (supertag-stream-agent--where drawing id))
                     (after-drawing (supertag-stream-agent--draw
                                     agent (supertag-stream-agent--with-value
                                            nodes id (plist-get action :field) value)))
                     (after (and (not (plist-get after-drawing :failed))
                                 (supertag-stream-agent--where after-drawing id))))
                (push (format "按 %s（%s，写 %s=%s）：一条原在第 %d 组「%s」第 %d 位 → %s"
                              (plist-get action :key) (plist-get action :label)
                              (plist-get action :field) value
                              (nth 2 before) (nth 0 before) (nth 1 before)
                              (cond ((plist-get after-drawing :failed)
                                     (format "画不出来：%s" (plist-get after-drawing :failed)))
                                    (after (format "第 %d 组「%s」第 %d 位（共 %d 组）"
                                                   (nth 2 after) (nth 0 after) (nth 1 after)
                                                   (length (plist-get after-drawing :groups))))))
                      lines)))))))
    (string-join (nreverse lines) "\n")))

(defun supertag-stream-agent--note (job verdict response)
  "Record on JOB one attempt: its VERDICT and the model's RESPONSE."
  (plist-put job :attempts
             (append (plist-get job :attempts) (list (list verdict response)))))

(defun supertag-stream-agent--finish (job agent)
  "Keep AGENT, the outcome of JOB, and show its Stream."
  (supertag-stream-agent--write agent)
  (setq supertag-stream-agent--last (plist-put job :outcome 'kept))
  (supertag-stream-agent--refresh-streams)
  (supertag-stream-agent--show-stream (plist-get agent :scope))
  (message "Stream agent %s kept" (plist-get agent :name)))

(defun supertag-stream-agent--give-up (job why)
  "End JOB without an agent, because of WHY."
  (setq supertag-stream-agent--last (plist-put (plist-put job :outcome 'none) :why why))
  (message "Stream agent %s: no agent was accepted: %s" (plist-get job :name) why))

(defun supertag-stream-agent--ask (job prompt tries)
  "Ask the model for JOB's agent with PROMPT; retry TRIES more times."
  (supertag-summary--ask
   prompt supertag-stream-agent--system
   (lambda (response status)
     ;; Superchat swallows errors raised here; say them.
     (condition-case err
         (supertag-stream-agent--handle job response status tries)
       (error
        (supertag-stream-agent--give-up job (error-message-string err)))))))

(defun supertag-stream-agent--handle (job response status tries)
  "Check RESPONSE for JOB; self-check it, keep it, retry, or give up."
  (let* ((parsed (if (eq status 'completed)
                     (supertag-stream-agent--parse response)
                   (list :failed (format "%s: %s" status response))))
         (agent (and (eq (car parsed) :ok)
                     (list :name (plist-get job :name)
                           :sentence (plist-get job :sentence)
                           :revisions (plist-get job :revisions)
                           :scope (list :tag (plist-get job :tag))
                           :fields (nth 1 parsed)
                           :actions (nth 2 parsed)
                           :view (nth 3 parsed))))
         (why (if agent (supertag-stream-agent--check agent) (cadr parsed))))
    (supertag-stream-agent--note job why response)
    (cond
     ((and (null why) (> (plist-get job :checks) 0))
      (supertag-stream-agent--self-check job agent response tries))
     ((null why) (supertag-stream-agent--finish job agent))
     ((and (eq status 'completed) (> tries 0))
      (supertag-stream-agent--ask
       job
       (format "%s\n\n你上次的输出是：\n%s\n\n它被拒绝了：%s\n请改正后重新输出完整的表达式。"
               (plist-get job :base) response why)
       (1- tries)))
     (t (supertag-stream-agent--give-up job why)))))

(defun supertag-stream-agent--self-check (job agent response tries)
  "Show the model what AGENT draws; keep it on OK, otherwise take its fix.
RESPONSE is what the model wrote; TRIES how many retries remain."
  (let ((report (supertag-stream-agent--report agent)))
    (plist-put job :checks (1- (plist-get job :checks)))
    (supertag-stream-agent--note job (concat "self-check:\n" report) nil)
    (message "Stream agent %s: checking what it draws…" (plist-get job :name))
    (supertag-summary--ask
     (format "%s\n\n你写的代理是：\n%s\n\n它已经能运行。用户真实数据画出的结果（不含标题和属性值）：\n%s\n\n\
对照用户的话逐条检查：分组和顺序对不对；该在某组的记录有没有掉进最后；每个按键之后，那条记录是不是到了用户说的位置。\n\
全部符合，只输出 OK。有不符合的，输出改正后的完整表达式（不要解释）。"
             (plist-get job :base) response report)
     supertag-stream-agent--system
     (lambda (reply status)
       (condition-case err
           (cond
            ((and (eq status 'completed)
                  (string-match-p "\\`[ \t\n]*OK[ \t\n。.]*\\'" (or reply "")))
             (supertag-stream-agent--note job "self-check: OK" reply)
             (supertag-stream-agent--finish job agent))
            ((eq status 'completed)
             (supertag-stream-agent--handle job reply status (max tries 2)))
            ;; The check could not run; keep what already works.
            (t (supertag-stream-agent--finish job agent)))
         (error
          (supertag-stream-agent--give-up job (error-message-string err))))))))

(defun supertag-stream-agent--start (tag sentence revisions base)
  "Ask for the agent of TAG from SENTENCE and REVISIONS with prompt BASE."
  (let ((job (list :name (supertag-tag--name tag) :tag tag :sentence sentence
                   :revisions revisions :base base
                   :checks supertag-stream-agent-self-check-rounds
                   :attempts nil)))
    (setq supertag-stream-agent--last job)
    (supertag-stream-agent--ask job base 2)))

(defun supertag-stream-agent-design (tag sentence)
  "Have the model write the agent of the Stream of TAG from SENTENCE.
The agent is kept beside the notes and used by every Stream of TAG."
  (interactive
   (list (plist-get (supertag-view--read-tag) :value)
         (read-string "What should this Stream do: ")))
  (let* ((tag (or (supertag-view-api-tag-id tag) (user-error "No tag named %s" tag)))
         (name (supertag-tag--name tag)))
    (when (and (file-exists-p (supertag-stream-agent--file name))
               (not (yes-or-no-p (format "Replace the agent of #%s? " name))))
      (user-error "Kept the agent of #%s" name))
    (message "Stream agent %s: asking the model…" name)
    (supertag-stream-agent--start tag sentence nil
                                  (supertag-stream-agent--prompt tag sentence))))

(defun supertag-stream-agent-revise (name change)
  "Have the model change the agent NAME as CHANGE says.
The model sees the agent as it is and every change asked before.  Only the
user's words are kept as revisions, never the model's own checks."
  (interactive
   (let ((name (supertag-stream-agent--read-name)))
     (list name (read-string (format "How should %s change: " name)))))
  (let* ((agent (or (supertag-stream-agent--read (supertag-stream-agent--file name))
                    (user-error "No agent named %s" name)))
         (tag (plist-get (plist-get agent :scope) :tag))
         (before (plist-get agent :revisions))
         (undeclared (seq-uniq
                      (seq-remove (lambda (field)
                                    (or (supertag-stream-agent--planning-p field)
                                        (supertag-stream-agent--declared agent field)))
                                  (mapcar (lambda (a) (plist-get a :field))
                                          (plist-get agent :actions)))))
         (print-length nil) (print-level nil))
    (message "Stream agent %s: asking the model to revise…" name)
    (supertag-stream-agent--start
     tag (plist-get agent :sentence) (append before (list change))
     (format "%s\n\n这个代理现在是：\n(:fields %S\n :actions %S\n :view %s)\n%s%s\n这次用户要求：%s\n\n\
在现在的代理上改，用户没提到的部分保持不变。输出完整的表达式。"
             (supertag-stream-agent--prompt tag (plist-get agent :sentence))
             (plist-get agent :fields) (plist-get agent :actions) (plist-get agent :view)
             (if before
                 (concat "\n用户之前要求过的修改（都要继续满足）：\n"
                         (mapconcat (lambda (c) (concat "- " c)) before "\n") "\n")
               "")
             (if undeclared
                 (format "\n动作要写的字段 %s 还没有在 :fields 里声明，这次一并补上。\n"
                         (string-join undeclared "、"))
               "")
             change))))

;;; Managing agents

(defun supertag-stream-agent--state (entry)
  "Return the state of ENTRY, an (AGENT . TROUBLE) pair, as a word."
  (cond ((cdr entry) "broken")
        ((plist-get (car entry) :disabled) "stopped")
        (t "active")))

(defun supertag-stream-agent--pick (&optional predicate)
  "Have the user pick a kept agent; return its (AGENT . TROUBLE) pair.
PREDICATE, when given, keeps only the pairs it accepts."
  (let* ((entries (or (seq-filter (or predicate #'identity)
                                  (supertag-stream-agent--all))
                      (user-error "No Stream agent yet; make one with `supertag-stream-agent-design'")))
         (table (mapcar (lambda (entry) (cons (plist-get (car entry) :name) entry))
                        entries))
         (completion-extra-properties
          (list :annotation-function
                (lambda (name)
                  (let ((entry (cdr (assoc name table))))
                    (format "  %s  %s" (supertag-stream-agent--state entry)
                            (or (cdr entry) (plist-get (car entry) :sentence) "")))))))
    (cdr (assoc (completing-read "Stream agent: " table nil t
                                 (plist-get (supertag-stream-agent--current) :name))
                table))))

(defun supertag-stream-agent--set-disabled (name disabled)
  "Stop the agent NAME when DISABLED is non-nil, else start it again."
  (let ((agent (or (supertag-stream-agent--read (supertag-stream-agent--file name))
                   (user-error "No agent named %s" name))))
    (supertag-stream-agent--write
     (if disabled (plist-put agent :disabled t)
       (supertag-stream-agent--without agent :disabled)))
    (supertag-stream-agent--refresh-streams)))

(defun supertag-stream-agent--without (plist key)
  "Return PLIST without KEY."
  (let (out)
    (while plist
      (unless (eq (car plist) key)
        (setq out (cons (cadr plist) (cons (car plist) out))))
      (setq plist (cddr plist)))
    (nreverse out)))

(defun supertag-stream-agent-stop (name)
  "Stop the agent NAME: its tag's Stream is drawn as before, its file is kept."
  (interactive (list (plist-get (car (supertag-stream-agent--pick)) :name)))
  (supertag-stream-agent--set-disabled name t)
  (message "Stream agent %s stopped" name))

(defun supertag-stream-agent-start (name)
  "Start the stopped agent NAME again."
  (interactive (list (plist-get (car (supertag-stream-agent--pick)) :name)))
  (supertag-stream-agent--set-disabled name nil)
  (message "Stream agent %s started" name))

(defun supertag-stream-agent-delete (name)
  "Delete the agent NAME and its file, after asking."
  (interactive (list (plist-get (car (supertag-stream-agent--pick)) :name)))
  (let ((file (supertag-stream-agent--file name)))
    (unless (file-exists-p file) (user-error "No agent named %s" name))
    (when (yes-or-no-p (format "Delete agent %s? This cannot be undone. " name))
      (delete-file file)
      (supertag-stream-agent--refresh-streams)
      (message "Stream agent %s deleted" name))))

;;;###autoload
(defun supertag-stream-agent-open (name)
  "Open the Stream the agent NAME lays out, from anywhere.
Only agents in use are offered: started, working, with a scope."
  (interactive
   (list (plist-get
          (car (supertag-stream-agent--pick
                (lambda (entry)
                  (and (null (cdr entry))
                       (not (plist-get (car entry) :disabled))
                       (plist-get (car entry) :scope)))))
          :name)))
  (let ((agent (or (supertag-stream-agent--read (supertag-stream-agent--file name))
                   (user-error "No agent named %s" name))))
    (supertag-stream-agent--show-stream (plist-get agent :scope))))

(defun supertag-stream-agent-manage ()
  "List every Stream agent and act on the one picked.
Each shows its state (active, stopped, or broken with why) and its sentence."
  (interactive)
  (let* ((entry (supertag-stream-agent--pick))
         (agent (car entry))
         (name (plist-get agent :name))
         (stopped (plist-get agent :disabled))
         (choice (read-multiple-choice
                  (format "%s (%s)" name (supertag-stream-agent--state entry))
                  (delq nil
                        (list (and (plist-get agent :scope) '(?o "open" "open its Stream"))
                              (and (plist-get agent :view) '(?s "show" "show its sentence and code"))
                              (and (plist-get agent :view) '(?r "revise" "revise it with one sentence"))
                              (if stopped '(?t "start" "use it again")
                                '(?t "stop" "the Stream goes back to plain; the file stays"))
                              '(?d "delete" "delete it and its file"))))))
    (pcase (car choice)
      (?o (supertag-stream-agent--show-stream (plist-get agent :scope)))
      (?s (supertag-stream-agent-show name))
      (?r (supertag-stream-agent-revise
           name (read-string (format "How should %s change: " name))))
      (?t (if stopped (supertag-stream-agent-start name)
            (supertag-stream-agent-stop name)))
      (?d (supertag-stream-agent-delete name)))))

(provide 'supertag-stream-agent)

;;; supertag-stream-agent.el ends here
