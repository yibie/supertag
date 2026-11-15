;;; test-view-stream.el --- Stream View workflow tests -*- lexical-binding: t; -*-

;;; Code:

(require 'ert)
(require 'cl-lib)
(require 'org)

(when load-file-name
  (add-to-list 'load-path
               (expand-file-name ".." (file-name-directory load-file-name))))

(require 'supertag-core-store)
(require 'supertag-view-framework)
(require 'supertag-view-stream)

(defmacro supertag-view-stream-test--with-store (&rest body)
  "Run BODY with an isolated Store and subscriber table."
  (declare (indent 0))
  `(let ((supertag--store nil)
         (supertag--subscribers (make-hash-table :test 'equal))
         ;; Most tests state their expected rows oldest first.
         (supertag-view-stream-order 'oldest-first))
     (supertag--ensure-store)
     (supertag-view-stream--register-view)
     ,@body))

(defun supertag-view-stream-test--put-node
    (id title tags content created-at &optional file level)
  "Put a Stream fixture node with ID, TITLE, TAGS and CONTENT."
  (supertag-store-put-entity
   :nodes id
   (list :id id :type :node :title title :tags tags :content content
         :created-at created-at :file file :level (or level 1))))

(defun supertag-view-stream-test--put-tag (id &optional parent)
  "Put a Stream fixture Tag ID with an optional `:extends' PARENT."
  (supertag-store-put-entity
   :tags id (list :id id :name id :type :tag :extends (list parent))))

(defun supertag-view-stream-test--kill-buffers ()
  "Kill Stream test buffers without prompting."
  (dolist (buffer (buffer-list))
    (when (and (buffer-name buffer)
               (string-match-p
                "\\`\\*Supertag \\(Stream\\|Stream Index\\|Edit\\)"
                (buffer-name buffer)))
      (with-current-buffer buffer
        (set-buffer-modified-p nil))
      (kill-buffer buffer))))

(ert-deftest supertag-view-stream-state-includes-real-descendants-and-sorts ()
  "Stream uses transitive `:extends' descendants only."
  (supertag-view-stream-test--with-store
    (supertag-view-stream-test--put-tag "diary")
    (supertag-view-stream-test--put-tag "diary/happy" "diary")
    (supertag-view-stream-test--put-tag "diary/private" "diary")
    (supertag-view-stream-test--put-tag "diary/private/day" "diary/private")
    (supertag-view-stream-test--put-tag "diaryx")
    (supertag-view-stream-test--put-tag "legacy" "diary")
    (supertag-view-stream-test--put-node
     "late" "Late" '("diary") "late" '(0 30 0 0))
    (supertag-view-stream-test--put-node
     "early" "Early" '("diary/happy") "early" '(0 10 0 0))
    (supertag-view-stream-test--put-node
     "lookalike" "Wrong" '("diaryx") "wrong" '(0 1 0 0))
    (supertag-view-stream-test--put-node
     "flat-extends" "Inherited" '("legacy") "inherited" '(0 2 0 0))
    (supertag-view-stream-test--put-node
     "untimed-b" "B" '("diary/private/day") "b" nil)
    (supertag-view-stream-test--put-node
     "untimed-a" "A" '("diary/private") "a" nil)
    (let ((state (supertag-view-stream--build-state '(:tag "diary"))))
      (should-not (plist-member state :layout))
      (should
       (equal (mapcar (lambda (node) (plist-get node :id))
              (plist-get state :nodes))
              '("flat-extends" "early" "late" "untimed-a" "untimed-b")))
      (let ((undated
             (car (last (supertag-view-stream--group-nodes-by-date
                         (plist-get state :nodes))))))
        (should (equal (car undated) "No date"))
        (should (equal (mapcar (lambda (node) (plist-get node :id))
                               (cdr undated))
                       '("untimed-a" "untimed-b")))))
    ;; A query for the tag finds the same nodes as the tag's Stream.
    (should (equal (sort (supertag-query-node-ids '(tag "diary")) #'string<)
                   '("early" "flat-extends" "late" "untimed-a" "untimed-b")))))

(ert-deftest supertag-view-stream-runtime-renders-date-grouped-title-list ()
  "The Runtime must group keyed title/tag rows by creation day."
  (supertag-view-stream-test--with-store
    (unwind-protect
        (progn
          (supertag-view-stream-test--put-node
           "node-1" "Package archives"
           '("emacs" "elpa")
           "A paragraph.\n\n| Name | URL |\n| GNU | elpa.gnu.org |\n\n#+begin_quote\nKeep it small.\n#+end_quote"
           (encode-time 0 14 7 2 11 2025)
           "/tmp/private-note.org")
          (supertag-view-stream-test--put-node
           "node-2" "Second package" '("emacs") "Second body"
           (encode-time 0 45 9 2 11 2025))
          (supertag-view-stream-test--put-node
           "node-3" "Next day" '("emacs") "Next body"
           (encode-time 0 0 8 3 11 2025))
          (let ((system-time-locale "C"))
            (cl-letf (((symbol-function 'display-buffer) #'ignore))
              (let ((buffer
                     (supertag-view-open
                      'stream '(:tag "emacs"))))
                (with-current-buffer buffer
                  (font-lock-ensure)
                  (should (derived-mode-p 'supertag-view-stream-mode))
                  (should (equal (plist-get supertag-view--instance :view-id)
                                 'stream))
                  (should (= (how-many "^ 2025-11-02 SUN $"
                                       (point-min) (point-max))
                             1))
                  (should (= (how-many "^ 2025-11-03 MON $"
                                       (point-min) (point-max))
                             1))
                  (should-not (string-match-p "07:14" (buffer-string)))
                  (should (string-match-p
                           "Package archives  #emacs #elpa"
                           (buffer-string)))
                  (should (string-match-p "Second package  #emacs"
                                          (buffer-string)))
                  (should (string-match-p "Next day  #emacs"
                                          (buffer-string)))
                  (should (string-match-p "Package archives" (buffer-string)))
                  ;; Fix 2: the stored body is shown, indented under its title.
                  (should (string-match-p "A paragraph\\." (buffer-string)))
                  (should (string-match-p "| GNU | elpa.gnu.org |"
                                          (buffer-string)))
                  ;; The 6-line default cap hides the tail and marks it.
                  (should (string-match-p "…" (buffer-string)))
                  (should-not (string-match-p "Keep it small" (buffer-string)))
                  (should-not (string-match-p "/tmp/private-note.org"
                                              (buffer-string)))
                  (goto-char (point-min))
                  (should (eq (get-text-property (point) 'font-lock-face)
                              'supertag-view-stream-date-face))
                  (search-forward " 2025-11-02 SUN ")
                  (search-forward "Package archives")
                  (should (equal (buffer-substring-no-properties
                                  (line-beginning-position)
                                  (line-end-position))
                                 "Package archives  #emacs #elpa"))
                  (let ((position (1- (point))))
                    (should (equal (get-text-property
                                    position 'supertag-entity-id)
                                   "node-1"))
                    (should-not (button-at position))
                    (should-not (get-text-property position 'mouse-face))
                    (should (eq (get-text-property position 'font-lock-face)
                                'supertag-view-stream-title-face)))
                  (search-forward "#emacs")
                  (should (equal (get-text-property
                                  (1- (point)) 'supertag-entity-id)
                                 "node-1"))
                  (search-forward "Second package")
                  (search-forward "2025-11-03 MON")
                  (search-forward "Next day"))))))
      (supertag-view-stream-test--kill-buffers))))

(ert-deftest supertag-view-stream-each-group-sits-on-one-surface ()
  "Each date group is one surface from its label to its last line.

The label keeps its fill, the blank line between groups stays on the ground,
and the selected node's background ranks above the surface."
  (supertag-view-stream-test--with-store
    (unwind-protect
        (progn
          (supertag-view-stream-test--put-node
           "node-1" "First" '("emacs") "First body"
           (encode-time 0 14 7 2 11 2025))
          (supertag-view-stream-test--put-node
           "node-2" "Next day" '("emacs") "Next body"
           (encode-time 0 0 8 3 11 2025))
          (let ((system-time-locale "C"))
            (cl-letf (((symbol-function 'display-buffer) #'ignore))
              (with-current-buffer (supertag-view-open 'stream '(:tag "emacs"))
                (let ((surfaces
                       (sort (cl-remove-if-not
                              (lambda (overlay)
                                (overlay-get overlay 'supertag-view-stream-surface))
                              (overlays-in (point-min) (point-max)))
                             (lambda (a b) (< (overlay-start a) (overlay-start b))))))
                  (should (= 2 (length surfaces)))
                  (goto-char (point-min))
                  (search-forward " 2025-11-02 SUN ")
                  ;; The label is outside the surface; its line end is inside.
                  (should (= (overlay-start (car surfaces)) (point)))
                  (should-not (cl-some (lambda (overlay)
                                         (overlay-get overlay 'supertag-view-stream-surface))
                                       (overlays-at (match-beginning 0))))
                  (search-forward "First body")
                  (should (= (overlay-end (car surfaces)) (1+ (line-end-position))))
                  ;; The blank line between the groups is on the ground.
                  (forward-line 1)
                  (should (looking-at-p "$"))
                  (should-not (cl-some (lambda (overlay)
                                         (overlay-get overlay 'supertag-view-stream-surface))
                                       (overlays-at (point))))
                  (search-forward " 2025-11-03 MON ")
                  (should (= (overlay-start (cadr surfaces)) (point)))
                  (should (< (overlay-get (car surfaces) 'priority) 0)))))))
      (supertag-view-stream-test--kill-buffers))))

(ert-deftest supertag-view-stream-refresh-restores-node-id-and-falls-back ()
  "Refresh must restore the same node, then fall back when it disappears."
  (supertag-view-stream-test--with-store
    (unwind-protect
        (progn
          (supertag-view-stream-test--put-node
           "node-1" "First" '("diary") "First body" '(0 10 0 0))
          (supertag-view-stream-test--put-node
           "node-2" "Second" '("diary") "Second body" '(0 20 0 0))
          (cl-letf (((symbol-function 'display-buffer) #'ignore))
            (let ((buffer
                   (supertag-view-open
                    'stream '(:tag "diary"))))
              (with-current-buffer buffer
                (goto-char (point-min))
                (search-forward "Second")
                (should (equal (supertag-view-stream--current-node-id)
                               "node-2")))
              (supertag-view-stream-test--put-node
               "node-0" "Earlier" '("diary") "Earlier body" '(0 1 0 0))
              (supertag-view-refresh buffer)
              (with-current-buffer buffer
                (should (equal (supertag-view-stream--current-node-id)
                               "node-2")))
              (remhash "node-2" (supertag-store-get-collection :nodes))
              (supertag-view-refresh buffer)
              (with-current-buffer buffer
                (should (equal (supertag-view-stream--current-node-id)
                               "node-0"))))))
      (supertag-view-stream-test--kill-buffers))))

(ert-deftest supertag-view-stream-public-command-opens-one-summary-buffer ()
  "The public command must open one metadata/title Runtime buffer."
  (supertag-view-stream-test--with-store
    (unwind-protect
        (save-window-excursion
          (supertag-view-stream-test--put-tag "diary")
          (supertag-view-stream-test--put-tag "diary/happy" "diary")
          (supertag-view-stream-test--put-node
           "node-1" "First title" '("diary")
           "First body"
           '(0 10 0 0))
          (supertag-view-stream-test--put-node
           "node-2" "Second title" '("diary/happy") "Second body" '(0 20 0 0))
          (let ((main (supertag-view-stream "diary")))
            (should (buffer-live-p main))
            (should-not (get-buffer "*Supertag Stream Index: diary*"))
            (with-current-buffer main
              (should (string-match-p "First title" (buffer-string)))
              (should (string-match-p "Second title" (buffer-string)))
              (should (string-match-p "First body" (buffer-string)))
              (should (string-match-p "Second body" (buffer-string)))
              (should-not (lookup-key supertag-view-stream-mode-map
                                      (kbd "s"))))
            (with-current-buffer main
              (supertag-view-stream-quit))
            (should-not (buffer-live-p main))))
      (supertag-view-stream-test--kill-buffers))))

(ert-deftest supertag-view-stream-public-command-keeps-one-buffer-per-tag ()
  "Different tags get different buffers; reopening one tag reuses its buffer."
  (supertag-view-stream-test--with-store
    (unwind-protect
        (save-window-excursion
          (supertag-view-stream-test--put-tag "diary")
          (supertag-view-stream-test--put-tag "work")
          (supertag-view-stream-test--put-node
           "diary-node" "Diary title" '("diary") "Diary body" '(0 10 0 0))
          (supertag-view-stream-test--put-node
           "work-node" "Work title" '("work") "Work body" '(0 20 0 0))
          (let* ((diary (supertag-view-stream "diary"))
                 (work (supertag-view-stream "work")))
            (should-not (eq diary work))
            (should (equal (buffer-name diary) "*Supertag Stream: diary*"))
            (should (equal (buffer-name work) "*Supertag Stream: work*"))
            (should-not (get-buffer "*Supertag Stream Index: diary*"))
            (should-not (get-buffer "*Supertag Stream Index: work*"))
            (let ((diary-again (supertag-view-stream "diary")))
              (should (eq diary diary-again))
              (should (buffer-live-p work))
              (with-current-buffer diary
                (should (equal (plist-get
                                (plist-get supertag-view--instance :input) :tag)
                               "diary"))
                (should (string-match-p "Diary title" (buffer-string)))
                (should (string-match-p "Diary body" (buffer-string)))
                (should-not (string-match-p "Work title" (buffer-string))))
              (with-current-buffer work
                (should (equal (plist-get
                                (plist-get supertag-view--instance :input) :tag)
                               "work"))
                (should (string-match-p "Work title" (buffer-string)))
                (should (string-match-p "Work body" (buffer-string)))
                (should-not (string-match-p "Diary title" (buffer-string)))))))
      (supertag-view-stream-test--kill-buffers))))

(ert-deftest supertag-view-stream-navigation-and-node-view-use-stable-id ()
  "Navigation and field dispatch must use the node ID at point."
  (supertag-view-stream-test--with-store
    (unwind-protect
        (progn
          (supertag-view-stream-test--put-node
           "node-1" "First" '("diary") "First body" '(0 10 0 0))
          (supertag-view-stream-test--put-node
           "node-2" "Second" '("diary") "Second body" '(0 20 0 0))
          (cl-letf (((symbol-function 'display-buffer) #'ignore))
            (let ((buffer
                   (supertag-view-open
                    'stream '(:tag "diary")))
                  opened no-focus)
              (with-current-buffer buffer
                (goto-char (point-min))
                (should (equal (supertag-view-stream--current-node-id)
                               "node-1"))
                (supertag-view-stream-next-node)
                (should (equal (supertag-view-stream--current-node-id)
                               "node-2"))
                (should
                 (equal (get-text-property
                         (overlay-start supertag-view-stream--selection-overlay)
                         'supertag-entity-id)
                        "node-2"))
                (cl-letf (((symbol-function 'supertag-view-node-open)
                           (lambda (node-id &optional no-focus-arg)
                             (setq opened node-id
                                   no-focus no-focus-arg))))
                  (supertag-view-stream-open-node-view))
                (should (equal opened "node-2"))
                ;; `v' never focuses Node View from the Stream.
                (should no-focus)))))
      (supertag-view-stream-test--kill-buffers))))

(ert-deftest supertag-view-stream-navigation-does-not-pin-point-to-window-top ()
  "Moving among visible Stream titles must preserve the window start."
  (supertag-view-stream-test--with-store
    (unwind-protect
        (save-window-excursion
          (supertag-view-stream-test--put-node
           "node-1" "First" '("diary") "First body" '(0 10 0 0))
          (supertag-view-stream-test--put-node
           "node-2" "Second" '("diary") "Second body" '(0 20 0 0))
          (let* ((main (supertag-view-stream "diary"))
                 (window (get-buffer-window main t))
                 (start (window-start window)))
            (with-selected-window window
              (supertag-view-stream-next-node))
            (should (= (window-start window) start))
            (should (equal (with-current-buffer main
                             (supertag-view-stream--current-node-id))
                           "node-2"))))
      (supertag-view-stream-test--kill-buffers))))

(ert-deftest supertag-view-stream-edit-confirms-or-aborts-expanded-source ()
  "Stream edit must show title/body, confirm changes and support abort."
  (supertag-view-stream-test--with-store
    (let ((file (make-temp-file
                 "supertag-stream-edit-" nil ".org"
                 "* Parent #diary\n:PROPERTIES:\n:ID: edit-node\n:END:\nOriginal body\n** Child\nChild body\n"))
          base
          edit
          main)
      (unwind-protect
          (progn
            (supertag-view-stream-test--put-node
             "edit-node" "Parent" '("diary") "Original body"
             '(0 10 0 0) file 1)
            (setq base (find-file-noselect file))
            (with-current-buffer base
              (org-mode)
              (goto-char (point-min))
              (org-fold-hide-entry))
            (cl-letf (((symbol-function 'display-buffer) #'ignore))
              (setq main
                    (supertag-view-open
                     'stream '(:tag "diary")))
              (with-current-buffer main
                (setq edit (supertag-view-stream-edit)))
              (with-current-buffer edit
                (should (buffer-narrowed-p))
                (should (eq (key-binding (kbd "C-c C-c"))
                            #'supertag-view-stream-edit-finish))
                (goto-char (point-min))
                (should (looking-at-p "\\* Parent"))
                (search-forward "Original body")
                (should-not (invisible-p (1- (point))))
                (should-not (string-match-p "Child body" (buffer-string)))
                (should (eq (key-binding (kbd "C-c C-k"))
                            #'supertag-view-stream-edit-abort))
                (goto-char (point-max))
                (insert "Aborted in Stream\n")
                (call-interactively (key-binding (kbd "C-c C-k"))))
              (should-not (buffer-live-p edit))
              (with-current-buffer base
                (should (string-match-p "Original body" (buffer-string)))
                (should-not (string-match-p "Aborted in Stream"
                                            (buffer-string)))
                (should-not (buffer-modified-p)))
              (should (equal (plist-get
                              (supertag-store-get-entity :nodes "edit-node")
                              :content)
                             "Original body"))
              (with-current-buffer main
                (setq edit (supertag-view-stream-edit)))
              (with-current-buffer edit
                (goto-char (point-max))
                (insert "Changed in Stream\n")
                (call-interactively (key-binding (kbd "C-c C-c"))))
              (should-not (buffer-live-p edit))
              (with-current-buffer base
                (should (string-match-p "Changed in Stream"
                                        (buffer-string)))
                (should-not (buffer-modified-p)))
              (should (equal (plist-get
                              (supertag-store-get-entity :nodes "edit-node")
                              :created-at)
                             '(0 10 0 0)))
              (should (string-match-p
                       "Changed in Stream"
                       (or (plist-get
                            (supertag-store-get-entity :nodes "edit-node")
                            :content)
                           "")))
              (with-temp-buffer
                (insert-file-contents file)
                (should (string-match-p "Changed in Stream"
                                        (buffer-string))))))
        (when (buffer-live-p edit)
          (with-current-buffer edit (set-buffer-modified-p nil))
          (kill-buffer edit))
        (when (buffer-live-p base)
          (with-current-buffer base (set-buffer-modified-p nil))
          (kill-buffer base))
        (supertag-view-stream-test--kill-buffers)
        (delete-file file)))))

(ert-deftest supertag-view-stream-runtime-owns-store-subscription ()
  "Killing the main Stream buffer must remove its only Store subscription."
  (supertag-view-stream-test--with-store
    (unwind-protect
        (progn
          (supertag-view-stream-test--put-node
           "node-1" "First" '("diary") "Body" '(0 10 0 0))
          (cl-letf (((symbol-function 'display-buffer) #'ignore))
            (let ((buffer
                   (supertag-view-open
                    'stream '(:tag "diary"))))
              (should (= 1 (length
                            (gethash :store-changed supertag--subscribers))))
              (kill-buffer buffer)
              (should-not (gethash :store-changed supertag--subscribers)))))
      (supertag-view-stream-test--kill-buffers))))

(defmacro supertag-view-stream-test--with-open-stream (&rest body)
  "Run BODY in an open diary Stream, `draws' counting how often it is built."
  (declare (indent 0))
  `(supertag-view-stream-test--with-store
     (unwind-protect
         (progn
           (supertag-view-stream-test--put-node
            "node-1" "First" '("diary") "Body" '(0 10 0 0))
           (cl-letf (((symbol-function 'display-buffer) #'ignore))
             (let* ((buffer (supertag-view-open 'stream '(:tag "diary")))
                    (draws 0)
                    (count-draw (lambda (&rest _) (cl-incf draws))))
               (ignore buffer draws)
               (advice-add 'supertag-view-stream--build-state
                           :before count-draw)
               (unwind-protect
                   (with-current-buffer buffer ,@body)
                 (advice-remove 'supertag-view-stream--build-state
                                count-draw)))))
       (supertag-view-stream-test--kill-buffers))))

(defun supertag-view-stream-test--put-many ()
  "Write nodes in a batch, as syncing a file does."
  (dotimes (n 20)
    (let ((id (format "batch-%d" n)))
      (supertag-store-put-entity
       :nodes id
       (list :id id :type :node :title (format "Batch %d" n) :tags '("diary")
             :content "Body" :created-at '(0 20 0 0) :level 1)
       t))))

(ert-deftest supertag-view-stream-draws-once-for-a-batch-of-changes ()
  "Syncing a file writes many nodes; the Stream draws once, when idle.
A draw can cost a child Emacs, and a large file moves hundreds of nodes."
  (supertag-view-stream-test--with-open-stream
    (supertag-view-stream-test--put-many)
    (should (= draws 0))
    (should (timerp supertag-view-stream--refresh-timer))
    (funcall (timer--function supertag-view-stream--refresh-timer))
    (should (= draws 1))
    (should-not supertag-view-stream--refresh-timer)
    (should (string-match-p "Batch 19" (buffer-string)))))

(ert-deftest supertag-view-stream-refresh-replaces-a-pending-draw ()
  "A draw already done leaves no pending one to do the same work again."
  (supertag-view-stream-test--with-open-stream
    (supertag-view-stream-test--put-many)
    (let ((timer supertag-view-stream--refresh-timer))
      (should (timerp timer))
      (supertag-view-refresh buffer)
      (should (= draws 1))
      (should-not supertag-view-stream--refresh-timer)
      (should-not (memq timer timer-idle-list)))))

(ert-deftest supertag-view-stream-killing-the-buffer-drops-a-pending-draw ()
  "A Stream closed before its draw leaves no timer behind."
  (supertag-view-stream-test--with-open-stream
    (supertag-view-stream-test--put-many)
    (let ((timer supertag-view-stream--refresh-timer))
      (should (timerp timer))
      (kill-buffer buffer)
      (should-not (memq timer timer-idle-list))
      (should (= draws 0)))))

(ert-deftest supertag-view-stream-shows-tag-names-not-ids ()
  "A row and the header show a Tag's name, never its opaque stable ID."
  (supertag-view-stream-test--with-store
    (unwind-protect
        (progn
          (let ((stable "tag-6e82dd80ff784c00bf2b9a94685930db"))
            (supertag-store-put-entity
             :tags stable
             (list :id stable :name "emacs" :type :tag :extends nil))
            (supertag-view-stream-test--put-node
             "node-1" "Package archives" (list stable "diary")
             "Body" '(0 10 0 0))
            (cl-letf (((symbol-function 'display-buffer) #'ignore))
              (let ((buffer (supertag-view-open 'stream (list :tag stable))))
                (with-current-buffer buffer
                  (should (string-match-p "Package archives  #emacs #diary"
                                          (buffer-string)))
                  (should-not (string-match-p stable (buffer-string)))
                  (should (equal header-line-format " #emacs   1 node "))))))
          ;; An ID with no Tag record falls back to the ID string.
          (supertag-view-stream-test--put-node
           "node-2" "Orphan" '("tag-ffffffffffffffffffffffffffffffff") "body" '(0 20 0 0))
          (cl-letf (((symbol-function 'display-buffer) #'ignore))
            (let ((buffer (supertag-view-open
                           'stream (list :tag "tag-ffffffffffffffffffffffffffffffff"))))
              (with-current-buffer buffer
                (should (string-match-p
                         "Orphan  #tag-ffffffffffffffffffffffffffffffff"
                         (buffer-string)))
                (should (equal header-line-format
                               " #tag-ffffffffffffffffffffffffffffffff   1 node ")))))
          ;; The empty-stream text names the Tag too, not the raw token.
          (cl-letf (((symbol-function 'display-buffer) #'ignore))
            (let ((buffer (supertag-view-open 'stream (list :tag "unknown-token"))))
              (with-current-buffer buffer
                (should (equal (buffer-string) "No nodes for #unknown-token.\n"))))))
      (supertag-view-stream-test--kill-buffers))))

(ert-deftest supertag-view-stream-body-is-shown-capped-and-drawer-free ()
  "The stored body is shown, capped with `…', and hides Org scaffolding."
  (supertag-view-stream-test--with-store
    (unwind-protect
        (progn
          (supertag-view-stream-test--put-tag "diary")
          (supertag-view-stream-test--put-node
           "node-1" "With body" '("diary")
           (concat ":PROPERTIES:\n:ID: node-1\n:END:\n"
                   "First line.\n"
                   "SCHEDULED: <2026-01-01 Thu>\n"
                   "\n"
                   "Second line.\n"
                   "Third line.\nFourth line.\nFifth line.\nSixth line.\n"
                   "Seventh line.\nEighth line.\n")
           '(0 10 0 0))
          (supertag-view-stream-test--put-node
           "node-2" "Empty body" '("diary") "   \n  \n" '(0 20 0 0))
          (cl-letf (((symbol-function 'display-buffer) #'ignore))
            (let ((buffer (supertag-view-open 'stream '(:tag "diary"))))
              (with-current-buffer buffer
                (font-lock-ensure)
                (should (string-match-p "First line\\." (buffer-string)))
                (should (string-match-p "^  Second line\\.$" (buffer-string)))
                ;; The property drawer and planning line are not shown.
                (should-not (string-match-p ":PROPERTIES:" (buffer-string)))
                (should-not (string-match-p ":ID: node-1" (buffer-string)))
                (should-not (string-match-p "SCHEDULED:" (buffer-string)))
                ;; Six body lines show (blank lines included), the rest is
                ;; replaced by the visible marker.
                (should (string-match-p "Fifth line\\.…" (buffer-string)))
                (should-not (string-match-p "Sixth line" (buffer-string)))
                (should-not (string-match-p "Seventh line" (buffer-string)))
                (should-not (string-match-p "Eighth line" (buffer-string)))
                ;; An empty body contributes no lines at all.
                (should-not (string-match-p "Empty body\n  " (buffer-string)))
                ;; Body lines belong to the node and use the quiet face.
                (goto-char (point-min))
                (search-forward "First line")
                (should (equal "node-1"
                               (get-text-property (1- (point)) 'supertag-entity-id)))
                (should (eq (get-text-property (1- (point)) 'font-lock-face)
                            'supertag-view-excerpt))
                ;; The selection overlay covers the whole block.
                (supertag-view-stream--highlight "node-1")
                (should (equal (buffer-substring-no-properties
                                (overlay-start supertag-view-stream--selection-overlay)
                                (overlay-end supertag-view-stream--selection-overlay))
                               (concat "With body  #diary\n"
                                       "  First line.\n\n  Second line.\n"
                                       "  Third line.\n  Fourth line.\n"
                                       "  Fifth line.…\n")))))))
      (supertag-view-stream-test--kill-buffers))))

(ert-deftest supertag-view-stream-v-keeps-focus-and-point-in-the-stream ()
  "`v' shows Node View without selecting its window."
  (supertag-view-stream-test--with-store
    (unwind-protect
        (save-window-excursion
          (supertag-view-stream-test--put-tag "diary")
          (supertag-view-stream-test--put-node
           "node-1" "First" '("diary") "First body" '(0 10 0 0))
          (supertag-view-stream-test--put-node
           "node-2" "Second" '("diary") "Second body" '(0 20 0 0))
          (let ((main (supertag-view-stream "diary")))
            (should (eq main (window-buffer (selected-window))))
            (with-current-buffer main
              (goto-char (point-min))
              (supertag-view-stream-next-node)
              (let ((point (point)))
                (supertag-view-stream-open-node-view)
                (should (= point (point)))))
            ;; Focus never left the Stream window or buffer.
            (should (eq main (window-buffer (selected-window))))
            (should (eq main (current-buffer)))
            ;; Node View was shown for the current node, without focus.
            (let ((node-view (supertag-view-node--buffer)))
              (should node-view)
              (should (equal "node-2"
                             (plist-get (plist-get (buffer-local-value
                                                    'supertag-view--instance
                                                    node-view)
                                                   :input)
                                        :node-id))))))
      (supertag-view-stream-test--kill-buffers))))

;;; Substreams: every node, a query, narrowing and widening

(defun supertag-view-stream-test--put-substream-fixture ()
  "Put three nodes: two tagged diary, one of them done, and one untagged."
  (supertag-view-stream-test--put-tag "diary")
  (supertag-view-stream-test--put-tag "diary/happy" "diary")
  (supertag-store-put-entity
   :nodes "node-1"
   (list :id "node-1" :type :node :title "First" :tags '("diary")
         :properties '(:STATUS "done") :created-at '(0 10 0 0)))
  (supertag-store-put-entity
   :nodes "node-2"
   (list :id "node-2" :type :node :title "Second" :tags '("diary/happy")
         :properties '(:STATUS "todo") :created-at '(0 20 0 0)))
  (supertag-store-put-entity
   :nodes "node-3"
   (list :id "node-3" :type :node :title "Third" :tags nil
         :properties '(:STATUS "done") :created-at '(0 30 0 0))))

(defun supertag-view-stream-test--ids (input)
  "Return the ordered node IDs of the stream state for INPUT."
  (mapcar (lambda (node) (plist-get node :id))
          (plist-get (supertag-view-stream--build-state input) :nodes)))

(ert-deftest supertag-view-stream-without-a-condition-holds-every-node ()
  (supertag-view-stream-test--with-store
    (supertag-view-stream-test--put-substream-fixture)
    (should (equal (supertag-view-stream-test--ids nil)
                   '("node-1" "node-2" "node-3")))
    (should (equal (supertag-view-stream--buffer-name nil)
                   "*Supertag Stream*"))
    (should (equal (supertag-view-stream--label nil) "all"))))

(ert-deftest supertag-view-stream-query-selects-a-substream ()
  (supertag-view-stream-test--with-store
    (supertag-view-stream-test--put-substream-fixture)
    (should (equal (supertag-view-stream-test--ids
                    '(:query (property "STATUS" "done")))
                   '("node-1" "node-3")))))

(ert-deftest supertag-view-stream-query-narrows-a-tag-and-its-descendants ()
  "A tag keeps the nodes of the tags that extend it when a query narrows it."
  (supertag-view-stream-test--with-store
    (supertag-view-stream-test--put-substream-fixture)
    (should (equal (supertag-view-stream-test--ids '(:tag "diary"))
                   '("node-1" "node-2")))
    (should (equal (supertag-view-stream-test--ids
                    '(:tag "diary" :query (property "STATUS" "todo")))
                   '("node-2")))
    (should (equal (supertag-view-stream-test--ids
                    '(:tag "diary" :query (property "STATUS" "done")))
                   '("node-1")))))

(ert-deftest supertag-view-stream-narrowing-adds-one-condition-and-up-removes-it ()
  (let* ((tagged '(:tag "diary"))
         (one (supertag-view-stream--narrowed tagged '(term "a")))
         (two (supertag-view-stream--narrowed one '(term "b")))
         (three (supertag-view-stream--narrowed two '(term "c"))))
    (should (equal one '(:tag "diary" :query (term "a"))))
    (should (equal two '(:tag "diary" :query (and (term "a") (term "b")))))
    (should (equal three
                   '(:tag "diary"
                     :query (and (term "a") (term "b") (term "c")))))
    (should (equal (supertag-view-stream--widened three) two))
    (should (equal (supertag-view-stream--widened two) one))
    (should (equal (supertag-view-stream--widened one) tagged))
    (should (equal (supertag-view-stream--widened tagged) nil))
    (should (eq (supertag-view-stream--widened nil) 'none))
    (should (equal (supertag-view-stream--narrowed nil '(term "a"))
                   '(:query (term "a"))))
    (should (equal (supertag-view-stream--widened '(:query (term "a")))
                   nil))
    ;; One tag asked of the stream of every node is that tag's stream.
    (should (equal (supertag-view-stream--narrowed nil '(tag "diary"))
                   tagged))
    (should (equal (supertag-view-stream--narrowed tagged '(tag "work"))
                   '(:tag "diary" :query (tag "work"))))
    (should (equal (supertag-view-stream--narrowed
                    nil '(and (tag "diary") (word "a")))
                   '(:query (and (tag "diary") (word "a")))))))

(ert-deftest supertag-view-stream-find-and-up-open-the-substream-and-its-parent ()
  (supertag-view-stream-test--with-store
    (unwind-protect
        (save-window-excursion
          (supertag-view-stream-test--put-substream-fixture)
          (let ((main (supertag-view-stream "diary")))
            (with-current-buffer main
              (should (equal header-line-format " #diary   2 nodes ")))
            (let ((sub (with-current-buffer main
                         (cl-letf (((symbol-function
                                     'supertag-query-block--build-condition)
                                    (lambda ()
                                      '(property "STATUS" "todo"))))
                           (supertag-view-stream-find t)))))
              (should-not (eq sub main))
              (with-current-buffer sub
                (should (equal header-line-format
                               " #diary  (property \"STATUS\" \"todo\")   1 node "))
                (should (string-match-p "Second" (buffer-string)))
                (should-not (string-match-p "First" (buffer-string)))
                (should (eq (supertag-view-stream-up) main))))
            (let ((all (with-current-buffer main (supertag-view-stream-up))))
              (should (equal (buffer-name all) "*Supertag Stream*"))
              (with-current-buffer all
                (should (equal header-line-format " all   3 nodes "))
                (should-error (supertag-view-stream-up)
                              :type 'user-error)
                ;; tag:diary in the stream of every node reopens the
                ;; diary stream itself.
                (cl-letf (((symbol-function 'read-string)
                           (lambda (&rest _) "tag:diary")))
                  (should (eq (supertag-view-stream-find) main)))))))
      (supertag-view-stream-test--kill-buffers))))

;; Find takes typed words, tag:NAME, KEY:VALUE or a query expression in
;; one prompt, and one find is one step back up.
(ert-deftest supertag-view-stream-find-reads-words-or-a-query ()
  (supertag-view-stream-test--with-store
    (supertag-view-stream-test--put-substream-fixture)
    (should (equal (supertag-query-parse-words "  发票 ") '(word "发票")))
    (should (equal (supertag-query-parse-words "箱单 发票")
                   '(and (word "箱单") (word "发票"))))
    (should (equal (supertag-query-parse-words "tag:prj 发票")
                   '(and (tag "prj") (word "发票"))))
    (should (equal (supertag-query-parse-words "status:todo")
                   '(property "status" "todo")))
    ;; A colon before a name no node carries is part of a plain word.
    (should (equal (supertag-query-parse-words "12:55 https://x.org")
                   '(and (word "12:55") (word "https://x.org"))))
    (should (equal (supertag-query-parse-words "(property \"STATUS\" \"todo\")")
                   '(property "STATUS" "todo")))
    (should-error (supertag-query-parse-words "") :type 'user-error)
    (should-error (supertag-query-parse-words "(tag \"prj\"") :type 'user-error)
    (should-error (supertag-query-parse-words "(tag \"a\") extra")
                  :type 'user-error)
    ;; A word is found in tags and property values, not only text.
    (should (equal (sort (supertag-query-node-ids '(word "happy")) #'string<)
                   '("node-2")))
    (should (equal (sort (supertag-query-node-ids '(word "TODO")) #'string<)
                   '("node-2")))
    (should (equal (sort (supertag-query-node-ids
                          (supertag-query-parse-words "tag:diary status:done"))
                         #'string<)
                   '("node-1"))))
  (should (equal (supertag-view-stream--narrowed '(:tag "prj") '(and (word "a") (word "b")))
                 '(:tag "prj" :query (and (word "a") (word "b")))))
  (supertag-view-stream-test--with-store
    (unwind-protect
        (save-window-excursion
          (supertag-view-stream-test--put-substream-fixture)
          (let ((main (supertag-view-stream "diary")))
            (cl-letf (((symbol-function 'supertag-query-block--build-condition)
                       (lambda () (ert-fail "Guided prompts without a prefix"))))
              (let ((sub (with-current-buffer main
                           (cl-letf (((symbol-function 'read-string)
                                      (lambda (&rest _) "(property \"STATUS\" \"todo\")")))
                             (supertag-view-stream-find)))))
                (with-current-buffer sub
                  (should (string-match-p "Second" (buffer-string)))
                  (should-not (string-match-p "First" (buffer-string)))
                  (should (eq (supertag-view-stream-up) main)))))))
      (supertag-view-stream-test--kill-buffers))))

(ert-deftest supertag-view-stream-shows-the-newest-nodes-up-to-the-limit ()
  (supertag-view-stream-test--with-store
    (unwind-protect
        (save-window-excursion
          (supertag-view-stream-test--put-substream-fixture)
          (let ((supertag-view-stream-max-nodes 2))
            (should (equal (supertag-view-stream-test--ids nil)
                           '("node-2" "node-3")))
            (should (equal (supertag-view-stream-test--ids '(:limit nil))
                           '("node-1" "node-2" "node-3")))
            (let ((main (supertag-view-stream)))
              (with-current-buffer main
                (should (equal header-line-format
                               " all   newest 2 of 3 nodes "))
                (should (eq (supertag-view-stream-more) main))
                (should (equal header-line-format " all   3 nodes "))
                (should-error (supertag-view-stream-more)
                              :type 'user-error)))))
      (supertag-view-stream-test--kill-buffers))))

(ert-deftest supertag-view-stream-default-order-is-newest-first ()
  (should (eq (default-value 'supertag-view-stream-order) 'newest-first))
  (supertag-view-stream-test--with-store
    (supertag-view-stream-test--put-substream-fixture)
    (supertag-view-stream-test--put-node "undated" "Undated" nil "" nil)
    (let ((supertag-view-stream-order 'newest-first))
      (should (equal (supertag-view-stream-test--ids '(:limit nil))
                     '("node-3" "node-2" "node-1" "undated")))
      (let ((supertag-view-stream-max-nodes 2))
        (should (equal (supertag-view-stream-test--ids nil)
                       '("node-3" "node-2")))))))

(ert-deftest supertag-view-stream-archive-rules-follow-org-and-denote ()
  "A node is archived by Org's tag, the archive location, or denote's keyword."
  (let ((org-archive-location "~/notes/archive.org::"))
    (should (supertag-node-archived-p '(:archived t :file "/x/a.org")))
    (should (supertag-node-archived-p
             (list :file (expand-file-name "~/notes/archive.org"))))
    (should-not (supertag-node-archived-p
                 (list :file (expand-file-name "~/notes/other.org"))))
    (should (supertag-node-archived-p
             '(:file "/x/20260617T084039--reference__archive.org")))
    (should (supertag-node-archived-p
             '(:file "/x/20260622T100518--threadnote__archive_electron.org")))
    ;; Only a whole keyword counts, and only in the keyword part.
    (should-not (supertag-node-archived-p
                 '(:file "/x/20260617T084039--archive-notes__reference.org")))
    (should-not (supertag-node-archived-p
                 '(:file "/x/20260617T084039--notes__archived.org"))))
  ;; Org's default puts each file's archive beside it as FILE_archive.
  (let ((org-archive-location "%s_archive::"))
    (should (supertag-node-archived-p '(:file "/x/todo.org_archive")))
    (should-not (supertag-node-archived-p '(:file "/x/todo.org")))))

(ert-deftest supertag-view-stream-archive-tag-covers-the-subtree ()
  "Org's ARCHIVE tag marks its heading and the headings under it."
  (with-temp-buffer
    (insert "* Kept\n:PROPERTIES:\n:ID: kept\n:END:\n"
            "* Old :ARCHIVE:\n:PROPERTIES:\n:ID: old\n:END:\n"
            "** Under\n:PROPERTIES:\n:ID: under\n:END:\n")
    (org-mode)
    (let ((archived nil))
      (org-element-map (org-element-parse-buffer) 'headline
        (lambda (headline)
          (push (cons (org-element-property :ID headline)
                      (plist-get (supertag-extractor--archived headline nil nil)
                                 :archived))
                archived)))
      (should (equal (nreverse archived)
                     '(("kept") ("old" . t) ("under" . t)))))))

(ert-deftest supertag-view-stream-hides-archived-nodes-until-asked ()
  "Stream leaves archived nodes out, counts them, and shows them on request."
  (supertag-view-stream-test--with-store
    (let ((org-archive-location "~/notes/archive.org::")
          (supertag-view-include-archived nil))
      (supertag-view-stream-test--put-node
       "live" "Live" nil "" '(0 1 0 0) "/x/a.org")
      (supertag-view-stream-test--put-node
       "moved" "Moved" nil "" '(0 2 0 0)
       (expand-file-name "~/notes/archive.org"))
      (supertag-store-put-entity
       :nodes "tagged"
       '(:id "tagged" :type :node :title "Tagged" :archived t
         :created-at (0 3 0 0) :file "/x/a.org" :level 1))
      (let ((state (supertag-view-stream--build-state nil)))
        (should (equal (mapcar (lambda (node) (plist-get node :id))
                               (plist-get state :nodes))
                       '("live")))
        (should (= 1 (plist-get state :total)))
        (should (= 2 (plist-get state :archived-hidden))))
      (let ((supertag-view-include-archived t))
        (should (equal (supertag-view-stream-test--ids nil)
                       '("live" "moved" "tagged")))))))

(provide 'test-view-stream)

;;; test-view-stream.el ends here
