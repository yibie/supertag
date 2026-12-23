;;; view-query-test.el --- Query page tests -*- lexical-binding: t; -*-

;;; Commentary:

;; The Query page: its model (groups <-> query sexp), its counts, its
;; drawing at several widths, its edits and its round trip with Stream.

;;; Code:

(require 'ert)
(require 'cl-lib)
(require 'org)

(when load-file-name
  (add-to-list 'load-path
               (expand-file-name ".." (file-name-directory load-file-name))))

(require 'supertag-core-store)
(require 'supertag-view-stream)
(require 'supertag-view-query)

(defmacro supertag-view-query-test--with-store (&rest body)
  "Run BODY with an isolated Store holding the bonsai fixture.
bonsai-new and bonsai-old carry #bonsai, made 5 and 90 days ago; follow is
a FOLLOWUP task; other is neither."
  (declare (indent 0))
  `(let ((supertag--store nil)
         (supertag--subscribers (make-hash-table :test 'equal))
         (supertag-view-stream-order 'newest-first)
         (supertag-view-include-archived nil))
     (supertag--ensure-store)
     (supertag-view-stream--register-view)
     (supertag-store-put-entity :tags "bonsai" '(:id "bonsai" :name "bonsai" :type :tag))
     (cl-flet ((put (id title tags days &optional todo)
                 (supertag-store-put-entity
                  :nodes id
                  (list :id id :type :node :title title :tags tags :todo todo
                        :content "" :level 1
                        :created-at (time-subtract nil (days-to-time days))))))
       (put "bonsai-new" "修剪真柏的新芽，顺便记录一下今年的长势和来年的计划" '("bonsai") 5)
       (put "bonsai-old" "Repotting the juniper" '("bonsai") 90)
       (put "follow" "Call the nursery back" nil 2 "FOLLOWUP")
       (put "other" "Grocery list" nil 1))
     (unwind-protect
         (progn ,@body)
       (dolist (buffer (buffer-list))
         (when (string-match-p "\\`\\*Supertag \\(Query\\|Stream\\)" (buffer-name buffer))
           (kill-buffer buffer))))))

(defconst supertag-view-query-test--daynotez
  '(or (and (tag "bonsai") (recent-days 30)) (todo "FOLLOWUP"))
  "The filter the DayNotez video builds.")

(defun supertag-view-query-test--ids (nodes)
  "Return the IDs of NODES."
  (mapcar (lambda (node) (plist-get node :id)) nodes))

(defun supertag-view-query-test--render (width)
  "Draw the open Query page at WIDTH and return its text."
  (with-current-buffer supertag-view-query--buffer-name
    (cl-letf (((symbol-function 'textui--available-width) (lambda (_) width)))
      (textui-refresh (current-buffer)))
    (buffer-substring-no-properties (point-min) (point-max))))

;;; Model

(ert-deftest supertag-view-query-groups-round-trip ()
  "A query becomes groups and comes back unchanged, and the parser takes it."
  (dolist (sexp (list supertag-view-query-test--daynotez
                      '(tag "bonsai")
                      '(not (tag "bonsai"))
                      '(and (tag "a") (not (todo "DONE")))
                      '(or (tag "a") (tag "b"))
                      ;; Not taken apart: each stays one row.
                      '(and (tag "a") (or (tag "b") (tag "c")))
                      '(not (and (tag "a") (tag "b")))
                      '(link "knows" (tag "a"))))
    (let ((groups (supertag-view-query-groups sexp)))
      (should (equal sexp (supertag-view-query-sexp groups)))
      (supertag-query-validate (supertag-view-query-sexp groups)))))

(ert-deftest supertag-view-query-groups-shape ()
  "The DayNotez filter is two groups; a nested `or' stays one row."
  (should (equal '(((:sexp (tag "bonsai") :negated nil)
                    (:sexp (recent-days 30) :negated nil))
                   ((:sexp (todo "FOLLOWUP") :negated nil)))
                 (supertag-view-query-groups supertag-view-query-test--daynotez)))
  (should (equal '(((:sexp (tag "a") :negated nil)
                    (:sexp (or (tag "b") (tag "c")) :negated nil)))
                 (supertag-view-query-groups '(and (tag "a") (or (tag "b") (tag "c"))))))
  (should (equal '(((:sexp (tag "a") :negated t)))
                 (supertag-view-query-groups '(not (tag "a")))))
  (should (equal '(nil) (supertag-view-query-groups nil))))

(ert-deftest supertag-view-query-empty-groups-are-left-out ()
  "An empty group never becomes an `and' that matches every note."
  (should-not (supertag-view-query-sexp '(nil)))
  (should-not (supertag-view-query-sexp '(nil nil)))
  (should (equal '(tag "a")
                 (supertag-view-query-sexp '(nil ((:sexp (tag "a") :negated nil)) nil)))))

(ert-deftest supertag-view-query-scope-folds-into-the-query ()
  "COPY and INSERT BLOCK carry the scope as a leading tag condition."
  (should (equal '(tag "s") (supertag-view-query--full-sexp "s" nil)))
  (should (equal '(and (tag "s") (tag "a") (tag "b"))
                 (supertag-view-query--full-sexp "s" '(and (tag "a") (tag "b")))))
  (should (equal '(and (tag "s") (or (tag "a") (tag "b")))
                 (supertag-view-query--full-sexp "s" '(or (tag "a") (tag "b")))))
  (should (equal '(tag "a") (supertag-view-query--full-sexp nil '(tag "a")))))

(ert-deftest supertag-view-query-row-labels ()
  "Rows read as KIND and value; an unknown shape shows its expression."
  (should (equal '("TAG" . "#bonsai")
                 (supertag-view-query-row-label '(:sexp (tag "bonsai")))))
  (should (equal '("NOT TODO" . "DONE")
                 (supertag-view-query-row-label '(:sexp (todo "DONE") :negated t))))
  (should (equal '("CREATED" . "last 30 days")
                 (supertag-view-query-row-label '(:sexp (recent-days 30)))))
  (should (equal '("PROPERTY" . "status = doing")
                 (supertag-view-query-row-label '(:sexp (status "doing")))))
  (should (equal '("QUERY" . "(or (tag \"b\") (tag \"c\"))")
                 (supertag-view-query-row-label '(:sexp (or (tag "b") (tag "c")))))))

;;; Counts

(ert-deftest supertag-view-query-results-count-each-group ()
  "The total and each group's count come from Stream's own path."
  (supertag-view-query-test--with-store
    (let* ((groups (supertag-view-query-groups supertag-view-query-test--daynotez))
           (result (supertag-view-query-results nil groups)))
      (should (= 2 (plist-get result :total)))
      (should (equal '("bonsai-new" "follow")
                     (sort (supertag-view-query-test--ids (plist-get result :nodes))
                           #'string<)))
      (should (equal '(1 1) (plist-get result :counts))))
    ;; One group: its count is the total.
    (should-not (plist-get (supertag-view-query-results
                            nil (supertag-view-query-groups '(tag "bonsai")))
                           :counts))
    ;; No condition: every note.
    (should (= 4 (plist-get (supertag-view-query-results nil '(nil)) :total)))
    ;; A scope holds for every group.
    (should (= 1 (plist-get (supertag-view-query-results
                             "bonsai"
                             (supertag-view-query-groups '(or (recent-days 30) (todo "FOLLOWUP"))))
                            :total)))))

(ert-deftest supertag-view-query-results-report-a-refused-query ()
  "A query the engine refuses gives its message, not a broken page."
  (supertag-view-query-test--with-store
    (let ((result (supertag-view-query-results
                   nil '(((:sexp (tag "a" "b") :negated nil))))))
      (should (stringp (plist-get result :error)))
      (should-not (plist-get result :total)))))

;;; The page

(ert-deftest supertag-view-query-page-fits-every-width ()
  "The page draws its bands and never runs past 120, 80 or 60 columns."
  (supertag-view-query-test--with-store
    (supertag-view-query supertag-view-query-test--daynotez)
    (dolist (width '(120 80 60))
      (let ((text (supertag-view-query-test--render width)))
        (dolist (needle '("SUPERTAG / QUERY" "2 NOTES" "QUERY / LIVE"
                          "GROUP / 01" "GROUP / 02" " OR " "+ TAG" "#bonsai"
                          "+ CREATED" "last 30 days" "[ NOT ]" "[ × ]"
                          "[ + CONDITION ]" "[ OPEN STREAM ]" "RESULTS / 2 NOTES"
                          "→ 修剪真柏" "+ . + . +"))
          (should (string-match-p (regexp-quote needle) text)))
        (dolist (line (split-string text "\n"))
          (should (<= (string-width line) width)))))))

(ert-deftest supertag-view-query-edits-redraw-the-page ()
  "Adding, turning around and removing conditions changes query and counts."
  (supertag-view-query-test--with-store
    (supertag-view-query)
    (with-current-buffer supertag-view-query--buffer-name
      (should (= 4 (plist-get (plist-get textui-state :result) :total)))
      (supertag-view-query--add-row 0 '(tag "bonsai") nil)
      (supertag-view-query--add-row 0 '(recent-days 30) nil)
      (supertag-view-query-add-group)
      (supertag-view-query--add-row 1 '(todo "FOLLOWUP") nil)
      (should (equal supertag-view-query-test--daynotez
                     (supertag-view-query-sexp (plist-get textui-state :groups))))
      (should (= 2 (plist-get (plist-get textui-state :result) :total)))
      (supertag-view-query--toggle-not-at 0 1)
      (should (equal '(or (and (tag "bonsai") (not (recent-days 30))) (todo "FOLLOWUP"))
                     (supertag-view-query-sexp (plist-get textui-state :groups))))
      (should (equal '(1 1) (plist-get (plist-get textui-state :result) :counts)))
      (supertag-view-query--delete-at 1 nil)
      (should (equal '(and (tag "bonsai") (not (recent-days 30)))
                     (supertag-view-query-sexp (plist-get textui-state :groups))))
      (supertag-view-query--delete-at 0 1)
      (should (equal '(tag "bonsai")
                     (supertag-view-query-sexp (plist-get textui-state :groups))))
      (should (= 2 (plist-get (plist-get textui-state :result) :total)))
      (supertag-view-query-reset)
      (should (equal '(nil) (plist-get textui-state :groups))))))

(ert-deftest supertag-view-query-point-names-its-row ()
  "Point on a row's buttons names that row; on a header, its group."
  (supertag-view-query-test--with-store
    (supertag-view-query supertag-view-query-test--daynotez)
    (supertag-view-query-test--render 80)
    (with-current-buffer supertag-view-query--buffer-name
      (goto-char (point-min))
      (search-forward "last 30 days")
      (should (equal '(:group 0 :row 1) (supertag-view-query--where)))
      (goto-char (point-min))
      (search-forward "GROUP / 02")
      (should (equal 1 (plist-get (supertag-view-query--where) :group)))
      (should-not (plist-get (supertag-view-query--where) :row)))))

(ert-deftest supertag-view-query-edit-text-takes-the-query-apart ()
  "A typed query becomes groups again."
  (supertag-view-query-test--with-store
    (supertag-view-query)
    (with-current-buffer supertag-view-query--buffer-name
      (cl-letf (((symbol-function 'read-from-minibuffer)
                 (lambda (&rest _) (prin1-to-string supertag-view-query-test--daynotez))))
        (supertag-view-query-edit-text))
      (should (= 2 (length (plist-get textui-state :groups))))
      (cl-letf (((symbol-function 'read-from-minibuffer) (lambda (&rest _) "(tag")))
        (should-error (supertag-view-query-edit-text) :type 'user-error)))))

;;; Stream round trip

(ert-deftest supertag-view-query-opens-and-replaces-a-stream ()
  "A Stream's tag becomes the scope; OPEN STREAM hands back tag and query."
  (supertag-view-query-test--with-store
    (let ((stream (supertag-view-stream--open
                   '(:tag "bonsai" :query (recent-days 30)))))
      (with-current-buffer stream
        (supertag-view-query-edit-stream))
      (with-current-buffer supertag-view-query--buffer-name
        (should (equal "bonsai" (plist-get textui-state :scope)))
        (should (equal '(((:sexp (recent-days 30) :negated nil)))
                       (plist-get textui-state :groups)))
        (should (= 1 (plist-get (plist-get textui-state :result) :total)))
        (supertag-view-query-add-group)
        (supertag-view-query--add-row 1 '(todo "FOLLOWUP") nil)
        (let ((new (supertag-view-query-open-stream)))
          (should-not (buffer-live-p stream))
          (should (equal '(:tag "bonsai" :query (or (recent-days 30) (todo "FOLLOWUP")))
                         (plist-get (buffer-local-value 'supertag-view--instance new)
                                    :input))))))))

(ert-deftest supertag-view-query-one-tag-opens-that-tags-stream ()
  "A query of one tag opens the tag's own Stream, as `find' does."
  (supertag-view-query-test--with-store
    (supertag-view-query '(tag "bonsai"))
    (with-current-buffer supertag-view-query--buffer-name
      (let ((stream (supertag-view-query-open-stream)))
        (should (equal '(:tag "bonsai")
                       (plist-get (buffer-local-value 'supertag-view--instance stream)
                                  :input)))))))

(ert-deftest supertag-view-query-inserts-a-block-where-it-was-opened ()
  "INSERT BLOCK writes the query, scope included, into the Org buffer."
  (supertag-view-query-test--with-store
    (with-temp-buffer
      (org-mode)
      (insert "* Notes\n")
      (let ((org (current-buffer)))
        (supertag-view-query '(tag "bonsai"))
        (with-current-buffer supertag-view-query--buffer-name
          (supertag-view-query-insert-block))
        (with-current-buffer org
          (should (string-match-p
                   (regexp-quote "#+BEGIN_SRC supertag-query-block :results raw\n(tag \"bonsai\")\n#+END_SRC")
                   (buffer-string))))))))

;;; Adding through the menu

(ert-deftest supertag-view-query-menu-adds-to-its-group ()
  "A menu key reads its operator's arguments and adds to the menu's group."
  (supertag-view-query-test--with-store
    (supertag-view-query supertag-view-query-test--daynotez)
    (with-current-buffer supertag-view-query--buffer-name
      (cl-letf (((symbol-function 'transient-scope) (lambda (&rest _) 1))
                ((symbol-function 'transient-args) (lambda (&rest _) '("--not")))
                ((symbol-function 'supertag-ui-read-tag) (lambda (&rest _) "bonsai")))
        (supertag-view-query--add-tag))
      (should (equal '(or (and (tag "bonsai") (recent-days 30))
                          (and (todo "FOLLOWUP") (not (tag "bonsai"))))
                     (supertag-view-query-sexp (plist-get textui-state :groups))))))
  (with-temp-buffer
    (should-error (call-interactively #'supertag-view-query-add) :type 'user-error)))

;;; Readers

(ert-deftest supertag-view-query-readers-cover-the-new-operators ()
  "todo, priority and word have readers the menu and the page share."
  (cl-letf (((symbol-function 'completing-read) (lambda (&rest _) "NEXT"))
            ((symbol-function 'supertag-query-nodes) (lambda (&rest _) nil)))
    (should (equal '(todo "NEXT") (supertag-query-block--read-condition-args "todo"))))
  (cl-letf (((symbol-function 'completing-read) (lambda (&rest _) "A")))
    (should (equal '(priority "A") (supertag-query-block--read-condition-args "priority"))))
  (cl-letf (((symbol-function 'read-string) (lambda (&rest _) "juniper")))
    (should (equal '(word "juniper") (supertag-query-block--read-condition-args "word"))))
  (dolist (op '("todo" "priority" "word"))
    (should (assoc op supertag-query-block--operators))))

(provide 'view-query-test)

;;; view-query-test.el ends here
