;;; stream-day-test.el --- The Stream of one day and :touched-at -*- lexical-binding: t; -*-

;;; Commentary:
;; A node is touched when sync sees its own text change, and only then.  The
;; Stream of a day shows what was created that day and what was last touched
;; that day, each node once.

;;; Code:

(require 'ert)
(require 'cl-lib)
(require 'org)
(require 'document-fixture)
(require 'supertag-services-sync)
(require 'supertag-service-org)
(require 'supertag-view-stream)

(defmacro supertag-stream-day-test--isolated (&rest body)
  "Run BODY with a temporary directory TMP and an isolated library."
  (declare (indent 0))
  `(let* ((tmp (file-truename (make-temp-file "supertag-stream-day-" t)))
          (supertag-data-directory (expand-file-name "data/" tmp))
          (supertag-db-file (expand-file-name "db.el" tmp))
          (supertag-db-backup-directory (expand-file-name "backup/" tmp))
          (supertag-sync-state-file (expand-file-name "state.el" tmp))
          (supertag-sync-directories (list tmp))
          (supertag--store nil) (supertag--store-origin nil)
          (supertag--subscribers (make-hash-table :test 'equal))
          (supertag--index-source-revisions (make-hash-table :test 'eq))
          (supertag-automation-sync--enabled nil)
          (supertag-view-stream-arrange-function nil)
          (org-id-locations nil) (org-id-files nil)
          (org-id-locations-file (expand-file-name "ids" tmp))
          (original-buffers (buffer-list)))
     (unwind-protect
         (save-window-excursion
           (supertag--ensure-store)
           (supertag-tag-create '(:id "issue" :name "issue"))
           ,@body)
       (dolist (buffer (cl-set-difference (buffer-list) original-buffers))
         (when (buffer-live-p buffer)
           (with-current-buffer buffer (set-buffer-modified-p nil))
           (kill-buffer buffer)))
       (delete-directory tmp t))))

(defconst supertag-stream-day-test--text
  (concat "* First #issue\n:PROPERTIES:\n:ID: first\n:CREATED: 2026-12-12 07:40\n:END:\nFirst body\n"
          "** Child\n:PROPERTIES:\n:ID: child\n:CREATED: 2026-12-12 08:00\n:END:\nChild body\n"
          "* Second #issue\n:PROPERTIES:\n:ID: second\n:CREATED: 2026-12-13 17:07\n:END:\nSecond body\n")
  "A project file: a task with a child, and a task made a day later.")

(defun supertag-stream-day-test--time (text)
  "Return TEXT, \"YYYY-MM-DD HH:MM\", as a Store time."
  (time-convert (date-to-time text) 'list))

(defmacro supertag-stream-day-test--at (text &rest body)
  "Run BODY with the Store clock at TEXT, \"YYYY-MM-DD HH:MM\"."
  (declare (indent 1))
  `(cl-letf (((symbol-function 'supertag-current-time)
              (lambda () (supertag-stream-day-test--time ,text))))
     ,@body))

(defun supertag-stream-day-test--sync (file)
  "Project every heading of FILE as a save would."
  (with-current-buffer (find-file-noselect file)
    (org-mode)
    (save-buffer)
    (org-map-entries (lambda () (supertag-node-sync-at-point)) nil 'file)))

(defun supertag-stream-day-test--file (tmp)
  "Write the project file in TMP, project it on 2026-12-13 and return it."
  (let ((file (expand-file-name "project.org" tmp)))
    (with-temp-file file (insert supertag-stream-day-test--text))
    (supertag-stream-day-test--at "2026-12-13 17:08"
      (supertag-stream-day-test--sync file))
    file))

(defun supertag-stream-day-test--replace (file old new)
  "Replace OLD with NEW in FILE's buffer, once."
  (with-current-buffer (find-file-noselect file)
    (goto-char (point-min))
    (search-forward old)
    (replace-match new t t)))

(defun supertag-stream-day-test--touched (id)
  "Return the day and time node ID was touched, or nil."
  (when-let* ((time (plist-get (supertag-node-get id) :touched-at)))
    (format-time-string "%Y-%m-%d %H:%M" time)))

(ert-deftest supertag-stream-day-a-new-node-is-not-touched ()
  "Creation is not a touch: the creation time already says when."
  (supertag-stream-day-test--isolated
    (supertag-stream-day-test--file tmp)
    (dolist (id '("first" "child" "second"))
      (should (supertag-node-get id))
      (should-not (supertag-stream-day-test--touched id)))))

(ert-deftest supertag-stream-day-own-text-touches-a-node ()
  "A body edit, a title edit and a property each touch the node they are in."
  (supertag-stream-day-test--isolated
    (let ((file (supertag-stream-day-test--file tmp)))
      (supertag-stream-day-test--replace file "Second body" "Second body, more")
      (supertag-stream-day-test--at "2026-12-14 09:00"
        (supertag-stream-day-test--sync file))
      (should (equal "2026-12-14 09:00" (supertag-stream-day-test--touched "second")))
      (supertag-stream-day-test--replace file "* Second #issue" "* Second, renamed #issue")
      (supertag-stream-day-test--at "2026-12-15 09:00"
        (supertag-stream-day-test--sync file))
      (should (equal "2026-12-15 09:00" (supertag-stream-day-test--touched "second")))
      (supertag-stream-day-test--replace
       file ":CREATED: 2026-12-13 17:07\n" ":CREATED: 2026-12-13 17:07\n:STAGE: done\n")
      (supertag-stream-day-test--at "2026-12-16 09:00"
        (supertag-stream-day-test--sync file))
      (should (equal "2026-12-16 09:00" (supertag-stream-day-test--touched "second")))
      (should-not (supertag-stream-day-test--touched "first")))))

(ert-deftest supertag-stream-day-text-above-touches-nothing-below ()
  "Lines added above a node move it; they do not touch it."
  (supertag-stream-day-test--isolated
    (let ((file (supertag-stream-day-test--file tmp))
          (position (plist-get (supertag-node-get "second") :position)))
      (supertag-stream-day-test--replace
       file "First body" "First body\nwith three\nmore lines\nthan before")
      (supertag-stream-day-test--at "2026-12-14 09:00"
        (supertag-stream-day-test--sync file))
      (should (equal "2026-12-14 09:00" (supertag-stream-day-test--touched "first")))
      ;; The node did move, so its projection was written again.
      (should-not (equal position (plist-get (supertag-node-get "second") :position)))
      (should-not (supertag-stream-day-test--touched "second")))))

(ert-deftest supertag-stream-day-a-child-does-not-touch-its-parent ()
  "A node's own text ends where its first child begins."
  (supertag-stream-day-test--isolated
    (let ((file (supertag-stream-day-test--file tmp)))
      (supertag-stream-day-test--replace file "Child body" "Child body, more")
      (supertag-stream-day-test--at "2026-12-14 09:00"
        (supertag-stream-day-test--sync file))
      (should (equal "2026-12-14 09:00" (supertag-stream-day-test--touched "child")))
      (should-not (supertag-stream-day-test--touched "first")))))

(ert-deftest supertag-stream-day-a-rescan-keeps-the-time ()
  "A full rescan writes every node again and touches none."
  (supertag-stream-day-test--isolated
    (let ((file (supertag-stream-day-test--file tmp)))
      (supertag-stream-day-test--replace file "Second body" "Second body, more")
      (supertag-stream-day-test--at "2026-12-14 09:00"
        (supertag-stream-day-test--sync file))
      (let ((supertag-sync--is-full-rescan-p t))
        (supertag-stream-day-test--at "2026-12-20 09:00"
          (supertag-stream-day-test--sync file)))
      (should (equal "2026-12-14 09:00" (supertag-stream-day-test--touched "second")))
      (should-not (supertag-stream-day-test--touched "first")))))

(ert-deftest supertag-stream-day-the-time-survives-save-and-load ()
  "The time is kept in the Store file, and reindexing a loaded vault keeps it."
  (supertag-document-test-with-vault
    (should-not (supertag-stream-day-test--touched "document-node"))
    (supertag-stream-day-test--replace file "Body." "Body, more.")
    (supertag-stream-day-test--at "2026-12-14 09:00"
      (supertag-stream-day-test--sync file))
    (should (equal "2026-12-14 09:00"
                   (supertag-stream-day-test--touched "document-node")))
    (let ((supertag-db--dirty t))
      (supertag--record-store-origin :ok)
      (should (supertag-save-store)))
    (setq supertag--store nil supertag--store-origin nil)
    (supertag-load-store)
    (should (equal "2026-12-14 09:00"
                   (supertag-stream-day-test--touched "document-node")))
    (supertag-stream-day-test--at "2026-12-20 09:00"
      (should (eq 'complete (plist-get (supertag-reindex-org) :status))))
    (should (equal "2026-12-14 09:00"
                   (supertag-stream-day-test--touched "document-node")))))

(ert-deftest supertag-stream-day-a-tag-typed-in-the-heading-touches-the-node ()
  "Marking a task with #done is a change to its own text."
  (supertag-stream-day-test--isolated
    (supertag-tag-create '(:id "done" :name "done"))
    (let ((file (supertag-stream-day-test--file tmp)))
      (supertag-stream-day-test--replace file "* First #issue" "* First #issue #done")
      (supertag-stream-day-test--at "2026-12-14 09:00"
        (supertag-stream-day-test--sync file))
      (should (equal "2026-12-14 09:00" (supertag-stream-day-test--touched "first")))
      (should-not (supertag-stream-day-test--touched "second")))))

(ert-deftest supertag-stream-day-supertag-writing-a-property-touches-the-node ()
  "The key of a Stream agent writes through `supertag-service-org-set-property'."
  (supertag-document-test-with-vault
    (supertag-stream-day-test--at "2026-12-14 09:00"
      (supertag-service-org-set-property "document-node" "STAGE" "done"))
    (should (string-match-p "^:STAGE: +done$" (supertag-document-test-disk file)))
    (should (equal "2026-12-14 09:00"
                   (supertag-stream-day-test--touched "document-node")))))

(ert-deftest supertag-stream-day-a-field-touches-the-node ()
  "A field in the body, typed or written by Supertag, is the node's own text."
  (supertag-stream-day-test--isolated
    (let ((file (supertag-stream-day-test--file tmp)))
      (supertag-stream-day-test--replace file "Second body" "- kind :: task\n\nSecond body")
      (supertag-stream-day-test--at "2026-12-14 09:00"
        (supertag-stream-day-test--sync file))
      (should (equal '(("kind" . "task")) (plist-get (supertag-node-get "second") :meta)))
      (should (equal "2026-12-14 09:00" (supertag-stream-day-test--touched "second")))
      (supertag-stream-day-test--at "2026-12-15 09:00"
        (supertag-service-org-set-meta "second" "kind" "issue"))
      (should (equal '(("kind" . "issue")) (plist-get (supertag-node-get "second") :meta)))
      (should (equal "2026-12-15 09:00" (supertag-stream-day-test--touched "second")))
      (should-not (supertag-stream-day-test--touched "first")))))

(ert-deftest supertag-stream-day-supertag-adding-a-tag-touches-the-node ()
  "Adding or removing a tag through Supertag is an edit of the node's own text."
  (supertag-document-test-with-vault
    (supertag-tag-create '(:id "done" :name "done"))
    (let ((supertag-created-time-format nil))
      (supertag-stream-day-test--at "2026-12-14 09:00"
        (supertag-service-org-add-tag "document-node" "done")))
    (should (string-match-p "#done" (supertag-document-test-disk file)))
    (should (equal "2026-12-14 09:00"
                   (supertag-stream-day-test--touched "document-node")))
    ;; Asking for a tag the node already has changes nothing.
    (let ((supertag-created-time-format nil))
      (supertag-stream-day-test--at "2026-12-15 09:00"
        (supertag-service-org-add-tag "document-node" "done")))
    (should (equal "2026-12-14 09:00"
                   (supertag-stream-day-test--touched "document-node")))
    (supertag-stream-day-test--at "2026-12-16 09:00"
      (supertag-service-org-remove-tag "document-node" "done"))
    (should (equal "2026-12-16 09:00"
                   (supertag-stream-day-test--touched "document-node")))))

(ert-deftest supertag-stream-day-an-edit-from-the-stream-touches-the-node ()
  "`e' in a Stream, then finishing, counts as any other edit."
  (supertag-stream-day-test--isolated
    (supertag-stream-day-test--file tmp)
    (let ((buffer (supertag-view-stream "issue")))
      (supertag-view-stream--select-node buffer "second")
      (supertag-view-stream-edit)
      (goto-char (point-max))
      (insert "Written from the Stream.\n")
      (supertag-stream-day-test--at "2026-12-14 09:00"
        (supertag-view-stream-edit-finish)))
    (should (equal "2026-12-14 09:00" (supertag-stream-day-test--touched "second")))
    (should-not (supertag-stream-day-test--touched "first"))))

(defun supertag-stream-day-test--groups (buffer)
  "Return BUFFER's Stream groups as ((LABEL (ID . LINE) ...) ...)."
  (mapcar (lambda (group)
            (cons (car group)
                  (mapcar (lambda (row) (cons (plist-get (car row) :id) (cdr row)))
                          (cdr group))))
          (plist-get (plist-get (plist-get (buffer-local-value
                                            'supertag-view--instance buffer)
                                           :state)
                                :arrangement)
                     :groups)))

(ert-deftest supertag-stream-day-shows-what-was-made-and-what-was-touched ()
  "A task made on the 12th and finished on the 13th is in both days' logs."
  (supertag-stream-day-test--isolated
    (let ((file (supertag-stream-day-test--file tmp)))
      (supertag-stream-day-test--replace
       file ":CREATED: 2026-12-12 07:40\n" ":CREATED: 2026-12-12 07:40\n:STAGE: done\n")
      (supertag-stream-day-test--at "2026-12-13 10:48"
        (supertag-stream-day-test--sync file))
      ;; Made and touched on the same day: drawn once, as new.
      (supertag-stream-day-test--replace file "Second body" "Second body, more")
      (supertag-stream-day-test--at "2026-12-13 23:40"
        (supertag-stream-day-test--sync file))
      (let ((buffer (supertag-view-stream-day "2026-12-13")))
        (should (equal '(("2026-12-13 SUN / NEW" ("second" . "17:07"))
                         ("2026-12-13 SUN / TOUCHED" ("first" . "10:48")))
                       (supertag-stream-day-test--groups buffer)))
        (should (equal '("second" "first") (supertag-view-stream--node-ids buffer)))
        (with-current-buffer buffer
          (should (string-match-p "2026-12-13 SUN / TOUCHED" (buffer-string)))
          (should (string-match-p "First.*10:48" (buffer-string)))))
      (should (equal '(("2026-12-12 SAT / NEW" ("child" . "08:00") ("first" . "07:40")))
                     (supertag-stream-day-test--groups
                      (supertag-view-stream-day "2026-12-12"))))
      (let ((empty (supertag-view-stream-day "2026-12-14")))
        (should-not (supertag-view-stream--node-ids empty))
        (with-current-buffer empty
          (should (string-match-p "No nodes for 2026-12-14" (buffer-string))))))))

(ert-deftest supertag-stream-day-keeps-to-the-node-limit ()
  "A day a bulk edit touched shows as many nodes as any Stream; `m' shows more."
  (supertag-stream-day-test--isolated
    (supertag-stream-day-test--file tmp)
    (let* ((supertag-view-stream-max-nodes 1)
           (buffer (supertag-view-stream-day "2026-12-12")))
      (should (equal '(("2026-12-12 SAT / NEW" ("child" . "08:00")))
                     (supertag-stream-day-test--groups buffer)))
      (with-current-buffer buffer
        (should (string-match-p "1 of 2 nodes" (format "%s" header-line-format)))
        (call-interactively #'supertag-view-stream-more)
        (should (equal '("child" "first")
                       (supertag-view-stream--node-ids (current-buffer))))
        (should (equal "2026-12-12"
                       (plist-get (car (supertag-view-stream--current-input)) :day)))))))

(ert-deftest supertag-stream-day-is-not-arranged-by-an-agent ()
  "A day keeps its own groups whatever agent holds the tag."
  (supertag-stream-day-test--isolated
    (supertag-stream-day-test--file tmp)
    (let* ((supertag-view-stream-arrange-function
            (lambda (_input _state) (error "An agent must not arrange a day")))
           (buffer (supertag-view-stream--open '(:tag "issue" :day "2026-12-12"))))
      (should (equal '(("2026-12-12 SAT / NEW" ("first" . "07:40")))
                     (supertag-stream-day-test--groups buffer)))
      (with-current-buffer buffer
        (should (eq (current-local-map) supertag-view-stream-mode-map))))))

(ert-deftest supertag-stream-day-stays-the-day-through-narrowing ()
  "Narrowing a day keeps the day; going up from a bare day gives every node."
  (supertag-stream-day-test--isolated
    (supertag-stream-day-test--file tmp)
    (let* ((day '(:day "2026-12-12"))
           (tagged (supertag-view-stream--narrowed day '(tag "issue")))
           (termed (supertag-view-stream--narrowed tagged '(term "First"))))
      (should (equal '(:tag "issue" :day "2026-12-12") tagged))
      (should (equal '(:tag "issue" :query (term "First") :day "2026-12-12") termed))
      (should (equal tagged (supertag-view-stream--widened termed)))
      (should (equal day (supertag-view-stream--widened tagged)))
      (should-not (supertag-view-stream--widened day))
      (should (eq 'none (supertag-view-stream--widened nil)))
      ;; Without a day both work as they did.
      (should (equal '(:tag "issue") (supertag-view-stream--narrowed nil '(tag "issue"))))
      (should-not (supertag-view-stream--widened '(:tag "issue"))))
    (let ((buffer (supertag-view-stream-day "2026-12-12")))
      (should (equal "*Supertag Stream: day*" (buffer-name buffer)))
      (with-current-buffer buffer
        ;; The child carries no tag, so the tag's day leaves it out.
        (should (equal '(("2026-12-12 SAT / NEW" ("first" . "07:40")))
                       (supertag-stream-day-test--groups
                        (supertag-view-stream--open
                         (supertag-view-stream--narrowed
                          (car (supertag-view-stream--current-input))
                          '(tag "issue"))))))))))

(ert-deftest supertag-stream-day-steps-a-day-at-a-time ()
  "`[' and `]' move one day and reuse the buffer; `.' and `,' open a day."
  (supertag-stream-day-test--isolated
    (supertag-stream-day-test--file tmp)
    (let ((buffer (supertag-view-stream-day "2026-12-13")))
      (with-current-buffer buffer
        (should (eq (lookup-key (current-local-map) "[")
                    #'supertag-view-stream-day-previous))
        (should (eq (lookup-key (current-local-map) "]")
                    #'supertag-view-stream-day-next))
        (should (eq (lookup-key (current-local-map) ".")
                    #'supertag-view-stream-today))
        (should (eq (lookup-key (current-local-map) ",")
                    #'supertag-view-stream-day))
        ;; Letters stay free for the keys of Stream agents.
        (should-not (lookup-key supertag-view-stream-mode-map "d"))
        (call-interactively #'supertag-view-stream-day-previous))
      (should (eq buffer (current-buffer)))
      (should (equal "2026-12-12"
                     (plist-get (car (supertag-view-stream--current-input)) :day)))
      (call-interactively #'supertag-view-stream-day-next)
      (call-interactively #'supertag-view-stream-day-next)
      (should (equal "2026-12-14"
                     (plist-get (car (supertag-view-stream--current-input)) :day)))
      (should-error (supertag-view-stream-day "yesterday") :type 'user-error))))

(provide 'stream-day-test)
;;; stream-day-test.el ends here
