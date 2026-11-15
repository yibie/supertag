;;; hierarchy-query-test.el --- Queries over the Org outline -*- lexical-binding: t; -*-

;; Org's outline is containment: every heading already sits under another,
;; and that costs nothing to maintain.  A node's `:parent-id' is the nearest
;; identified ancestor, with the file node as the root; `under', `children'
;; and `siblings' read it.

(require 'ert)
(require 'cl-lib)
(require 'org)
(when load-file-name
  (add-to-list 'load-path (expand-file-name ".." (file-name-directory load-file-name))))
(require 'supertag-core-store)
(require 'supertag-node)
(require 'supertag-query)
(require 'supertag-services-sync)
(require 'supertag-doctor)

(defconst supertag-hierarchy-query-test--fixture
  (concat ":PROPERTIES:\n:ID: file-a\n:END:\n#+TITLE: A\n"
          "* Parent #topic\n:PROPERTIES:\n:ID: parent\n:END:\n"
          "** Child\n:PROPERTIES:\n:ID: child\n:END:\nBody\n"
          "*** Grandchild\n:PROPERTIES:\n:ID: grand\n:END:\nDeep\n"
          "** Idless sibling\nno ID here\n"
          "*** Under idless\n:PROPERTIES:\n:ID: under-idless\n:END:\nX\n"
          "* Top\n:PROPERTIES:\n:ID: top\n:END:\n"
          "* Top two\n:PROPERTIES:\n:ID: top-two\n:END:\n")
  "Two top-level headings under one file, and one id-less heading between.")

(defun supertag-hierarchy-query-test--sort (ids)
  "Return IDS sorted, for comparison."
  (sort (copy-sequence ids) #'string<))

(defmacro supertag-hierarchy-query-test--vault (&rest body)
  "Run BODY with a synced vault holding the hierarchy fixture."
  (declare (indent 0))
  `(let* ((tmp (file-truename (make-temp-file "supertag-hierarchy-test-" t)))
          (supertag-data-directory tmp)
          (supertag-db-file (expand-file-name "db.el" tmp))
          (supertag-db-backup-directory (expand-file-name "backup" tmp))
          (supertag-sync-directories (list tmp))
          (supertag-sync-directories-mode 'unified)
          (supertag-sync-parse-in-subprocess nil)
          (supertag--store nil) (supertag--store-origin nil)
          (org-id-locations nil) (org-id-files nil)
          (org-id-locations-file (expand-file-name "org-id" tmp)))
     (supertag--ensure-store)
     (with-temp-file (expand-file-name "a.org" tmp)
       (insert supertag-hierarchy-query-test--fixture))
     (supertag-reindex-org)
     (unwind-protect
         (progn ,@body)
       (dolist (buffer (buffer-list))
         (when-let* ((file (buffer-file-name buffer)))
           (when (string-prefix-p tmp file) (kill-buffer buffer))))
       (ignore-errors (delete-directory tmp t)))))

(ert-deftest supertag-hierarchy-query-parent-is-the-nearest-identified-ancestor ()
  "The outline, not the file, says who a node's parent is."
  (supertag-hierarchy-query-test--vault
    (should (equal "parent" (plist-get (supertag-node-get "child") :parent-id)))
    (should (equal "child" (plist-get (supertag-node-get "grand") :parent-id)))
    ;; A heading without an ID is not a node, so it is stepped over.
    (should (equal "parent" (plist-get (supertag-node-get "under-idless") :parent-id)))
    ;; The file node is the root.
    (should (equal "file-a" (plist-get (supertag-node-get "top") :parent-id)))))

(ert-deftest supertag-hierarchy-query-under-and-children ()
  "`under' walks every ancestor; `children' reads one step."
  (supertag-hierarchy-query-test--vault
    (should (equal '("child" "grand" "under-idless")
                   (supertag-hierarchy-query-test--sort
                    (supertag-query-node-ids '(under "parent")))))
    ;; A title that one node carries names it as well as its ID does.
    (should (equal '("child" "grand" "under-idless")
                   (supertag-hierarchy-query-test--sort
                    (supertag-query-node-ids '(under "Parent")))))
    (should (equal '("child" "under-idless")
                   (supertag-hierarchy-query-test--sort
                    (supertag-query-node-ids '(children "parent")))))
    ;; The node itself is not below itself.
    (should-not (member "parent" (supertag-query-node-ids '(under "parent"))))
    ;; Nothing is below a leaf.
    (should-not (supertag-query-node-ids '(under "grand")))))

(ert-deftest supertag-hierarchy-query-siblings-share-a-parent ()
  "Siblings read the same parent and leave the queried node out."
  (supertag-hierarchy-query-test--vault
    (should (equal '("under-idless")
                   (supertag-query-node-ids '(siblings "child"))))
    ;; Top-level headings of the same file are siblings of each other, and
    ;; they share the file node as their parent.
    (should (equal '("parent" "top-two")
                   (supertag-hierarchy-query-test--sort
                    (supertag-query-node-ids '(siblings "top")))))
    (should (equal '("parent" "top")
                   (supertag-hierarchy-query-test--sort
                    (supertag-query-node-ids '(siblings "top-two")))))))

(ert-deftest supertag-hierarchy-query-composes-with-tags-and-properties ()
  "An outline condition is a condition like any other."
  (supertag-hierarchy-query-test--vault
    ;; `#topic' sits on the parent itself, so only a wider `under' finds it.
    (should (equal '("parent")
                   (supertag-query-node-ids '(and (under "file-a")
                                                  (tag "topic")))))
    ;; `under' excludes the node it names.
    (should-not (supertag-query-node-ids '(and (under "parent")
                                               (tag "topic"))))
    (should-not (supertag-query-node-ids '(and (under "parent")
                                               (tag "nope"))))))

(ert-deftest supertag-hierarchy-query-refuses-to-guess ()
  "A reference that names nothing, or two nodes, errors instead of guessing."
  (supertag-hierarchy-query-test--vault
    (should-error (supertag-query-node-ids '(under "No such node")) :type 'user-error)
    ;; Two headings share this title, so it is not a reference.
    (with-temp-file (expand-file-name "b.org" tmp)
      (insert "* Top\n:PROPERTIES:\n:ID: other-top\n:END:\n"))
    (supertag-reindex-org)
    (should-error (supertag-query--parse-sexp '(children))
                  :type 'error)
    (should-error (supertag-query-node-ids '(children "Top")) :type 'user-error)))

(ert-deftest supertag-hierarchy-query-doctor-finds-old-parents ()
  "A node whose parent is still its file is reported, with what to run.
An ordinary sync leaves a file whose text did not change unparsed, so a
vault synced before the outline parents existed keeps the file node there."
  (supertag-hierarchy-query-test--vault
    (let ((text (lambda ()
                  (with-current-buffer (supertag-doctor t)
                    (buffer-string)))))
      (should (string-match-p "Nodes with an outdated parent: 0 of" (funcall text)))
      ;; Put an old shape back: the file node where the parent heading is.
      (let ((node (copy-tree (supertag-node-get "child"))))
        (supertag-node-create (plist-put node :parent-id "file-a")))
      (let ((report (funcall text)))
        (should (string-match-p "Nodes with an outdated parent: 1 of" report))
        (should (string-match-p "supertag-sync-full-rescan" report))))))

(provide 'hierarchy-query-test)
;;; hierarchy-query-test.el ends here
