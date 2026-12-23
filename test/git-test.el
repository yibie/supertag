;;; git-test.el --- Isolated Org Git transport contracts -*- lexical-binding: t; -*-
(require 'ert)
(require 'cl-lib)
(require 'document-fixture)
(require 'supertag-git)

(defun supertag-git-test-run (root &rest args)
  (let ((result (apply #'supertag-git--run root args)))
    (should (equal 0 (car result)))
    (cdr result)))

(defun supertag-git-test-write (root name text)
  (let ((path (expand-file-name name root)))
    (make-directory (file-name-directory path) t)
    (with-temp-file path (insert text))))

(defun supertag-git-test-commit (root)
  (supertag-git-test-run root "add" "-A" "--" "*.org")
  (supertag-git-test-run root "commit" "-m" "Synthetic Org edit"))

(defmacro supertag-git-test-with-vault (&rest body)
  (declare (indent 0))
  `(supertag-document-test-with-vault
     (let* ((root (expand-file-name "vault/" tmp))
            (bare (expand-file-name "remote.git/" tmp))
            (peer (expand-file-name "peer/" tmp))
            (process-environment (copy-sequence process-environment))
            (default-directory tmp)
            (supertag-git-sync--synchronous t)
            (supertag-git-sync-mode nil)
            (supertag-git-sync--vault-root nil)
            (supertag-git-sync--pull-timer nil) (supertag-git-sync--commit-timer nil)
            (supertag-git-sync--exit-wait-timer nil) (supertag-git-sync--in-flight nil)
            (supertag-git-sync--pending-push-count 0)
            (supertag-git--conflicted-files nil)
            (supertag-git-sync--offline-warned nil)
            (supertag-git-sync--conflict-commit-warned nil)
            (supertag-git-sync--metadata-error nil)
            (supertag-git-sync--metadata-unsubscribe nil)
            (supertag--config-guard-allow t))
       (setenv "HOME" (expand-file-name "home/" tmp))
       (make-directory (getenv "HOME") t)
       (setenv "GIT_CONFIG_GLOBAL" "/dev/null") (setenv "GIT_CONFIG_NOSYSTEM" "1")
       (setenv "GIT_TERMINAL_PROMPT" "0")
       (setenv "GIT_AUTHOR_NAME" "Supertag Test") (setenv "GIT_COMMITTER_NAME" "Supertag Test")
       (setenv "GIT_AUTHOR_EMAIL" "test@example.invalid") (setenv "GIT_COMMITTER_EMAIL" "test@example.invalid")
       (make-directory root t) (make-directory bare t)
       (supertag-git-test-run root "init" "-q" "-b" "main")
       (supertag-git-test-run bare "init" "-q" "--bare" "--initial-branch=main")
       (supertag-git-test-run root "config" "commit.gpgsign" "false")
       (rename-file file (expand-file-name "note.org" root))
       (setq file (expand-file-name "note.org" root)
             supertag-sync-directories (list root)
             supertag-active-sync-directory root)
       (supertag-git-test-write root "unchanged.org" "* Stable\n:PROPERTIES:\n:ID: stable\n:END:\nUnchanged.\n")
       (supertag-git-test-write root "delete.org" "* Delete\n:PROPERTIES:\n:ID: deleted\n:END:\nDelete.\n")
       (supertag-git-test-commit root)
       (supertag-git-test-run root "remote" "add" "origin" bare)
       (supertag-git-test-run root "push" "-u" "origin" "main")
       (supertag-git-test-run tmp "clone" bare peer)
       (supertag-git-test-run peer "config" "commit.gpgsign" "false")
       (should (eq 'complete (plist-get (supertag-reindex-org) :status)))
       (setq supertag-async--queue nil)
       (unwind-protect (progn ,@body)
         (supertag-git--cancel-timers)
         (supertag-git-sync-mode -1)))))

(ert-deftest supertag-git-org-only-setup-and-root-independence ()
  (supertag-git-test-with-vault
    (let ((db supertag-db-file))
      (supertag-git-test-write root "credential.txt" "synthetic secret")
      (supertag-git-test-write root ".supertag/supertag-db.el" "cache")
      (cl-letf (((symbol-function 'read-string) (lambda (&rest _) "")))
        (supertag-git-setup))
      (should (equal db supertag-db-file))
      (should-not (file-exists-p (expand-file-name ".gitattributes" root)))
      (should-not (supertag-git--get-config root "merge.supertag-db.driver"))
      (should (plist-get (supertag-git-check) :org-only-p))
      (should (member ".gitignore" (supertag-git--tracked-files root)))
      (let ((supertag-sync-directories (list root peer)))
        (should-error (supertag-git-setup) :type 'user-error))
      (let ((supertag-sync-directories nil))
        (should-error (supertag-git-setup) :type 'user-error)))))

(ert-deftest supertag-git-setup-untracks-old-cache-only-after-confirmation ()
  (supertag-git-test-with-vault
    (supertag-git-test-write root ".supertag/supertag-db.el" "old DB")
    (supertag-git-test-write root ".gitattributes" "*.el merge=supertag-db\n")
    (supertag-git-test-run root "add" "--" ".supertag/supertag-db.el" ".gitattributes")
    (supertag-git-test-run root "commit" "-m" "Old layout")
    (let ((head (supertag-git-test-run root "rev-parse" "HEAD")))
      (cl-letf (((symbol-function 'yes-or-no-p) (lambda (&rest _) nil)))
        (should-error (supertag-git-setup) :type 'user-error))
      (should (equal head (supertag-git-test-run root "rev-parse" "HEAD"))))
    (let ((count 0))
      (cl-letf (((symbol-function 'yes-or-no-p) (lambda (&rest _) (cl-incf count) t))
                ((symbol-function 'read-string) (lambda (&rest _) "")))
        (supertag-git-setup))
      (should (= count 1)))
    (should-not (supertag-git--retired-tracked root))
    (should (file-exists-p (expand-file-name ".supertag/supertag-db.el" root)))
    (should (file-exists-p (expand-file-name ".gitattributes" root)))))

(ert-deftest supertag-git-clone-rebuilds-org-not-remote-db ()
  (supertag-git-test-with-vault
    (supertag-git-test-write root ".supertag/supertag-db.el" "not a database")
    (supertag-git-test-run root "add" ".supertag/supertag-db.el")
    (supertag-git-test-run root "commit" "-m" "Legacy remote cache")
    (supertag-git-test-run root "push")
    (let ((db supertag-db-file) (dest (expand-file-name "new/" tmp)))
      ;; Initialize this local Store as startup does; never load the cloned DB.
      (supertag-load-store)
      (cl-letf (((symbol-function 'supertag-load-store) (lambda (&rest _) (ert-fail "Remote DB loaded"))))
        (should (plist-get (supertag-git-clone bare dest) :rebuilt)))
      (should (equal supertag-db-file db))
      (should (file-exists-p db))
      (should (equal (file-truename (expand-file-name "note.org" dest))
                     (plist-get (supertag-node-get "document-node") :file))))))

(ert-deftest supertag-git-pull-projects-exact-delta-and-deletion ()
  (supertag-git-test-with-vault
    (supertag-git-sync-mode 1)
    (supertag-git-test-write peer "note.org" "* Changed\n:PROPERTIES:\n:ID: document-node\n:END:\nChanged body.\n")
    (delete-file (expand-file-name "delete.org" peer))
    (supertag-git-test-write peer "nested/new.org" "* Added\n:PROPERTIES:\n:ID: added\n:END:\nNew.\n")
    (supertag-git-test-commit peer) (supertag-git-test-run peer "push")
    (should (supertag-git-sync-now))
    (should (equal (sort (mapcar #'file-name-nondirectory supertag-async--queue) #'string<)
                   '("new.org" "note.org")))
    (supertag-document-test-drain)
    (should-not (supertag-find-nodes-by-file (expand-file-name "delete.org" root)))
    (should-not (supertag-node-get "deleted"))
    (should (equal "Changed" (plist-get (supertag-node-get "document-node") :title)))
    (should (supertag-node-get "added"))
    (should (equal "Stable" (plist-get (supertag-node-get "stable") :title)))))

;;; An unsaved buffer must never be left to overwrite a merged file.
;;; The merge waits for the user instead of relying on Emacs's
;;; file-changed prompt to protect the other machine's edits.

(defun supertag-git-test--messages (thunk)
  "Run THUNK, returning the messages it emitted, oldest first."
  (let (messages)
    (cl-letf (((symbol-function 'message)
               (lambda (fmt &rest args) (push (apply #'format fmt args) messages))))
      (funcall thunk))
    (nreverse messages)))

(defun supertag-git-test--peer-note (peer text)
  "Rewrite note.org on PEER with TEXT and push it."
  (supertag-git-test-write peer "note.org" text)
  (supertag-git-test-commit peer)
  (supertag-git-test-run peer "push"))

(defconst supertag-git-test--peer-note-remote
  "* Changed\n:PROPERTIES:\n:ID: document-node\n:END:\nRemote body.\n"
  "note.org text the peer pushes in the unsaved-buffer tests.")

(defun supertag-git-test--disk (path)
  "Return PATH's current disk text."
  (with-temp-buffer (insert-file-contents path) (buffer-string)))

(defun supertag-git-test--postponed-messages (messages)
  "Return MESSAGES' merge-postponed lines, oldest first."
  (cl-remove-if-not (lambda (m) (string-match-p "merge postponed" m)) messages))

(defun supertag-git-test--commit-owned (root)
  "Commit the Org edit a fixture or mode enable left in ROOT's worktree.
Keeps these tests measuring the unsaved-buffer decision alone; the pull
cycle itself commits saved edits before its merge decision anyway."
  (when (supertag-git-sync--owned-changes-p root)
    (supertag-git-test-run root "add" "-A" "--" "*.org")
    (supertag-git-test-run root "commit" "-m" "Fixture normalization")))

(ert-deftest supertag-git-unsaved-buffer-postpones-merge ()
  "A merge waits while a file it would replace has a modified buffer."
  (supertag-git-test-with-vault
    (let ((supertag-git-sync--unsaved-merge-warned nil)
          (disk (supertag-git-test--disk file)) buffer messages head)
      (supertag-git-sync-mode 1)
      ;; Mode enable may rewrite Org text; commit that first so the only
      ;; thing between HEAD and the merge is the peer's commit.
      (supertag-git-test--commit-owned root)
      (setq head (supertag-git-test-run root "rev-parse" "HEAD"))
      (supertag-git-test--peer-note peer supertag-git-test--peer-note-remote)
      (unwind-protect
          (progn
            (setq buffer (find-file-noselect file))
            (with-current-buffer buffer
              (goto-char (point-max))
              (insert "Local unsaved line.\n"))
            (should (buffer-modified-p buffer))
            ;; Two ticks: the hold must be reported once, not once per tick.
            (setq messages
                  (supertag-git-test--messages
                   (lambda () (supertag-git-sync--pull) (supertag-git-sync--pull))))
            ;; No merge: HEAD, the disk text and the buffer all stand still.
            (should (equal head (supertag-git-test-run root "rev-parse" "HEAD")))
            (should (equal disk (supertag-git-test--disk file)))
            (with-current-buffer buffer
              (should (buffer-modified-p))
              (should (string-match-p "Local unsaved line" (buffer-string)))
              (should-not (string-match-p "Remote body" (buffer-string))))
            (should (= 1 (length (supertag-git-test--postponed-messages messages))))
            (should (string-match-p "note\\.org"
                                    (car (supertag-git-test--postponed-messages messages))))
            ;; A hold is not an offline failure and pauses nothing.
            (should-not supertag-git-sync--offline-warned)
            (should-not supertag-git-sync--in-flight)
            (should-not supertag-git--conflicted-files)
            (should-not (supertag-git-sync--unmerged-paths root))
            (should (timerp supertag-git-sync--pull-timer)))
        (when (buffer-live-p buffer)
          (with-current-buffer buffer (set-buffer-modified-p nil))
          (kill-buffer buffer))))))

(ert-deftest supertag-git-unsaved-buffer-save-then-merge-continues ()
  "Saving the held buffer funnels the sync into the safe merge path again."
  (supertag-git-test-with-vault
    (let ((supertag-git-sync--unsaved-merge-warned nil) buffer messages)
      (supertag-git-sync-mode 1)
      (supertag-git-test--commit-owned root)
      (supertag-git-test--peer-note peer supertag-git-test--peer-note-remote)
      (unwind-protect
          (progn
            (setq buffer (find-file-noselect file))
            ;; A local edit far from the peer's line, so the merge is clean.
            (with-current-buffer buffer
              (goto-char (point-min))
              (insert "Local preamble line.\n"))
            (supertag-git-sync--pull)
            (should supertag-git-sync--unsaved-merge-warned)
            (should-not (string-match-p "Remote body" (supertag-git-test--disk file)))
            ;; Saving hands the file to the normal commit path; its push is
            ;; rejected, and the retry's fetch + merge is no longer held.
            ;; A merge that conflicts puts the file back on disk under this
            ;; buffer, so suppress the reread prompt the way an interactive
            ;; user answers it; the local text is already committed by then.
            (with-current-buffer buffer (save-buffer))
            (cl-letf (((symbol-function 'yes-or-no-p) (lambda (&rest _) t)))
              (setq messages
                    (supertag-git-test--messages (lambda () (supertag-git-sync-now)))))
            (should-not supertag-git-sync--unsaved-merge-warned)
            (should-not supertag-git-sync--in-flight)
            (should (= 0 (length (supertag-git-test--postponed-messages messages))))
            ;; Either the merge landed clean, or it paused on a real conflict
            ;; for the user -- never the postponed state either way.
            (if supertag-git--conflicted-files
                (with-current-buffer (get-file-buffer file) (should smerge-mode))
              (should (= 0 (supertag-git-sync--rev-count root "@{upstream}..HEAD")))
              (should (string-match-p "Remote body" (supertag-git-test--disk file)))
              (should (string-match-p "Local preamble line" (supertag-git-test--disk file)))))
        (when (buffer-live-p buffer)
          (with-current-buffer buffer (set-buffer-modified-p nil))
          (kill-buffer buffer))))))

(ert-deftest supertag-git-unsaved-buffer-unrelated-file-does-not-postpone ()
  "An unsaved buffer on a file the merge does not touch holds nothing."
  (supertag-git-test-with-vault
    (let ((supertag-git-sync--unsaved-merge-warned nil)
          (other (expand-file-name "unchanged.org" root)) buffer messages)
      (supertag-git-sync-mode 1)
      (supertag-git-test--commit-owned root)
      (supertag-git-test--peer-note peer supertag-git-test--peer-note-remote)
      (unwind-protect
          (progn
            (setq buffer (find-file-noselect other))
            (with-current-buffer buffer
              (goto-char (point-max))
              (insert "Unsaved line in an untouched file.\n"))
            (setq messages
                  (supertag-git-test--messages (lambda () (supertag-git-sync--pull))))
            (should-not supertag-git-sync--unsaved-merge-warned)
            (should (= 0 (length (supertag-git-test--postponed-messages messages))))
            (should-not supertag-git-sync--in-flight)
            ;; The merge really happened, and the buffer was left alone.
            (should (= 0 (supertag-git-sync--rev-count root "@{upstream}..HEAD")))
            (should (string-match-p "Remote body" (supertag-git-test--disk file)))
            (with-current-buffer buffer
              (should (buffer-modified-p))
              (should (string-match-p "Unsaved line in an untouched file" (buffer-string)))))
        (when (buffer-live-p buffer)
          (with-current-buffer buffer (set-buffer-modified-p nil))
          (kill-buffer buffer))))))

(ert-deftest supertag-git-unsaved-buffer-postpones-rejected-push-retry ()
  "The rejected-push retry honours the same hold, without going offline."
  (supertag-git-test-with-vault
    (let ((supertag-git-sync--unsaved-merge-warned nil) buffer messages)
      (supertag-git-sync-mode 1)
      (supertag-git-test--commit-owned root)
      (supertag-git-test--peer-note peer supertag-git-test--peer-note-remote)
      (unwind-protect
          (progn
            ;; A saved local Org edit that the commit path must commit and
            ;; then push, plus an unsaved buffer on the very file the peer's
            ;; pushed commit touches.
            (supertag-git-test-write root "local.org" "* Local\n")
            (setq buffer (find-file-noselect file))
            (with-current-buffer buffer
              (goto-char (point-max))
              (insert "Unsaved local line.\n"))
            (setq messages
                  (supertag-git-test--messages (lambda () (supertag-git-sync--fire-commit))))
            (should (= 1 (length (supertag-git-test--postponed-messages messages))))
            ;; Not an offline failure: the pending push stays pending and is
            ;; retried on a later cycle, so the lighter stays truthful.
            (should-not supertag-git-sync--offline-warned)
            (should-not supertag-git-sync--in-flight)
            (should (> supertag-git-sync--pending-push-count 0))
            (should (> (supertag-git-sync--rev-count root "@{upstream}..HEAD") 0))
            (should (string-match-p "Remote body"
                                    (supertag-git-test-run root "show" "@{upstream}:note.org")))
            (should-not (string-match-p "Remote body" (supertag-git-test--disk file)))
            (with-current-buffer buffer (should (buffer-modified-p))))
        (when (buffer-live-p buffer)
          (with-current-buffer buffer (set-buffer-modified-p nil))
          (kill-buffer buffer))))))

(ert-deftest supertag-git-unsaved-buffer-residual-case-names-the-buffer ()
  "A buffer modified after the pre-merge check is named, not left silent."
  (supertag-git-test-with-vault
    (let ((other (expand-file-name "unchanged.org" root)) buffer messages)
      (unwind-protect
          (progn
            (setq buffer (find-file-noselect other))
            (with-current-buffer buffer
              (goto-char (point-max))
              (insert "Typed while the merge ran.\n"))
            (setq messages
                  (supertag-git-test--messages
                   (lambda () (supertag-git--project-files root (list "unchanged.org") nil))))
            ;; The merged text is on disk, the buffer is kept as it is, and
            ;; the user is told which buffer a save would overwrite it with.
            (with-current-buffer buffer
              (should (buffer-modified-p))
              (should (string-match-p "Typed while the merge ran" (buffer-string))))
            (should (= 1 (length (cl-remove-if-not
                                 (lambda (m) (string-match-p "unsaved edits" m)) messages)))))
        (when (buffer-live-p buffer)
          (with-current-buffer buffer (set-buffer-modified-p nil))
          (kill-buffer buffer))))))

(defun supertag-git-test-conflict (root peer)
  (supertag-git-test-write root "note.org" "* Local\n:PROPERTIES:\n:ID: document-node\n:END:\nLocal.\n")
  (supertag-git-test-commit root)
  (supertag-git-test-write peer "note.org" "* Remote\n:PROPERTIES:\n:ID: document-node\n:END:\nRemote.\n")
  (supertag-git-test-commit peer) (supertag-git-test-run peer "push"))

(ert-deftest supertag-git-conflict-pauses-and-explicit-resolution-resumes ()
  (supertag-git-test-with-vault
    (supertag-git-sync-mode 1)
    (supertag-git-test-conflict root peer)
    (supertag-git-sync--schedule-commit)
    (supertag-git-sync-now)
    (should supertag-git-sync-mode)
    (should supertag-git--conflicted-files)
    (should-not supertag-git-sync--pull-timer) (should-not supertag-git-sync--commit-timer)
    (should (string-match-p "!" (supertag-git-sync--lighter)))
    (with-current-buffer (get-file-buffer file) (should smerge-mode))
    (should-not (supertag-git-sync-now))
    (should (equal "Property Node" (plist-get (supertag-node-get "document-node") :title)))
    (with-current-buffer (get-file-buffer file)
      (erase-buffer)
      (insert "* Local\n:PROPERTIES:\n:ID: document-node\n:END:\nLocal.\n")
      (should-not (supertag-git-sync-now))
      (save-buffer))
    (should (supertag-git-sync-now))
    (should-not supertag-git--conflicted-files)
    (should (timerp supertag-git-sync--pull-timer))
    (should-not (supertag-git-sync--unmerged-paths root))
    (supertag-document-test-drain)
    (should (equal "Local" (plist-get (supertag-node-get "document-node") :title)))
    (should (= 0 (supertag-git-sync--rev-count root "@{upstream}..HEAD")))))

(ert-deftest supertag-git-cold-unmerged-enable-pauses ()
  (supertag-git-test-with-vault
    (supertag-git-test-conflict root peer)
    (supertag-git-test-run root "fetch")
    (should-not (supertag-git--ok-p (supertag-git--run root "merge" "--no-edit" "@{upstream}")))
    (supertag-git-sync-mode 1)
    (should supertag-git--conflicted-files)
    (should-not supertag-git-sync--pull-timer)
    (with-current-buffer (get-file-buffer file) (should smerge-mode))))

(ert-deftest supertag-git-staging-scope-debounce-disable-and-symlink ()
  (supertag-git-test-with-vault
    (let ((alias (expand-file-name "alias" tmp)))
      (make-symbolic-link root alias)
      (let ((supertag-sync-directories (list alias)))
        (should (equal (plist-get (supertag-git-check) :repo-root) (file-truename root)))))
    (supertag-git-sync-mode 1)
    (supertag-git-sync--schedule-commit)
    (let ((timer supertag-git-sync--commit-timer))
      (supertag-git-sync--schedule-commit)
      (should-not (eq timer supertag-git-sync--commit-timer)))
    (supertag-git-test-write root "credentials.txt" "synthetic only")
    (supertag-git-test-run root "add" "credentials.txt")
    (let ((index (supertag-git-test-run root "diff" "--cached")))
      (supertag-git-sync--fire-commit)
      (should (equal index (supertag-git-test-run root "diff" "--cached"))))
    (supertag-git-test-run root "reset" "--" "credentials.txt")
    (supertag-git-test-write root "nested/new.org" "* Added\n")
    (supertag-git-sync--schedule-commit)
    (supertag-git-sync-mode -1)
    (should-not supertag-git-sync--pull-timer) (should-not supertag-git-sync--commit-timer)
    (should (member "nested/new.org" (supertag-git--tracked-files root)))
    (should-not (member "credentials.txt" (supertag-git--tracked-files root)))))

(ert-deftest supertag-git-offline-commit-and-catchup-restart ()
  (supertag-git-test-with-vault
    (supertag-git-sync-mode 1)
    (supertag-git-test-run root "remote" "set-url" "origin" (expand-file-name "missing.git" tmp))
    (supertag-git-test-write root "new.org" "* Offline\n")
    (supertag-git-sync--fire-commit)
    (should-not supertag-git-sync--in-flight)
    (should (> supertag-git-sync--pending-push-count 0))
    (supertag-git-test-run root "remote" "set-url" "origin" bare)
    (supertag-git-sync-mode -1)
    (supertag-git-sync-mode 1)
    (should (= 0 supertag-git-sync--pending-push-count))
    (should (= 0 (supertag-git-sync--rev-count root "@{upstream}..HEAD")))))

(ert-deftest supertag-git-rejected-push-fetches-merges-and-retries ()
  (supertag-git-test-with-vault
    (supertag-git-sync-mode 1)
    (supertag-git-test-write peer "remote.org" "* Remote\n")
    (supertag-git-test-commit peer) (supertag-git-test-run peer "push")
    (supertag-git-test-write root "local.org" "* Local\n")
    (let ((runner (symbol-function 'supertag-git-sync--run-git)) (pushes 0))
      (cl-letf (((symbol-function 'supertag-git-sync--run-git)
                 (lambda (dir args callback)
                   (when (equal (car args) "push") (cl-incf pushes))
                   (funcall runner dir args callback))))
        (supertag-git-sync--fire-commit))
      (should (= pushes 2)))
    (should-not supertag-git-sync--in-flight)
    (should (file-exists-p (expand-file-name "remote.org" root)))
    (should (= 0 (supertag-git-sync--rev-count root "@{upstream}..HEAD")))))
(ert-deftest supertag-git-repair-chinese-conflict-pauses ()
  (supertag-git-test-with-vault
    (supertag-git-test-write root "中文.org" "* Base\n")
    (supertag-git-test-commit root) (supertag-git-test-run root "push")
    (supertag-git-test-run peer "pull" "--no-edit")
    (supertag-git-sync-mode 1)
    (supertag-git-test-write root "中文.org" "* Local\n")
    (supertag-git-test-commit root)
    (supertag-git-test-write peer "中文.org" "* Remote\n")
    (supertag-git-test-commit peer) (supertag-git-test-run peer "push")
    (supertag-git-sync-now)

    (should supertag-git--conflicted-files)))

(ert-deftest supertag-git-repair-continue-rejects-extra-staged-markers ()
  (supertag-git-test-with-vault
    (supertag-git-sync-mode 1)
    (supertag-git-test-conflict root peer)
    (supertag-git-sync-now)
    (should supertag-git--conflicted-files)
    (with-current-buffer (get-file-buffer file)
      (erase-buffer) (insert "* Resolved\n:PROPERTIES:\n:ID: document-node\n:END:\n") (save-buffer))
    (supertag-git-test-write root "extra.org" "<<<<<<< HEAD\nsecret local\n=======\nremote\n>>>>>>> incoming\n")
    (supertag-git-test-run root "add" "extra.org")
    (let ((head (supertag-git-test-run root "rev-parse" "HEAD"))
          (index (supertag-git-test-run root "diff" "--cached")))
      (let ((err (should-error (supertag-git-sync-now) :type 'user-error)))
        (should (string-match-p "extra.org" (error-message-string err))))
      (should supertag-git--conflicted-files)
      (should (equal index (supertag-git-test-run root "diff" "--cached")))
      (should (equal head (supertag-git-test-run root "rev-parse" "HEAD"))))))

(ert-deftest supertag-git-repair-clone-excludes-backup-org ()
  (supertag-git-test-with-vault
    (supertag-load-store)
    (let ((dest (expand-file-name "clone/" tmp)))
      (supertag-git-clone bare dest)
      (supertag-git-test-write dest "backups/private.org" "* Synthetic backup only\n")
      (supertag-git-sync-mode 1)
      (supertag-git-sync-now)

      (should-not (member "backups/private.org" (supertag-git--tracked-files dest))))))

(ert-deftest supertag-git-repair-setup-excludes-tracked-backup-org ()
  (supertag-git-test-with-vault
    (supertag-git-test-write root "backups/private.org" "* Old backup\n")
    (supertag-git-test-commit root)
    (supertag-git-test-write root "backups/private.org" "* New backup\n")
    (supertag-git-sync-mode 1)
    (let (messages)
      (cl-letf (((symbol-function 'message)
                 (lambda (format-string &rest args)
                   (push (apply #'format format-string args) messages))))
        (supertag-git-sync-now))
      (should (cl-some (lambda (m) (string-match-p "supertag-git-setup" m)) messages)))
    (should (equal "* Old backup" (supertag-git-test-run root "show" "HEAD:backups/private.org")))))

(ert-deftest supertag-git-repair-fire-marker-control ()
  (supertag-git-test-with-vault
    (supertag-git-sync-mode 1)
    (supertag-git-test-write root "extra.org" "<<<<<<< HEAD\nlocal\n=======\nremote\n>>>>>>> other\n")
    (let ((head (supertag-git-test-run root "rev-parse" "HEAD")))
      (supertag-git-sync-now)
      (should (equal head (supertag-git-test-run root "rev-parse" "HEAD"))))))

(ert-deftest supertag-git-repair-renamed-file-removed-node-deleted ()
  (supertag-git-test-with-vault
    (let ((text (mapconcat (lambda (n) (format "* Node %d\n:PROPERTIES:\n:ID: rename-%d\n:END:\nStable content with sufficient lines for rename detection.\n" n n))
                           (number-sequence 0 19) "")))
      (supertag-git-test-write root "rename.org" text)
      (supertag-git-test-commit root) (supertag-git-test-run root "push")
      (supertag-git-test-run peer "pull" "--no-edit")
      (should (eq 'complete (plist-get (supertag-reindex-org) :status)))
      (supertag-git-sync-mode 1)
      (supertag-git-test-run peer "mv" "rename.org" "renamed.org")
      (supertag-git-test-write peer "renamed.org"
        (mapconcat (lambda (n) (format "* Node %d\n:PROPERTIES:\n:ID: rename-%d\n:END:\nStable content with sufficient lines for rename detection.\n" n n))
                   (number-sequence 1 19) ""))
      (supertag-git-test-commit peer) (supertag-git-test-run peer "push")
      (supertag-git-sync-now)

      (supertag-document-test-drain)

      (should-not (supertag-node-get "rename-0"))
      (should-not (supertag-find-nodes-by-file (expand-file-name "rename.org" root)))
      (dolist (n (number-sequence 1 19))
        (should (equal (plist-get (supertag-node-get (format "rename-%d" n)) :file)
                       (file-truename (expand-file-name "renamed.org" root))))))))

(ert-deftest supertag-git-repair-conflict-pathspec-is-literal ()
  (supertag-git-test-with-vault
    (supertag-git-test-write root "[ab].org" "* Base\n")
    (supertag-git-test-write root "a.org" "* Unrelated\n")
    (supertag-git-test-commit root) (supertag-git-test-run root "push")
    (supertag-git-test-run peer "pull" "--no-edit")
    (supertag-git-sync-mode 1)
    (supertag-git-test-write root "[ab].org" "* Local\n")
    (supertag-git-test-commit root)
    (supertag-git-test-write peer "[ab].org" "* Remote\n")
    (supertag-git-test-commit peer) (supertag-git-test-run peer "push")
    (supertag-git-sync-now)
    (with-current-buffer (get-file-buffer (expand-file-name "[ab].org" root))
      (erase-buffer) (insert "* Resolved\n") (save-buffer))
    (supertag-git-test-write root "a.org" "* Unrelated pending draft on disk\n")
    (let ((result (condition-case err (supertag-git-sync-now) (error err))))

      (should (eq result t))
      (should (equal "* Unrelated" (supertag-git-test-run root "show" "HEAD:a.org"))))))

(ert-deftest supertag-git-repair-conflict-magic-never-stages-credentials ()
  (supertag-git-test-with-vault
    (supertag-git-test-write root ":(exclude).org" "* Base\n")
    (supertag-git-test-commit root) (supertag-git-test-run root "push")
    (supertag-git-test-run peer "pull" "--no-edit")
    (supertag-git-sync-mode 1)
    (supertag-git-test-write root ":(exclude).org" "* Local\n")
    (supertag-git-test-commit root)
    (supertag-git-test-write peer ":(exclude).org" "* Remote\n")
    (supertag-git-test-commit peer) (supertag-git-test-run peer "push")
    (supertag-git-sync-now)
    (with-current-buffer (get-file-buffer (expand-file-name ":(exclude).org" root))
      (erase-buffer) (insert "* Resolved\n") (save-buffer))
    (supertag-git-test-write root "credentials.txt" "SYNTHETIC SECRET ONLY")
    (let ((runner (symbol-function 'supertag-git-sync--run-git)) (add-checked nil))
      (cl-letf (((symbol-function 'supertag-git-sync--run-git)
                 (lambda (dir args callback)
                   (funcall runner dir args
                            (lambda (result)
                              (when (equal (car args) "add")
                                (setq add-checked t)
                                (should-not (member "credentials.txt" (supertag-git--tracked-files dir))))
                              (funcall callback result))))))
        (should (supertag-git-sync-now)))
      (should add-checked)
      (should-not (supertag-git--ok-p (supertag-git--run root "show" "HEAD:credentials.txt")))
      (should-not (supertag-git--ok-p (supertag-git--run bare "show" "HEAD:credentials.txt")))
      (should-not (member "credentials.txt" (supertag-git--tracked-files root))))))



(defun supertag-git-test-named-conflict (root peer name)
  "Create a real conflict at literal NAME in the isolated pair."
  (supertag-git-test-write root name "* Base\n")
  (supertag-git-test-commit root) (supertag-git-test-run root "push")
  (supertag-git-test-run peer "pull" "--no-edit")
  (supertag-git-test-write root name "* Local\n")
  (supertag-git-test-commit root)
  (supertag-git-test-write peer name "* Remote\n")
  (supertag-git-test-commit peer) (supertag-git-test-run peer "push"))

(ert-deftest supertag-git-repair-unusual-conflicts-live-and-cold ()
  (dolist (name '("中文.org" "space quote\" tab\t.org" "line\nbreak.org" " leading.org"))
    (dolist (cold '(nil t))
      (supertag-git-test-with-vault
        (supertag-git-test-named-conflict root peer name)
        (if cold
            (progn
              (supertag-git-test-run root "fetch")
              (should-not (supertag-git--ok-p
                           (supertag-git--run root "merge" "--no-edit" "@{upstream}")))
              (supertag-git-sync-mode 1))
          ;; Enable before the fetch/merge, without pushing the divergent head.
          (cl-letf (((symbol-function 'supertag-git-sync--maybe-push-after-cycle)
                     (lambda (_) (setq supertag-git-sync--in-flight nil))))
            (supertag-git-sync-mode 1))
          (supertag-git-sync-now))
        (should (equal (supertag-git-sync--unmerged-paths root) (list name)))
        (should (member (file-truename (expand-file-name name root)) supertag-git--conflicted-files))
        (should-not supertag-git-sync--pull-timer)))))

(ert-deftest supertag-git-repair-post-add-scope-restores-index ()
  (dolist (continuing '(nil t))
    (supertag-git-test-with-vault
      (supertag-git-sync-mode 1)
      (when continuing
        (supertag-git-test-conflict root peer) (supertag-git-sync-now)
        (with-current-buffer (get-file-buffer file)
          (erase-buffer) (insert "* Saved resolution\n") (save-buffer)))
      (supertag-git-test-write root "extra.org" "* Pre-staged user content\n")
      (supertag-git-test-run root "add" "extra.org")
      (supertag-git-test-write root "credentials.txt" "SYNTHETIC ONLY")
      (let ((index (supertag-git-test-run root "ls-files" "--stage" "-z"))
            (head (supertag-git-test-run root "rev-parse" "HEAD"))
            (runner (symbol-function 'supertag-git-sync--run-git)) (commits 0) (pushes 0))
        (cl-letf (((symbol-function 'supertag-git-sync--run-git)
                   (lambda (dir args callback)
                     (when (equal (car args) "commit") (cl-incf commits))
                     (when (equal (car args) "push") (cl-incf pushes))
                     (funcall runner dir args
                              (lambda (result)
                                (when (equal (car args) "add")
                                  (supertag-git-test-run dir "add" "--" ":(literal)credentials.txt"))
                                (funcall callback result))))))
          (condition-case nil (supertag-git-sync-now) (user-error nil)))
        (should (= commits 0)) (should (= pushes 0))
        (should (equal head (supertag-git-test-run root "rev-parse" "HEAD")))
        (should (equal index (supertag-git-test-run root "ls-files" "--stage" "-z")))
        (when continuing (should supertag-git--conflicted-files))))))

(ert-deftest supertag-git-repair-local-data-shared-exclusion ()
  (supertag-git-test-with-vault
    (let ((supertag-data-directory (expand-file-name "private-data/" root))
          (supertag-db-backup-directory (expand-file-name "private-backup/" root))
          (supertag-sync-state-file (expand-file-name "state.org" root)))
      (dolist (path '("private-data/cache.org" "private-backup/copy.org" "state.org" ".supertag/cache.org"))
        (supertag-git-test-write root path "* Local only\n")
        (should (supertag-git--local-data-path-p root path))
        (should-not (supertag-git-sync--auto-commit-path-p root path)))
      (make-symbolic-link supertag-data-directory (expand-file-name "alias-data" root))
      (should-not (supertag-git-sync--auto-commit-path-p root "alias-data/cache.org"))
      (cl-letf (((symbol-function 'read-string) (lambda (&rest _) "")))
        (supertag-git-setup))
      (should-not (cl-intersection '("private-data/cache.org" "private-backup/copy.org" "state.org" ".supertag/cache.org")
                                  (supertag-git--tracked-files root) :test #'equal))
      ;; Historically tracked exclusions are retained until explicit setup approval.
      (supertag-git-test-run root "add" "-f" "--" ":(literal)private-backup/copy.org")
      (supertag-git-test-run root "commit" "-m" "Synthetic historical tracking")
      (let ((index (supertag-git-test-run root "ls-files" "--stage" "-z")))
        (cl-letf (((symbol-function 'yes-or-no-p) (lambda (&rest _) nil)))
          (should-error (supertag-git-setup) :type 'user-error))
        (should (equal index (supertag-git-test-run root "ls-files" "--stage" "-z"))))
      (cl-letf (((symbol-function 'yes-or-no-p) (lambda (&rest _) t))
                ((symbol-function 'read-string) (lambda (&rest _) "")))
        (supertag-git-setup))
      (should-not (member "private-backup/copy.org" (supertag-git--tracked-files root)))
      (should (file-exists-p (expand-file-name "private-backup/copy.org" root))))))

(ert-deftest supertag-git-repair-pure-rename-preserves-identities ()
  (supertag-git-test-with-vault
    (supertag-git-sync-mode 1)
    (supertag-git-test-run peer "mv" "note.org" "renamed.org")
    (supertag-git-test-commit peer) (supertag-git-test-run peer "push")
    (supertag-git-sync-now) (supertag-document-test-drain)
    (should-not (supertag-find-nodes-by-file file))
    (should (equal (plist-get (supertag-node-get "document-node") :file)
                   (file-truename (expand-file-name "renamed.org" root))))))

(ert-deftest supertag-git-retained-exit-sync-wait-failure ()
  (supertag-git-test-with-vault
    (supertag-git-sync-mode 1)
    (should (supertag-git-sync--query-exit))
    (supertag-git-test-write root "exit.org" "* Save before exit\n")
    (let (wait-callback exit-called)
      (cl-letf (((symbol-function 'y-or-n-p) (lambda (&rest _) t))
                ((symbol-function 'run-with-timer)
                 (lambda (_secs _repeat fn &rest args)
                   (setq wait-callback (lambda () (apply fn args))) nil))
                ((symbol-function 'save-buffers-kill-emacs)
                 (lambda (&rest _) (setq exit-called t))))
        (should-not (supertag-git-sync--query-exit))
        (should wait-callback) (funcall wait-callback) (should exit-called)
        (setq exit-called nil wait-callback nil)
        (let ((supertag-git-sync--in-flight t))
          (should-not (supertag-git-sync--query-exit))
          (should wait-callback) (funcall wait-callback) (should-not exit-called))
        (supertag-git-test-write root "exit.org" "* Failure leaves work\n")
        (supertag-git-test-run root "remote" "set-url" "origin" (expand-file-name "missing.git" tmp))
        (should-not (supertag-git-sync--query-exit))
        (funcall wait-callback) (should-not exit-called)
        (should-not supertag-git-sync--exit-wait-timer)))))

(ert-deftest supertag-git-retained-modify-delete-symlink-and-teardown ()
  (supertag-git-test-with-vault
    (supertag-git-sync-mode 1)
    (supertag-git-test-write root "note.org" "* Local edit\n") (supertag-git-test-commit root)
    (supertag-git-test-run peer "rm" "note.org")
    (supertag-git-test-run peer "commit" "-m" "Remote deletes") (supertag-git-test-run peer "push")
    (supertag-git-sync-now)
    (should-not (supertag-git-sync--file-has-conflict-markers-p file))
    (should supertag-git--conflicted-files)
    (let ((alias (expand-file-name "alias" tmp)) (calls 0))
      (make-symbolic-link root alias)
      (supertag-git-sync--skip-conflicted-file-advice
       (lambda (&rest _) (cl-incf calls)) (expand-file-name "note.org" alias))
      (should (= calls 0)))
    (supertag-git-sync--schedule-exit-after-sync)
    (supertag-git-sync-mode -1)
    (dolist (symbol '(supertag-git-sync--pull-timer supertag-git-sync--commit-timer supertag-git-sync--exit-wait-timer))
      (should-not (symbol-value symbol)))
    (should-not (memq #'supertag-git-sync--on-file-saved after-save-hook))
    (should-not (memq #'supertag-git-sync--query-exit kill-emacs-query-functions))
    (should-not (advice-member-p #'supertag-git-sync--maybe-focus-pull after-focus-change-function))
    (should-not (advice-member-p #'supertag-git-sync--skip-conflicted-file-advice 'supertag-sync--process-single-file))))

(ert-deftest supertag-git-retained-offline-diagnostic-once ()
  (supertag-git-test-with-vault
    (supertag-git-sync-mode 1)
    (supertag-git-test-run root "remote" "set-url" "origin" (expand-file-name "missing.git" tmp))
    (let (messages)
      (cl-letf (((symbol-function 'message)
                 (lambda (fmt &rest args) (push (apply #'format fmt args) messages))))
        (supertag-git-sync-now) (supertag-git-sync-now))
      (should (= 1 (cl-count-if (lambda (m) (string-match-p "Automatic retry remains enabled" m)) messages))))))

(ert-deftest supertag-git-retained-diverged-pull-cycle ()
  (supertag-git-test-with-vault
    (supertag-git-sync-mode 1)
    (supertag-git-test-write root "local.org" "* Local\n") (supertag-git-test-commit root)
    (supertag-git-test-write peer "remote.org" "* Remote\n")
    (supertag-git-test-commit peer) (supertag-git-test-run peer "push")
    (supertag-git-sync-now)
    (should (file-exists-p (expand-file-name "remote.org" root)))
    (should (supertag-git--ok-p (supertag-git--run bare "show" "HEAD:local.org")))
    (should (= 0 supertag-git-sync--pending-push-count))
    (should-not supertag-git-sync--in-flight)))


;;; A pull must not silently fail on saved-but-uncommitted Org edits.

(defun supertag-git-dirty-merge--base (root)
  "Write the shared base NOTE.ORG that both sides branch from."
  (supertag-git-test-write
   root "note.org"
   (concat "* Property Node\n:PROPERTIES:\n:ID: document-node\n:END:\n"
           "alpha line\n"
           "middle one\nmiddle two\nmiddle three\nmiddle four\n"
           "beta line\n")))

(ert-deftest supertag-git-dirty-merge-commits-saved-edits-before-merging ()
  "Saved-but-uncommitted Org edits are committed first, so the pull's merge
is a real three-way merge instead of the refusal that used to be silent."
  (supertag-git-test-with-vault
    (let ((supertag-git-sync--merge-refused-warned nil))
      (supertag-git-dirty-merge--base root)
      (supertag-git-test-commit root) (supertag-git-test-run root "push")
      (supertag-git-test-run peer "pull" "--no-edit")
      (supertag-git-sync-mode 1)
      ;; The peer moves one line and pushes it.
      (supertag-git-test-write
       peer "note.org"
       (concat "* Property Node\n:PROPERTIES:\n:ID: document-node\n:END:\n"
               "alpha peer\n"
               "middle one\nmiddle two\nmiddle three\nmiddle four\n"
               "beta line\n"))
      (supertag-git-test-commit peer) (supertag-git-test-run peer "push")
      ;; The user's edit to the other line is saved but not yet committed:
      ;; exactly the auto-commit debounce window.
      (supertag-git-test-write
       root "note.org"
       (concat "* Property Node\n:PROPERTIES:\n:ID: document-node\n:END:\n"
               "alpha line\n"
               "middle one\nmiddle two\nmiddle three\nmiddle four\n"
               "beta local\n"))
      (should (supertag-git-sync--owned-changes-p root))
      (supertag-git-sync--pull)
      (should-not supertag-git-sync--in-flight)
      (should-not supertag-git--conflicted-files)
      (should (equal "" (string-trim (supertag-git-test-run root "status" "--porcelain"))))
      (should (= 0 (supertag-git-sync--rev-count root "@{upstream}..HEAD")))
      (let ((head (supertag-git-test-run root "show" "HEAD:note.org")))
        (should (string-match-p "alpha peer" head))
        (should (string-match-p "beta local" head)))
      (supertag-document-test-drain))))

(ert-deftest supertag-git-dirty-merge-pauses-on-an-overlapping-edit ()
  "With the local edit committed first, overlapping edits reach the normal
conflict pause instead of a silent no-op."
  (supertag-git-test-with-vault
    (let ((supertag-git-sync--merge-refused-warned nil))
      (supertag-git-dirty-merge--base root)
      (supertag-git-test-commit root) (supertag-git-test-run root "push")
      (supertag-git-test-run peer "pull" "--no-edit")
      (supertag-git-sync-mode 1)
      (supertag-git-test-write
       peer "note.org"
       (concat "* Property Node\n:PROPERTIES:\n:ID: document-node\n:END:\n"
               "alpha peer\n"
               "middle one\nmiddle two\nmiddle three\nmiddle four\n"
               "beta line\n"))
      (supertag-git-test-commit peer) (supertag-git-test-run peer "push")
      (supertag-git-test-write
       root "note.org"
       (concat "* Property Node\n:PROPERTIES:\n:ID: document-node\n:END:\n"
               "alpha local\n"
               "middle one\nmiddle two\nmiddle three\nmiddle four\n"
               "beta line\n"))
      (supertag-git-sync--pull)
      (should supertag-git--conflicted-files)
      (should (member (file-truename file) supertag-git--conflicted-files))
      (should (supertag-git-sync--live-conflicted-org-files root))
      ;; The existing pause path, not a silent no-op: timers off, smerge on.
      (should-not supertag-git-sync--pull-timer)
      (should-not supertag-git-sync--commit-timer)
      (with-current-buffer (get-file-buffer file) (should smerge-mode))
      (should-not supertag-git-sync--in-flight))))

(ert-deftest supertag-git-dirty-merge-reports-a-refused-merge-once ()
  "A merge git refuses without unmerged paths is reported, once per episode,
and still leaves `supertag-git-sync--in-flight' cleared."
  (supertag-git-test-with-vault
    (let ((supertag-git-sync--merge-refused-warned nil))
      ;; A tracked non-Org file, dirty locally and changed upstream: outside
      ;; auto-commit scope, so it must not be committed and git refuses.
      (supertag-git-test-write root "notes.txt" "base\n")
      (supertag-git-test-run root "add" "--" "notes.txt")
      (supertag-git-test-run root "commit" "-m" "Tracked non-Org file")
      (supertag-git-test-run root "push")
      (supertag-git-test-run peer "pull" "--no-edit")
      (supertag-git-test-write peer "notes.txt" "peer\n")
      (supertag-git-test-run peer "add" "--" "notes.txt")
      (supertag-git-test-run peer "commit" "-m" "Peer non-Org edit")
      (supertag-git-test-run peer "push")
      (supertag-git-sync-mode 1)
      (supertag-git-test-write root "notes.txt" "local\n")
      (should-not (supertag-git-sync--owned-changes-p root))
      (let (messages)
        (cl-letf (((symbol-function 'message)
                   (lambda (fmt &rest args) (push (apply #'format fmt args) messages))))
          (supertag-git-sync--pull)
          (supertag-git-sync--pull))
        (should (= 1 (cl-count-if (lambda (m) (string-match-p "git merge refused" m))
                                  messages)))
        (should (= 1 (cl-count-if (lambda (m) (string-match-p "No local data was discarded" m))
                                  messages))))
      (should-not supertag-git-sync--in-flight)
      (should-not supertag-git--conflicted-files))))


(ert-deftest supertag-git-r4b-setup-and-clone-ignore-literal-directory ()
  (dolist (clone '(nil t))
    (supertag-git-test-with-vault
      (let* ((target (if clone (expand-file-name "clone/" tmp) root))
             (supertag-data-directory (expand-file-name "cache[ab]/" target))
             (supertag-sync-state-file (expand-file-name "sync-state.el" supertag-data-directory)))
        (when clone
          (supertag-load-store)
          (supertag-git-clone bare target))
        (dolist (name '("cachea/ordinary.org" "cacheb/ordinary.org" "cache[ab]/private.org"))
          (supertag-git-test-write target name "* Synthetic text\n"))
        (unless clone
          (cl-letf (((symbol-function 'read-string) (lambda (&rest _) "")))
            (supertag-git-setup)))
        (should (supertag-git--ok-p
                 (supertag-git--run target "check-ignore" "--" "cache[ab]/private.org")))
        (supertag-git-sync-mode 1)
        (supertag-git-sync-now)
        (dolist (name '("cachea/ordinary.org" "cacheb/ordinary.org"))
          (should (member name (supertag-git--tracked-files target)))
          (should (equal "* Synthetic text" (supertag-git-test-run bare "show" (concat "HEAD:" name)))))
        (should-not (member "cache[ab]/private.org" (supertag-git--tracked-files target)))))))

(ert-deftest supertag-git-r4b-dynamic-ignore-special-filenames ()
  (supertag-git-test-with-vault
    (let ((names '("back\\slash.org" "star*.org" "question?.org" "[ab].org"
                   "trailing.org " "#hash.org" "!bang.org")))
      (dolist (name names) (supertag-git-test-write root name "local"))
      (supertag-git--prepare-ignore root names)
      (dolist (name names)
        (should (supertag-git--ok-p (supertag-git--run root "check-ignore" "--" name))))
      (dolist (name '("backslash.org" "starX.org" "questionX.org" "a.org" "b.org" "trailing.org"))
        (should-not (supertag-git--ok-p (supertag-git--run root "check-ignore" "--" name)))))))

(ert-deftest supertag-git-r4b-unrepresentable-ignore-path-is-one-warning ()
  (supertag-git-test-with-vault
    (let (messages)
      (cl-letf (((symbol-function 'message)
                 (lambda (fmt &rest args) (push (apply #'format fmt args) messages))))
        (supertag-git--prepare-ignore root '("unsafe\n*.org" "unsafe\rname")))
      (should (= 2 (length messages))))
    (should-not (supertag-git--ok-p (supertag-git--run root "check-ignore" "--" "ordinary.org")))
    (with-temp-buffer
      (insert-file-contents (expand-file-name ".gitignore" root))
      (should-not (string-match-p "unsafe" (buffer-string))))))

(provide 'git-test)

;;; V2-VAULT-C: public local clone with independent fresh loading phases.
(defconst supertag-git-test--vc-program
  '(progn
     (require 'ert) (require 'cl-lib)
     (setq user-emacs-directory (file-name-as-directory vc-tmp)
           default-directory (file-name-as-directory vc-tmp)
           after-init-time nil load-prefer-newer t)
     (let* ((states '(supertag--config-guard-enabled supertag--config-guard-allow
                      supertag--config-guard--reverting supertag--config-guard-state))
            (seed (expand-file-name "seed/" vc-tmp))
            (bare (expand-file-name "local.git/" vc-tmp))
            (dest (expand-file-name "clone/" vc-tmp))
            (data (expand-file-name "data/" vc-tmp))
            (body "* VC local node\n:PROPERTIES:\n:ID: vc-clone-node\n:END:\nLocal only.\n")
            (calls 0) (capture-observer (lambda (&rest _) (cl-incf calls)))
            available)
       (dolist (s states) (should-not (boundp s)))
       (should-not (fboundp 'supertag-config-guard--capture))
       (when (eq vc-case 'template-first)
         (require (if vc-before 'supertag-services-template 'supertag-service-org))
         (princ (format "VC-GIT-TEMPLATE-PURE states=%S capture=%S\n"
                        (mapcar #'boundp states) (fboundp 'supertag-config-guard--capture)))
         (dolist (s states) (should-not (boundp s)))
         (should-not (featurep 'supertag))
         (should-not (featurep 'supertag-services-sync))
         (should-not (featurep 'supertag-core-persistence)))
       ;; Local-only configuration begins AFTER entry observation, no document fixture.
       (setq supertag-data-directory data
             supertag-db-file (expand-file-name "store.el" data)
             supertag-db-backup-directory (expand-file-name "backups/" data)
             supertag-sync-state-file (expand-file-name "sync-state.el" data)
             supertag-sync-directories-mode 'unified supertag-sync-directories nil
             supertag-active-sync-directory nil supertag-sync-auto-start nil
             supertag-vault-auto-switch nil supertag-vault-modeline-indicator nil
             supertag-tag-auto-enable nil org-id-locations-file (expand-file-name "ids" vc-tmp)
             org-id-track-globally nil)
       (when (eq vc-case 'main-preinit) (require 'supertag) (should-not supertag--initialized))
       (require 'supertag-git)
       (setq available (fboundp 'supertag-config-guard--capture))
       (princ (format "VC-GIT-ENTRY %S template=%S main=%S capture=%S states=%S owner=%S\n"
                      vc-case (featurep 'supertag-services-template) (featurep 'supertag)
                      available (mapcar #'boundp states)
                      (and available (symbol-file 'supertag-config-guard--capture 'defun))))
       (if (eq vc-case 'main-preinit) (should (featurep 'supertag)) (should-not (featurep 'supertag)))
       ;; Historical VC Git-only was light; current Node loads shared Org/Template.
       (if (and vc-before (eq vc-case 'git-only))
           (should-not (featurep 'supertag-services-template))
         (if vc-before
             (should (featurep 'supertag-services-template))
           (should (featurep 'supertag-service-org))
           (should-not (featurep 'supertag-services-template))))
       (should (eq available (or (eq vc-case 'main-preinit) (not vc-before))))
       (when available
         (should (equal (if vc-before "supertag.el" "supertag-vault.el")
                        (file-name-nondirectory (symbol-file 'supertag-config-guard--capture 'defun)))))
       ;; Record genuine Git-only dependency facts; branch execution below follows
       ;; the actual provider, rather than manufacturing one to attach advice.
       (when available (advice-add 'supertag-config-guard--capture :after capture-observer))
       (unwind-protect
           (progn
             (make-directory seed t) (make-directory bare t)
             (cl-labels ((git (dir &rest args)
                           (let ((result (apply #'supertag-git--run dir args)))
                             (princ (format "VC-LOCAL-GIT %S exit=%S\n" args (car result)))
                             (should (equal 0 (car result))) (cdr result))))
               (git seed "init" "-q" "-b" "main")
               (git bare "init" "-q" "--bare" "--initial-branch=main")
               (git seed "config" "commit.gpgsign" "false")
               (with-temp-file (expand-file-name "note.org" seed) (insert body))
               (git seed "add" "--" "note.org")
               (git seed "commit" "-m" "VC synthetic local seed")
               (git seed "remote" "add" "origin" bare)
               (git seed "push" "-u" "origin" "main"))
             (supertag-sync-load-state)
             (supertag-load-store)
             (let ((result (supertag-git-clone bare dest)))
               (princ (format "VC-CLONE-ACTUAL result=%S capture-count=%d state=%S\n"
                              result calls (and (boundp 'supertag--config-guard-state)
                                                supertag--config-guard-state)))
               (should (plist-get result :rebuilt))
               (should (equal (plist-get result :db-file) supertag-db-file))
               (should (file-exists-p supertag-db-file))
               (should-not (supertag-dirty-p))
               (should (equal (with-temp-buffer (insert-file-contents (expand-file-name "note.org" dest))
                                               (buffer-string)) body))
               (should (equal (file-truename (expand-file-name "note.org" dest))
                              (plist-get (supertag-node-get "vc-clone-node") :file)))
               (should (= calls (if available 1 0)))
               (when available
                 (should (equal supertag-sync-directories
                                (plist-get supertag--config-guard-state :sync-directories)))
                 (should (equal supertag-db-file (plist-get supertag--config-guard-state :db-file))))
               (let ((state (and (boundp 'supertag--config-guard-state) supertag--config-guard-state)))
                 (require 'supertag)
                 (should-not supertag--initialized)
                 (when available (should (eq state supertag--config-guard-state)))
                 (should (= calls (if available 1 0))))))
         (when available (advice-remove 'supertag-config-guard--capture capture-observer)))
       (princ (format "VC-GIT-DONE %S\n" vc-case)))))

(defun supertag-git-test--vc-child (case)
  "Run real local public clone CASE without warming it through document-fixture."
  (let* ((tmp (make-temp-file "supertag-vc-git-" t))
         (root (file-name-as-directory (or (getenv "SUPERTAG_VC_ROOT")
                                          (file-name-directory (locate-library "supertag-vault")))))
         (before (equal (getenv "SUPERTAG_VC_STAGE") "before"))
         (deps (split-string (or (getenv "SUPERTAG_DEPS_LOADPATH") "") path-separator t))
         (program (or (getenv "EMACS_BIN") (expand-file-name invocation-name invocation-directory)))
         (process-environment (copy-sequence process-environment))
         (script (expand-file-name "case.el" tmp))
         (evidence (getenv "SUPERTAG_VC_EVIDENCE")))
    (unwind-protect
        (progn
          ;; Pin the child cwd before HOME is repointed.
          (setq default-directory (file-truename default-directory))
          (setenv "HOME" tmp) (setenv "CFFIXED_USER_HOME" tmp)
          (setenv "GIT_CONFIG_GLOBAL" "/dev/null") (setenv "GIT_CONFIG_NOSYSTEM" "1")
          (setenv "GIT_TERMINAL_PROMPT" "0") (setenv "GIT_ALLOW_PROTOCOL" "file")
          (setenv "GIT_AUTHOR_NAME" "VC Test") (setenv "GIT_COMMITTER_NAME" "VC Test")
          (setenv "GIT_AUTHOR_EMAIL" "vc@example.invalid") (setenv "GIT_COMMITTER_EMAIL" "vc@example.invalid")
          (setenv "EMACSLOADPATH" (concat (mapconcat #'identity deps path-separator) path-separator))
          (with-temp-file script
            (insert ";;; -*- lexical-binding: t; -*-\n")
            (prin1 `(setq vc-root ,root vc-tmp ,tmp vc-before ,before vc-case ',case) (current-buffer))
            (terpri (current-buffer))
            (prin1 `(condition-case err
                        (unwind-protect ,supertag-git-test--vc-program
                          (dolist (s '(supertag-data-directory supertag-db-file supertag-db-backup-directory
                                       supertag-sync-state-file supertag-sync-directories supertag-active-sync-directory))
                            (remove-variable-watcher s 'supertag-config-guard--watch))
                          (setq emacs-startup-hook nil kill-emacs-hook nil org-mode-hook nil enable-theme-functions nil)
                          (mapc #'cancel-timer (append timer-list timer-idle-list)))
                      (error (princ (format "VC-GIT-ERROR %S\n" err)) (kill-emacs 1))) (current-buffer)))
          (with-temp-buffer
            (let ((status (apply #'call-process program nil t nil
                                 (append '("-Q" "--batch")
                                         (apply #'append (mapcar (lambda (d) (list "-L" d)) deps))
                                         (list "-L" root "-l" script)))))
              (when evidence
                (make-directory evidence t)
                (let ((base (expand-file-name (format "git-%s" case) evidence)))
                  (copy-file script (concat base ".el") t)
                  (write-region (point-min) (point-max) (concat base ".log") nil 'silent)
                  (with-temp-file (concat base ".exit") (insert (format "%s\n" status)))))
              (princ (buffer-string)) (should (equal 0 status))
              (should (string-match-p (format "VC-GIT-DONE %s" case) (buffer-string))))))
      (delete-directory tmp t))))

(ert-deftest supertag-git-vc-git-only () (supertag-git-test--vc-child 'git-only))
(ert-deftest supertag-git-vc-template-first () (supertag-git-test--vc-child 'template-first))
(ert-deftest supertag-git-vc-main-preinit () (supertag-git-test--vc-child 'main-preinit))

;;; Portable metadata travels with Org, never the machine-local Store.

(defun supertag-git-test--tag (id name &optional parents)
  "Create a deterministic test tag."
  (supertag-tag-create (list :id id :name name :extends parents)))

(defun supertag-git-test--metadata-commit (root)
  "Commit an exported metadata snapshot in ROOT."
  (supertag-git-test-run root "add" "--" supertag-git-metadata-file)
  (supertag-git-test-run root "commit" "-m" "Portable metadata edit"))

(ert-deftest supertag-git-metadata-roundtrip-and-private-boundary ()
  (supertag-git-test-with-vault
    (supertag-git-test--tag "parent" "project")
    (supertag-git-test--tag "child" "active" '("parent"))
    (let* ((tag (supertag-tag-get "child"))
           (rule (supertag-automation-create
                  '(:name "Portable" :trigger :manual
                    :actions ((:action :add-tag :params (:tag "child")))))))
      (supertag-store-put-entity :tags "child" (plist-put (copy-tree tag) :file "/private/local.org"))
      (supertag-git-metadata-reconcile root t)
      (let ((text (supertag-git-test--disk (expand-file-name supertag-git-metadata-file root))))
        (should-not (string-match-p "private/local\\|document-node\\|created-at\\|modified-at" text))
        (should (string-match-p "child" text))
        (supertag-git-metadata-reconcile root t)
        (should (equal text (supertag-git-test--disk (expand-file-name supertag-git-metadata-file root)))))
      (let ((supertag--store nil))
        (supertag--ensure-store)
        (supertag-git-metadata-reconcile root)
        (should (equal '("parent") (plist-get (supertag-tag-get "child") :extends)))
        (should (equal (plist-get tag :aliases) (plist-get (supertag-tag-get "child") :aliases)))
        (should (equal (plist-get rule :actions)
                       (plist-get (supertag-automation-get (plist-get rule :id)) :actions)))
        (should (= 0 (hash-table-count (supertag-store-get-collection :nodes))))))))

(ert-deftest supertag-git-metadata-two-stores-add-edit-delete ()
  (supertag-git-test-with-vault
    (supertag-git-test--tag "portable" "first")
    (supertag-git-metadata-reconcile root t)
    (supertag-git-test--metadata-commit root)
    (supertag-git-test-run root "push")
    (let ((store-a supertag--store) store-b)
      (supertag-git-test-run peer "pull" "--ff-only")
      (let ((supertag--store nil))
        (supertag--ensure-store)
        (supertag-git-metadata-reconcile peer)
        (should (equal "first" (plist-get (supertag-tag-get "portable") :name)))
        (supertag-store-put-entity :tags "portable"
                                   (plist-put (copy-tree (supertag-tag-get "portable")) :name "second"))
        (supertag-git-metadata-reconcile peer t)
        (setq store-b supertag--store))
      (supertag-git-test--metadata-commit peer)
      (supertag-git-test-run peer "push")
      (supertag-git-sync-mode 1)
      (should (supertag-git-sync-now))
      (should (equal "second" (plist-get (supertag-tag-get "portable") :name)))
      (should (eq store-a supertag--store))
      (should (supertag-node-get "document-node"))
      (let ((supertag--store store-b))
        (supertag-store-remove-entity :tags "portable")
        (supertag-git-metadata-reconcile peer t))
      (supertag-git-test--metadata-commit peer)
      (supertag-git-test-run peer "push")
      (should (supertag-git-sync-now))
      (should-not (supertag-tag-get "portable"))
      (should (supertag-node-get "document-node")))))

(ert-deftest supertag-git-metadata-only-edit-debounces-and-pushes ()
  (supertag-git-test-with-vault
    (supertag-git-sync-mode 1)
    (supertag-git-test--tag "metadata-only" "portable")
    (should (timerp supertag-git-sync--commit-timer))
    (should (supertag-git-sync--pending-p))
    (supertag-git-sync-now)
    (should-not supertag-git-sync--metadata-error)
    (should (member supertag-git-metadata-file (supertag-git--tracked-files root)))
    (supertag-git-test-run peer "pull" "--ff-only")
    (should (equal (supertag-git-metadata-read root) (supertag-git-metadata-read peer)))
    (should-not (supertag-git-metadata-pending-p root))))

(ert-deftest supertag-git-metadata-async-edits-are-not-overwritten ()
  (supertag-git-test-with-vault
    (supertag-git-test--tag "existing" "old")
    (supertag-git-metadata-reconcile root t)
    (let* ((base (supertag-git-metadata-read root))
           (remote (copy-tree base)))
      (setf (plist-get (nth 2 (car remote)) :name) "remote")
      (supertag-git-metadata--write root remote)
      ;; Another entity changed in memory while fetch/merge was in flight.
      (supertag-git-test--tag "concurrent" "local")
      (supertag-git-metadata-reconcile root)
      (should (equal "remote" (plist-get (supertag-tag-get "existing") :name)))
      (should (supertag-tag-get "concurrent"))
      (should (supertag-git-metadata-pending-p root))
      (supertag-git-metadata-reconcile root t)
      (should (= 2 (length (supertag-git-metadata-read root)))))))

(ert-deftest supertag-git-metadata-conflict-is-atomic-and-retryable ()
  (supertag-git-test-with-vault
    (supertag-git-test--tag "same" "original")
    (supertag-git-metadata-reconcile root t)
    (let ((remote (copy-tree (supertag-git-metadata-read root))))
      (setf (plist-get (nth 2 (car remote)) :name) "remote")
      (supertag-git-metadata--write root remote)
      (supertag-store-put-entity :tags "same"
                                 (plist-put (copy-tree (supertag-tag-get "same")) :name "local"))
      (let ((before (supertag-git-metadata-snapshot))
            (base (copy-tree (supertag-git-metadata--base root)))
            (disk (supertag-git-test--disk (expand-file-name supertag-git-metadata-file root))))
        (should-not (supertag-git-sync--metadata-prepare root t))
        (should supertag-git-sync--metadata-error)
        (should (equal before (supertag-git-metadata-snapshot)))
        (should (equal base (supertag-git-metadata--base root)))
        (should (equal disk (supertag-git-test--disk (expand-file-name supertag-git-metadata-file root))))
        ;; User explicitly reconciles the file with the retained local value.
        (supertag-git-metadata--write root before)
        (should (supertag-git-sync--metadata-prepare root t))
        (should-not supertag-git-sync--metadata-error)))))

(ert-deftest supertag-git-metadata-invalid-file-and-symlink-refused ()
  (supertag-git-test-with-vault
    (supertag-git-test--tag "keep" "keep")
    (dolist (text '("(:supertag-metadata 99)" "(:supertag-metadata 1) (message \"not data\")"
                    "#.(error \"must not execute\")"
                    "(:supertag-metadata 1 (:nodes \"x\" (:id \"x\")))"
                    "(:supertag-metadata 1 (:tags \"x\" (:id \"x\" :name \"x\" :extends (\"missing\"))))"
                    "<<<<<<< ours\n=======\n>>>>>>> theirs\n"))
      (supertag-git-test-write root supertag-git-metadata-file text)
      (should-error (supertag-git-metadata-reconcile root t))
      (should (supertag-tag-get "keep"))
      (should (equal text (supertag-git-test--disk (expand-file-name supertag-git-metadata-file root)))))
    (let ((path (expand-file-name supertag-git-metadata-file root))
          (target (expand-file-name "outside" tmp)))
      (delete-file path)
      (with-temp-file target (insert "untouched"))
      (make-symbolic-link target path)
      (should-error (supertag-git-metadata-reconcile root t))
      (should (equal "untouched" (supertag-git-test--disk target))))))

(ert-deftest supertag-git-metadata-clone-imports-before-org-projection ()
  (supertag-git-test-with-vault
    (supertag-git-test--tag "stable-tag-id" "portable")
    (supertag-git-test-write root "tagged.org" "* Tagged #portable\n:PROPERTIES:\n:ID: tagged\n:END:\n")
    (supertag-git-metadata-reconcile root t)
    (supertag-git-test--metadata-commit root)
    (supertag-git-test-commit root)
    (supertag-git-test-run root "push")
    (let ((supertag--store nil) (dest (expand-file-name "new-metadata/" tmp)))
      (supertag-load-store)
      (supertag-git-clone bare dest)
      (should (supertag-tag-get "stable-tag-id"))
      (should (member "stable-tag-id" (plist-get (supertag-node-get "tagged") :tags)))
      (should (equal "portable" (plist-get (supertag-tag-get "stable-tag-id") :name))))))

(ert-deftest supertag-git-metadata-real-conflict-resumes-with-file-choice ()
  (supertag-git-test-with-vault
    (supertag-git-test--tag "same-id" "original")
    (supertag-git-metadata-reconcile root t)
    (supertag-git-test--metadata-commit root)
    (supertag-git-test-run root "push")
    (supertag-git-test-run peer "pull" "--ff-only")
    (let ((remote (copy-tree (supertag-git-metadata-read peer))))
      (setf (plist-get (nth 2 (car remote)) :name) "remote")
      (supertag-git-metadata--write peer remote)
      (supertag-git-test--metadata-commit peer)
      (supertag-git-test-run peer "push")
      (supertag-git-sync-mode 1)
      (supertag-store-put-entity :tags "same-id"
                                 (plist-put (copy-tree (supertag-tag-get "same-id")) :name "local"))
      (supertag-git-sync-now)
      (should (member supertag-git-metadata-file (supertag-git-sync--unmerged-paths root)))
      (should (equal "local" (plist-get (supertag-tag-get "same-id") :name)))
      (should supertag-git--conflicted-files)
      ;; The metadata conflict also blocks projection of otherwise clean Org.
      (should-not (supertag-git-sync--skip-conflicted-file-advice
                   (lambda (&rest _) (ert-fail "Projected with unresolved tag identities")) file))
      ;; Resolve explicitly to the remote version, without a concurrent DB edit.
      (supertag-git-metadata--write root remote)
      (supertag-git-sync-now)
      (should-not (supertag-git-sync--unmerged-paths root))
      (should-not supertag-git--conflicted-files)
      (should (equal "remote" (plist-get (supertag-tag-get "same-id") :name)))
      (should-not (member (expand-file-name supertag-git-metadata-file root) supertag-async--queue)))))

(ert-deftest supertag-git-metadata-baseline-survives-store-reload ()
  (supertag-git-test-with-vault
    (supertag-load-store)
    (supertag-git-test--tag "persisted" "persisted")
    (supertag-automation-create
     '(:name "Persisted rule" :trigger :manual
       :actions ((:params (:value "ready" :property "STATUS") :action :update-property))))
    (supertag-git-metadata-reconcile root t)
    (supertag-save-store)
    (should-not (supertag-dirty-p))
    (setq supertag--store nil)
    (supertag-load-store)
    (should-not (supertag-git-metadata-pending-p root))
    (should (supertag-git-metadata--base root))
    ;; A remote deletion is not mistaken for first contact after restart.
    (supertag-git-metadata--write root nil)
    (supertag-git-metadata-reconcile root)
    (should-not (supertag-tag-get "persisted"))))

(ert-deftest supertag-git-metadata-invalid-merge-never-retries-push ()
  (supertag-git-test-with-vault
    (supertag-git-metadata-reconcile root t)
    (supertag-git-test--metadata-commit root)
    (supertag-git-test-run root "push")
    (supertag-git-test-run peer "pull" "--ff-only")
    (supertag-git-test-write peer supertag-git-metadata-file "(:supertag-metadata 99)\n")
    (supertag-git-test--metadata-commit peer)
    (supertag-git-test-run peer "push")
    (supertag-git-sync-mode 1)
    (supertag-git-test-write root "local.org" "* Saved local work\n")
    (let ((run (symbol-function 'supertag-git-sync--run-git)) (pushes 0))
      (cl-letf (((symbol-function 'supertag-git-sync--run-git)
                 (lambda (dir args callback)
                   (when (equal args '("push")) (cl-incf pushes))
                   (funcall run dir args callback))))
        (supertag-git-sync-now))
      (should (= 1 pushes))
      (should supertag-git-sync--metadata-error)
      (should (supertag-git-sync--pending-p))
      (should-not supertag-git-sync--in-flight)
      (should (supertag-node-get "document-node")))))

(ert-deftest supertag-git-metadata-ignored-and-unsaved-files-refuse-export ()
  (supertag-git-test-with-vault
    (supertag-git-test--tag "private" "private")
    (supertag-git-test-write root ".gitignore" (concat supertag-git-metadata-file "\n"))
    (should-not (supertag-git-sync--metadata-prepare root t))
    (should-not (supertag-git-metadata--base root))
    (supertag-git-test-write root ".gitignore" "")
    (should (supertag-git-sync--metadata-prepare root t))
    (let* ((path (expand-file-name supertag-git-metadata-file root))
           (disk (supertag-git-test--disk path))
           (buffer (find-file-noselect path)))
      (with-current-buffer buffer (goto-char (point-max)) (insert "draft"))
      (should-error (supertag-git-metadata-reconcile root t))
      (should (buffer-modified-p buffer))
      (should (equal disk (supertag-git-test--disk path))))))

(ert-deftest supertag-git-metadata-tag-import-does-not-reset-rule-runtime ()
  (supertag-git-test-with-vault
    (supertag-git-test--tag "tag" "old")
    (supertag-store-put-entity
     :automations "scheduled"
     '(:id "scheduled" :name "Scheduled" :trigger :on-schedule
       :schedule (:time "10:00") :enabled nil
       :actions ((:action :call-function :params (:function ignore)))))
    (supertag-git-metadata-reconcile root t)
    (let ((remote (copy-tree (supertag-git-metadata-read root))))
      (setf (plist-get (nth 2 (cl-find :tags remote :key #'car)) :name) "new")
      (supertag-git-metadata--write root remote)
      (cl-letf (((symbol-function 'supertag-automation--register-scheduled-rule)
                 (lambda (&rest _) (ert-fail "Reset schedule on unrelated Tag import")))
                ((symbol-function 'supertag-automation--deregister-scheduled-rule)
                 (lambda (&rest _) (ert-fail "Removed schedule on unrelated Tag import")))
                ((symbol-function 'supertag-rule-execute)
                 (lambda (&rest _) (ert-fail "Import executed automation"))))
        (supertag-git-metadata-reconcile root))
      (should (equal "new" (plist-get (supertag-tag-get "tag") :name))))))

(ert-deftest supertag-git-metadata-legacy-field-rules-roundtrip-unchanged ()
  (supertag-git-test-with-vault
    (dolist (trigger '(:on-field-change ":on-field-change" :on-change))
      (let* ((id (format "legacy-%s-%s" (type-of trigger) trigger))
             (rule (list :id id :name id :trigger trigger :enabled t
                         :condition '(field-equals "status" "old")
                         :actions '((:action :case :params
                                     (:branches ((:default t :actions
                                                  ((:action :update-field
                                                    :params (:field "status" :value "new")))))))))))
        ;; Existing persisted data, not creation of a new V2 rule.
        (supertag-store-put-entity :automations id rule)))
    (let ((before (supertag-git-metadata-snapshot)))
      (cl-letf (((symbol-function 'supertag-rule-execute)
                 (lambda (&rest _) (ert-fail "Import ran a legacy rule"))))
        (supertag-git-metadata-reconcile root t)
        (should (equal before (supertag-git-metadata-snapshot)))
        (should (equal before (supertag-git-metadata-read root)))
        (let ((supertag--store nil))
          (supertag--ensure-store)
          (supertag-git-metadata-reconcile root)
          (should (equal before (supertag-git-metadata-snapshot))))))))

(ert-deftest supertag-git-metadata-if-missing-roundtrip ()
  "The `:if-missing' action parameter survives export and import."
  (supertag-git-test-with-vault
    (supertag-automation-create
     '(:name "book default status"
       :trigger (:on-tag-added "book")
       :actions ((:action :update-property
                  :params (:property :status :value "unread" :if-missing t)))))
    (let ((before (supertag-git-metadata-snapshot)))
      (supertag-git-metadata-reconcile root t)
      (should (equal before (supertag-git-metadata-read root)))
      (let ((supertag--store nil))
        (supertag--ensure-store)
        (supertag-git-metadata-reconcile root)
        (let ((rule (supertag-automation-get "auto-book-default-status")))
          (should rule)
          (should (eq t (plist-get
                         (plist-get (car (plist-get rule :actions)) :params)
                         :if-missing))))))))

(ert-deftest supertag-git-metadata-unknown-rules-still-refused-with-id ()
  (supertag-git-test-with-vault
    (dolist (rule '((:id "bad-trigger" :name "Bad trigger" :trigger :typo
                    :actions ((:action :add-tag :params (:tag "x"))))
                   (:id "bad-action" :name "Bad action" :trigger :on-field-change
                    :actions ((:action :typo)))))
      (let ((error (should-error (supertag-git-metadata--validate-automation rule))))
        (should (string-match-p (plist-get rule :id) (error-message-string error)))))
    (should-error
     (supertag-automation-create
      '(:name "Still retired" :trigger :on-field-change
        :actions ((:action :update-field :params (:field "x" :value "y"))))))))

;;; Summary panels: one more owned file type, NAME.org.summary

(ert-deftest supertag-git-summary-panel-is-owned-text ()
  "A summary panel is staged, scheduled and committed like a note."
  (supertag-git-test-with-vault
    (let ((panel (expand-file-name "summaries/board.org.summary" root)))
      (dolist (path '("summaries/board.org.summary"
                      "summaries/components/week-heat.org.summary"))
        (should (supertag-git-sync--auto-commit-path-p root path)))
      (dolist (path '("summaries/board.summary" "summaries/board.org.summary~"
                      "summaries/.#board.org.summary" "summaries/board.data"))
        (should-not (supertag-git-sync--auto-commit-path-p root path)))
      (supertag-git-sync-mode 1)
      (supertag-git-test-write root "summaries/board.org.summary" "(:format 1)\n")
      (supertag-git-test-write root "credentials.txt" "synthetic only")
      ;; Code writes a panel, so no save hook sees it; its writer says so.
      (when (timerp supertag-git-sync--commit-timer)
        (cancel-timer supertag-git-sync--commit-timer))
      (setq supertag-git-sync--commit-timer nil)
      (should-not (supertag-git-sync-file-written
                   (expand-file-name "credentials.txt" root)))
      (should-not (supertag-git-sync-file-written
                   (expand-file-name "outside.org.summary" tmp)))
      (should-not supertag-git-sync--commit-timer)
      (should (supertag-git-sync-file-written panel))
      (should (timerp supertag-git-sync--commit-timer))
      ;; The index-scope guard accepts a staged panel and nothing else new.
      (supertag-git-test-run root "add" "summaries/board.org.summary")
      (supertag-git--assert-index-scope root)
      (supertag-git-test-run root "add" "credentials.txt")
      (should-error (supertag-git--assert-index-scope root) :type 'user-error)
      (supertag-git-test-run root "reset" "--" "credentials.txt")
      (supertag-git-sync-mode -1)
      (should (member "summaries/board.org.summary"
                      (supertag-git--tracked-files root)))
      (should-not (member "credentials.txt" (supertag-git--tracked-files root))))))

(ert-deftest supertag-git-summary-panel-is-not-parsed-as-notes ()
  "The Org scan never reads a summary panel, whatever it contains."
  (supertag-git-test-with-vault
    (supertag-git-test-write
     root "summaries/fake.org.summary"
     "* Heading\n:PROPERTIES:\n:ID: summary-fake-node\n:END:\n")
    (should (eq 'complete (plist-get (supertag-reindex-org) :status)))
    (should-not (supertag-node-get "summary-fake-node"))
    (should (supertag-node-get "stable"))))

(ert-deftest supertag-git-conflicted-summary-panel-pauses-and-resumes ()
  "A panel changed on both machines is resolved like a conflicted note."
  (supertag-git-test-with-vault
    (let ((panel (expand-file-name "summaries/board.org.summary" root)))
      (supertag-git-sync-mode 1)
      (supertag-git-test-write root "summaries/board.org.summary"
                               "(:format 1 :code \"local\")\n")
      (supertag-git-test-run root "add" "summaries/board.org.summary")
      (supertag-git-test-run root "commit" "-m" "Local panel")
      (supertag-git-test-write peer "summaries/board.org.summary"
                               "(:format 1 :code \"remote\")\n")
      (supertag-git-test-run peer "add" "summaries/board.org.summary")
      (supertag-git-test-run peer "commit" "-m" "Remote panel")
      (supertag-git-test-run peer "push")
      (supertag-git-sync--schedule-commit)
      (supertag-git-sync-now)
      (should (member (file-truename panel) supertag-git--conflicted-files))
      (should (string-match-p "^<<<<<<< " (supertag-document-test-disk panel)))
      (with-current-buffer (get-file-buffer panel)
        (should smerge-mode)
        (erase-buffer)
        (insert "(:format 1 :code \"local\")\n")
        (save-buffer))
      (should (supertag-git-sync-now))
      (should-not supertag-git--conflicted-files)
      (should-not (supertag-git-sync--unmerged-paths root))
      (should (= 0 (supertag-git-sync--rev-count root "@{upstream}..HEAD"))))))

(defun supertag-git-test-fake-git (dir)
  "Write a fake git in DIR that prints its Git environment.
Its `fetch' never returns, like a fetch on a dead connection."
  (let ((git (expand-file-name "fake-git" dir)))
    (with-temp-file git
      (insert "#!/bin/sh\n"
              "echo \"$GIT_TERMINAL_PROMPT $GIT_HTTP_LOW_SPEED_LIMIT $GIT_HTTP_LOW_SPEED_TIME\"\n"
              "[ \"$3\" = fetch ] && exec sleep 30\n"
              "exit 0\n"))
    (set-file-modes git #o755)
    git))

(defun supertag-git-test-run-async (dir args)
  "Run ARGS through the async runner in DIR; return the callback's result."
  (let ((result nil) (deadline (+ (float-time) 10)))
    (supertag-git-sync--run-git dir args (lambda (r) (setq result r)))
    (while (and (not result) (< (float-time) deadline))
      (accept-process-output nil 0.05))
    result))

(ert-deftest supertag-git-hung-command-is-killed-and-reported ()
  (let* ((dir (make-temp-file "supertag-git-timeout" t))
         (git (supertag-git-test-fake-git dir))
         (supertag-git-sync--synchronous nil)
         (supertag-git-sync-process-timeout 1)
         (start (float-time)))
    (unwind-protect
        (cl-letf (((symbol-function 'supertag-git--executable) (lambda () git)))
          (let ((result (supertag-git-test-run-async dir '("fetch"))))
            (should result)
            (should (< (- (float-time) start) 5))
            (should-not (supertag-git--ok-p result))
            (should (string-match-p "git fetch timed out after 1 seconds" (cdr result))))
          ;; A command that finishes in time is untouched, and leaves no timer.
          (let ((timers (length timer-list))
                (result (supertag-git-test-run-async dir '("push"))))
            (should (supertag-git--ok-p result))
            (should-not (string-match-p "timed out" (cdr result)))
            (should (= timers (length timer-list)))))
      (delete-directory dir t))))

(ert-deftest supertag-git-commands-never-prompt-and-abort-stalled-http ()
  (let* ((dir (make-temp-file "supertag-git-env" t))
         (git (supertag-git-test-fake-git dir))
         (supertag-git-sync--synchronous nil)
         (process-environment
          (cons "GIT_HTTP_LOW_SPEED_TIME=99"
                (cl-remove-if
                 (lambda (entry)
                   (string-match-p "\\`GIT_\\(TERMINAL_PROMPT\\|HTTP_LOW_SPEED_\\)" entry))
                 process-environment))))
    (unwind-protect
        (cl-letf (((symbol-function 'supertag-git--executable) (lambda () git)))
          (should (equal "0 1000 99\n" (cdr (supertag-git-test-run-async dir '("push")))))
          (should (equal "0 1000 99" (cdr (supertag-git--run dir "push")))))
      (delete-directory dir t))))

(ert-deftest supertag-git-auth-failure-says-how-to-sign-in ()
  (let* ((root (make-temp-file "supertag-git-auth" t)) (messages nil)
         (supertag-git-sync--offline-warned nil)
         (supertag-git-sync--vault-root nil)
         (supertag-git-sync--pending-push-count 1))
    (unwind-protect
        (cl-letf (((symbol-function 'message)
                   (lambda (fmt &rest args) (push (apply #'format fmt args) messages)))
                  ((symbol-function 'supertag-git-sync--owned-changes-p) #'ignore))
          (supertag-git--run root "init" "-q")
          (supertag-git--run root "remote" "add" "origin" "git@github.com:someone/notes.git")
          (supertag-git-sync--note-offline
           "push" root
           '(128 . "git@github.com: Permission denied (publickey).\nfatal: Could not read from remote repository.\n\nPlease make sure you have the correct access rights\n"))
          (should (string-match-p "git@github.com:someone/notes.git refused this machine's SSH key"
                                  (car messages)))
          (should (string-match-p "ssh -T git@github.com" (car messages)))
          (should (string-match-p "pending commits: 1" (car messages)))
          (should-not (string-match-p "Automatic retry" (car messages)))
          ;; Reported once per episode, like any other failure.
          (let ((count (length messages)))
            (supertag-git-sync--note-offline "fetch" root '(128 . "Permission denied (publickey)"))
            (should (= count (length messages))))
          ;; An HTTPS origin gets the gh sign-in hint.
          (setq supertag-git-sync--offline-warned nil)
          (supertag-git--run root "remote" "set-url" "origin" "https://github.com/someone/notes")
          (supertag-git-sync--note-offline
           "fetch" root
           '(128 . "fatal: could not read Username for 'https://github.com': terminal prompts disabled\n"))
          (should (string-match-p "refused this machine's HTTPS login.*gh auth login" (car messages)))
          ;; A network failure is still reported as offline.
          (setq supertag-git-sync--offline-warned nil)
          (supertag-git-sync--note-offline
           "fetch" root
           '(128 . "fatal: unable to access 'https://github.com/someone/notes/': Could not resolve host: github.com\n"))
          (should (string-match-p "Automatic retry remains enabled" (car messages)))
          (should-not (string-match-p "refused" (car messages))))
      (delete-directory root t))))
