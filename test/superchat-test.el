;;; superchat-test.el --- Supertag as tools of Superchat -*- lexical-binding: t; -*-

;;; Commentary:
;; The plugin `supertag' offers the read functions of `supertag-api' to
;; Superchat.  The tools are run as Superchat runs them, through
;; `superchat-tool-call' on a Tape of their own.
;;
;; Superchat is a separate checkout.  It is looked for in
;; SUPERTAG_SUPERCHAT_DIR, then in ../superchat-next; without it the tests
;; that need it are skipped.

;;; Code:

(require 'ert)
(require 'cl-lib)
(require 'json)
(require 'supertag-superchat)

(defconst supertag-superchat-test--alone (not (featurep 'superchat-plugin))
  "Non-nil when Supertag's plugin file loaded with no Superchat loaded.")

(load (expand-file-name "stream-day-test.el"
                        (file-name-directory (or load-file-name buffer-file-name)))
      nil t)

(defvar superchat-directory)
(defvar superchat-tape-file)
(defvar superchat-plugins)
(declare-function superchat-tape-open "superchat-tape")
(declare-function superchat-tape-close "superchat-tape")
(declare-function superchat-tape-append "superchat-tape")
(declare-function superchat-tool-call "superchat-tools")
(declare-function superchat-tool-offered "superchat-tools")
(declare-function superchat-tool-catalog "superchat-tools")
(declare-function superchat-plugin-enable "superchat-plugin")
(declare-function superchat-plugin-disable "superchat-plugin")
(defvar superchat-tools--registry)
(defvar superchat-plugin--definitions)
(defvar superchat-plugin--enabled)
(declare-function superchat-plugin-enabled-p "superchat-plugin")
(declare-function superchat-run "superchat-agent")
(declare-function superchat-tape-entries "superchat-tape")

(defconst supertag-superchat-test--dir
  (cl-find-if (lambda (dir) (and dir (file-exists-p (expand-file-name "superchat-plugin.el" dir))))
              (list (getenv "SUPERTAG_SUPERCHAT_DIR")
                    (expand-file-name "../superchat-next" default-directory)))
  "The Superchat checkout, or nil.")

(defun supertag-superchat-test--load ()
  "Load Superchat's plugin and tool modules, or skip the test."
  (unless supertag-superchat-test--dir
    (ert-skip "Superchat is not on this machine; set SUPERTAG_SUPERCHAT_DIR"))
  (add-to-list 'load-path supertag-superchat-test--dir)
  (add-to-list 'load-path (expand-file-name "bridge/lisp" supertag-superchat-test--dir))
  (require 'superchat-plugin)
  (require 'superchat-tools))

(defmacro supertag-superchat-test--with (&rest body)
  "Run BODY with the plugin on, a Tape of its own and the day fixture.
The fixture is projected on 2026-12-13; then `Second' is edited the next day."
  (declare (indent 0))
  `(progn
     (supertag-superchat-test--load)
     (let* ((chat (file-name-as-directory (make-temp-file "supertag-superchat-" t)))
            (superchat-directory chat)
            (superchat-tape-file nil))
       (unwind-protect
           (supertag-stream-day-test--isolated
             (superchat-tape-open)
             (superchat-tape-append "t" 'user "go" :scope "home")
             (superchat-plugin-enable 'supertag)
             (let ((file (supertag-stream-day-test--file tmp)))
               (supertag-stream-day-test--replace file "First body" "First body, more")
               (supertag-stream-day-test--at "2026-12-13 10:48"
                 (supertag-stream-day-test--sync file)))
             ,@body)
         (ignore-errors (superchat-plugin-disable 'supertag))
         (ignore-errors (superchat-tape-close))
         (delete-directory chat t)))))

(defun supertag-superchat-test--call (name &rest args)
  "Call tool NAME with ARGS as Superchat does; return its Tape entry."
  (let (entry)
    (superchat-tool-call "t" (list :id (format "c%s" (random 100000)) :name name :args args)
                         (lambda (e) (setq entry e)))
    (with-timeout (5 (error "Tool %s gave no result" name))
      (while (not entry) (accept-process-output nil 0.01)))
    entry))

(defun supertag-superchat-test--json (entry)
  "Return the JSON ENTRY's text holds, as a plist."
  (json-parse-string (plist-get entry :text) :object-type 'plist :array-type 'list))

(defun supertag-superchat-test--error-p (entry)
  "Non-nil when ENTRY is a tool result that reports an error."
  (plist-get (plist-get entry :data) :error))

(ert-deftest supertag-superchat-loads-without-superchat ()
  "Supertag's plugin file needs no Superchat to load."
  (should supertag-superchat-test--alone)
  (should (featurep 'supertag-superchat)))

(ert-deftest supertag-superchat-offers-read-tools-only ()
  "The plugin's tools are the four read functions, deferred, of class read."
  (supertag-superchat-test--with
    (dolist (name '("supertag_query" "supertag_node" "supertag_schema" "supertag_day"))
      (let ((tool (gethash name superchat-tools--registry)))
        (should tool)
        (should (eq 'read (plist-get tool :class)))
        (should (plist-get tool :deferred))))
    (should (string-match-p "supertag_day: List what the person did"
                            (superchat-tool-catalog "t")))
    (superchat-plugin-disable 'supertag)
    (should-not (gethash "supertag_day" superchat-tools--registry))))

(ert-deftest supertag-superchat-enable-needs-no-order ()
  "Turning the tools on cannot fail: it defines the plugin itself."
  (supertag-superchat-test--load)
  (let ((superchat-plugin--definitions nil)
        (superchat-plugin--enabled nil))
    (unwind-protect
        (progn
          (supertag-superchat-enable)
          (supertag-superchat-enable)
          (should (superchat-plugin-enabled-p 'supertag))
          (should (gethash "supertag_day" superchat-tools--registry))
          (supertag-superchat-disable)
          (should-not (gethash "supertag_day" superchat-tools--registry)))
      (ignore-errors (supertag-superchat-disable))))
  (supertag-superchat-define))

(ert-deftest supertag-superchat-a-model-loads-then-calls ()
  "A run loads the deferred tool, calls it, and reads the day's log."
  (supertag-superchat-test--with
    (load (expand-file-name "test/helper.el" supertag-superchat-test--dir) nil t)
    (require 'superchat-agent)
    (let (status)
      (supertag-stream-day-test--at "2026-12-13 20:00"
        (eval
         `(superchat-test-script
              (list '(:calls ((:id "a" :name "supertag_day" :args (:day "2026-12-13"))))
                    '(:calls ((:id "b" :name "load_tools" :args (:names "supertag_day"))))
                    '(:calls ((:id "c" :name "supertag_day" :args (:day "2026-12-13"))))
                    '(:text "done"))
            (superchat-run "t" "what did I do"
                           :on-done (lambda (run) (setq status (plist-get run :status)))))
         `((status . ,status))))
      (let* ((tools (cl-remove-if-not (lambda (e) (eq (plist-get e :kind) 'tool))
                                      (superchat-tape-entries :tape "t")))
             (texts (mapcar (lambda (e) (plist-get e :text)) tools)))
        (should (equal 3 (length tools)))
        (should (string-match-p "not loaded" (nth 0 texts)))
        (should (string-match-p "Loaded supertag_day" (nth 1 texts)))
        (should (string-match-p "\"touched\":\\[{\"id\":\"first\"" (nth 2 texts)))
        (should (member "supertag_day" (superchat-tool-offered "t")))))))

(ert-deftest supertag-superchat-tags-are-names-and-archived-stay-out ()
  "A summary names its tags; the day leaves an archived node out and counts it."
  (supertag-superchat-test--with
    (supertag-tag-create '(:id "tag-0001" :name "errand"))
    (supertag-node-update "second"
                          (lambda (node) (plist-put (copy-sequence node) :tags '("tag-0001"))))
    (let ((log (supertag-superchat-test--json
                (supertag-superchat-test--call "supertag_day" :day "2026-12-13"))))
      (should (member "errand" (plist-get (car (plist-get log :new)) :tags)))
      (should-not (member "tag-0001" (plist-get (car (plist-get log :new)) :tags)))
      (should-not (plist-member log :archived-hidden)))
    (cl-letf (((symbol-function 'supertag-node-archived-p)
               (lambda (node) (equal (plist-get node :id) "second"))))
      (let ((log (supertag-superchat-test--json
                  (supertag-superchat-test--call "supertag_day" :day "2026-12-13"))))
        (should-not (plist-get log :new))
        (should (equal 1 (plist-get log :count)))
        (should (equal 1 (plist-get log :archived-hidden)))))))

(ert-deftest supertag-superchat-a-large-limit-is-lowered ()
  "The model cannot ask for more nodes than one result can hold."
  (supertag-superchat-test--with
    (let* ((supertag-superchat-max-nodes 1)
           (found (supertag-superchat-test--json
                   (supertag-superchat-test--call "supertag_query"
                                                  :query "(tag \"issue\")" :limit 5000)))
           (log (supertag-superchat-test--json
                 (supertag-superchat-test--call "supertag_day" :day "2026-12-13" :limit 5000))))
      (should (equal 1 (length (plist-get found :nodes))))
      (should (eq t (plist-get found :truncated)))
      (should (equal 1 (+ (length (plist-get log :new)) (length (plist-get log :touched)))))
      (should (eq t (plist-get log :truncated))))))

(ert-deftest supertag-superchat-a-write-entry-is-not-offered ()
  "An API entry that writes gets no tool."
  (cl-letf (((symbol-function 'supertag-api-catalog)
             (lambda ()
               '((:name "query" :function supertag-api-query :effect :read :parameters nil)
                 (:name "set" :function ignore :effect :write :parameters nil)))))
    (should (equal '("query")
                   (mapcar (lambda (entry) (plist-get entry :name))
                           (supertag-superchat--entries))))))

(ert-deftest supertag-superchat-day-lists-new-and-touched ()
  "The day tool answers with what was made and what was changed that day."
  (supertag-superchat-test--with
    (let* ((entry (supertag-superchat-test--call "supertag_day" :day "2026-12-13"))
           (log (supertag-superchat-test--json entry)))
      (should-not (supertag-superchat-test--error-p entry))
      (should (equal "2026-12-13" (plist-get log :day)))
      (should (equal 2 (plist-get log :count)))
      (should (equal '("second") (mapcar (lambda (n) (plist-get n :id)) (plist-get log :new))))
      (should (equal "17:07" (plist-get (car (plist-get log :new)) :time)))
      (should (equal '("first") (mapcar (lambda (n) (plist-get n :id)) (plist-get log :touched))))
      (should (equal "10:48" (plist-get (car (plist-get log :touched)) :time)))
      (should (equal "First" (plist-get (car (plist-get log :touched)) :title))))
    (let ((log (supertag-superchat-test--json
                (supertag-superchat-test--call "supertag_day" :day "2026-12-12"))))
      (should (equal '("first" "child")
                     (mapcar (lambda (n) (plist-get n :id)) (plist-get log :new))))
      (should-not (plist-get log :touched)))))

(ert-deftest supertag-superchat-day-defaults-to-today-and-caps ()
  "No day is today; a limit keeps new notes first and says it cut."
  (supertag-superchat-test--with
    (supertag-stream-day-test--at "2026-12-13 20:00"
      (let ((log (supertag-superchat-test--json (supertag-superchat-test--call "supertag_day"))))
        (should (equal "2026-12-13" (plist-get log :day))))
      (let ((log (supertag-superchat-test--json
                  (supertag-superchat-test--call "supertag_day" :limit 1.0))))
        (should (eq t (plist-get log :truncated)))
        (should (equal 2 (plist-get log :count)))
        (should (equal 1 (length (plist-get log :new))))
        (should-not (plist-get log :touched))))
    (should (supertag-superchat-test--error-p
             (supertag-superchat-test--call "supertag_day" :day "yesterday")))))

(ert-deftest supertag-superchat-query-and-its-errors ()
  "A query answers with nodes; a malformed one is a readable error result."
  (supertag-superchat-test--with
    (let* ((entry (supertag-superchat-test--call "supertag_query" :query "(tag \"issue\")"))
           (found (supertag-superchat-test--json entry)))
      (should-not (supertag-superchat-test--error-p entry))
      (should (equal 2 (plist-get found :count)))
      (should (equal '("first" "second")
                     (sort (mapcar (lambda (n) (plist-get n :id)) (plist-get found :nodes))
                           #'string<))))
    (let ((supertag-superchat-query-limit 1))
      (let ((found (supertag-superchat-test--json
                    (supertag-superchat-test--call "supertag_query" :query "(tag \"issue\")"))))
        (should (eq t (plist-get found :truncated)))
        (should (equal 1 (length (plist-get found :nodes))))))
    (dolist (bad '("(tag \"issue\"" "(no-such-operator 1)"))
      (let ((entry (supertag-superchat-test--call "supertag_query" :query bad)))
        (should (supertag-superchat-test--error-p entry))
        (should (> (length (plist-get entry :text)) 10))))
    (let ((entry (supertag-superchat-test--call "supertag_query")))
      (should (supertag-superchat-test--error-p entry))
      (should (string-match-p "query" (plist-get entry :text))))))

(ert-deftest supertag-superchat-node-and-schema ()
  "A node comes with its text, cut when long; a tag with its count."
  (supertag-superchat-test--with
    (let ((node (supertag-superchat-test--json
                 (supertag-superchat-test--call "supertag_node" :node_id "first"))))
      (should (equal "First" (plist-get node :title)))
      (should (string-match-p "First body, more" (plist-get node :content)))
      (should-not (plist-member node :content-truncated)))
    (let* ((supertag-superchat-content-limit 5)
           (node (supertag-superchat-test--json
                  (supertag-superchat-test--call "supertag_node" :node_id "first"))))
      (should (equal 5 (length (plist-get node :content))))
      (should (eq t (plist-get node :content-truncated))))
    (should (supertag-superchat-test--error-p
             (supertag-superchat-test--call "supertag_node" :node_id "nobody")))
    (let ((schema (supertag-superchat-test--json
                   (supertag-superchat-test--call "supertag_schema" :tag "issue"))))
      (should (equal 2 (plist-get schema :node-count))))))

;;; Asking about one note

(declare-function supertag-view-stream-day "supertag-view-stream")
(declare-function supertag-view-node-show "supertag-view-node")
(defvar superchat-test-requests)

(defmacro supertag-superchat-test--asking (&rest body)
  "Run BODY with the fixture, a scripted model that answers `ok', and FILE."
  (declare (indent 0))
  `(supertag-superchat-test--with
     (load (expand-file-name "test/helper.el" supertag-superchat-test--dir) nil t)
     (require 'superchat-chat)
     (ignore-errors (superchat-plugin-disable 'supertag))
     (let ((file (expand-file-name "project.org" tmp)))
       (eval '(superchat-test-script (list '(:text "ok") '(:text "ok"))
                (funcall body-function))
             (list (cons 'body-function (lambda () ,@body))))
       (ignore file))))

(defun supertag-superchat-test--asked (buffer)
  "Return the `user' entry of the chat BUFFER, once its run is over."
  (let ((tape (buffer-local-value 'superchat-chat--tape buffer)))
    (with-timeout (5 (error "The question gave no answer"))
      (while (not (cl-find 'assistant (superchat-tape-entries :tape tape)
                           :key (lambda (e) (plist-get e :kind))))
        (accept-process-output nil 0.01)))
    (car (superchat-tape-entries :tape tape :kinds '(user)))))

(ert-deftest supertag-superchat-ask-sends-the-note-and-writes-nothing ()
  "The request carries the note, its origin is the note's file, the file stays."
  (supertag-superchat-test--asking
    (let* ((before (with-temp-buffer (insert-file-contents file) (buffer-string)))
           (entry (supertag-superchat-test--asked
                   (supertag-superchat-ask "first" "what is left")))
           (text (plist-get entry :text))
           (origin (plist-get (plist-get entry :data) :origin)))
      (should (string-prefix-p "what is left\n" text))
      (should (string-match-p "Supertag node first" text))
      (should (string-match-p "^> \\* First +#issue$" text))
      (should (string-match-p "^> First body, more$" text))
      (should-not (string-match-p "Child body" text))
      (should (equal file (plist-get origin :file)))
      (should (equal "first" (plist-get origin :node)))
      (should (equal before (with-temp-buffer (insert-file-contents file) (buffer-string))))
      ;; The first press turns the tools on: the catalog names them.
      (should (superchat-plugin-enabled-p 'supertag))
      (should (string-match-p "supertag_node"
                              (plist-get (car (last superchat-test-requests)) :system))))))

(ert-deftest supertag-superchat-ask-with-no-question-and-a-long-note ()
  "An empty question asks for a response; a long text is cut and says so."
  (supertag-superchat-test--asking
    (should (string-prefix-p "Respond to this note.\n"
                             (supertag-superchat-ask-text "first" "  ")))
    (let* ((supertag-superchat-content-limit 5)
           (text (supertag-superchat-ask-text "first" "q")))
      (should (string-match-p "^> First$" text))
      (should-not (string-match-p "First body" text))
      (should (string-match-p "supertag_node gives the rest" text)))
    (should (string-prefix-p "Question: /new\n"
                             (supertag-superchat-ask-text "first" "/new")))
    (should-error (supertag-superchat-ask-text "no-such-node" "q"))))

(ert-deftest supertag-superchat-ask-twice-keeps-the-tools ()
  "A second question leaves the plugin on and its tools defined."
  (supertag-superchat-test--asking
    (supertag-superchat-test--asked (supertag-superchat-ask "first" "one"))
    (supertag-superchat-test--asked (supertag-superchat-ask "second" "two"))
    (should (superchat-plugin-enabled-p 'supertag))
    (should (gethash "supertag_node" superchat-tools--registry))))

(ert-deftest supertag-superchat-ask-from-org-and-from-nowhere ()
  "An Org heading is asked about; a Stream line with no node is refused."
  (supertag-superchat-test--asking
    (require 'supertag-view-stream)
    (with-current-buffer (find-file-noselect file)
      (goto-char (point-min))
      (search-forward "Second body")
      (should (equal "second" (supertag-superchat--node-here))))
    (with-temp-buffer
      (supertag-view-stream-mode)
      (cl-letf (((symbol-function 'supertag-view-stream--current-node-id) #'ignore))
        (should-error (call-interactively #'supertag-superchat-ask)
                      :type 'user-error)))))

(ert-deftest supertag-superchat-ask-keeps-the-node-view-window ()
  "Asked from the Node View side window, the chat takes another window."
  (supertag-superchat-test--asking
    (require 'supertag-view-node)
    (delete-other-windows)
    (let* ((view (get-buffer-create "*node view under test*"))
           (side (display-buffer-in-side-window view '((side . right)))))
      (with-current-buffer view
        (supertag-view-node-mode)
        (setq supertag-view-node--current-node-id "first"))
      (select-window side)
      (cl-letf (((symbol-function 'read-string) (lambda (&rest _) "why")))
        (let ((chat (call-interactively #'supertag-superchat-ask)))
          (supertag-superchat-test--asked chat)
          (should (window-live-p side))
          (should (eq view (window-buffer side)))
          (should (eq chat (window-buffer (selected-window))))
          (should-not (eq side (selected-window))))))))

(ert-deftest supertag-superchat-ask-from-a-stream-and-a-node-view ()
  "The key is bound in both views and finds the node each shows."
  (supertag-superchat-test--asking
    (require 'supertag-view-stream)
    (require 'supertag-view-node)
    (should (eq 'supertag-superchat-ask
                (lookup-key supertag-view-stream-mode-map "?")))
    (should (eq 'supertag-superchat-ask
                (lookup-key supertag-view-node-mode-map "?")))
    (with-current-buffer (supertag-view-stream-day "2026-12-13")
      (goto-char (point-min))
      (should (search-forward "Second" nil t))
      (should (equal "second" (supertag-superchat--node-here)))
      (cl-letf (((symbol-function 'read-string) (lambda (&rest _) "why")))
        (let ((entry (supertag-superchat-test--asked
                      (call-interactively #'supertag-superchat-ask))))
          (should (string-match-p "Supertag node second" (plist-get entry :text))))))
    (with-temp-buffer
      (supertag-view-node-mode)
      (setq supertag-view-node--current-node-id "first")
      (should (equal "first" (supertag-superchat--node-here))))
    (with-temp-buffer
      (should-error (call-interactively #'supertag-superchat-ask) :type 'user-error))))

(provide 'superchat-test)
;;; superchat-test.el ends here
