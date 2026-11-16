;;; supertag-view-walk-svg.el --- Draw a walk scene as an SVG image -*- lexical-binding: t; -*-

;; Commands: none.
;; Lisp entry points: supertag-view-walk-svg-element.
;; Dependencies: svg, cl-lib, subr-x, supertag-view-walk (the scene), and the
;; faces the palette is read from.

;;; Commentary:
;; A walk is one state; its text renderer draws rows.  This file draws the
;; same scene as an image: one rectangle per node, one elbow per edge, the
;; titles inside the boxes, and the cursor as a stroke around the selected
;; node.  A GUI frame shows it above the rows, so the shape of a trail is
;; visible at a glance while every command still works on the rows.
;;
;; TextUI's `:image' leaf takes a file, not an image object, and sets no
;; `:map'.  The image is therefore written to a disposable cache file under
;; the data directory, named by a hash of the scene, the palette and the
;; pixel size, and clicks are carried by text properties the walk view adds
;; to the image's lines after a render.

;;; Code:
(require 'cl-lib)
(require 'subr-x)
(require 'svg)
(require 'supertag-view-walk)

(defgroup supertag-view-walk-svg nil
  "Image rendering of a walk scene."
  :group 'supertag-view-walk)

(defcustom supertag-view-walk-svg-height 20
  "Pixel height of one node row in the image."
  :type 'natnum :group 'supertag-view-walk-svg)

(defcustom supertag-view-walk-svg-font-size 12
  "Font size in pixels for the titles drawn in the image."
  :type 'natnum :group 'supertag-view-walk-svg)

(require 'supertag-view-framework nil t)
(defvar supertag-view-palette)
(defvar supertag-view--local-palette)

(defun supertag-view-walk-svg--role (face attribute)
  "Return FACE's ATTRIBUTE from the view palette in force, or nil.
Palettes are data (`supertag-view-palettes'), so a view that remaps its
faces cannot hide the colour from an image; `face-attribute' would."
  (when (boundp 'supertag-view-palettes)
    (let* ((name (or (and (boundp 'supertag-view--local-palette)
                          supertag-view--local-palette)
                     (and (boundp 'supertag-view-palette) supertag-view-palette)
                     'neon))
           (palette (assq name supertag-view-palettes))
           (entry (and palette (assq face (cdr palette))))
           (light (and entry (cadr entry)))
           (dark (and entry (cddr entry)))
           (spec (if (eq (frame-parameter nil 'background-mode) 'dark) dark light)))
      (plist-get spec attribute))))

(defun supertag-view-walk-svg--face (face attribute fallback)
  "Return FACE's ATTRIBUTE from the frame, or FALLBACK."
  (let ((value (ignore-errors (face-attribute face attribute nil t))))
    (if (and (stringp value) (not (string-empty-p value))
             (not (eq value 'unspecified)))
        value
      fallback)))

(defun supertag-view-walk-svg--palette ()
  "Return the colors the image is drawn with.
The panel and the band bars come from the view palette's data; the text and
the cursor come from the frame's own faces, which is what the rows below
the image use."
  (list
   :background (or (supertag-view-walk-svg--role 'supertag-view-panel :background)
                   (supertag-view-walk-svg--face 'default :background "#1f1f1f"))
   :surface (or (supertag-view-walk-svg--role 'supertag-view-panel :background)
                (supertag-view-walk-svg--face 'default :background "#1f1f1f"))
   :border (or (supertag-view-walk-svg--role 'supertag-view-rule :foreground)
               (supertag-view-walk-svg--face 'default :foreground "#8a8a8a"))
   :title (supertag-view-walk-svg--face 'default :foreground "#e6e6e6")
   :mute (or (supertag-view-walk-svg--role 'supertag-view-rule :foreground)
             (supertag-view-walk-svg--face 'default :foreground "#8a8a8a"))
   :cursor (or (supertag-view-walk-svg--face 'region :background "#4a6fa5")
               (supertag-view-walk-svg--role 'supertag-view-chip1 :background))))

(defun supertag-view-walk-svg--band-color (band palette)
  "Return PALETTE's color for relation BAND.
A band is an area, so it takes a chip background when the palette has one
and falls back to the palette's rule colour."
  (pcase band
    ('strong (or (supertag-view-walk-svg--role 'supertag-view-chip2 :background)
                 (plist-get palette :title)))
    ('related (or (supertag-view-walk-svg--role 'supertag-view-chip3 :background)
                  (plist-get palette :mute)))
    (_ (plist-get palette :border))))

(defun supertag-view-walk-svg--fit (text max-pixels)
  "Return TEXT shortened to MAX-PIXELS, with an ellipsis when it had to be.
Pixel width comes from the frame when there is one; without a frame it falls
back to 0.6 of the font size per character, which is close for Latin and for
CJK (two cells) alike."
  (let* ((unit (* 0.6 supertag-view-walk-svg-font-size))
         (cells (max 1 (floor (/ max-pixels unit))))
         (width (string-width text)))
    (if (<= width cells)
        text
      (concat (truncate-string-to-width text (max 1 (1- cells)) nil nil)
              "…"))))

(defun supertag-view-walk-svg--data (scene width palette &optional cursor-id-holder)
  "Return SCENE's SVG document as a string, sized WIDTH pixels wide.
SCENE is the geometry `supertag-view-walk-scene' returns; PALETTE supplies
the colors, and CURSOR-ID-HOLDER's `:cursor' names the selected node.
Every visible node takes one row, so the image and the text rows line up
one for one."
  (let* ((rows (plist-get scene :rows))
         (edges (plist-get scene :edges))
         (depth-count (max 1 (1+ (apply #'max 0 (mapcar (lambda (row) (plist-get row :depth)) rows)))))
         (row-height supertag-view-walk-svg-height)
         (column-width (max 1 (/ width depth-count)))
         (height (+ 2 (max row-height (* row-height (length rows)))))
         (svg (svg-create width height)))
    (svg-rectangle svg 0 0 width height
                   :fill (plist-get palette :background))
    (dolist (edge edges)
      (let* ((depth-of (lambda (node-id)
                         (or (plist-get (seq-find (lambda (row)
                                                    (equal (plist-get row :id) node-id))
                                                  rows)
                                        :depth)
                             0)))
             (y1 (+ (* row-height (plist-get edge :y1)) (/ row-height 2)))
             (y2 (+ (* row-height (plist-get edge :y2)) (/ row-height 2)))
             ;; Start at the parent box's right edge, end at the child's left.
             (x1 (- (* column-width (1+ (funcall depth-of (plist-get edge :from)))) 22))
             (x2 (+ (* column-width (funcall depth-of (plist-get edge :to))) 2)))
        (svg-line svg x1 y1 (/ (+ x1 x2) 2) y1
                  :stroke (plist-get palette :border) :stroke-width 1)
        (svg-line svg (/ (+ x1 x2) 2) y1 (/ (+ x1 x2) 2) y2
                  :stroke (plist-get palette :border) :stroke-width 1)
        (svg-line svg (/ (+ x1 x2) 2) y2 x2 y2
                  :stroke (plist-get palette :border) :stroke-width 1)))
    (dolist (row rows)
      (let* ((y (* row-height (plist-get row :y)))
             (x (+ (* column-width (plist-get row :depth)) 2))
             (w (- column-width 26))
             (text (or (plist-get (supertag-view-walk--node (plist-get row :id)) :title)
                       (plist-get row :id))))
        (svg-rectangle svg x (+ y 2) w (- row-height 4) :rx 3
                       :fill (plist-get palette :surface))
        ;; The band is an area, not an outline: a bar on the box's left edge.
        (svg-rectangle svg x (+ y 2) 3 (- row-height 4)
                       :fill (supertag-view-walk-svg--band-color
                              (plist-get row :band) palette))
        (svg-text svg (supertag-view-walk-svg--fit text (- w 12))
                  :x (+ x 6) :y (+ y (/ row-height 2) 4)
                  :font-family (or (ignore-errors
                                     (face-attribute 'default :family nil t))
                                   "monospace")
                  :font-size supertag-view-walk-svg-font-size
                  :fill (plist-get palette :title))))
    ;; The cursor is a stroke around the selected row.
    (when-let* ((cursor-id (plist-get cursor-id-holder :cursor))
                (cursor (seq-find (lambda (row) (equal (plist-get row :id) cursor-id))
                                  rows)))
      (let ((y (* row-height (plist-get cursor :y))))
        (svg-rectangle svg 0 y width row-height
                       :fill "none"
                       :stroke (plist-get palette :cursor)
                       :stroke-width 2)))
    (with-temp-buffer (svg-print svg) (buffer-string))))

(defun supertag-view-walk-svg--cache-file (state width)
  "Return the cache file for STATE drawn at WIDTH pixels."
  (let* ((dir (expand-file-name "walk" supertag-data-directory))
         (key (secure-hash 'sha1
                           (prin1-to-string
                            (list width supertag-view-walk-svg-height
                                  supertag-view-walk-svg-font-size
                                  (supertag-view-walk-svg--palette)
                                  (plist-get state :cursor)
                                  (face-attribute 'default :family nil t)
                                  (mapcar (lambda (row)
                                            (list (plist-get row :id)
                                                  (plist-get row :band)
                                                  (plist-get row :x)
                                                  (plist-get row :y)
                                                  (plist-get (supertag-view-walk--node
                                                              (plist-get row :id))
                                                             :title)))
                                          (plist-get (supertag-view-walk-scene state) :rows)))))))
    (make-directory dir t)
    (expand-file-name (format "%s.svg" key) dir)))

(defun supertag-view-walk-svg-element (walk width-chars)
  "Return a TextUI `:image' element for WALK at WIDTH-CHARS, or nil.
Nil when the frame cannot show an image, so the caller keeps its rows."
  (when (and (display-graphic-p)
             (fboundp 'svg-image)
             (plist-get walk :root))
    (let* ((scene (supertag-view-walk-scene walk))
           (rows (plist-get scene :rows))
           (width (max 1 (* width-chars (frame-char-width))))
           (file (supertag-view-walk-svg--cache-file walk width)))
      (unless (file-readable-p file)
        (let ((coding-system-for-write 'utf-8-unix))
          (with-temp-file file
            (insert (supertag-view-walk-svg--data scene width
                                                  (supertag-view-walk-svg--palette)
                                                  walk))))
        ;; One scene on screen means one file on disk.
        (dolist (old (directory-files (file-name-directory file) t "\\.svg\\'"))
          (unless (equal old file) (ignore-errors (delete-file old)))))
      (list :type :image :file file :rows (max 1 (length rows))
            :alt (make-string width-chars ?\s)))))

(provide 'supertag-view-walk-svg)
;;; supertag-view-walk-svg.el ends here
