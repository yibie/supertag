;;; supertag-view-walk.el --- A semantic trail through the vault -*- lexical-binding: t; -*-

;; Commands: supertag-view-walk-toggle, supertag-view-walk-new-root,
;;           supertag-view-walk-expand, supertag-view-walk-collapse,
;;           supertag-view-walk-copy-route.
;; Lisp entry points: supertag-view-walk-state, supertag-view-walk-expand-in,
;;                    supertag-view-walk-scene, supertag-view-walk-rows.
;; Dependencies: cl-lib, subr-x, seq, supertag-core-store, supertag-node,
;; supertag-semantic (similarity), supertag-view-framework (faces); the view is
;; rendered by Discovery, which owns the buffer.

;;; Commentary:
;; Discovery already opens on a random sample of notes.  A walk turns one of
;; them into a root and lets the reader step to the notes closest in meaning,
;; keeping the route visible: cross-tag adjacency, and the path itself, which
;; no other view gives.
;;
;; The module holds one state and two renderings of it.  `supertag-view-walk-
;; scene' turns the state into geometry without touching a frame, so the text
;; renderer, the SVG renderer and the tests all read the same numbers.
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
(declare-function supertag-semantic--node "supertag-semantic" (id))
(declare-function supertag-semantic--hash "supertag-semantic" (node))
(declare-function supertag-semantic--score "supertag-semantic" (a b))
(declare-function supertag-store-get-collection "supertag-core-store" (name))
(defvar supertag-semantic--vectors)
(defvar supertag-semantic-model)
(defvar supertag-semantic-enabled)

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
  "Width in cells of one depth column in the scene."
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

(defun supertag-view-walk--score-candidates (state id node)
  "Return (ENTRIES . STATUS) scoring STATE's index against NODE, reached by ID."
  (let* ((vectors supertag-semantic--vectors)
         (entry (gethash id vectors)))
    (cond
     ((not entry)
      (cons nil "This node has no vector yet."))
     ((not (equal (car entry) (supertag-semantic--hash node)))
      (cons nil "This node's text changed; its vector is stale."))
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

(provide 'supertag-view-walk)
;;; supertag-view-walk.el ends here
