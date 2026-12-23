;;; fields-test.el --- Declared fields: schemas, asking and typing -*- lexical-binding: t; -*-

;;; Commentary:
;; The contracts of `supertag-schema.el' and `supertag-fields.el'.

;;; Code:

(require 'ert)
(require 'cl-lib)
(require 'org)

(when load-file-name
  (add-to-list 'load-path (file-name-directory load-file-name))
  (add-to-list 'load-path
               (expand-file-name ".." (file-name-directory load-file-name))))

(require 'document-fixture)
(require 'supertag-schema)
(require 'supertag-fields)
(require 'supertag-git)

;;; Helpers

(defconst supertag-fields-test--task
  '((:key "when" :type date)
    (:key "how-long" :type text)
    (:key "project" :type node :target-tag "Project")
    (:key "kind" :type choice :values ("task" "note") :default "task"))
  "The fields most tests declare for the tag Task.")

(defun supertag-fields-test--declare (tag fields &optional name)
  "Keep a schema of FIELDS for TAG in the file NAME, default TAG."
  (let ((file (expand-file-name (concat (or name tag) ".eld")
                                (supertag-schema--directory))))
    (make-directory (file-name-directory file) t)
    (with-temp-file file
      (prin1 (list :format 1 :tag tag :fields fields) (current-buffer)))
    file))

(defmacro supertag-fields-test--with-task (body-text &rest body)
  "Run BODY at a projected heading tagged Task whose text is BODY-TEXT.
FILE is its file; the buffer visiting it is current, point on the heading."
  (declare (indent 1) (debug t))
  `(supertag-document-test-with-vault
     (clrhash supertag-schema--cache)
     (supertag-tag-create '(:id "Task" :name "Task"))
     (supertag-tag-create '(:id "Project" :name "Project"))
     (supertag-fields-test--declare "Task" supertag-fields-test--task)
     (with-temp-file file
       (insert "* Proposal #Task\n:PROPERTIES:\n:ID: document-node\n:END:\n" ,body-text))
     (supertag-node-create
      (list :id "document-node" :title "Proposal" :file file :level 1 :position 1
            :tags '("Task")))
     (with-current-buffer (find-file-noselect file)
       (revert-buffer t t t)
       (org-mode)
       (goto-char (point-min))
       ,@body)))

(defmacro supertag-fields-test--answering (answers &rest body)
  "Run BODY with every prompt taking the next of ANSWERS.
A date answer is what is typed at Org's prompt; `quit' quits.  The prompts
are left in `asked', oldest first."
  (declare (indent 1) (debug t))
  `(let ((answers ,answers) (asked nil))
     (cl-flet ((next (prompt)
                 (setq asked (append asked (list prompt)))
                 (let ((answer (pop answers)))
                   (if (eq answer 'quit) (signal 'quit nil) answer))))
       (cl-letf (((symbol-function 'read-string)
                  (lambda (prompt &rest _) (next prompt)))
                 ((symbol-function 'completing-read)
                  (lambda (prompt _table &optional _pred _match _initial _hist default &rest _)
                    (let ((answer (next prompt)))
                      (if (equal answer "") default answer))))
                 ((symbol-function 'y-or-n-p) (lambda (_) t)))
         (let ((org-read-date-popup-calendar nil))
           ,@body)))))

(defun supertag-fields-test--at (text)
  "Put point right behind the first TEXT after the heading."
  (goto-char (point-min))
  (search-forward text))

(defun supertag-fields-test--rows (capf)
  "Return the candidates CAPF offers for nothing typed, as plain text."
  (mapcar #'substring-no-properties (all-completions "" (nth 2 capf))))

(defun supertag-fields-test--accept (capf row)
  "Insert ROW the way a completion UI does and run CAPF's exit function."
  (goto-char (nth 0 capf))
  (delete-region (nth 0 capf) (nth 1 capf))
  (insert row)
  (when-let* ((exit (plist-get (nthcdr 3 capf) :exit-function)))
    (funcall exit row 'finished)))

;;; Schemas

(ert-deftest supertag-fields-schema-is-found-by-id-or-name ()
  "A schema names its tag by ID, or by name when written by hand."
  (supertag-document-test-with-vault
    (supertag-tag-create '(:id "tag-1" :name "Task"))
    (supertag-fields-test--declare "tag-1" '((:key "when" :type date)))
    (should (equal '((:key "when" :type date)) (supertag-schema-for-tag "tag-1")))
    (supertag-fields-test--declare "Task" '((:key "then" :type date)) "tag-1")
    (should (equal '((:key "then" :type date)) (supertag-schema-for-tag "tag-1")))
    (should-not (supertag-schema-for-tag "other"))))

(ert-deftest supertag-fields-schema-mistakes-are-named ()
  "Each mistake is refused with what is wrong; nothing in a file is run."
  (dolist (case '((((:key "a" :type money)) "unknown type")
                  (((:key "a" :type choice)) "without a list of :values")
                  (((:key "a" :type choice :values ("x") :default "y")) "not among")
                  (((:key "a :: b" :type text)) "not a field name")
                  (((:key "a" :type text :multiple t)) "unknown property")
                  (((:key "a" :type text) (:key "A" :type text)) "declared twice")
                  (((:key "a" :type text :target-tag "T")) "needs the type node")))
    (should (string-match-p
             (cadr case)
             (or (supertag-schema--error
                  (list :format 1 :tag "T" :fields (car case)))
                 ""))))
  (should (supertag-schema--error '(:format 2 :tag "T" :fields nil)))
  (should-not (supertag-schema--error
               (list :format 1 :tag "T" :fields supertag-fields-test--task))))

(ert-deftest supertag-fields-broken-schema-is-reported-once-and-ignored ()
  "A broken file gives no fields and one message until it changes."
  (supertag-document-test-with-vault
    (clrhash supertag-schema--cache)
    (supertag-tag-create '(:id "Task" :name "Task"))
    (let ((file (supertag-fields-test--declare "Task" '((:key "a" :type money))))
          (said 0))
      (cl-letf (((symbol-function 'message)
                 (lambda (format-string &rest _)
                   (when (string-match-p "is ignored" format-string) (cl-incf said)))))
        (should-not (supertag-schema-for-tag "Task"))
        (should-not (supertag-schema-for-tag "Task")))
      (should (= 1 said))
      (with-temp-file file (insert "<<<<<<< HEAD\n(:format 1)\n"))
      (should (equal :failed (car (supertag-schema--read file)))))))

(ert-deftest supertag-fields-tags-are-merged-and-conflicts-refused ()
  "Two tags give one list; a key with two types is an error."
  (supertag-document-test-with-vault
    (dolist (tag '("A" "B" "C")) (supertag-tag-create (list :id tag :name tag)))
    (supertag-fields-test--declare "A" '((:key "when" :type date) (:key "x" :type text)))
    (supertag-fields-test--declare "B" '((:key "When" :type date) (:key "y" :type text)))
    (supertag-fields-test--declare "C" '((:key "when" :type text)))
    (should (equal '("when" "x" "y")
                   (mapcar (lambda (field) (plist-get field :key))
                           (supertag-schema-fields '("A" "B")))))
    (should-error (supertag-schema-fields '("A" "C")) :type 'user-error)))

(ert-deftest supertag-fields-schema-follows-a-new-tag-id ()
  "A rekey rewrites the tag and leaves the rest of the file as written."
  (supertag-document-test-with-vault
    (let ((file (supertag-fields-test--declare "old" nil)))
      (with-temp-file file
        (insert ";; my note\n(:format 1\n :tag \"old\"\n :fields ((:key \"old\" :type text)))\n"))
      (supertag-schema-rekey-tag "old" "new")
      (should (equal ";; my note\n(:format 1\n :tag \"new\"\n :fields ((:key \"old\" :type text)))\n"
                     (supertag-document-test-disk file))))))

(ert-deftest supertag-fields-schema-edit-starts-a-usable-file ()
  "The starting text is a valid schema with no fields, named after the tag."
  (supertag-document-test-with-vault
    (supertag-tag-create '(:id "tag-1" :name "Task"))
    (supertag-schema-edit "tag-1")
    (unwind-protect
        (progn
          (should (equal "Task.eld" (file-name-nondirectory buffer-file-name)))
          (insert "(:key \"when\" :type date)")
          (save-buffer)
          (should (equal '((:key "when" :type date)) (supertag-schema-for-tag "tag-1"))))
      (set-buffer-modified-p nil)
      (kill-buffer))))

(ert-deftest supertag-fields-schemas-sync-with-git ()
  "A schema is owned text; other data files are not."
  (should (supertag-git--owned-text-path-p "schemas/Task.eld"))
  (should (supertag-git--owned-text-path-p "/vault/schemas/Task.eld"))
  (should-not (supertag-git--owned-text-path-p "projects.eld"))
  (should-not (supertag-git--owned-text-path-p "myschemas/Task.eld")))

;;; Asking

(ert-deftest supertag-fields-fill-asks-writes-once-and-links-a-node ()
  "Answers become fields in declared order, in one save.
The typed date is never today: without its calendar Org's prompt answers
empty input with today, so today reads as no answer."
  (supertag-fields-test--with-task "Body\n"
    (supertag-node-create
     (list :id "erp" :title "Replace the ERP" :file file :level 1 :position 1
           :tags '("Project")))
    (let ((saves 0) (save (symbol-function 'save-buffer)))
      (cl-letf (((symbol-function 'save-buffer)
                 (lambda (&rest args) (cl-incf saves) (apply save args))))
        (supertag-fields-test--answering '("2031-05-20" "30min" "Replace the ERP")
          (supertag-fields-fill)
          (should (= 3 (length asked)))
          (should (string-match-p "\\`\\[1/3\\] when" (car asked)))))
      (should (= 1 saves)))
    (should (string-match-p
             (concat "^:END:\n- when :: <2031-05-20 [^>]+>\n- how-long :: 30min\n"
                     "- project :: \\[\\[id:erp\\]\\[Replace the ERP\\]\\]\n"
                     "- kind :: task\nBody\n")
             (supertag-document-test-disk file)))
    (should (equal "task" (cdr (assoc "kind" (plist-get (supertag-node-get "document-node")
                                                        :meta)))))))

(ert-deftest supertag-fields-empty-answers-skip ()
  "Empty input leaves a field out, for every type; a default is still written."
  (supertag-fields-test--with-task "Body\n"
    (let ((today (format-time-string "%Y-%m-%d")))
      ;; Without its calendar Org's prompt answers empty input with today.
      (supertag-fields-test--answering (list today "" "")
        (supertag-fields-fill)))
    (should (equal '(("kind" . "task")) (supertag-meta-at-point)))))

(ert-deftest supertag-fields-empty-date-skips-in-the-calendar-prompt ()
  "With the calendar, Org reports empty input as blank and answers today."
  (cl-letf (((symbol-function 'org-read-date)
             (lambda (&rest _)
               (setq org-read-date-final-answer " ")
               (format-time-string "%Y-%m-%d"))))
    (let ((org-read-date-popup-calendar t))
      (should-not (supertag-fields--read-date "when" '(:key "when" :type date)))))
  (let ((org-read-date-popup-calendar nil))
    (cl-letf (((symbol-function 'read-string) (lambda (&rest _) ".")))
      (should (string-prefix-p
               (format-time-string "<%Y-%m-%d")
               (supertag-fields--read-date "when" '(:key "when" :type date)))))
    (cl-letf (((symbol-function 'read-string) (lambda (&rest _) "2026-12-17 14:00")))
      (should (string-match-p
               "\\`\\[2026-12-17 [^]]+ 14:00\\]\\'"
               (supertag-fields--read-date
                "when" '(:key "when" :type datetime :inactive t)))))))

(ert-deftest supertag-fields-quit-keeps-earlier-answers ()
  "`C-g' stops asking; what was answered is written, nothing after it."
  (supertag-fields-test--with-task "Body\n"
    (supertag-fields-test--answering '("2031-05-20" quit)
      (supertag-fields-fill))
    (should (equal '("when") (mapcar #'car (supertag-meta-at-point))))))

(ert-deftest supertag-fields-fill-asks-only-for-what-is-missing ()
  "A field with a value is not asked for; an empty one is, and is set in place."
  (supertag-fields-test--with-task "- kind :: note\n- how-long ::\n- when :: x\nBody\n"
    (supertag-fields-test--answering '("1h" "")
      (supertag-fields-fill)
      (should (= 2 (length asked))))
    (should (equal '(("kind" . "note") ("how-long" . "1h") ("when" . "x"))
                   (supertag-meta-at-point)))))

(ert-deftest supertag-fields-new-title-creates-a-tagged-node ()
  "A title no node has makes one with the target tag, without asking for a preset."
  (supertag-fields-test--with-task "Body\n"
    (let ((supertag-creation-templates
           (list (list :key "c" :name "Concept"
                       :target-file (expand-file-name "concepts.org" tmp)))))
      (supertag-fields-test--answering '("" "" "Hire a driver")
        (supertag-fields-fill)
        (should (= 3 (length asked)))))
    (should (string-match-p "\\`\\[\\[id:[^]]+\\]\\[Hire a driver\\]\\]\\'"
                            (supertag-meta-get-at-point "project")))
    (should (string-match-p "^\\* Hire a driver #Project"
                            (supertag-document-test-disk
                             (expand-file-name "concepts.org" tmp))))))

(ert-deftest supertag-fields-preset-with-the-target-tag-wins ()
  "Of several presets the one carrying the target tag is used unasked."
  (supertag-fields-test--with-task ""
    (let ((supertag-creation-templates
           (list (list :key "c" :name "Concept" :target-file "/c.org")
                 (list :key "p" :name "Project" :target-file "/p.org"
                       :tags '("Project")))))
      (cl-letf (((symbol-function 'completing-read)
                 (lambda (&rest _) (ert-fail "asked for a preset"))))
        (should (equal "/p.org" (plist-get (supertag-fields--template "Project")
                                           :target-file)))))))

(ert-deftest supertag-fields-fill-explains-when-there-is-nothing-to-ask ()
  "Without declared fields the command says how to declare them."
  (supertag-document-test-with-vault
    (with-current-buffer (find-file-noselect file)
      (goto-char (point-min))
      (should-error (supertag-fields-fill) :type 'user-error))))

;;; After a tag

(defmacro supertag-fields-test--typing-a-tag (&rest body)
  "Run BODY in a buffer with a heading to tag; timers are kept, not run.
`scheduled' holds (KIND . SECONDS) for each."
  (declare (indent 0) (debug t))
  `(supertag-document-test-with-vault
     (clrhash supertag-schema--cache)
     (setq supertag-fields--pending nil)
     (supertag-tag-create '(:id "Task" :name "Task"))
     (supertag-tag-create '(:id "Plain" :name "Plain"))
     (supertag-fields-test--declare
      "Task" '((:key "how-long" :type text)
               (:key "kind" :type choice :values ("task" "note") :default "task")))
     (let (scheduled)
       (cl-letf (((symbol-function 'run-at-time)
                  (lambda (seconds _repeat function &rest _)
                    (when (eq function #'supertag-fields--run-pending)
                      (push (cons 'soon seconds) scheduled))
                    (timer-create)))
                 ((symbol-function 'run-with-idle-timer)
                  (lambda (seconds _repeat function &rest _)
                    (when (eq function #'supertag-fields--run-pending)
                      (push (cons 'idle seconds) scheduled))
                    (timer-create))))
         (with-current-buffer (find-file-noselect file)
           (set-window-buffer (selected-window) (current-buffer))
           (supertag-fields-mode 1)
           (goto-char (point-min))
           (end-of-line)
           ,@body)))))

(defun supertag-fields-test--type-tag (tag)
  "Type #TAG and a space, as the boundary hook sees it."
  (insert " #" tag " ")
  (supertag-completion--auto-record-on-boundary))

(ert-deftest supertag-fields-typed-tag-asks-when-idle ()
  "A tag ended by a space waits for a pause, then asks for its fields."
  (supertag-fields-test--typing-a-tag
    (supertag-fields-test--type-tag "Task")
    (should (equal `((idle . ,supertag-fields-ask-delay)) scheduled))
    (supertag-fields-test--answering '("30min")
      (supertag-fields--run-pending))
    (should (equal '(("how-long" . "30min") ("kind" . "task")) (supertag-meta-at-point)))
    (should-not supertag-fields--pending)))

(ert-deftest supertag-fields-chosen-tag-asks-after-the-command ()
  "A tag chosen from completion asks at once, but never inside the command."
  (supertag-fields-test--typing-a-tag
    (insert " #Ta")
    (let* ((capf (supertag-completion-at-point))
           (row (seq-find (lambda (row) (equal "Task" (get-text-property 0 'supertag-tag-id row)))
                          (all-completions "" (nth 2 capf)))))
      (supertag-fields-test--answering nil
        (supertag-completion--post-completion-action row)
        (should-not asked)))
    (should (equal '((soon . 0)) scheduled))))

(ert-deftest supertag-fields-moving-on-drops-the-question ()
  "Point in another heading when the time comes means no question."
  (supertag-fields-test--typing-a-tag
    (supertag-fields-test--type-tag "Task")
    (goto-char (point-max))
    (insert "* Elsewhere\n")
    (supertag-fields-test--answering nil
      (supertag-fields--run-pending)
      (should-not asked))))

(ert-deftest supertag-fields-an-open-popup-only-delays-the-question ()
  "A completion popup at the pause puts the question off to the next one."
  (supertag-fields-test--typing-a-tag
    (supertag-fields-test--type-tag "Task")
    (supertag-fields-test--answering '("30min")
      (let ((completion-in-region-mode t))
        (supertag-fields--run-pending))
      (should-not asked)
      (should (memq (car supertag-fields--pending) timer-idle-list))
      (cancel-timer (car supertag-fields--pending))
      (supertag-fields--run-pending)
      (should (= 1 (length asked))))
    (should (equal "30min" (supertag-meta-get-at-point "how-long")))))

(ert-deftest supertag-fields-nothing-is-scheduled-without-need ()
  "A tag without a schema, a tag already there and nil schedule nothing."
  (supertag-fields-test--typing-a-tag
    (supertag-fields-test--type-tag "Plain")
    (should-not scheduled)
    (let ((supertag-fields-after-tag nil))
      (supertag-fields-test--type-tag "Task"))
    (should-not scheduled)
    ;; Already on the heading now.
    (supertag-fields-test--type-tag "Task")
    (should-not scheduled)))

(ert-deftest supertag-fields-insert-writes-empty-fields ()
  "With `insert' the fields appear at once, defaults filled in."
  (supertag-fields-test--typing-a-tag
    (let ((supertag-fields-after-tag 'insert))
      (supertag-fields-test--type-tag "Task")
      (should (equal '((soon . 0)) scheduled))
      (supertag-fields--run-pending)
      (should (equal '(("how-long" . "") ("kind" . "task")) (supertag-meta-at-point))))))

;;; Typing

(ert-deftest supertag-fields-key-completion-offers-what-is-left ()
  "On a new item the declared keys not yet written are offered, in order."
  (supertag-fields-test--with-task "- how-long :: 1h\n- \nBody\n"
    (supertag-fields-test--at "1h\n- ")
    (let ((capf (supertag-fields-completion-at-point)))
      (should (equal '("when" "project" "kind") (supertag-fields-test--rows capf)))
      (supertag-fields-test--accept capf "kind")
      (should (equal "- kind :: " (buffer-substring (line-beginning-position) (point))))
      (should (equal '("task" "note")
                     (supertag-fields-test--rows (supertag-fields-completion-at-point)))))))

(ert-deftest supertag-fields-key-completion-on-the-very-first-line ()
  "The first item has no `::' yet, so Org's parser sees no field there."
  (supertag-fields-test--with-task "- wh\n- kind :: task\nBody\n"
    (supertag-fields-test--at "- wh")
    (should (equal '("when" "how-long" "project")
                   (supertag-fields-test--rows (supertag-fields-completion-at-point))))))

(ert-deftest supertag-fields-key-completion-uses-the-separator-org-wrote ()
  "`M-RET' in a description list leaves `-  :: ' with point before it."
  (supertag-fields-test--with-task "- how-long :: 1h\n"
    (supertag-fields-test--at "1h")
    (org-meta-return)
    (let ((capf (supertag-fields-completion-at-point)))
      (should (equal '("when" "project" "kind") (supertag-fields-test--rows capf)))
      (supertag-fields-test--accept capf "kind"))
    (should (equal "- kind :: " (buffer-substring (line-beginning-position)
                                                  (line-end-position))))
    (should (eolp))))

(ert-deftest supertag-fields-nothing-is-offered-outside-the-block ()
  "Body lists, nested items and headings without a schema are left alone."
  (supertag-fields-test--with-task "- kind :: task\n  - \nText.\n- \n* Other\n- \n"
    (supertag-fields-test--at "task\n  - ")
    (should-not (supertag-fields-completion-at-point))
    (supertag-fields-test--at "Text.\n- ")
    (should-not (supertag-fields-completion-at-point))
    (supertag-fields-test--at "* Other\n- ")
    (should-not (supertag-fields-completion-at-point))))

(ert-deftest supertag-fields-values-leave-tags-and-references-alone ()
  "A #tag or [[reference typed in a value keeps its own completion."
  (supertag-fields-test--with-task "- project :: [[Rep\n- kind :: #Ta\n"
    (supertag-fields-test--at "[[Rep")
    (should-not (supertag-fields-completion-at-point))
    (supertag-fields-test--at "kind :: #Ta")
    (should-not (supertag-fields-completion-at-point))))

(ert-deftest supertag-fields-date-completion-writes-a-timestamp ()
  "A day becomes a timestamp; the last row opens Org's prompt."
  (supertag-fields-test--with-task "- when :: \n"
    (supertag-fields-test--at "when :: ")
    (supertag-fields-test--accept (supertag-fields-completion-at-point) "tomorrow")
    (should (string-prefix-p
             (format-time-string "<%Y-%m-%d" (time-add nil (days-to-time 1)))
             (supertag-meta-get-at-point "when")))
    (supertag-meta-set-at-point "when" "")
    (supertag-fields-test--at "when ::") (insert " ")
    (supertag-fields-test--answering '("2026-12-24")
      (supertag-fields-test--accept (supertag-fields-completion-at-point)
                                    supertag-fields--pick-date))
    (should (string-prefix-p "<2026-12-24" (supertag-meta-get-at-point "when")))))

(ert-deftest supertag-fields-node-completion-links-or-creates ()
  "Nodes with the target tag are offered; a new title can be created."
  (supertag-fields-test--with-task "- project :: \n"
    (supertag-node-create
     (list :id "erp" :title "Replace the ERP" :file file :level 1 :position 1
           :tags '("Project")))
    (supertag-node-create
     (list :id "paul" :title "Paul Vance" :file file :level 1 :position 1))
    (supertag-fields-test--at "project :: ")
    (let ((rows (supertag-fields-test--rows (supertag-fields-completion-at-point))))
      (should (= 1 (length rows)))
      (should (string-match-p "Replace the ERP" (car rows)))
      ;; A completion UI may hand the bare text back, without properties.
      (supertag-fields-test--accept (supertag-fields-completion-at-point) (car rows)))
    (should (equal "[[id:erp][Replace the ERP]]" (supertag-meta-get-at-point "project")))
    ;; A finished link is not completed again.
    (end-of-line)
    (should-not (supertag-fields-completion-at-point))
    (supertag-meta-set-at-point "project" "Hire a driver")
    (supertag-fields-test--at "Hire a driver")
    (let* ((supertag-creation-templates
            (list (list :key "c" :name "Concept"
                        :target-file (expand-file-name "concepts.org" tmp))))
           (capf (supertag-fields-completion-at-point))
           (rows (all-completions "Hire" (nth 2 capf))))
      (should (= 1 (length rows)))
      (supertag-fields-test--accept capf (car rows)))
    (should (string-match-p "\\`\\[\\[id:[^]]+\\]\\[Hire a driver\\]\\]\\'"
                            (supertag-meta-get-at-point "project")))))

(ert-deftest supertag-fields-mode-follows-the-completion-mode ()
  "The hooks come and go with `supertag-ui-completion-mode'."
  (with-temp-buffer
    (org-mode)
    (add-hook 'supertag-ui-completion-mode-hook
              #'supertag-fields-follow-completion-mode nil t)
    (supertag-ui-completion-mode 1)
    (should (memq 'supertag-fields-completion-at-point completion-at-point-functions))
    (should (memq 'supertag-fields--promote-line supertag-completion-before-tag-record-functions))
    (should (memq 'supertag-fields--tag-added supertag-completion-tag-added-functions))
    (supertag-ui-completion-mode -1)
    (should-not (memq 'supertag-fields-completion-at-point completion-at-point-functions))
    (should-not (memq 'supertag-fields--promote-line supertag-completion-before-tag-record-functions))
    (should-not (memq 'supertag-fields--tag-added supertag-completion-tag-added-functions))))

;;; Promoting a body line or list item on `#tag'

(defun supertag-fields-test--complete-tag (prefix tag-id)
  "Insert `#PREFIX' and commit TAG-ID through `supertag-completion-at-point'."
  (insert " #" prefix)
  (let* ((capf (supertag-completion-at-point))
         (row (seq-find (lambda (row)
                          (equal tag-id (get-text-property 0 'supertag-tag-id row)))
                        (all-completions "" (nth 2 capf)))))
    (should row)
    (supertag-completion--post-completion-action row)))

(ert-deftest supertag-fields-promote-body-line-at-end-in-place ()
  "A plain body line at the end of a section becomes a subheading in place."
  (supertag-fields-test--typing-a-tag
    (goto-char (point-max))
    (unless (bolp) (insert "\n"))
    (insert "Hire a driver")
    (supertag-fields-test--type-tag "Task")
    (should (org-at-heading-p))
    (should (= 2 (org-current-level)))
    (should (string-match-p "^\\*\\* Hire a driver #Task $"
                            (buffer-substring-no-properties
                             (line-beginning-position) (line-end-position))))
    (let ((child-id (org-entry-get nil "ID")))
      (should (and child-id (not (equal child-id "document-node"))))
      (should (member "Task" (plist-get (supertag-node-get child-id) :tags)))
      (should-not (member "Task" (plist-get (supertag-node-get "document-node") :tags)))
      (supertag-fields-test--answering '("30min")
        (supertag-fields--run-pending))
      (should (equal '(("how-long" . "30min") ("kind" . "task"))
                     (supertag-meta-at-point))))))

(ert-deftest supertag-fields-promote-list-and-checkbox-at-end ()
  "List items and checkboxes promote cleanly, keeping dedented sub-items."
  (supertag-fields-test--typing-a-tag
    (goto-char (point-max))
    (unless (bolp) (insert "\n"))
    (insert "- [ ] Call Rita\n  - bring slides\n")
    (search-backward "Call Rita")
    (end-of-line)
    (supertag-fields-test--complete-tag "Ta" "Task")
    (should (org-at-heading-p))
    (should (string-match-p "^\\*\\* TODO Call Rita #Task $"
                            (buffer-substring-no-properties
                             (line-beginning-position) (line-end-position))))
    (supertag-fields-test--answering '("15min")
      (supertag-fields--run-pending))
    (should (equal '(("how-long" . "15min") ("kind" . "task"))
                   (supertag-meta-at-point)))
    ;; Child bullet survived dedented as body, separated from the field block.
    (should (string-match-p "\n\n\n- bring slides" (buffer-string))))
  (supertag-fields-test--typing-a-tag
    (goto-char (point-max))
    (unless (bolp) (insert "\n"))
    (insert "1. [X] Ship release")
    (supertag-fields-test--type-tag "Task")
    (should (string-match-p "^\\*\\* DONE Ship release #Task $"
                            (buffer-substring-no-properties
                             (line-beginning-position) (line-end-position))))))

(ert-deftest supertag-fields-promote-middle-moves-and-leaves-link ()
  "Promoting in the middle appends subheadings in order and leaves links."
  (supertag-fields-test--typing-a-tag
    (goto-char (point-max))
    (unless (bolp) (insert "\n"))
    (insert "- First task\n  - detail one\n- Second task\n- Keep as sibling\n")
    (goto-char (point-min))
    (search-forward "- First task")
    (supertag-fields-test--type-tag "Task")
    (let ((id1 (org-entry-get nil "ID")))
      (should (and id1 (not (equal id1 "document-node"))))
      (should (string-match-p "^\\*\\* First task #Task $"
                              (buffer-substring-no-properties
                               (line-beginning-position) (line-end-position))))
      (supertag-fields-test--answering '("10min")
        (supertag-fields--run-pending))
      (should (equal '(("how-long" . "10min") ("kind" . "task"))
                     (supertag-meta-at-point)))
      ;; Parent link stayed in place, sibling was not swallowed, parent ref synced.
      (should (string-match-p (regexp-quote (format "- [[id:%s][First task]]\n- Second task\n- Keep as sibling" id1))
                              (buffer-string)))
      (should (member id1 (plist-get (supertag-node-get "document-node") :ref-to)))
      (should-not (member "Task" (plist-get (supertag-node-get "document-node") :tags)))
      ;; Mark was pushed at the original link.
      (should (save-excursion
                (goto-char (mark t))
                (string-match-p (regexp-quote id1)
                                (buffer-substring-no-properties
                                 (line-beginning-position) (line-end-position)))))
      ;; Promoting the second item appends it after the first (chronological order).
      (goto-char (point-min))
      (search-forward "- Second task")
      (supertag-fields-test--complete-tag "Ta" "Task")
      (let ((id2 (org-entry-get nil "ID"))
            (text (buffer-string)))
        (should (and id2 (not (equal id2 id1))))
        (should (< (string-match (regexp-quote "** First task #Task") text)
                   (string-match (regexp-quote "** Second task #Task") text)))
        (should (string-match-p
                 (regexp-quote (format "- [[id:%s][First task]]\n- [[id:%s][Second task]]\n- Keep as sibling"
                                       id1 id2))
                 text))))))

(ert-deftest supertag-fields-promote-cleans-nested-links-in-link-title ()
  "A line containing an Org link flattens it in the left-behind link title."
  (supertag-fields-test--typing-a-tag
    (goto-char (point-max))
    (unless (bolp) (insert "\n"))
    (insert "- Email [[id:rita][Rita]] about ERP\n- 招一个司机#Plain\n- Trailing note\n")
    (goto-char (point-min))
    (search-forward "about ERP")
    (supertag-fields-test--type-tag "Task")
    (let ((child-id (org-entry-get nil "ID")))
      (should (string-match-p
               (regexp-quote (format "- [[id:%s][Email Rita about ERP]]" child-id))
               (buffer-string))))
    ;; Earlier inline tag next to CJK keeps the preceding CJK character intact.
    (goto-char (point-min))
    (search-forward "招一个司机#Plain")
    (supertag-fields-test--type-tag "Task")
    (let ((child-id (org-entry-get nil "ID")))
      (should (string-match-p
               (regexp-quote (format "- [[id:%s][招一个司机]]" child-id))
               (buffer-string))))))

(ert-deftest supertag-fields-promote-before-first-heading-makes-level-one ()
  "A line before the first heading promotes to a level-1 heading."
  (supertag-fields-test--typing-a-tag
    (goto-char (point-min))
    (insert "Top idea\n")
    (goto-char (point-min))
    (end-of-line)
    (supertag-fields-test--type-tag "Task")
    (should (org-at-heading-p))
    (should (= 1 (org-current-level)))
    (should (string-match-p "^\\* Top idea #Task $"
                            (buffer-substring-no-properties
                             (line-beginning-position) (line-end-position))))))

(ert-deftest supertag-fields-promote-respects-guards-and-custom-option ()
  "Non-body contexts, bare tags, mid-line tags and disabled options stay put."
  ;; Bare tag, mid-line tag, field block, quote block, table, non-schema tag.
  (supertag-fields-test--typing-a-tag
    (goto-char (point-min))
    (org-end-of-meta-data t)
    (insert "- note :: existing\n  - nested\n\n- Body bullet\n")
    ;; 1. Inside field block line -> never promote.
    (goto-char (point-min))
    (search-forward "- note :: existing")
    (supertag-fields-test--type-tag "Task")
    (should-not (org-at-heading-p))
    ;; 2. Nested under field block item -> never promote.
    (goto-char (point-min))
    (search-forward "  - nested")
    (supertag-fields-test--type-tag "Task")
    (should-not (org-at-heading-p))
    ;; 3. Ordinary bullet right after field block -> DOES promote.
    (goto-char (point-min))
    (search-forward "- Body bullet")
    (supertag-fields-test--type-tag "Task")
    (should (org-at-heading-p))
    (should (string-match-p "^\\*\\* Body bullet #Task $"
                            (buffer-substring-no-properties
                             (line-beginning-position) (line-end-position)))))
  ;; Bare tag, mid-line, quote block, table, and `supertag-fields-promote-on-tag'.
  (supertag-fields-test--typing-a-tag
    (goto-char (point-max))
    (unless (bolp) (insert "\n"))
    (insert "#+begin_quote\nQuoted line\n#+end_quote\n| col | cell |\n")
    (goto-char (point-min))
    (search-forward "Quoted line")
    (supertag-fields-test--type-tag "Task")
    (should-not (org-at-heading-p))
    (goto-char (point-min))
    (search-forward "cell")
    (supertag-fields-test--type-tag "Task")
    (should-not (org-at-heading-p))
    ;; Mid-line tag does not promote.
    (goto-char (point-max))
    (insert "Discuss  later\n")
    (search-backward " later")
    (supertag-fields-test--type-tag "Task")
    (should-not (org-at-heading-p))
    ;; Bare tag line does not promote.
    (goto-char (point-max))
    (insert "-")
    (supertag-fields-test--type-tag "Task")
    (should-not (org-at-heading-p))
    ;; Tag without schema does not promote under `schema', but does under `all'.
    (goto-char (point-max))
    (insert "\nPlain note")
    (supertag-fields-test--type-tag "Plain")
    (should-not (org-at-heading-p))
    (let ((supertag-fields-promote-on-tag 'all))
      (goto-char (point-max))
      (insert "\nAnother plain note")
      (supertag-fields-test--type-tag "Plain")
      (should (org-at-heading-p))
      (should (string-match-p "^\\*\\* Another plain note #Plain $"
                              (buffer-substring-no-properties
                               (line-beginning-position) (line-end-position)))))
    ;; Disabled when nil.
    (let ((supertag-fields-promote-on-tag nil))
      (goto-char (point-max))
      (insert "\nStay as body")
      (supertag-fields-test--type-tag "Task")
      (should-not (org-at-heading-p)))))

;;; Migrating declared drawer properties to the field block

(ert-deftest supertag-fields-migrate-preview-and-apply ()
  "Only declared drawer keys move; duplicates clean up; conflicts and others stay."
  (supertag-document-test-with-vault
    (clrhash supertag-schema--cache)
    (supertag-tag-create '(:id "Task" :name "Task"))
    (supertag-fields-test--declare
     "Task" '((:key "how-long" :type text)
              (:key "kind" :type choice :values ("task" "note"))
              (:key "note" :type text)))
    (let ((mig-file (expand-file-name "migrate.org" tmp)))
      (with-temp-file mig-file
        (insert
         "* Move and cleanup #Task\n"
         ":PROPERTIES:\n"
         ":ID: mig-1\n"
         ":HOW-LONG: 30min\n"
         ":KIND: task\n"
         ":OWNER: Rita\n"
         ":EFFORT: 1:00\n"
         ":END:\n"
         "- kind :: task\n"
         "Body one.\n"
         "* Conflicts stay untouched #Task\n"
         ":PROPERTIES:\n"
         ":ID: mig-2\n"
         ":KIND: draft\n"
         ":NOTE: a :: b\n"
         ":END:\n"
         "- kind :: task\n"
         "Body two.\n"))
      (supertag-sync--async-processor mig-file)
      ;; Preview leaves files and Store untouched.
      (let* ((disk-before (supertag-document-test-disk mig-file))
             (report (supertag-fields-migrate-preview)))
        (should (= 1 (plist-get report :move-count)))
        (should (= 1 (plist-get report :cleanup-count)))
        (should (= 1 (plist-get report :node-count)))
        (should (= 2 (plist-get report :conflict-count)))
        (should (equal disk-before (supertag-document-test-disk mig-file)))
        (with-current-buffer "*Supertag Fields Migration*"
          (should (string-match-p "move +:HOW-LONG: 30min -> - how-long :: 30min" (buffer-string)))
          (should (string-match-p "cleanup +:KIND:" (buffer-string)))
          (should (string-match-p "conflict kind:" (buffer-string)))
          (should (string-match-p "conflict note:" (buffer-string)))
          (should-not (string-match-p "OWNER\\|EFFORT" (buffer-string)))))
      ;; Declining confirmation edits nothing.
      (let ((disk-before (supertag-document-test-disk mig-file)))
        (cl-letf (((symbol-function 'yes-or-no-p) (lambda (_) nil)))
          (supertag-fields-migrate-apply))
        (should (equal disk-before (supertag-document-test-disk mig-file))))
      ;; Confirming applies moves and cleanups, preserves undeclared/reserved/conflicts.
      (cl-letf (((symbol-function 'yes-or-no-p) (lambda (_) t)))
        (let ((after (supertag-fields-migrate-apply)))
          (should (= 0 (plist-get after :move-count)))
          (should (= 0 (plist-get after :cleanup-count)))
          (should (= 2 (plist-get after :conflict-count)))))
      ;; Verify disk and Store projection for mig-1.
      (let ((node1 (supertag-node-get "mig-1"))
            (disk (supertag-document-test-disk mig-file)))
        (should (equal "30min" (cdr (assoc "how-long" (plist-get node1 :meta)))))
        (should (equal "task" (cdr (assoc "kind" (plist-get node1 :meta)))))
        (should-not (plist-member (plist-get node1 :properties) :HOW-LONG))
        (should-not (plist-member (plist-get node1 :properties) :KIND))
        (should (equal "Rita" (plist-get (plist-get node1 :properties) :OWNER)))
        (should (equal "1:00" (plist-get (plist-get node1 :properties) :EFFORT)))
        (should (string-match-p "^- how-long :: 30min$" disk))
        (should (string-match-p "^:OWNER: +Rita$" disk))
        (should (string-match-p "^:EFFORT: +1:00$" disk)))
      ;; Verify mig-2 conflicts were not modified.
      (let ((node2 (supertag-node-get "mig-2")))
        (should (equal "draft" (plist-get (plist-get node2 :properties) :KIND)))
        (should (equal "a :: b" (plist-get (plist-get node2 :properties) :NOTE)))
        (should (equal "task" (cdr (assoc "kind" (plist-get node2 :meta))))))
      ;; A second apply with 0 moves/cleanups skips the confirmation prompt.
      (let ((asked nil))
        (cl-letf (((symbol-function 'yes-or-no-p)
                   (lambda (_) (setq asked t) t)))
          (supertag-fields-migrate-apply))
        (should-not asked)))))

(ert-deftest supertag-fields-migrate-skips-file-nodes-and-missing-files ()
  "File nodes and missing files are reported in `:skipped' without error."
  (supertag-document-test-with-vault
    (clrhash supertag-schema--cache)
    (supertag-tag-create '(:id "Task" :name "Task"))
    (supertag-fields-test--declare "Task" '((:key "kind" :type text)))
    (supertag-node-create
     (list :id "file-node-1" :title "Top" :file file :level 0 :position 1
           :tags '("Task") :properties '(:KIND "task")))
    (supertag-node-create
     (list :id "gone-node-1" :title "Gone"
           :file (expand-file-name "does-not-exist.org" tmp)
           :level 1 :position 1 :tags '("Task") :properties '(:KIND "task")))
    (let* ((report (supertag-fields-migrate-preview))
           (reasons (mapcar (lambda (item) (plist-get item :reason))
                            (plist-get report :skipped))))
      (should (= 0 (plist-get report :move-count)))
      (should (memq :file-node reasons))
      (should (memq :unlocatable reasons)))))

;;; Stray declared fields outside the field block

(ert-deftest supertag-fields-stray-detects-and-moves-safely ()
  "Stray declared fields are found across all three patterns and moved safely."
  (supertag-document-test-with-vault
    (clrhash supertag-schema--cache)
    (supertag-tag-create '(:id "Task" :name "Task"))
    (supertag-fields-test--declare
     "Task" '((:key "when" :type date)
              (:key "how-long" :type text)
              (:key "kind" :type choice :values ("task" "note"))))
    (let ((stray-file (expand-file-name "stray.org" tmp)))
      (with-temp-file stray-file
        (insert
         "* Stray check #Task\n"
         ":PROPERTIES:\n"
         ":ID: stray-1\n"
         ":END:\n"
         "- kind :: task\n"
         "  - how-long :: 30min\n"
         "\n"
         "Paragraph interrupts the block.\n"
         "- when :: <2026-12-17 Thu>\n"
         "  - keep this nested note\n"
         "- kind :: note\n"
         "- undeclared :: stays in body\n"
         "#+begin_quote\n"
         "- when :: <2026-12-18 Fri>\n"
         "#+end_quote\n"
         "** Child heading\n"
         ":PROPERTIES:\n"
         ":ID: stray-child\n"
         ":END:\n"
         "- when :: <2026-12-19 Sat>\n"))
      (supertag-sync--async-processor stray-file)
      ;; Stray check sees how-long (nested), when (after paragraph), kind (conflict),
      ;; and ignores undeclared, quote block, and child heading.
      (let ((stray (supertag-fields-stray-for-node "stray-1")))
        (should (equal '(("how-long" . move) ("when" . move) ("kind" . conflict))
                       (mapcar (lambda (item)
                                 (cons (plist-get item :schema-key)
                                       (plist-get item :status)))
                               stray))))
      ;; Move moves the two non-conflicting fields and preserves nested body note.
      (let ((res (supertag-fields-move-stray-to-block "stray-1"))
            (node (supertag-node-get "stray-1"))
            (disk (supertag-document-test-disk stray-file)))
        (should (equal '(:moved 2 :cleaned 0 :conflicts 1) res))
        (should (equal "30min" (cdr (assoc "how-long" (plist-get node :meta)))))
        (should (equal "<2026-12-17 Thu>" (cdr (assoc "when" (plist-get node :meta)))))
        (should (equal "task" (cdr (assoc "kind" (plist-get node :meta)))))
        ;; Nested note under moved stray item survived; conflicting line survived.
        (should (string-match-p "keep this nested note" disk))
        (should (string-match-p "^- kind :: note$" disk))
        (should (string-match-p "^- undeclared :: stays in body$" disk))
        ;; Only the conflict remains stray.
        (should (equal '(("kind" . conflict))
                       (mapcar (lambda (item)
                                 (cons (plist-get item :schema-key)
                                       (plist-get item :status)))
                               (supertag-fields-stray-for-node "stray-1"))))))))

(provide 'fields-test)
;;; fields-test.el ends here
