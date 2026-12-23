;;; view-walk-test.el --- The semantic trail's state, filters and geometry -*- lexical-binding: t; -*-

;; A walk is one state and a text rendering of it that grows to the right.
;; The state, the scene and the layout need no frame, so what this file
;; asserts is what the buffer draws.

(require 'ert)
(require 'cl-lib)
(when load-file-name
  (add-to-list 'load-path (expand-file-name ".." (file-name-directory load-file-name))))
(require 'supertag-core-store)
(require 'supertag-view-walk)

;; The similarity module is optional; the walk only needs these bindings.
(defvar supertag-semantic--vectors nil)
(defvar supertag-semantic-enabled nil)
(defvar supertag-semantic-model nil)

(defun supertag-view-walk-test--vector (score)
  "Return a one-byte int8 vector whose value is SCORE."
  (let ((bytes (string-make-unibyte (make-string 4 128))))
    (aset bytes 0 (+ 128 (round (* 100 score))))
    bytes))

(defun supertag-view-walk-test--node (store id title tags &optional content)
  "Put ID with TITLE, TAGS and CONTENT into STORE's :nodes."
  (puthash id (list :id id :title title :tags tags :content (or content "body"))
           (plist-get store :nodes))
  (plist-get store :nodes))

(defmacro supertag-view-walk-test--vault (&rest body)
  "Run BODY over a toy vault with vectors, stubbing the Store and the model.
The vault: ROOT with five neighbours, two of them sharing a tag, and a
sixth that the candidate cap drops."
  (declare (indent 0))
  `(let ((store (list :nodes (make-hash-table :test 'equal)))
         (vectors (make-hash-table :test 'equal))
         (queued nil)
         (supertag-view-walk-candidates 5)
         (supertag-view-walk-per-tag 2)
         (supertag-view-walk-include-archived nil))
     (cl-labels
         ((node (id title tags &optional content)
            (supertag-view-walk-test--node store id title tags content))
          (vector (id score)
            (puthash id (cons (plist-get (gethash id (plist-get store :nodes)) :title)
                              (supertag-view-walk-test--vector score))
                     vectors)))
       (node "root" "Root note" '("a"))
       (node "n1" "First neighbour" '("a"))
       (node "n2" "Second neighbour" '("a"))
       (node "n3" "Third neighbour" '("b"))
       (node "n4" "Fourth neighbour" '("c"))
       (node "n5" "Fifth neighbour" '("d"))
       (node "n6" "Sixth neighbour" '("e"))
       (node "archived" "Archived neighbour" '("z"))
       (node "empty" "   " '("z") "")
       (puthash "archived" (plist-put (gethash "archived" (plist-get store :nodes))
                                      :archived t)
                (plist-get store :nodes))
       (dolist (pair '(("root" . 1.0) ("n1" . 0.95) ("n2" . 0.9) ("n3" . 0.85)
                       ("n4" . 0.8) ("n5" . 0.75) ("n6" . 0.7)
                       ("archived" . 0.99) ("empty" . 0.98)))
         (vector (car pair) (cdr pair)))
       (cl-letf (((symbol-function 'supertag-store-get-collection)
                  (lambda (_collection) (plist-get store :nodes)))
                 ((symbol-function 'supertag-semantic--score)
                  (lambda (a b) (* (aref a 0) (aref b 0))))
                 ((symbol-function 'supertag-semantic--hash)
                  (lambda (node) (plist-get node :title)))
                 ((symbol-function 'supertag-node-archived-p)
                  (lambda (node) (plist-get node :archived)))
                 ;; The real one observes the context and would reload (and so
                 ;; clear) the vectors this harness binds.
                 ((symbol-function 'supertag-semantic--ensure) #'ignore)
                 ;; A note without a usable vector is queued for embedding;
                 ;; record it instead of starting a real round.
                 ((symbol-function 'supertag-semantic--queue)
                  (lambda (id) (push id queued)))
                 ((symbol-function 'supertag-semantic--schedule) #'ignore))
         (let ((supertag-semantic--vectors vectors)
               (supertag-semantic--paused nil)
               (supertag-semantic--error nil)
               (supertag-semantic-enabled t)
               (supertag-semantic-model "stub"))
           ,@body)))))

(ert-deftest supertag-view-walk-expansion-offers-capped-neighbours ()
  "One expansion returns the five closest, two per tag at most."
  (supertag-view-walk-test--vault
    (let* ((state (supertag-view-walk-expand-in (supertag-view-walk-state "root") "root"))
           (children (gethash "root" (plist-get state :edges))))
      ;; `archived' outscores everything and is left out; `empty' never scores;
      ;; the sixth neighbour does not fit; the tag cap keeps n1 and n2 only.
      (should (equal '("n1" "n2" "n3" "n4" "n5") children))
      (should-not (memq "archived" children))
      (should-not (memq "empty" children))
      (should-not (memq "n6" children))
      (should (equal '(strong related related related exploratory)
                     (mapcar (lambda (id)
                               (plist-get (supertag-view-walk--entry state id) :band))
                             children))))))

(ert-deftest supertag-view-walk-path-is-never-a-neighbour ()
  "A node on the route is not offered again."
  (supertag-view-walk-test--vault
    (let* ((state (supertag-view-walk-expand-in (supertag-view-walk-state "root") "root"))
           (state (supertag-view-walk-expand-in state "n1")))
      (should-not (memq "root" (gethash "n1" (plist-get state :edges))))
      (should (equal '("root" "n1") (supertag-view-walk--path state "n1"))))))

(ert-deftest supertag-view-walk-collapse-keeps-the-branch ()
  "Collapsing hides a branch; expanding it again restores the same rows."
  (supertag-view-walk-test--vault
    (let* ((state (supertag-view-walk-expand-in (supertag-view-walk-state "root") "root"))
           (visible (supertag-view-walk--pre-order state))
           (collapsed (supertag-view-walk-collapse-in state "root")))
      (should (= 6 (length visible)))
      (should (equal '("root") (supertag-view-walk--pre-order collapsed)))
      ;; The expansion is remembered: expanding again reuses the cache.
      (should (equal (length visible)
                     (length (supertag-view-walk--pre-order
                              (supertag-view-walk-expand-in collapsed "root"))))))))

(ert-deftest supertag-view-walk-scene-gives-each-node-its-own-row ()
  "No two visible nodes share a row, and a parent centres on its children."
  (supertag-view-walk-test--vault
    (let* ((state (supertag-view-walk-expand-in (supertag-view-walk-state "root") "root"))
           (state (supertag-view-walk-expand-in state "n3"))
           (scene (supertag-view-walk-scene state 10))
           (rows (plist-get scene :rows))
           (ys (mapcar (lambda (row) (plist-get row :y)) rows)))
      (should (= (length ys) (length (delete-dups (copy-sequence ys)))))
      (let ((parent (seq-find (lambda (row) (equal "root" (plist-get row :id))) rows))
            (children (seq-filter (lambda (row) (= 1 (plist-get row :depth))) rows)))
        ;; The parent sits above every child, and children are one column right.
        (should (< (plist-get parent :y)
                   (apply #'min (mapcar (lambda (row) (plist-get row :y)) children))))
        (should (cl-every (lambda (row) (= 10 (plist-get row :x))) children)))
      ;; Every child row that has children is itself one column further.
      (let ((deep (seq-find (lambda (row) (= 2 (plist-get row :depth))) rows)))
        (should (= 20 (plist-get deep :x)))))))

(ert-deftest supertag-view-walk-rows-name-the-branch-corner ()
  "The text renderer marks the last child with a corner, the root with none."
  (supertag-view-walk-test--vault
    (let* ((state (supertag-view-walk-expand-in (supertag-view-walk-state "root") "root"))
           (rows (supertag-view-walk-rows state)))
      (should (equal '(0 "root" "Root note" nil nil) (car rows)))
      (should (equal "├─" (nth 4 (nth 1 rows))))
      (should (equal "└─" (nth 4 (nth 5 rows)))))))

(ert-deftest supertag-view-walk-route-is-the-path-not-the-tree ()
  "The route to a node is its ancestors, in order."
  (supertag-view-walk-test--vault
    (let* ((state (supertag-view-walk-expand-in (supertag-view-walk-state "root") "root"))
           (state (supertag-view-walk-expand-in state "n3")))
      (should (equal '(("root" "Root note") ("n3" "Third neighbour"))
                     (supertag-view-walk-route state "n3"))))))

(ert-deftest supertag-view-walk-says-why-meaning-is-unavailable ()
  "Each unavailable case answers a status string and expands nothing."
  (supertag-view-walk-test--vault
    (let ((supertag-semantic--vectors nil))
      (should (string-match-p "No semantic index yet"
                              (plist-get (supertag-view-walk-expand-in
                                          (supertag-view-walk-state "root") "root")
                                         :status))))
    (let ((supertag-semantic-enabled nil))
      (should (string-match-p "off"
                              (plist-get (supertag-view-walk-expand-in
                                          (supertag-view-walk-state "root") "root")
                                         :status))))
    ;; A vector whose recorded hash no longer matches is stale.
    (puthash "root" (cons "other text" (supertag-view-walk-test--vector 1.0))
             supertag-semantic--vectors)
    (let ((state (supertag-view-walk-expand-in (supertag-view-walk-state "root") "root")))
      (should (string-match-p "stale" (plist-get state :status)))
      (should-not (gethash "root" (plist-get state :edges))))))

(ert-deftest supertag-view-walk-queues-a-note-without-a-vector ()
  "A note with no usable vector is queued for embedding at once.
Before, the walk only reported the missing vector, nothing asked for it,
and the note stayed unembedded until a rebuild."
  (supertag-view-walk-test--vault
    (remhash "root" supertag-semantic--vectors)
    (let ((state (supertag-view-walk-expand-in (supertag-view-walk-state "root") "root")))
      (should (equal '("root") queued))
      (should (string-match-p "embedding it now" (plist-get state :status)))
      (should-not (gethash "root" (plist-get state :edges))))
    (setq queued nil)
    (let ((supertag-semantic--paused t))
      (let ((state (supertag-view-walk-expand-in (supertag-view-walk-state "root") "root")))
        (should-not queued)
        (should (string-match-p "supertag-semantic-resume"
                                (plist-get state :status)))))
    (let ((supertag-semantic--error "connection refused"))
      (let ((state (supertag-view-walk-expand-in (supertag-view-walk-state "root") "root")))
        (should-not queued)
        (should (string-match-p "connection refused"
                                (plist-get state :status)))))))

(ert-deftest supertag-view-walk-layout-grows-to-the-right ()
  "A first child shares its parent's line; later children stack below it."
  (supertag-view-walk-test--vault
    (let* ((supertag-view-walk-column-width 20)
           (state (supertag-view-walk-expand-in (supertag-view-walk-state "root") "root"))
           (state (supertag-view-walk-expand-in state "n3"))
           (lines (supertag-view-walk-layout-text
                   (supertag-view-walk-layout state 60 "n3"))))
      (should (equal
               '("Root note ────────┬─ First neighbour"
                 "                  ├─ Second neighbour"
                 "                  ├─ Third neighbour ──── Sixth neighbour"
                 "                  ├─ Fourth neighbour"
                 "                  └─ Fifth neighbour")
               lines)))))

(ert-deftest supertag-view-walk-layout-fits-the-width ()
  "No line is wider than the window; deep columns fold into crumbs."
  (supertag-view-walk-test--vault
    (let* ((state (supertag-view-walk-expand-in (supertag-view-walk-state "root") "root"))
           (state (supertag-view-walk-expand-in state "n3"))
           (child (car (gethash "n3" (plist-get state :edges)))))
      (dolist (width '(120 80 60 30))
        (let ((layout (supertag-view-walk-layout state width child)))
          (dolist (line (supertag-view-walk-layout-text layout))
            (should (<= (string-width line) width)))
          ;; The selection is always drawn.
          (should (cl-some (lambda (segments)
                             (cl-some (lambda (segment) (equal child (nth 2 segment)))
                                      segments))
                           (plist-get layout :lines)))))
      ;; At 30 cells only one column fits, so the route folds into crumbs.
      (let ((layout (supertag-view-walk-layout state 30 child)))
        (should (equal '("root" "n3") (plist-get layout :crumbs)))))))

(ert-deftest supertag-view-walk-buffer-titles-are-buttons ()
  "Every title in the buffer is a button whose action opens its branch."
  (supertag-view-walk-test--vault
    (with-temp-buffer
      (supertag-view-walk-mode)
      (setq supertag-view-walk--state (supertag-view-walk-state "root")
            supertag-view-walk--selection "root")
      (supertag-view-walk-render)
      (let ((button (button-at (point))))
        (should button)
        (should (equal "root" (button-get button 'node-id)))
        (button-activate button))
      (should (gethash "root" (plist-get supertag-view-walk--state :expanded)))
      (goto-char (point-min))
      (let ((titles 0))
        (while (setq button (next-button (point)))
          (goto-char (button-start button))
          (when (button-get button 'supertag-view-walk-title) (cl-incf titles)))
        (should (= 6 titles)))
      ;; Activating an open branch closes it.
      (goto-char (point-min))
      (text-property-search-forward 'node-id "root" t)
      (button-activate (button-at (1- (point))))
      (should-not (gethash "root" (plist-get supertag-view-walk--state :expanded))))))

(ert-deftest supertag-view-walk-steps-left-and-right ()
  "Right steps into the first child, expanding first; left goes back."
  (supertag-view-walk-test--vault
    (with-temp-buffer
      (supertag-view-walk-mode)
      (setq supertag-view-walk--state (supertag-view-walk-state "root")
            supertag-view-walk--selection "root")
      (supertag-view-walk-child)
      (should (equal "n1" supertag-view-walk--selection))
      (supertag-view-walk-next-sibling)
      (should (equal "n2" supertag-view-walk--selection))
      (supertag-view-walk-parent)
      (should (equal "root" supertag-view-walk--selection)))))

(ert-deftest supertag-view-walk-j-and-k-move-by-screen-row ()
  "After an expansion j goes down a row, not right to the first child.
The first child shares its parent's row; tree order would step there."
  (supertag-view-walk-test--vault
    (with-temp-buffer
      (supertag-view-walk-mode)
      (setq supertag-view-walk--state (supertag-view-walk-state "root")
            supertag-view-walk--selection "root")
      (supertag-view-walk-expand)
      (should (equal "n1" (car (supertag-view-walk--children
                                supertag-view-walk--state "root"))))
      ;; The root's column holds no other note: fall back to the next row.
      (supertag-view-walk-next-node)
      (should (equal "n2" supertag-view-walk--selection))
      ;; Up again lands on the row's note nearest in depth: n1, not root.
      (supertag-view-walk-previous-node)
      (should (equal "n1" supertag-view-walk--selection))
      ;; The top row is an edge.
      (supertag-view-walk-previous-node)
      (should (equal "n1" supertag-view-walk--selection))
      ;; Open n1's branch: j keeps n1's column and passes its children.
      (supertag-view-walk-expand)
      (should (supertag-view-walk--children supertag-view-walk--state "n1"))
      (supertag-view-walk-next-node)
      (should (equal "n2" supertag-view-walk--selection))
      (supertag-view-walk-previous-node)
      (should (equal "n1" supertag-view-walk--selection)))))

(ert-deftest supertag-view-walk-loads-the-index-on-first-use ()
  "A session that has not observed the context still expands.
The side-car is read on the first observation; a walk that read the
vectors before that answered `No semantic index yet' for an index that
exists on disk, on every restart."
  (supertag-view-walk-test--vault
    (let ((supertag-semantic--vectors nil)
          (asked 0))
      (cl-letf (((symbol-function 'supertag-semantic--ensure)
                 (lambda ()
                   (cl-incf asked)
                   (setq supertag-semantic--vectors
                         (let ((vectors (make-hash-table :test 'equal)))
                           (dolist (spec '(("root" . 1.0) ("n1" . 0.95) ("n2" . 0.9)))
                             (puthash (car spec)
                                      (cons (plist-get (gethash (car spec) (plist-get store :nodes))
                                                       :title)
                                            (supertag-view-walk-test--vector (cdr spec)))
                                      vectors))
                           vectors)))))
        (let ((state (supertag-view-walk-expand-in (supertag-view-walk-state "root") "root")))
          (should (= 1 asked))
          (should-not (plist-get state :status))
          (should (equal '("n1" "n2") (gethash "root" (plist-get state :edges)))))))))

(ert-deftest supertag-view-walk-never-offers-a-note-already-on-the-trail ()
  "A note already somewhere on the trail is not offered again.
Without this a note can gain a second parent, the trail gains a cycle, and
the pre-order recursion never terminates."
  (supertag-view-walk-test--vault
    (let* ((state (supertag-view-walk-expand-in (supertag-view-walk-state "root") "root"))
           (state (supertag-view-walk-expand-in state "n1"))
           (order (supertag-view-walk--pre-order state)))
      ;; root scores highest of all for n1, and is refused.
      (should-not (member "root" (gethash "n1" (plist-get state :edges))))
      (should (= (length order) (length (delete-dups (copy-sequence order)))))
      (should (member "n1" order)))))

(ert-deftest supertag-view-walk-a-failed-expansion-keeps-the-branch ()
  "A stale vector reports why and leaves the rows that are already there."
  (supertag-view-walk-test--vault
    (let* ((state (supertag-view-walk-expand-in (supertag-view-walk-state "root") "root"))
           (before (gethash "root" (plist-get state :edges))))
      ;; The root's text changed after it was embedded.
      (puthash "root" (cons "old text" (cdr (gethash "root" supertag-semantic--vectors)))
               supertag-semantic--vectors)
      (clrhash (plist-get state :cache))
      (let ((after (supertag-view-walk-expand-in state "root")))
        (should (string-match-p "stale" (plist-get after :status)))
        (should (equal before (gethash "root" (plist-get after :edges))))))))

(ert-deftest supertag-view-walk-cached-expansion-does-not-rescore ()
  "Collapsing and expanding again reuses the batch instead of rescanning."
  (supertag-view-walk-test--vault
    (let ((calls 0)
          (state (supertag-view-walk-state "root")))
      (cl-letf* ((real (symbol-function 'supertag-semantic--score))
                 ((symbol-function 'supertag-semantic--score)
                  (lambda (a b) (cl-incf calls) (funcall real a b))))
        (setq state (supertag-view-walk-expand-in state "root"))
        (let ((first calls)
              (collapsed (supertag-view-walk-collapse-in state "root")))
          (setq state (supertag-view-walk-expand-in collapsed "root"))
          (should (= first calls))
          (should (> first 0)))))))

(ert-deftest supertag-view-walk-keys-follow-vim-and-leave-ret-to-visit ()
  "hjkl move, e expands, RET visits, d returns to Discovery."
  (let ((map supertag-view-walk-mode-map))
    (should (eq (lookup-key map (kbd "h")) #'supertag-view-walk-parent))
    (should (eq (lookup-key map (kbd "l")) #'supertag-view-walk-child))
    (should (eq (lookup-key map (kbd "j")) #'supertag-view-walk-next-node))
    (should (eq (lookup-key map (kbd "k")) #'supertag-view-walk-previous-node))
    (should (eq (lookup-key map (kbd "e")) #'supertag-view-walk-expand))
    (should (eq (lookup-key map (kbd "RET")) #'supertag-view-walk-open-node))
    (should (eq (lookup-key map (kbd "d")) #'supertag-view-walk-back-to-discovery)))
  ;; Titles keep the click but must not shadow RET.
  (should-not (lookup-key supertag-view-walk-title-map (kbd "RET")))
  (should (eq (lookup-key supertag-view-walk-title-map [mouse-2]) #'push-button)))

(provide 'view-walk-test)
;;; view-walk-test.el ends here
