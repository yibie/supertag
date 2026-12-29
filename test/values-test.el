;;; values-test.el --- Fields and drawer properties read and written as one -*- lexical-binding: t; -*-

;;; Commentary:
;; `supertag-meta-node-values' is the one reader of a node's values and
;; `supertag-service-org-set-property' the one writer.  These are the
;; contracts of both, and of the consumers that go through them: queries,
;; automation, summary records, Stream agents, the API, AI and templates.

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
(require 'supertag-query)
(require 'supertag-automation)
(require 'supertag-concept)
(require 'supertag-discovery)
(require 'supertag-api)
(require 'supertag-ai)
(require 'supertag-summary)
(require 'supertag-stream-agent)

;;; Helpers

(defconst supertag-values-test--fields
  '((:key "when" :type date)
    (:key "kind" :type choice :values ("task" "note"))
    (:key "how long" :type text)
    (:key "project" :type node))
  "The fields the tag Task declares.")

(defmacro supertag-values-test--with-node (drawer text &rest body)
  "Run BODY on a projected heading tagged Task, at its heading.
DRAWER is added to its property drawer, TEXT follows the drawer."
  (declare (indent 2) (debug t))
  `(supertag-document-test-with-vault
     (clrhash supertag-schema--cache)
     (supertag-tag-create '(:id "Task" :name "Task"))
     (let ((schema (expand-file-name "Task.eld" (supertag-schema--directory))))
       (make-directory (file-name-directory schema) t)
       (with-temp-file schema
         (prin1 (list :format 1 :tag "Task" :fields supertag-values-test--fields)
                (current-buffer))))
     (with-temp-file file
       (insert "* Proposal #Task\n:PROPERTIES:\n:ID: document-node\n"
               ,drawer ":END:\n" ,text))
     (supertag-node-create
      (list :id "document-node" :title "Proposal" :file file :level 1 :position 1
            :tags '("Task")))
     (with-current-buffer (find-file-noselect file)
       (revert-buffer t t t)
       (org-mode)
       (goto-char (point-min))
       (supertag-node-sync-at-point)
       ,@body)))

(defun supertag-values-test--text ()
  "Return the text under the ID line of the node on disk."
  (let ((text (supertag-document-test-disk
               (plist-get (supertag-node-get "document-node") :file))))
    (substring text (progn (string-match ":ID:.*\n" text) (match-end 0)))))

(defun supertag-values-test--value (name)
  "Return the projected value NAME of the node."
  (supertag-query-property-value "document-node" name))

;;; Reading

(ert-deftest supertag-values-a-field-wins-over-the-drawer ()
  (should (equal '(:STATUS "new" :OWNER "Rita" :HOW-LONG "1h")
                 (supertag-meta-node-values
                  '(:properties (:STATUS "old" :OWNER "Rita")
                    :meta (("status" . "new") ("how-long" . "1h")))))))

(ert-deftest supertag-values-an-empty-field-hides-nothing ()
  (should (equal '(:STATUS "old" :KIND "")
                 (supertag-meta-node-values
                  '(:properties (:STATUS "old")
                    :meta (("status" . "") ("kind" . "")))))))

(ert-deftest supertag-values-names-are-upper-case-in-any-script ()
  (let ((node '(:meta (("how long" . "1h") ("项目" . "ERP") ("é" . "x")))))
    (should (equal "1h" (supertag-meta-node-value node "How Long")))
    (should (equal "ERP" (supertag-meta-node-value node "项目")))
    (should (equal "x" (supertag-meta-node-value node "É")))))

(ert-deftest supertag-values-the-first-of-a-field-written-twice-counts ()
  (should (equal '(:KIND "a")
                 (supertag-meta-node-values '(:meta (("kind" . "a") ("Kind" . "b")))))))

(ert-deftest supertag-values-the-drawer-keeps-what-programs-read ()
  (should (equal "real" (supertag-meta-node-value
                         '(:properties (:ID "real") :meta (("id" . "fake"))) "ID")))
  (dolist (name '("ID" "created" "EFFORT" "STYLE" "TODO" "KIND_ALL" "header-args:python"
                  "ARCHIVE_TIME" "SUPERTAG_ALIASES"))
    (should (supertag-meta-drawer-key-p name)))
  (dolist (name '("STATUS" "when" "IDEA" "styles" "项目"))
    (should-not (supertag-meta-drawer-key-p name))))

(ert-deftest supertag-values-a-program-s-key-is-never-a-field ()
  "Readers and the writer agree: an item named like one is ordinary text."
  (should-not (supertag-meta-node-values '(:meta (("effort" . "2h")))))
  (should (supertag-schema--field-error '(:key "deadline" :type date)))
  (supertag-values-test--with-node "" "- effort :: 2h\nBody\n"
    (should-not (supertag-service-org-property-present-p "document-node" "EFFORT"))
    (supertag-service-org-set-property "document-node" "EFFORT" "1:00")
    (should (equal "1:00" (supertag-values-test--value "EFFORT")))
    (should (string-match-p "^- effort :: 2h$" (supertag-values-test--text)))))

(ert-deftest supertag-values-a-separator-cannot-enter-a-value ()
  "Org would read `- kind :: a :: b' as the field `kind :: a'."
  (dolist (value '("a :: b" "a ::" ":: b" "a\nb"))
    (should-not (supertag-meta-value-p value)))
  (dolist (value '("" "std::vector" "a: b" "[[id:x][y]]"))
    (should (supertag-meta-value-p value)))
  (should (equal "[[id:x][A: B]]" (supertag-fields--link "x" "A :: B")))
  (supertag-values-test--with-node "" "- kind :: task\nBody\n"
    (let ((before (supertag-values-test--text)))
      (should-error (supertag-service-org-set-property "document-node" "KIND" "a :: b")
                    :type 'user-error)
      (should-error (supertag-service-org-set-metas
                     "document-node" '(("kind" . "note") ("mood" . "a :: b")))
                    :type 'user-error)
      (should-error (supertag-service-org-create-node
                     file "New" '("Task") '(:properties (("KIND" . "a :: b"))))
                    :type 'user-error)
      (should-not (buffer-modified-p))
      (should (equal before (supertag-values-test--text))))))

(ert-deftest supertag-values-reading-changes-neither-place ()
  (let* ((node '(:properties (:STATUS "old") :meta (("status" . "new"))))
         (before (prin1-to-string node)))
    (supertag-meta-node-values node)
    (should (equal "x" (supertag-meta-node-value
                        (supertag-meta-node-with-value node "STATUS" "x") "STATUS")))
    (should (equal "x" (supertag-meta-node-value
                        (supertag-meta-node-with-value node "EFFORT" "x") "EFFORT")))
    (should (equal before (prin1-to-string node)))))

(ert-deftest supertag-values-no-other-code-reads-the-drawer-alone ()
  "A new reader of `:properties' is either on this list or misses fields."
  (let ((allowed
         '(;; The reader, and code that is about the drawer itself.
           "supertag-meta.el" "supertag-property.el" "supertag-services-sync.el"
           "supertag-service-org.el" "supertag-migrate.el"
           ;; Only keys Supertag keeps in the drawer: CREATED, aliases.
           "supertag-concept.el" "supertag-link.el" "supertag-mention.el"
           "supertag-summary.el"
           ;; Not a projected node: a template, a context plist, read entries.
           "supertag-node.el" "supertag-ai.el" "supertag-query.el"
           ;; The result of `supertag-api-node', which this reader made.
           "supertag-superchat.el"))
        (root (file-name-directory (locate-library "supertag-meta.el")))
        found)
    (dolist (path (directory-files root t "\\`supertag.*\\.el\\'"))
      (with-temp-buffer
        (insert-file-contents path)
        (when (re-search-forward "(plist-get [^\n]*[[:space:]]:properties)" nil t)
          (push (file-name-nondirectory path) found))))
    (should-not (cl-set-difference found allowed :test #'equal))))

;;; Consumers

(ert-deftest supertag-values-queries-find-fields ()
  (supertag-values-test--with-node ":STATUS: open\n"
      "- kind :: task\n- project :: [[id:erp][Replace the ERP]]\n- n :: 4\nBody\n"
    (dolist (query '((property "kind" "task") (kind "task") (field "KIND" "task")
                     (property "STATUS" "open")
                     ;; A link is found by what it says, or as written.
                     (project "Replace the ERP")
                     (property "project" "[[id:erp][Replace the ERP]]")
                     (word "ERP")))
      (should (equal '("document-node") (supertag-query-node-ids query))))
    (should-not (supertag-query-node-ids '(kind "note")))
    (should (= 8 (supertag-formula-evaluate "n * 2" (supertag-node-get "document-node"))))
    (should (member "document-node" (supertag-index-get-nodes-by-word "erp")))
    (should (member "PROJECT" (supertag-property-names)))
    (should (equal "task" (plist-get (plist-get (supertag-api-node "document-node")
                                                :properties)
                                     :KIND)))))

(ert-deftest supertag-values-summary-records-show-dates-and-titles ()
  (supertag-values-test--with-node ":OWNER: Rita\n"
      "- when :: <2031-05-20 Tue 14:00>\n- project :: [[id:erp][Replace the ERP]]\nBody\n"
    (let ((props (supertag-summary--props (supertag-node-get "document-node"))))
      (should (equal "2031-05-20" (cdr (assoc "WHEN" props))))
      (should (equal "Replace the ERP" (cdr (assoc "PROJECT" props))))
      (should (equal "Rita" (cdr (assoc "OWNER" props)))))))

(ert-deftest supertag-values-a-field-edit-is-a-property-change ()
  "Rules see a field change; a value that only moved is no change."
  (let ((drawer '(:properties (:KIND "task")))
        (field '(:meta (("kind" . "task"))))
        (edited '(:meta (("kind" . "note")))))
    (should-not (supertag-automation-sync--get-changed-properties drawer field))
    (should (equal '(:KIND) (supertag-automation-sync--get-changed-properties
                             field edited)))
    (should (equal '(:KIND) (supertag-automation-sync--get-changed-properties
                             field '(:meta nil))))))

(ert-deftest supertag-values-a-field-edit-runs-a-rule ()
  (supertag-values-test--with-node "" "- kind :: task\nBody\n"
    (let ((supertag-automation--enabled t)
          (supertag-automation-sync--enabled t)
          (supertag-after-operation-hook nil)
          (count 0))
      (supertag-automation-create
       '(:name "Count kind" :trigger :on-property-change
         :condition (property-changed "KIND")
         :actions ((:action :call-function :function ignore))))
      (supertag-subscribe :store-changed #'supertag-automation--handle-entity-change)
      (supertag-automation-sync-enable)
      (cl-letf (((symbol-function 'supertag-rule-execute)
                 (lambda (&rest _) (cl-incf count))))
        (supertag-service-org-set-meta "document-node" "kind" "note")
        (should (= count 1))
        (supertag-service-org-set-meta "document-node" "how long" "1h")
        (should (= count 1))))))

(defun supertag-values-test--type-and-save (from to)
  "Replace FROM with TO as a user would, save, and let sync finish.
The saved file goes the way the after-save hook sends it, to the parser
process, not through a service write."
  (goto-char (point-min))
  (search-forward from)
  (replace-match to t t)
  (save-buffer)
  (supertag-async-enqueue buffer-file-name)
  (let ((deadline (+ (float-time) 30)))
    (while (and (supertag-async-busy-p) (< (float-time) deadline))
      (supertag-async--worker)
      (when supertag-sync-parser--in-flight (accept-process-output nil 0.02))))
  (should-not (supertag-async-busy-p)))

(ert-deftest supertag-values-a-field-typed-by-hand-reaches-readers-and-rules ()
  "Through the parser process: one changed line is found, and runs a rule."
  (supertag-values-test--with-node "" "- kind :: task\nBody\n"
    (let ((supertag-sync-parse-in-subprocess t)
          (supertag-sync-parser--broken nil)
          (supertag-sync-parser--in-flight nil)
          (supertag-sync-parser--ready 0)
          (supertag-sync-parser--answered nil)
          (supertag-automation--enabled t)
          (supertag-automation-sync--enabled t)
          (supertag-after-operation-hook nil)
          (count 0))
      (supertag-automation-create
       '(:name "Count kind" :trigger :on-property-change
         :condition (property-changed "KIND")
         :actions ((:action :call-function :function ignore))))
      (supertag-subscribe :store-changed #'supertag-automation--handle-entity-change)
      (supertag-automation-sync-enable)
      (unwind-protect
          (cl-letf (((symbol-function 'supertag-rule-execute)
                     (lambda (&rest _) (cl-incf count))))
            (supertag-values-test--type-and-save "- kind :: task" "- kind :: note")
            (should-not supertag-sync-parser--broken)
            (should-not supertag-async--failed-items)
            (should supertag-sync-parser--answered)
            (should (equal '("document-node") (supertag-query-node-ids '(kind "note"))))
            (should-not (supertag-query-node-ids '(kind "task")))
            (should (= count 1)))
        (supertag-sync-parser--stop)))))

(ert-deftest supertag-values-ai-context-tells-fields-from-the-body ()
  (supertag-values-test--with-node ":OWNER: Rita\n" "- kind :: task\n\nBody\n"
    (let ((context (supertag-ai--context)))
      (should (equal '("KIND" . "task") (assoc "KIND" (plist-get context :properties))))
      (should (equal '("OWNER" . "Rita") (assoc "OWNER" (plist-get context :properties))))
      (should (equal "Body" (string-trim (plist-get context :body)))))))

;;; Writing

(ert-deftest supertag-values-a-write-follows-the-field ()
  "A field the note has is written in place, declared or not."
  (supertag-values-test--with-node "" "- mood :: calm\n- kind :: task\nBody\n"
    (supertag-service-org-set-property "document-node" "KIND" "note")
    (supertag-service-org-set-property "document-node" :mood "glad")
    (should (equal ":END:\n- mood :: glad\n- kind :: note\nBody\n"
                   (supertag-values-test--text)))
    (should (equal "glad" (supertag-values-test--value "mood")))))

(ert-deftest supertag-values-a-declared-value-becomes-a-field ()
  "It takes the declared spelling, and the drawer keeps no second copy."
  (supertag-values-test--with-node ":KIND: task\n:OWNER: Rita\n" "Body\n"
    (supertag-service-org-set-property "document-node" "KIND" "note")
    (supertag-service-org-set-property "document-node" "HOW LONG" "1h")
    (should (equal ":OWNER: Rita\n:END:\n- kind :: note\n- how long :: 1h\nBody\n"
                   (supertag-values-test--text)))))

(ert-deftest supertag-values-anything-else-stays-in-the-drawer ()
  (supertag-values-test--with-node "" "- kind :: task\nBody\n"
    (supertag-service-org-set-property "document-node" "STATUS" "open")
    (supertag-service-org-set-property "document-node" "EFFORT" "1:00")
    (should (string-match-p "\\`:STATUS: +open\n:EFFORT: +1:00\n:END:\n- kind :: task\nBody\n"
                            (supertag-values-test--text)))
    (should-error (supertag-service-org-set-property "document-node" "NO SUCH" "x")
                  :type 'user-error)))

(ert-deftest supertag-values-deleting-removes-both-copies ()
  (supertag-values-test--with-node ":KIND: old\n" "- kind :: task\nBody\n"
    (supertag-service-org-set-property "document-node" "KIND" nil)
    (should (equal ":END:\nBody\n" (supertag-values-test--text)))
    (should-not (supertag-values-test--value "KIND"))))

(ert-deftest supertag-values-an-unchanged-value-is-not-written ()
  (supertag-values-test--with-node ":KIND: task\n" "Body\n"
    (cl-letf (((symbol-function 'save-buffer) (lambda (&rest _) (error "Saved"))))
      (supertag-service-org-set-property "document-node" "KIND" "task"))
    (should-not (buffer-modified-p))))

(ert-deftest supertag-values-a-default-rule-respects-a-field ()
  (supertag-values-test--with-node "" "- kind :: task\n- mood ::\nBody\n"
    (supertag-automation-action-update-property
     "document-node" '(:property :KIND :value "note" :if-missing t))
    (supertag-automation-action-update-property
     "document-node" '(:property :MOOD :value "calm" :if-missing t))
    (should (equal ":END:\n- kind :: task\n- mood :: calm\nBody\n"
                   (supertag-values-test--text)))))

(ert-deftest supertag-values-today-is-written-as-the-field-is ()
  "A declaration decides the form, then the values in use."
  (should (equal "<2031-05-20 Tue>"
                 (supertag-service-org-date-text
                  '("<2030-01-01 Tue>") (encode-time 0 0 12 20 5 2031))))
  (should (equal "2031-05-20"
                 (supertag-service-org-date-text
                  '("2030-01-01") (encode-time 0 0 12 20 5 2031))))
  (supertag-values-test--with-node "" "Body\n"
    (supertag-automation-action-update-property
     "document-node" '(:property :WHEN :value today))
    (supertag-automation-action-update-property
     "document-node" '(:property :SEEN :value today))
    (should (string-prefix-p (format-time-string "<%Y-%m-%d") (supertag-values-test--value "WHEN")))
    (should (string-prefix-p (format-time-string "[%Y-%m-%d") (supertag-values-test--value "SEEN")))))

(ert-deftest supertag-values-a-template-fills-declared-fields ()
  "Its declared properties become fields above its body, the rest stay put."
  (supertag-values-test--with-node "" "Body\n"
    (let* ((id (supertag-service-org-create-node
                file "New" '("Task")
                '(:properties (("KIND" . "task") ("SOURCE" . "web") ("WHEN" . ""))
                  :body "- [ ] first\nText\n")))
           (node (supertag-node-get id)))
      (should (equal '(("kind" . "task") ("when" . "")) (plist-get node :meta)))
      (should (equal "web" (plist-get (plist-get node :properties) :SOURCE)))
      (should-not (plist-get (plist-get node :properties) :KIND))
      (should (string-match-p "- \\[ \\] first\nText" (plist-get node :content))))
    ;; Without a declaring tag nothing changes.
    (let ((node (supertag-node-get
                 (supertag-service-org-create-node
                  file "Plain" nil '(:properties (("KIND" . "task")))))))
      (should-not (plist-get node :meta))
      (should (equal "task" (plist-get (plist-get node :properties) :KIND))))))

(ert-deftest supertag-values-promote-adds-only-what-is-missing ()
  (supertag-values-test--with-node "" ""
    (should (equal "* A\n:PROPERTIES:\n:ID:       x\n:END:\n- kind :: note\n- when :: soon\nBody\n"
                   (replace-regexp-in-string
                    "^\\* A .*$" "* A"
                    (replace-regexp-in-string
                     "^:CREATED:.*\n" ""
                     (supertag-service-org--promote-text
                      "* A\n- kind :: note\nBody\n" "x" '("Task")
                      '(("KIND" . "task") ("WHEN" . "soon")))))))))

;;; Stream agents

(ert-deftest supertag-values-an-agent-writes-fields ()
  "Choices come from the tag first; a hyphen is a fair name; a try-out is seen."
  (supertag-values-test--with-node "" "- how-long :: 1h\nBody\n"
    (let ((agent '(:scope (:tag "Task")
                   :fields ((:name "KIND" :shape choice :values ("idea"))))))
      (should (equal '("task" "note" "idea")
                     (supertag-stream-agent--choices agent "KIND" '("document-node")
                                                     "document-node")))
      (should (equal '("task" "note" "idea")
                     (supertag-stream-agent--choices agent "KIND" '("document-node"))))
      (should-not (supertag-stream-agent--field-refused '(:name "HOW-LONG" :shape text)))
      (should-not (supertag-stream-agent--field-refused '(:name "项目" :shape text)))
      (should (supertag-stream-agent--field-refused '(:name "How-Long" :shape text)))
      (should (supertag-stream-agent--field-refused '(:name "HOW LONG" :shape text)))
      (should (string-prefix-p
               "<" (supertag-stream-agent--value
                    agent '(:field "WHEN" :value today)
                    (supertag-node-get "document-node") '("document-node"))))
      (should (equal "2h" (supertag-meta-node-value
                           (car (supertag-stream-agent--with-value
                                 (list (supertag-node-get "document-node"))
                                 "document-node" "HOW-LONG" "2h"))
                           "HOW-LONG"))))))

(provide 'values-test)

;;; values-test.el ends here
