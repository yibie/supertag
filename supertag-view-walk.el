;;; supertag-view-walk.el --- A semantic trail through the vault -*- lexical-binding: t; -*-

;; Commands: supertag-view-walk-toggle, supertag-view-walk-new-root,
;;           supertag-view-walk-expand, supertag-view-walk-collapse,
;;           supertag-view-walk-copy-route.
;; Lisp entry points: supertag-view-walk-state, supertag-view-walk-expand-in,
;;                    supertag-view-walk-scene, supertag-view-walk-rows,
;;                    supertag-view-walk-layout.
;; Dependencies: cl-lib, subr-x, seq, supertag-core-store, supertag-node,
;; supertag-semantic (similarity), supertag-view-framework (faces).  Discovery
;; opens a walk with `w'; the walk owns its own buffer.

;;; Commentary:
;; Discovery already opens on a random sample of notes.  A walk turns one of
;; them into a root and lets the reader step to the notes closest in meaning,
;; keeping the route visible: cross-tag adjacency, and the path itself, which
;; no other view gives.
;;
;; The module holds one state and a text rendering of it that grows to the
;; right.  `supertag-view-walk-layout' turns the state into lines without
;; touching a frame, so the buffer and the tests read the same text.
;;
;; Similarity proposes, never identity: nothing here writes to the Store, and
;; nothing is saved.  A trail that must be maintained would be the second data
;; structure the project refuses; closing the buffer ends it.

;;; Code:
(require 'cl-lib)
(require 'subr-x)
(require 'seq)
(require 'supertag-core-store)
(require 'supertag-node)
(require 'supertag-semantic nil t)

(declare-function supertag-semantic--ensure "supertag-semantic" ())
(declare-function supertag-goto-node "supertag-node" (id &optional other-window))
(declare-function supertag-semantic--node "supertag-semantic" (id))
(declare-function supertag-semantic--hash "supertag-semantic" (node))
(declare-function supertag-semantic--score "supertag-semantic" (a b))
(declare-function supertag-semantic--queue "supertag-semantic" (id))
(declare-function supertag-discovery "supertag-discovery" ())
(declare-function meow-mode "meow" (&optional arg))
(declare-function evil-local-mode "evil" (&optional arg))
(declare-function supertag-semantic--schedule "supertag-semantic" ())
(declare-function supertag-store-get-collection "supertag-core-store" (name))
(defvar supertag-semantic--vectors)
(defvar supertag-semantic-model)
(defvar supertag-semantic-enabled)
(defvar supertag-semantic--paused)
(defvar supertag-semantic--error)

(defgroup supertag-view-walk nil
  "A semantic trail through the vault."
  :group 'supertag)

(defcustom supertag-view-walk-candidates 5
  "How many notes one expansion offers."
  :type 'natnum :group 'supertag-view-walk)

(defcustom supertag-view-walk-per-tag 2
  "How many candidates one tag may contribute to an expansion.
Without a cap a walk out of a book note returns five more book notes and
the reader learns nothing new."
  :type 'natnum :group 'supertag-view-walk)

(defcustom supertag-view-walk-column-width 34
  "Widest a depth column gets, in cells.
Columns are narrower when the window cannot hold every depth at this
width; see `supertag-view-walk-min-column-width'."
  :type 'natnum :group 'supertag-view-walk)

(defcustom supertag-view-walk-include-archived nil
  "Whether an expansion may offer archived notes."
  :type 'boolean :group 'supertag-view-walk)

;;; State
;;
;; A trail is a plist of hash tables, passed around explicitly so the core is
;; testable without a buffer:
;;
;;   :root      node id the trail starts from
;;   :nodes     id -> (:id ID :depth N :band B :score S :parent ID
;;                     :expanded BOOL :loading BOOL :error STR)
;;   :edges     parent id -> ordered list of child ids
;;   :cache     cache key -> ((ID SCORE BAND) ...)
;;   :status    a string to show in the status line, or nil
;;

(defun supertag-view-walk-state (root)
  "Return a fresh walk state rooted at ROOT."
  (let ((nodes (make-hash-table :test 'equal)))
    (when root
      (puthash root (list :id root :depth 0) nodes))
    (list :root root
          :nodes nodes
          :edges (make-hash-table :test 'equal)
          :expanded (make-hash-table :test 'equal)
          :cache (make-hash-table :test 'equal)
          :revision nil
          :status nil)))

(defun supertag-view-walk--node (id)
  "Return ID's projection without initializing or writing the Store."
  (gethash id (supertag-store-get-collection :nodes)))

(defun supertag-view-walk--entry (state id)
  "Return STATE's entry for ID, or nil."
  (gethash id (plist-get state :nodes)))

(defun supertag-view-walk--children (state id)
  "Return the visible child ids of ID in STATE."
  (and (gethash id (plist-get state :expanded))
       (gethash id (plist-get state :edges))))

(defun supertag-view-walk--path (state id)
  "Return the ids from STATE's root down to ID, inclusive."
  (let ((ids nil) (seen (make-hash-table :test 'equal)))
    (while (and id (not (gethash id seen)))
      (puthash id t seen)
      (push id ids)
      (setq id (plist-get (supertag-view-walk--entry state id) :parent)))
    ids))

;;; Neighbours

(defun supertag-view-walk--cache-key (state id node)
  "Return the cache key for expanding ID whose projection is NODE.
The text hash, the model and the index revision all decide which notes are
close, so a change in any of them must miss the cache."
  (list id
        (supertag-semantic--hash node)
        (and (boundp 'supertag-semantic-model) supertag-semantic-model)
        (plist-get state :revision)))

(defun supertag-view-walk--cache-key-safe (id)
  "Return ID's cache key, or nil when similarity is unavailable.
The trail only keys a cache; it never needs identity when there is nothing
to cache, so a missing module or a missing node just means no key."
  (when (and (fboundp 'supertag-semantic--hash)
             (fboundp 'supertag-semantic--node)
             (boundp 'supertag-semantic-model))
    (when-let* ((node (supertag-view-walk--node id)))
      (ignore-errors
        (list id
              (supertag-semantic--hash node)
              supertag-semantic-model)))))

(defun supertag-view-walk--stale-p (id)
  "Return non-nil when ID's stored vector no longer matches its text."
  (and (boundp 'supertag-semantic--dirty)
       (hash-table-p supertag-semantic--dirty)
       (gethash id supertag-semantic--dirty)))

(defun supertag-view-walk--excluded-p (node)
  "Return non-nil when NODE must not be offered as a neighbour."
  (or (and (not supertag-view-walk-include-archived)
           (supertag-node-archived-p node))
      (let ((title (plist-get node :title))
            (content (plist-get node :content)))
        (and (stringp title) (string-empty-p (string-trim title))
             (or (not (stringp content))
                 (string-empty-p (string-trim content)))))))

(defun supertag-view-walk--bands (entries)
  "Return ENTRIES with a relative relation band each.
A quarter of the batch, rounded down and at least one, is `strong' at the
top and `exploratory' at the bottom; the rest is `related'.  The bands say
where a note sits in this batch, never how similar it is to anything, so a
weak batch still has a `strong' note."
  (let* ((n (length entries))
         (edge (max 1 (floor (/ n 4.0)))))
    (cl-loop for entry in entries
             for index from 0
             collect (append entry
                             (list :band (cond ((< index edge) 'strong)
                                               ((>= index (- n edge)) 'exploratory)
                                               (t 'related)))))))

(defun supertag-view-walk--neighbours (state id)
  "Return (ENTRIES . STATUS) for expanding ID in STATE.
ENTRIES are (:id :score :band) plists, best first.  STATUS is a string when
meaning is unavailable, else nil."
  (let ((node (supertag-view-walk--node id))
        (key (supertag-view-walk--cache-key-safe id)))
    (cond
     ((not (and (boundp 'supertag-semantic-enabled) supertag-semantic-enabled))
      (cons nil "Meaning search is off (supertag-semantic-enabled)."))

     ;; A session reads the side-car on its first observation; a view that
     ;; looked at the vectors before that never saw an index that exists.
     ((progn
        (ignore-errors (supertag-semantic--ensure))
        (not (and (hash-table-p supertag-semantic--vectors)
                  (> (hash-table-count supertag-semantic--vectors) 0))))
      (cons nil "No semantic index yet; run M-x supertag-semantic-rebuild."))

     ((not node)
      (cons nil "This node is no longer in the Store."))

     ((and key (gethash key (plist-get state :cache)))
      (cons (gethash key (plist-get state :cache)) nil))

     (t
      (supertag-view-walk--score-candidates state id node)))))

(defun supertag-view-walk--embed-now (id stale)
  "Ask for ID's vector now and return the status that says so.
STALE is non-nil when ID has a vector its text no longer matches.  A
paused or failed embedding round is not restarted here; the status names
the command that does.  Otherwise ID is queued like the Similar section
of the node view queues its node, so the next expansion can answer."
  (let ((what (if stale "This node's text changed; its vector is stale"
                "This node has no vector yet")))
    (cond
     ((and (boundp 'supertag-semantic--error) supertag-semantic--error)
      (format "%s; embedding stopped: %s.  M-x supertag-semantic-resume."
              what supertag-semantic--error))
     ((and (boundp 'supertag-semantic--paused) supertag-semantic--paused)
      (format "%s; embedding is paused.  M-x supertag-semantic-resume." what))
     ((and (fboundp 'supertag-semantic--queue)
           (fboundp 'supertag-semantic--schedule))
      (supertag-semantic--queue id)
      (supertag-semantic--schedule)
      (format "%s; embedding it now.  Press e again in a moment." what))
     (t (format "%s." what)))))

(defun supertag-view-walk--score-candidates (state id node)
  "Return (ENTRIES . STATUS) scoring STATE's index against NODE, reached by ID."
  (let* ((vectors supertag-semantic--vectors)
         (entry (gethash id vectors)))
    (cond
     ((or (not entry)
          (not (equal (car entry) (supertag-semantic--hash node))))
      (cons nil (supertag-view-walk--embed-now id (and entry t))))
     (t
      (let ((source (cdr entry))
            (path (supertag-view-walk--path state id))
            (known (plist-get state :nodes))
            matches)
        (maphash
         (lambda (other other-entry)
           (when (and (not (equal other id))
                      (not (member other path))
                      (not (gethash other known)))
             (let ((other-node (supertag-view-walk--node other)))
               (when (and other-node
                          (not (supertag-view-walk--stale-p other))
                          (not (supertag-view-walk--excluded-p other-node)))
                 (push (list :id other
                             :score (supertag-semantic--score source (cdr other-entry))
                             :node other-node)
                       matches)))))
         vectors)
        (let* ((sorted (sort matches
                             (lambda (a b)
                               (if (= (plist-get a :score) (plist-get b :score))
                                   (string-lessp (plist-get a :id) (plist-get b :id))
                                 (> (plist-get a :score) (plist-get b :score))))))
               (selected (supertag-view-walk--select sorted)))
          (cons (supertag-view-walk--bands selected) nil)))))))

(defun supertag-view-walk--select (sorted)
  "Return at most `supertag-view-walk-candidates' of SORTED, respecting tags.
Untagged notes share one bucket, so a cluster of them cannot fill the batch."
  (let ((per-tag (make-hash-table :test 'equal))
        (selected nil))
    (while (and sorted (< (length selected) supertag-view-walk-candidates))
      (let* ((entry (car sorted))
             (tags (or (plist-get (plist-get entry :node) :tags) '("")))
             (room (cl-every (lambda (tag)
                               (< (gethash tag per-tag 0)
                                  supertag-view-walk-per-tag))
                             tags)))
        (when room
          (dolist (tag tags) (puthash tag (1+ (gethash tag per-tag 0)) per-tag))
          (push (list :id (plist-get entry :id) :score (plist-get entry :score))
                selected)))
      (setq sorted (cdr sorted)))
    (nreverse selected)))

;;; Expansion

(defun supertag-view-walk-expand-in (state id)
  "Return STATE with ID expanded, and store the result in its cache.
A card already expanded from the same key keeps its candidates.  An
expansion that cannot answer reports why and changes nothing, so a branch
someone already walked is never wiped by a failed retry."
  (let* ((node (supertag-view-walk--node id))
         (key (and node (supertag-view-walk--cache-key-safe id)))
         (cached (and key (gethash key (plist-get state :cache))))
         (result (if (and cached (gethash id (plist-get state :expanded)))
                     (cons cached nil)
                   (supertag-view-walk--neighbours state id)))
         (entries (car result))
         (status (cdr result)))
    (if (and (null entries) status)
        (plist-put (copy-sequence state) :status status)
      (supertag-view-walk--apply-expansion state id entries status key))))

(defun supertag-view-walk--apply-expansion (state id entries status key)
  "Return STATE with ID's children replaced by ENTRIES, caching them under KEY.
The old children are dropped rather than appended: expanding again asks a
new question, and a trail that keeps both answers grows without a bound."
  (let ((nodes (plist-get state :nodes))
        (edges (plist-get state :edges))
        (expanded (plist-get state :expanded))
        (depth (1+ (or (plist-get (gethash id (plist-get state :nodes)) :depth) 0))))
    (puthash id (plist-put (copy-sequence (gethash id nodes)) :error status) nodes)
    (dolist (entry entries)
      (puthash (plist-get entry :id)
               (list :id (plist-get entry :id)
                     :depth depth
                     :band (plist-get entry :band)
                     :score (plist-get entry :score)
                     :parent id)
               nodes))
    (if entries
        (progn (puthash id (mapcar (lambda (entry) (plist-get entry :id)) entries) edges)
               (puthash id t expanded))
      (remhash id edges)
      (remhash id expanded))
    (when key (puthash key entries (plist-get state :cache)))
    (plist-put (plist-put state :status status) :nodes nodes)))

(defun supertag-view-walk-collapse-in (state id)
  "Return STATE with ID's branch hidden but remembered."
  (let ((expanded (plist-get state :expanded)))
    (when (gethash id expanded)
      (remhash id expanded))
    state))

(defun supertag-view-walk-route (state id)
  "Return STATE's route from the root to ID as (ID TITLE) pairs.
A route is what a reader keeps from a walk; the whole tree is not."
  (mapcar (lambda (step)
            (list step (or (plist-get (supertag-view-walk--node step) :title) step)))
          (supertag-view-walk--path state id)))

;;; Scene

(defun supertag-view-walk-scene (state &optional column-width)
  "Return STATE's geometry as (:rows ROWS :edges EDGES :size (COLS . ROWS)).
Each row is (:id ID :depth D :x X :y Y :band BAND :score S).  Every visible
node takes exactly one row, in pre-order, so a parent always sits above its
children and no two nodes share a row.  The function reads no window and no
frame: the text renderer, the SVG renderer and the tests read these numbers."
  (let* ((width (or column-width supertag-view-walk-column-width))
         (order (supertag-view-walk--pre-order state))
         (rows (cl-loop for id in order
                        for y from 0
                        for entry = (supertag-view-walk--entry state id)
                        collect (list :id id
                                      :depth (or (plist-get entry :depth) 0)
                                      :x (* width (or (plist-get entry :depth) 0))
                                      :y y
                                      :band (plist-get entry :band)
                                      :score (plist-get entry :score)))))
    (list :rows rows
          :edges (supertag-view-walk--scene-edges state rows width)
          :size (cons (* width (1+ (or (supertag-view-walk--max-depth state) 0)))
                      (max 1 (length rows))))))

(defun supertag-view-walk--pre-order (state)
  "Return the visible ids of STATE in pre-order, each exactly once."
  (let ((ids nil)
        (seen (make-hash-table :test 'equal)))
    (cl-labels ((walk (id)
                  (unless (gethash id seen)
                    (puthash id t seen)
                    (push id ids)
                    (dolist (child (supertag-view-walk--children state id))
                      (walk child)))))
      (when (plist-get state :root)
        (walk (plist-get state :root))))
    (nreverse ids)))

(defun supertag-view-walk--max-depth (state)
  "Return the deepest visible depth in STATE."
  (let ((max 0))
    (dolist (id (supertag-view-walk--pre-order state))
      (setq max (max max (or (plist-get (supertag-view-walk--entry state id) :depth) 0))))
    max))

(defun supertag-view-walk--scene-edges (state rows width)
  "Return elbow edges for STATE, using ROWS and WIDTH."
  (let ((row-of (make-hash-table :test 'equal))
        (depth-of (make-hash-table :test 'equal))
        edges)
    (dolist (row rows)
      (puthash (plist-get row :id) (plist-get row :y) row-of)
      (puthash (plist-get row :id) (plist-get row :depth) depth-of))
    (dolist (id (supertag-view-walk--pre-order state))
      (dolist (child (supertag-view-walk--children state id))
        (when (and (gethash id row-of) (gethash child row-of))
          (push (list :from id :to child
                      :x1 (1- (* width (1+ (gethash id depth-of))))
                      :y1 (gethash id row-of)
                      :x2 (* width (gethash child depth-of))
                      :y2 (gethash child row-of))
                edges))))
    (nreverse edges)))

;;; Rendering

(defun supertag-view-walk-rows (state)
  "Return STATE's text rows as (DEPTH ID TEXT BAND MARKER) lists.
The marker names the branch corner of a child row, or nil for the root."
  (let* ((scene (supertag-view-walk-scene state))
         (rows (plist-get scene :rows))
         (last-child (make-hash-table :test 'equal)))
    (dolist (id (supertag-view-walk--pre-order state))
      (let ((children (supertag-view-walk--children state id)))
        (when children (puthash (car (last children)) t last-child))))
    (mapcar
     (lambda (row)
       (let* ((id (plist-get row :id))
              (node (supertag-view-walk--node id))
              (title (or (plist-get node :title) id))
              (band (plist-get row :band)))
         (list (plist-get row :depth)
               id
               title
               band
               (cond ((zerop (plist-get row :depth)) nil)
                     ((gethash id last-child) "└─")
                     (t "├─")))))
     rows)))

;;; Rightward layout
;;
;; The trail grows to the right, one column per depth.  A first child sits
;; on its parent's line and the later children stack below it, so the
;; branch reads left to right:
;;
;;   Root note ────┬─ First neighbour ───┬─ A deeper note
;;                 │                     └─ Another one
;;                 ├─ Second neighbour
;;                 └─ Third neighbour
;;
;; The layout is a pure function of the state and the width, so the tests
;; read the same lines the buffer shows.

(defcustom supertag-view-walk-min-column-width 14
  "Narrowest a depth column may get before older columns fold away.
When the window cannot hold every depth at this width, the columns left of
the selection give way, and the route to them shows as one line above."
  :type 'natnum :group 'supertag-view-walk)

(defconst supertag-view-walk--gutter 4
  "Width of the connector between two depth columns.")

(defun supertag-view-walk--depth (state id)
  "Return ID's depth in STATE."
  (or (plist-get (supertag-view-walk--entry state id) :depth) 0))

(defun supertag-view-walk--lines-of (state order)
  "Return (LINE-OF . COUNT) placing ORDER's ids of STATE on lines.
A first child shares its parent's line; every other id opens a new one."
  (let ((line-of (make-hash-table :test 'equal))
        (count 0))
    (dolist (id order)
      (let ((parent (plist-get (supertag-view-walk--entry state id) :parent)))
        (if (and parent
                 (gethash parent line-of)
                 (equal id (car (supertag-view-walk--children state parent))))
            (puthash id (gethash parent line-of) line-of)
          (puthash id count line-of)
          (setq count (1+ count)))))
    (cons line-of count)))

(defun supertag-view-walk--fit (text width)
  "Return TEXT cut to WIDTH display cells, ending in … when cut."
  (let ((text (replace-regexp-in-string "[\n\t]+" " " (or text ""))))
    (if (<= (string-width text) width)
        text
      (truncate-string-to-width text width nil nil "…"))))

(defun supertag-view-walk-layout (state width &optional selection)
  "Return STATE laid out to the right in WIDTH cells around SELECTION.
The result is (:lines LINES :start S :columns N :column-width W :crumbs IDS).
Each line is a list of segments (KIND TEXT ID): KIND `title' names a node
ID, `fill' and `gutter' are connector text.  Depths before S are folded;
CRUMBS are the selection's ancestors in them, root first."
  (let* ((order (supertag-view-walk--pre-order state))
         (placed (supertag-view-walk--lines-of state order))
         (line-of (car placed))
         (count (cdr placed))
         (gutter supertag-view-walk--gutter)
         (deepest (apply #'max 0 (mapcar (lambda (id) (supertag-view-walk--depth state id))
                                         order)))
         (selected (or (and selection (gethash selection line-of) selection)
                       (plist-get state :root)))
         (selected-depth (if selected (supertag-view-walk--depth state selected) 0))
         (fit (max 1 (/ (+ width gutter)
                        (+ (max 1 supertag-view-walk-min-column-width) gutter))))
         (columns (min fit (1+ deepest)))
         ;; Keep the selection and, room permitting, one column after it.
         (start (min selected-depth
                     (max 0 (min (- (+ selected-depth 2) columns)
                                 (- (1+ deepest) columns)))))
         (column-width (max 1 (min supertag-view-walk-column-width
                                   (/ (- width (* gutter (1- columns))) columns))))
         (grid (make-vector count nil))
         (bars (make-hash-table :test 'equal))
         lines)
    (dotimes (line count) (aset grid line (make-vector columns nil)))
    (dolist (id order)
      (let ((column (- (supertag-view-walk--depth state id) start)))
        (when (and (>= column 0) (< column columns))
          (aset (aref grid (gethash id line-of)) column id))))
    ;; A vertical bar joins the children of one parent across the lines
    ;; between its first and its last child.
    (dolist (id order)
      (let ((children (supertag-view-walk--children state id))
            (column (- (1+ (supertag-view-walk--depth state id)) start)))
        (when (and (cdr children) (> column 0) (< column columns))
          (cl-loop for line from (1+ (gethash (car children) line-of))
                   below (gethash (car (last children)) line-of)
                   unless (aref (aref grid line) column)
                   do (puthash (cons line column) t bars)))))
    (dotimes (line count)
      (let ((row (aref grid line))
            (segments nil)
            (visible nil))
        (dotimes (column columns)
          (let ((id (aref row column)))
            (when (> column 0)
              (let* ((parent (and id (plist-get (supertag-view-walk--entry state id) :parent)))
                     (siblings (and parent (supertag-view-walk--children state parent))))
                (push (list 'gutter
                            (cond
                             ((and id (equal id (car siblings)))
                              (if (cdr siblings) "─┬─ " "─── "))
                             ((and id (equal id (car (last siblings)))) " └─ ")
                             (id " ├─ ")
                             ((gethash (cons line column) bars) " │  ")
                             (t "    "))
                            nil)
                      segments)
                (when (gethash (cons line column) bars) (setq visible t))))
            (if (not id)
                (push (list 'fill (make-string column-width ?\s) nil) segments)
              (setq visible t)
              (let* ((branch (supertag-view-walk--children state id))
                     (title (or (plist-get (supertag-view-walk--node id) :title) id))
                     (label (supertag-view-walk--fit title (max 1 (1- column-width))))
                     (room (- column-width (string-width label))))
                (push (list 'title label id) segments)
                (push (list 'fill
                            (if (and branch (> room 1))
                                (concat " " (make-string (1- room) ?─))
                              (make-string (max 0 room) ?\s))
                            nil)
                      segments)))))
        (when visible
          (push (nreverse segments) lines))))
    (list :lines (nreverse lines)
          :start start
          :columns columns
          :column-width column-width
          :crumbs (and selected
                       (seq-filter (lambda (id) (< (supertag-view-walk--depth state id) start))
                                   (supertag-view-walk--path state selected))))))

(defun supertag-view-walk-layout-text (layout)
  "Return LAYOUT's lines as plain strings, trailing blanks removed."
  (mapcar (lambda (segments)
            (string-trim-right (mapconcat #'cadr segments "")))
          (plist-get layout :lines)))

;;; The view buffer
;;
;; A trail is its own buffer in `special-mode'.  Every title is a button:
;; clicking it, or RET on it, opens or closes its branch, and moving point
;; onto a title selects it.

(defvar-local supertag-view-walk--state nil
  "The trail this buffer shows.")

(defvar-local supertag-view-walk--selection nil
  "The node the cursor and the buttons act on.")

(defvar-local supertag-view-walk--width nil
  "The width the buffer was last laid out to.")

(defun supertag-view-walk--ids ()
  "Return the visible ids of this buffer's trail, in row order."
  (supertag-view-walk--pre-order supertag-view-walk--state))

(defun supertag-view-walk--current ()
  "Return the selected node, or the root."
  (or supertag-view-walk--selection
      (plist-get supertag-view-walk--state :root)))

(defun supertag-view-walk--redraw ()
  "Re-render this buffer from its state and selection."
  (supertag-view-walk-render))

(defun supertag-view-walk-open (&optional node-id)
  "Open a trail from NODE-ID, the note at point, or a random note."
  (interactive)
  (let ((id (or node-id
                (get-text-property (point) 'node-id)
                (get-text-property (point) 'supertag-entity-id)
                (supertag-view-walk--random-id))))
    (unless id
      (user-error "No note to start the trail from"))
    (pop-to-buffer (get-buffer-create "*Supertag Walk*"))
    (supertag-view-walk-mode)
    ;; A global modal mode switches itself back on after the mode hooks.
    (supertag-view-walk--release-modal-keys)
    (setq supertag-view-walk--state (supertag-view-walk-state id)
          supertag-view-walk--selection id)
    (supertag-view-walk--redraw)))

(defun supertag-view-walk--random-id ()
  "Return a random projected node id, or nil."
  (let ((ids (let (acc)
               (maphash (lambda (id node)
                          (unless (and (not supertag-view-walk-include-archived)
                                       (supertag-node-archived-p node))
                            (push id acc)))
                        (or (supertag-store-get-collection :nodes)
                            (make-hash-table :test 'equal)))
               acc)))
    (and ids (nth (random (length ids)) ids))))

(defun supertag-view-walk--choose (id)
  "Select ID and redraw."
  (when id
    (setq supertag-view-walk--selection id)
    (supertag-view-walk--redraw)))

(defun supertag-view-walk-row-step (state id delta)
  "Return the note DELTA rows from ID in STATE, or ID at an edge.
Like a cursor, the step keeps its column: it goes to the nearest note
of ID's depth DELTA notes away in that direction, passing the rows of an
open branch.  When the column holds no further note, it falls back to
the next drawn row, taking that row's note nearest ID's depth.  A first
child shares its parent's row, so tree order would move right instead."
  (let* ((order (supertag-view-walk--pre-order state))
         (line-of (car (supertag-view-walk--lines-of state order)))
         (line (gethash id line-of))
         (depth (supertag-view-walk--depth state id))
         (column (sort (seq-filter (lambda (each)
                                     (= depth (supertag-view-walk--depth state each)))
                                   (copy-sequence order))
                       (lambda (a b) (< (gethash a line-of) (gethash b line-of)))))
         (place (cl-position id column :test #'equal))
         (beside (and place (<= 0 (+ place delta)) (nth (+ place delta) column)))
         (rows (delete-dups (sort (mapcar (lambda (each) (gethash each line-of)) order) #'<)))
         (index (cl-position line rows))
         (target (and index
                      (nth (max 0 (min (1- (length rows)) (+ index delta))) rows))))
    (cond
     (beside beside)
     ((or (null target) (eql target line)) id)
     (t
      (car (sort (seq-filter (lambda (each) (eql (gethash each line-of) target)) order)
                 (lambda (a b)
                   (< (abs (- (supertag-view-walk--depth state a) depth))
                      (abs (- (supertag-view-walk--depth state b) depth))))))))))

(defun supertag-view-walk-select (delta)
  "Move the selection DELTA screen rows and redraw the cursor."
  (when supertag-view-walk--state
    (supertag-view-walk--choose
     (supertag-view-walk-row-step supertag-view-walk--state
                                  (supertag-view-walk--current) delta))))

(defun supertag-view-walk-next-node ()
  "Select the note on the row below."
  (interactive)
  (supertag-view-walk-select 1))

(defun supertag-view-walk-previous-node ()
  "Select the note on the row above."
  (interactive)
  (supertag-view-walk-select -1))

(defun supertag-view-walk-expand ()
  "Expand the selected note into its closest notes."
  (interactive)
  (unless supertag-view-walk--state
    (user-error "No trail open"))
  (let ((id (supertag-view-walk--current)))
    (setq supertag-view-walk--state
          (supertag-view-walk-expand-in supertag-view-walk--state id))
    (supertag-view-walk--redraw)
    (when-let* ((status (plist-get supertag-view-walk--state :status)))
      (message "%s" status))))

(defun supertag-view-walk-collapse ()
  "Hide the branch under the selected note."
  (interactive)
  (unless supertag-view-walk--state
    (user-error "No trail open"))
  (setq supertag-view-walk--state
        (supertag-view-walk-collapse-in supertag-view-walk--state
                                        (supertag-view-walk--current)))
  (supertag-view-walk--redraw))

(defun supertag-view-walk-toggle ()
  "Open the selected note's branch, or close it when it is open."
  (interactive)
  (unless supertag-view-walk--state
    (user-error "No trail open"))
  (if (supertag-view-walk--children supertag-view-walk--state
                                     (supertag-view-walk--current))
      (supertag-view-walk-collapse)
    (supertag-view-walk-expand)))

(defun supertag-view-walk-child ()
  "Step right: into the selected note's first child, expanding it first."
  (interactive)
  (unless supertag-view-walk--state
    (user-error "No trail open"))
  (unless (supertag-view-walk--children supertag-view-walk--state
                                        (supertag-view-walk--current))
    (supertag-view-walk-expand))
  (supertag-view-walk--choose
   (car (supertag-view-walk--children supertag-view-walk--state
                                      (supertag-view-walk--current)))))

(defun supertag-view-walk-parent ()
  "Step left: to the selected note's parent."
  (interactive)
  (supertag-view-walk--choose
   (plist-get (supertag-view-walk--entry supertag-view-walk--state
                                         (supertag-view-walk--current))
              :parent)))

(defun supertag-view-walk--sibling (delta)
  "Select the sibling DELTA places from the selection."
  (let* ((id (supertag-view-walk--current))
         (parent (plist-get (supertag-view-walk--entry supertag-view-walk--state id)
                            :parent))
         (siblings (and parent (supertag-view-walk--children
                                supertag-view-walk--state parent)))
         (index (cl-position id siblings :test #'equal)))
    (when index
      (supertag-view-walk--choose
       (nth (max 0 (min (1- (length siblings)) (+ index delta))) siblings)))))

(defun supertag-view-walk-next-sibling ()
  "Select the next note of the same branch."
  (interactive)
  (supertag-view-walk--sibling 1))

(defun supertag-view-walk-previous-sibling ()
  "Select the previous note of the same branch."
  (interactive)
  (supertag-view-walk--sibling -1))

(defun supertag-view-walk-new-root ()
  "Start the trail again from a random note."
  (interactive)
  (let ((id (supertag-view-walk--random-id)))
    (unless id (user-error "No notes to start from"))
    (setq supertag-view-walk--state (supertag-view-walk-state id)
          supertag-view-walk--selection id)
    (supertag-view-walk--redraw)))

(defun supertag-view-walk-open-node ()
  "Visit the selected note in its Org buffer."
  (interactive)
  (when-let* ((id (supertag-view-walk--current)))
    (supertag-goto-node id)))

(defun supertag-view-walk-back-to-discovery ()
  "Return to the Discovery buffer, opening Discovery when it is gone."
  (interactive)
  (let ((buffer (get-buffer "*Supertag Discovery*")))
    (if (buffer-live-p buffer)
        (pop-to-buffer buffer)
      (supertag-discovery))))

(defun supertag-view-walk-copy-route ()
  "Copy the route from the root to the selected note as Org links."
  (interactive)
  (unless supertag-view-walk--state
    (user-error "No trail open"))
  (let ((route (supertag-view-walk-route supertag-view-walk--state
                                         (supertag-view-walk--current))))
    (kill-new (mapconcat (lambda (step)
                           (format "[[id:%s][%s]]"
                                   (car step)
                                   (replace-regexp-in-string "]" "\\]" (cadr step))))
                         route "\n"))
    (message "Copied %d step%s of the route" (length route)
             (if (= 1 (length route)) "" "s"))))

(defun supertag-view-walk--button (label command)
  "Insert a button named LABEL running COMMAND."
  (insert-text-button label
                      'face 'widget-button
                      'follow-link t
                      'action (lambda (&rest _) (call-interactively command)))
  (insert " "))

(defun supertag-view-walk--title-action (button)
  "Select the note BUTTON names and open or close its branch."
  (setq supertag-view-walk--selection (button-get button 'node-id))
  (supertag-view-walk-toggle))

(defvar supertag-view-walk-title-map
  (let ((map (make-sparse-keymap)))
    (define-key map [mouse-2] #'push-button)
    map)
  "Keymap on titles: a click opens or closes the branch.
RET is left to the mode, which visits the note.")

(defun supertag-view-walk--insert-title (label id)
  "Insert LABEL as the button for node ID."
  (let ((title (or (plist-get (supertag-view-walk--node id) :title) id)))
    (insert-text-button label
                        'face (if (equal id (supertag-view-walk--current))
                                  'supertag-view-chip1
                                'widget-button)
                        'node-id id
                        'supertag-entity-id id
                        'supertag-view-walk-title t
                        'follow-link t
                        'keymap supertag-view-walk-title-map
                        'help-echo title
                        'action #'supertag-view-walk--title-action)))

(defun supertag-view-walk--band-label (band)
  "Return BAND's label, or nil for the root."
  (pcase band
    ('strong "STRONG")
    ('related "RELATED")
    ('exploratory "EXPLORATORY")))

(defun supertag-view-walk--insert-detail (state id width)
  "Insert the full title and relation of ID in STATE, cut to WIDTH."
  (let* ((entry (supertag-view-walk--entry state id))
         (node (supertag-view-walk--node id))
         (band (supertag-view-walk--band-label (plist-get entry :band)))
         (score (plist-get entry :score))
         (file (plist-get node :file)))
    (insert (propertize (supertag-view-walk--fit (or (plist-get node :title) id) width)
                        'face 'supertag-view-entry)
            "\n")
    (when band
      (insert (propertize (format " %s " band) 'face 'supertag-view-chip3))
      (when (numberp score)
        (insert (propertize (format "  %.2f" score) 'face 'supertag-view-mute))))
    (when file
      (insert (if band "  " "")
              (propertize (supertag-view-walk--fit (file-name-nondirectory file)
                                                   (max 1 (- width 24)))
                          'face 'supertag-view-mute)))
    (insert "\n")))

(defun supertag-view-walk--fit-pixels (label cells face)
  "Return LABEL cut until, drawn in FACE, it fits CELLS columns of pixels.
CJK and ambiguous-width glyphs can be wider on screen than their
`string-width'; a title that overflows its column pushes the connectors
after it out of line."
  (if (not (and (display-graphic-p) (fboundp 'string-pixel-width)))
      label
    (let ((budget (* cells (frame-char-width))))
      (while (and (> (string-width label) 1)
                  (> (string-pixel-width (propertize label 'face face)) budget))
        (setq label (truncate-string-to-width
                     label (1- (string-width label)) nil nil "…")))
      label)))

(defun supertag-view-walk--pin (text column)
  "Return TEXT with its leading blank stretched to end at COLUMN.
Connectors then start on their grid column whatever the titles before
them measure in pixels."
  (if (and (> (length text) 0) (eq (aref text 0) ?\s))
      (let ((text (copy-sequence text)))
        (put-text-property 0 1 'display `(space :align-to ,(1+ column)) text)
        text)
    text))

(defun supertag-view-walk--window-width ()
  "Return the width to lay this buffer out to."
  (let ((window (get-buffer-window (current-buffer))))
    (max 20 (1- (if window (window-body-width window) 80)))))

(defun supertag-view-walk-render ()
  "Draw this buffer: masthead, actions, the trail, the selection, the keys."
  (interactive)
  (let* ((inhibit-read-only t)
         (state supertag-view-walk--state)
         (width (supertag-view-walk--window-width))
         (selected (and state (supertag-view-walk--current)))
         (layout (and state (supertag-view-walk-layout state width selected)))
         (order (and state (supertag-view-walk--pre-order state)))
         (expanded (and state (cl-count-if (lambda (id)
                                             (gethash id (plist-get state :expanded)))
                                           order)))
         (status (plist-get state :status))
         (target nil))
    (setq supertag-view-walk--width width)
    (erase-buffer)
    (insert (propertize " SUPERTAG / WALK " 'face 'supertag-view-chip1) "  "
            (propertize (format " %d NOTES / %d OPEN " (length order) (or expanded 0))
                        'face 'supertag-view-chip3)
            "\n\n")
    (supertag-view-walk--button "[ OPEN ]" #'supertag-view-walk-open-node)
    (supertag-view-walk--button "[ EXPAND ]" #'supertag-view-walk-expand)
    (supertag-view-walk--button "[ COLLAPSE ]" #'supertag-view-walk-collapse)
    (supertag-view-walk--button "[ COPY ROUTE ]" #'supertag-view-walk-copy-route)
    (supertag-view-walk--button "[ NEW ROOT ]" #'supertag-view-walk-new-root)
    (insert "\n\n")
    (if (not layout)
        (insert "No notes on the trail.\n")
      (when-let* ((crumbs (plist-get layout :crumbs)))
        (insert (propertize
                 (supertag-view-walk--fit
                  (concat (mapconcat (lambda (id)
                                       (or (plist-get (supertag-view-walk--node id) :title) id))
                                     crumbs " › ")
                          " ›")
                  width)
                 'face 'supertag-view-mute)
                "\n"))
      (dolist (segments (plist-get layout :lines))
        (let ((line-start (point))
              (column 0))
          (dolist (segment segments)
            (pcase-let ((`(,kind ,text ,id) segment))
              (if (eq kind 'title)
                  (progn
                    (when (equal id selected) (setq target (point)))
                    (supertag-view-walk--insert-title
                     (supertag-view-walk--fit-pixels
                      text (string-width text)
                      (if (equal id selected) 'supertag-view-chip1 'widget-button))
                     id))
                (insert (supertag-view-walk--pin
                         (propertize text 'face 'supertag-view-mute)
                         column))))
            (setq column (+ column (string-width (cadr segment)))))
          ;; Blank cells after the last title are padding, not content.
          (let ((end (point)))
            (skip-chars-backward " " line-start)
            (delete-region (point) end))
          (insert "\n")))
      (insert "\n")
      (supertag-view-walk--insert-detail state selected width))
    (when status
      (insert "\n" (propertize (supertag-view-walk--fit status width)
                               'face 'supertag-view-mute)
              "\n"))
    (insert "\n" (propertize
                  (supertag-view-walk--fit
                   "hjkl Move  e Expand  b Collapse  RET Visit  c Route  S New  d Discovery  q Quit"
                   width)
                  'face 'supertag-view-mute))
    (goto-char (or target (point-min)))))

(defun supertag-view-walk--follow-point ()
  "Select the title point moved onto, so TAB and the mouse pick a note."
  (when-let* ((id (and (get-text-property (point) 'supertag-view-walk-title)
                       (get-text-property (point) 'node-id))))
    (unless (equal id supertag-view-walk--selection)
      (supertag-view-walk--choose id))))

(defun supertag-view-walk--resize (window)
  "Lay the buffer out again when WINDOW's width changed."
  (with-current-buffer (window-buffer window)
    (when (and supertag-view-walk--state
               (not (equal supertag-view-walk--width
                           (supertag-view-walk--window-width))))
      (supertag-view-walk--redraw))))

(defun supertag-view-walk--release-modal-keys ()
  "Turn off meow and evil here, so hjkl reach the walk's own commands."
  (when (bound-and-true-p meow-mode)
    (meow-mode -1))
  (when (bound-and-true-p evil-local-mode)
    (ignore-errors (evil-local-mode -1))))

(define-derived-mode supertag-view-walk-mode special-mode "Walk"
  "Major mode for a semantic trail that grows to the right.
h and l step to the parent and into the branch, j and k move down
and up.  e expands the note at point, b collapses it, RET visits it,
d returns to Discovery.  A click on a title opens or closes its branch."
  :group 'supertag-view-walk
  (setq-local buffer-read-only t
              truncate-lines t
              cursor-type 'box)
  (supertag-view-walk--release-modal-keys)
  (add-hook 'post-command-hook #'supertag-view-walk--follow-point nil t)
  (add-hook 'window-size-change-functions #'supertag-view-walk--resize nil t)
  (when supertag-view-walk--state
    (supertag-view-walk--redraw)))

(define-key supertag-view-walk-mode-map (kbd "RET") #'supertag-view-walk-open-node)
(define-key supertag-view-walk-mode-map (kbd "o") #'supertag-view-walk-open-node)
(define-key supertag-view-walk-mode-map (kbd "e") #'supertag-view-walk-expand)
(define-key supertag-view-walk-mode-map (kbd "b") #'supertag-view-walk-collapse)
(define-key supertag-view-walk-mode-map (kbd "c") #'supertag-view-walk-copy-route)
(define-key supertag-view-walk-mode-map (kbd "S") #'supertag-view-walk-new-root)
(define-key supertag-view-walk-mode-map (kbd "n") #'supertag-view-walk-next-node)
(define-key supertag-view-walk-mode-map (kbd "p") #'supertag-view-walk-previous-node)
(define-key supertag-view-walk-mode-map (kbd "<down>") #'supertag-view-walk-next-node)
(define-key supertag-view-walk-mode-map (kbd "<up>") #'supertag-view-walk-previous-node)
(define-key supertag-view-walk-mode-map (kbd "<right>") #'supertag-view-walk-child)
(define-key supertag-view-walk-mode-map (kbd "l") #'supertag-view-walk-child)
(define-key supertag-view-walk-mode-map (kbd "<left>") #'supertag-view-walk-parent)
(define-key supertag-view-walk-mode-map (kbd "h") #'supertag-view-walk-parent)
(define-key supertag-view-walk-mode-map (kbd "j") #'supertag-view-walk-next-node)
(define-key supertag-view-walk-mode-map (kbd "k") #'supertag-view-walk-previous-node)
(define-key supertag-view-walk-mode-map (kbd "J") #'supertag-view-walk-next-sibling)
(define-key supertag-view-walk-mode-map (kbd "K") #'supertag-view-walk-previous-sibling)
(define-key supertag-view-walk-mode-map (kbd "d") #'supertag-view-walk-back-to-discovery)
(define-key supertag-view-walk-mode-map (kbd "TAB") #'forward-button)
(define-key supertag-view-walk-mode-map (kbd "<backtab>") #'backward-button)
(define-key supertag-view-walk-mode-map (kbd "g") #'supertag-view-walk-render)
(define-key supertag-view-walk-mode-map (kbd "q") #'quit-window)

(provide 'supertag-view-walk)
;;; supertag-view-walk.el ends here
