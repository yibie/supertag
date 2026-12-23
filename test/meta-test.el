;;; meta-test.el --- The field block at the top of a heading's text -*- lexical-binding: t; -*-

;;; Commentary:
;; The contract of `supertag-meta.el': which description list items are a
;; node's fields, how the writer edits them, and what the extractor projects.

;;; Code:

(require 'ert)
(require 'cl-lib)
(require 'org)

(when load-file-name
  (add-to-list 'load-path
               (expand-file-name ".." (file-name-directory load-file-name))))

(require 'supertag-meta)
(require 'supertag-core-store)
(require 'supertag-node)
(require 'supertag-service-org)
(require 'supertag-services-sync)

;;; Helpers

(defmacro supertag-meta-test--in (text &rest body)
  "Run BODY in an Org buffer holding TEXT, point at its start."
  (declare (indent 1) (debug t))
  `(with-temp-buffer
     (org-mode)
     (insert ,text)
     (goto-char (point-min))
     ,@body))

(defun supertag-meta-test--read (text)
  "Return the fields of the first heading in TEXT."
  (supertag-meta-test--in text (supertag-meta-at-point)))

(defun supertag-meta-test--write (text key value)
  "Set KEY to VALUE in the first heading of TEXT; return the buffer text."
  (supertag-meta-test--in text
    (supertag-meta-set-at-point key value)
    (buffer-string)))

(defun supertag-meta-test--headline ()
  "Return the current buffer's first headline, fully parsed.
The caller must be inside `supertag-meta-test--in'."
  (org-element-map (org-element-parse-buffer) 'headline #'identity nil t))

;;; Which items are fields

(ert-deftest supertag-meta-block-starts-under-the-drawer ()
  "Items right under the drawer are fields; a child heading's are not."
  (should (equal '(("when" . "周四") ("how-long" . "30min"))
                 (supertag-meta-test--read
                  "* H\n:PROPERTIES:\n:ID: x\n:END:\n- when :: 周四\n- how-long :: 30min\n\nBody.\n** Child\n- c :: 1\n"))))

(ert-deftest supertag-meta-blank-lines-do-not-end-the-block ()
  "Two blank lines split Org's list, but nothing stands between the halves."
  (should (equal '(("when" . "周四") ("how-long" . "30min"))
                 (supertag-meta-test--read
                  "* H\n- when :: 周四\n\n\n- how-long :: 30min\nBody\n"))))

(ert-deftest supertag-meta-first-other-element-ends-the-block ()
  "A paragraph ends the block; a description list after it is body text."
  (should (equal '(("when" . "周四"))
                 (supertag-meta-test--read
                  "* H\n- when :: 周四\n补一句\n- how-long :: 30min\n"))))

(ert-deftest supertag-meta-text-first-means-no-fields ()
  "When the first element is not a description list the node has no fields."
  (should-not (supertag-meta-test--read "* H\n先写一句\n- when :: 周四\n")))

(ert-deftest supertag-meta-nested-items-are-not-fields ()
  "Only top-level items count, and a nested list is not part of the value."
  (should (equal '(("when" . "周四") ("kind" . "task"))
                 (supertag-meta-test--read
                  "* H\n- when :: 周四\n  - how-long :: 30min\n- kind :: task\n"))))

(ert-deftest supertag-meta-skips-planning-and-every-drawer ()
  "Planning, the property drawer and a logbook may stand above the block.
An empty value is a field; a wrapped value reads as one line."
  (should (equal '(("sss" . "") ("link" . "[[id:abc][ERP]] more wrapped"))
                 (supertag-meta-test--read
                  (concat "* TODO H\nSCHEDULED: <2026-12-17 Thu>\n"
                          ":PROPERTIES:\n:ID: x\n:END:\n"
                          ":LOGBOOK:\n- State \"DONE\" from \"TODO\" [2026-12-16]\n:END:\n"
                          "- sss ::\n- link :: [[id:abc][ERP]] more\n  wrapped\n")))))

(ert-deftest supertag-meta-a-key-written-twice-gives-two-entries ()
  "Repeated keys are kept in order, with their spelling."
  (should (equal '(("tag" . "a") ("TAG" . "b"))
                 (supertag-meta-test--read "* H\n- tag :: a\n- TAG :: b\n")))
  (supertag-meta-test--in "* H\n- Tag :: a\n"
    (should (equal "a" (supertag-meta-get-at-point "TAG")))))

;;; Writing

(ert-deftest supertag-meta-set-replaces-in-place-and-drops-duplicates ()
  "An existing key keeps its place and spelling; later duplicates go."
  (should (equal "* H\n- when :: 周五\n- kind :: task\nBody\n"
                 (supertag-meta-test--write
                  "* H\n- when :: 周四\n- kind :: task\n- WHEN :: dup\nBody\n"
                  "WHEN" "周五"))))

(ert-deftest supertag-meta-set-keeps-a-nested-list ()
  "Rewriting a value leaves the list nested under it alone."
  (should (equal "* H\n- when :: 周五\n  - note :: x\n- kind :: task\n"
                 (supertag-meta-test--write
                  "* H\n- when :: 周四\n  - note :: x\n- kind :: task\n"
                  "when" "周五"))))

(ert-deftest supertag-meta-set-appends-after-the-last-field ()
  "A new key goes after the last field and anything nested under it."
  (should (equal "* H\n- when :: 周四\n  - nested :: x\n- kind :: task\n\nBody\n"
                 (supertag-meta-test--write
                  "* H\n- when :: 周四\n  - nested :: x\n\nBody\n" "kind" "task"))))

(ert-deftest supertag-meta-set-creates-the-block-under-the-drawer ()
  "With no block, the field goes right under the drawer, above blank lines."
  (should (equal "* H\n:PROPERTIES:\n:ID: x\n:END:\n- kind ::\n\nBody\n* Next\n"
                 (supertag-meta-test--write
                  "* H\n:PROPERTIES:\n:ID: x\n:END:\n\nBody\n* Next\n" "kind" "")))
  (should (equal "* H\n- kind :: task"
                 (supertag-meta-test--write "* H" "kind" "task"))))

(ert-deftest supertag-meta-new-block-does-not-join-a-list-below ()
  "A block created above a checklist stays a separate list."
  (let ((text (supertag-meta-test--write "* H\n- [ ] buy milk\n" "kind" "task")))
    (should (equal '(("kind" . "task")) (supertag-meta-test--read text)))
    (should (string-match-p "- \\[ \\] buy milk" text))))

(ert-deftest supertag-meta-set-nil-deletes-every-item-of-the-key ()
  "Deleting removes each item of the key and nothing else."
  (should (equal "* H\n- kind :: task\nBody\n"
                 (supertag-meta-test--write
                  "* H\n- when :: 周四\n- kind :: task\n- when :: again\nBody\n"
                  "when" nil))))

(ert-deftest supertag-meta-set-refuses-what-is-not-one-line ()
  "Keys and values are single lines; a key cannot hold the separator."
  (supertag-meta-test--in "* H\n"
    (should-error (supertag-meta-set-at-point "a\nb" "x") :type 'user-error)
    (should-error (supertag-meta-set-at-point "a :: b" "x") :type 'user-error)
    (should-error (supertag-meta-set-at-point " " "x") :type 'user-error)
    (should-error (supertag-meta-set-at-point "a" "x\ny") :type 'user-error)))

;;; Projection

(ert-deftest supertag-meta-extractor-projects-fields-and-keeps-them-out-of-content ()
  "The node gets :meta; :content loses the block; a link in a value is a ref."
  (supertag-meta-test--in
      (concat "* H\n:PROPERTIES:\n:ID: x\n:END:\n"
              "- project :: [[id:11111111-2222-3333-4444-555555555555][ERP]]\n"
              "- kind :: task\n\nBody text.\n")
    (let ((headline (supertag-meta-test--headline)))
      (should (equal '(("project" . "[[id:11111111-2222-3333-4444-555555555555][ERP]]")
                       ("kind" . "task"))
                     (plist-get (supertag-extractor--meta headline nil nil) :meta)))
      (let ((content (plist-get (supertag-extractor--content headline nil nil) :content)))
        (should (string-match-p "Body text\\." content))
        (should-not (string-match-p "kind ::" content)))
      (should (member "11111111-2222-3333-4444-555555555555"
                      (plist-get (supertag-extractor--refs headline nil nil) :ref-to))))))

(ert-deftest supertag-meta-is-a-document-fact ()
  "A field change changes the node hash."
  (should (memq :meta supertag-sync-document-fact-hash-props))
  (should-not (equal (supertag-node-hash '(:id "a" :meta (("k" . "1"))))
                     (supertag-node-hash '(:id "a" :meta (("k" . "2")))))))

;;; The service write

(defmacro supertag-meta-test--with-node (body-text &rest body)
  "Run BODY with an isolated projected node whose text is BODY-TEXT."
  (declare (indent 1) (debug t))
  `(let* ((tmp (make-temp-file "supertag-meta-test-" t))
          (file (expand-file-name "nodes.org" tmp))
          (supertag--store nil)
          (supertag--subscribers (make-hash-table :test 'equal))
          (supertag-sync--internal-modifications (make-hash-table :test 'equal))
          buffer)
     (unwind-protect
         (progn
           (with-temp-file file
             (insert "* Node\n:PROPERTIES:\n:ID:       node-id\n:END:\n" ,body-text))
           (supertag--ensure-store)
           (supertag-node-create
            `(:id "node-id" :title "Node" :file ,file :level 1 :position 1))
           (setq buffer (find-file-noselect file))
           (with-current-buffer buffer
             (org-mode)
             (goto-char (point-min)))
           ,@body)
       (when (buffer-live-p buffer)
         (with-current-buffer buffer (set-buffer-modified-p nil))
         (kill-buffer buffer))
       (ignore-errors (delete-directory tmp t)))))

(defun supertag-meta-test--disk (file)
  "Return the text of FILE as saved."
  (with-temp-buffer
    (insert-file-contents file)
    (buffer-string)))

(ert-deftest supertag-meta-service-writes-saves-and-projects ()
  "A field write reaches the file and the node's :meta."
  (supertag-meta-test--with-node "Body\n"
    (should (equal "task" (supertag-service-org-set-meta "node-id" "kind" 'task)))
    (should (string-match-p "^:END:\n- kind :: task\n" (supertag-meta-test--disk file)))
    (should (equal '(("kind" . "task"))
                   (plist-get (supertag-node-get "node-id") :meta)))
    (should-not (supertag-service-org-set-meta "node-id" "kind" nil))
    (should-not (string-match-p "kind" (supertag-meta-test--disk file)))
    (should-not (plist-get (supertag-node-get "node-id") :meta))))

(ert-deftest supertag-meta-service-unchanged-value-neither-saves-nor-projects ()
  "Writing the value already there touches nothing."
  (supertag-meta-test--with-node "- kind :: task\n"
    (let (calls)
      (cl-letf (((symbol-function 'save-buffer)
                 (lambda (&rest _) (push 'save calls)))
                ((symbol-function 'supertag-service-org--project-current-node)
                 (lambda (&rest _) (push 'project calls))))
        (supertag-service-org-set-meta "node-id" "KIND" "task"))
      (should-not calls))))

(provide 'meta-test)

;;; meta-test.el ends here
