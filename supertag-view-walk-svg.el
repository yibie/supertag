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
  "Pixel height of one node row in the image when no frame sets one.
With a frame, the height follows its line height so the image slices sit on
the same rhythm as the text."
  :type 'natnum :group 'supertag-view-walk-svg)

(defcustom supertag-view-walk-svg-box-width 260
  "Pixel width of one node box; the column may be wider."
  :type 'natnum :group 'supertag-view-walk-svg)

(defun supertag-view-walk-svg--row-height ()
  "Return the row height this frame draws at."
  (let ((height (and (display-graphic-p) (frame-char-height))))
    (if (and (integerp height) (> height 0)) height
      supertag-view-walk-svg-height)))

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
   ;; The selected row's tint: the theme's own selection colour when it has
   ;; one, so the row reads as chosen rather than as another band.
   :surface (or (supertag-view-walk-svg--face 'region :background "#d8d8d8")
                (supertag-view-walk-svg--role 'supertag-view-chip3 :background))
   :selected-text (supertag-view-walk-svg--face 'default :foreground "#e6e6e6")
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

(defun supertag-view-walk-svg--fit (text max-pixels &optional font-size)
  "Return TEXT shortened to MAX-PIXELS, with an ellipsis when it had to be.
Pixel width comes from the frame when there is one; without a frame it falls
back to 0.6 of the font size per character, which is close for Latin and for
CJK (two cells) alike."
  (let* ((unit (* 0.6 (or font-size supertag-view-walk-svg-font-size)))
         (cells (max 1 (floor (/ max-pixels unit))))
         (width (string-width text)))
    (if (<= width cells)
        text
      (concat (truncate-string-to-width text (max 1 (1- cells)) nil nil)
              "…"))))

(defun supertag-view-walk-svg--data (scene width palette &optional cursor-id-holder)
  "Return SCENE's SVG document as a string for a WIDTH-pixel slot.
The trail is drawn as an indented outline, not as boxes: one row per node,
a band bar in the band's colour, the title at the row's own size, and the
band named at the right edge when there is room.  A parent's guide drops
from its indent to its children, so depth reads at a glance.  PALETTE is
`supertag-view-walk-svg--palette'; CURSOR-ID-HOLDER's `:cursor' names the
selected node, which gets a tint and an accent bar."
  (let* ((rows (plist-get scene :rows))
         (edges (plist-get scene :edges))
         (row-height (supertag-view-walk-svg--row-height))
         (font-size (max 9 (- row-height 4)))
         (indent-step 20)
         (height (max row-height (* row-height (max 1 (length rows)))))
         (image-width (max 1 width))
         (label-room (>= (floor (/ image-width (max 1 (frame-char-width)))) 100))
         (label-width 84)
         (cursor-id (plist-get cursor-id-holder :cursor))
         (font-family (or (ignore-errors (face-attribute 'default :family nil t))
                          "monospace"))
         (family (concat font-family ", PingFang SC, Hiragino Sans GB, "
                         "Noto Sans CJK SC, Microsoft YaHei, sans-serif"))
         (svg (svg-create image-width height)))
    (svg-rectangle svg 0 0 image-width height :fill (plist-get palette :background))
    ;; Guides first, so rows sit on top of them.
    (dolist (edge edges)
      (let* ((from (plist-get edge :from))
             (to (plist-get edge :to))
             (parent (seq-find (lambda (row) (equal (plist-get row :id) from)) rows))
             (child (seq-find (lambda (row) (equal (plist-get row :id) to)) rows))
             (x (+ 6 (* indent-step (plist-get parent :depth))))
             (y1 (+ (* row-height (plist-get parent :y)) row-height))
             (y2 (+ (* row-height (plist-get child :y)) (/ row-height 2))))
        (when (and parent child)
          (svg-line svg (+ x 14) y2 (+ x 18) y2
                    :stroke (plist-get palette :border) :stroke-width 1)
          (svg-line svg x y1 x (1- y2)
                    :stroke (plist-get palette :border) :stroke-width 1))))
    (dolist (row rows)
      (let* ((depth (plist-get row :depth))
             (y (* row-height (plist-get row :y)))
             (x (+ 6 (* indent-step depth)))
             (text (or (plist-get (supertag-view-walk--node (plist-get row :id)) :title)
                       (plist-get row :id)))
             (selected (and cursor-id (equal cursor-id (plist-get row :id))))
             (band (pcase (plist-get row :band)
                     ('strong "STRONG")
                     ('related "RELATED")
                     ('exploratory "EXPLORATORY")
                     (_ "")))
             (title-room (- image-width x (if label-room (+ label-width 16) 12))))
        (when selected
          (svg-rectangle svg 0 y image-width row-height
                         :fill (plist-get palette :surface)))
        ;; The band is an area: a bar at the row's left edge.
        (svg-rectangle svg x (+ y 3) 4 (- row-height 6)
                       :fill (supertag-view-walk-svg--band-color
                              (plist-get row :band) palette))
        (when selected
          (svg-rectangle svg 0 y 3 row-height :fill (plist-get palette :cursor)))
        (svg-text svg (supertag-view-walk-svg--fit text (max 20 title-room) font-size)
                  :x (+ x 12) :y (+ y (/ row-height 2) (/ font-size 2.6))
                  :font-family family :font-size font-size
                  :fill (plist-get palette :title))
        (when (and label-room (not (string-empty-p band)))
          (svg-text svg band
                    :x (- image-width 10) :y (+ y (/ row-height 2) (/ font-size 2.6))
                    :text-anchor "end"
                    :font-family family :font-size (max 8 (- font-size 1))
                    :fill (plist-get palette :title)))))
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
           ;; Exactly the slot TextUI will give the image: one cell per row
           ;; and one cell per column, so nothing is scaled and the text is
           ;; drawn at its own size.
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
