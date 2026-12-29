;;; supertag-superchat.el --- Supertag as tools of Superchat -*- lexical-binding: t; -*-

;; This file is part of org-supertag.

;;; Commentary:
;; A Superchat plugin, `supertag', that offers the read functions of
;; `supertag-api' to the model as tools: `supertag_query', `supertag_node',
;; `supertag_schema' and `supertag_day'.  Each tool is one entry of
;; `supertag-api-catalog'; this file only maps the entry onto
;; `superchat-tool-define' and renders the result as JSON.
;;
;; Every tool is of class `read': it changes nothing, and Superchat runs it
;; without asking.  What it returns, note titles and note text, goes to the
;; model's provider as any tool result does.
;;
;; No tool writes.  A write tool of a plugin would be asked about with its
;; arguments only, a node id and a value, not with the change it makes to
;; the Org text; until Superchat shows a plugin's change, Supertag offers
;; none.
;;
;; Supertag does not depend on Superchat.  Loading this file defines the
;; plugin once Superchat's plugin module is loaded, and not before.  Turn
;; it on with (supertag-superchat-enable), which waits for Superchat.
;; Naming the plugin in `superchat-plugins' works only when Supertag is
;; loaded before the chat opens; otherwise Superchat finds no such plugin
;; and the chat does not open.

;; `supertag-superchat-ask' hands one note to a Superchat chat: the note at
;; point in a Stream, the one a Node View shows, or the Org heading at
;; point.  It writes nothing to the note.

;; Commands: supertag-superchat-ask; Lisp entrypoints:
;; supertag-superchat-enable, supertag-superchat-disable,
;; supertag-superchat-define, supertag-superchat-ask-text.
;; Dependencies: cl-lib, subr-x, supertag-api; Superchat's superchat-plugin
;; and superchat-tools when they are loaded; lazily superchat-chat and
;; supertag-view-node, when a question is asked.
;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'supertag-api)

(declare-function superchat-plugin-define "superchat-plugin" (name &rest keys))
(declare-function superchat-tool-define "superchat-tools" (name &rest keys))
(declare-function superchat-tool-remove "superchat-tools" (name))

(defgroup supertag-superchat nil
  "Supertag as tools of Superchat."
  :group 'supertag)

(defcustom supertag-superchat-query-limit 50
  "Nodes `supertag_query' returns when the model names no limit."
  :type 'natnum
  :group 'supertag-superchat)

(defcustom supertag-superchat-max-nodes 200
  "The most nodes one call of `supertag_query' or `supertag_day' returns.
A larger limit from the model is lowered to it: Superchat cuts a long
result in the middle, and half a list cannot be read."
  :type 'natnum
  :group 'supertag-superchat)

(defcustom supertag-superchat-content-limit 20000
  "Characters of a node's text `supertag_node' returns; the rest is cut.
Superchat cuts a whole tool result too, so a longer text would lose the
node's links and references, which come after it."
  :type 'natnum
  :group 'supertag-superchat)

(defconst supertag-superchat--descriptions
  '(("query" . "Find notes in the person's Supertag vault of Org notes by tag, field, word, date or outline position. \
The query is one expression: (tag \"NAME\"), (property \"KEY\" \"VALUE\"), (term \"WORD\") for a \
word in title or text, (todo \"STATE\"), (priority \"A\"), (after \"DATE\"), (before \"DATE\"), \
(between \"START\" \"END\") with dates as YYYY-MM-DD or relative such as -7d, (under \"NODE\"), \
(children \"NODE\"), (siblings \"NODE\"), joined with (and ...), (or ...), (not ...). \
Returns each note's id, title, tags and file; read one with supertag_node.")
    ("node" . "Read one note of the person's Supertag vault by its id: title, text, tags, fields, \
named links, and the notes it refers to and is referred to by.")
    ("schema" . "Describe one tag of the person's Supertag vault: its name, aliases, description \
and how many notes carry it.")
    ("day" . "List what the person did in their Supertag vault on one day: the notes created that day, \
and the older notes whose text last changed that day, each with its time of day. \
A note changed on several days is listed only on the last one."))
  "API name to the description the model reads.
The first sentence is all the model sees before it loads the tool.")

(defun supertag-superchat--tool-name (entry)
  "Return the name of the tool for catalog ENTRY."
  (concat "supertag_" (plist-get entry :name)))

(defun supertag-superchat--type (type)
  "Return the Superchat argument type for the API parameter TYPE."
  (pcase type
    (:integer 'number)
    (:number 'number)
    (:boolean 'boolean)
    (_ 'string)))

(defun supertag-superchat--args (entry)
  "Return catalog ENTRY's parameters as `superchat-tool-define' arguments."
  (mapcar (lambda (parameter)
            (list :name (plist-get parameter :name)
                  :type (supertag-superchat--type (plist-get parameter :type))
                  :description (plist-get parameter :description)
                  :required (plist-get parameter :required)))
          (plist-get entry :parameters)))

(defun supertag-superchat--value (parameter args)
  "Return the value ARGS, a tool call's plist, gives PARAMETER, or nil.
A model writes a whole number as 20 or 20.0; an integer parameter takes
both."
  (let ((value (plist-get args (intern (concat ":" (plist-get parameter :name))))))
    (cond
     ((memq value '(:null :false)) nil)
     ((and (eq (plist-get parameter :type) :integer) (floatp value)
           (= value (ftruncate value)))
      (truncate value))
     ((and (stringp value) (string-blank-p value)) nil)
     (t value))))

(defun supertag-superchat--trim (name result)
  "Return RESULT of API function NAME, kept to a size a tool result holds."
  (if (and (equal name "node")
           (> (length (plist-get result :content)) supertag-superchat-content-limit))
      (let ((result (copy-sequence result)))
        (plist-put result :content
                   (substring (plist-get result :content) 0
                              supertag-superchat-content-limit))
        (append result (list :content-truncated t)))
    result))

(defun supertag-superchat--call (entry args)
  "Call the API function of catalog ENTRY with ARGS; return JSON.
An error of the function is signalled, and Superchat reports it to the
model as the call's result."
  (let* ((name (plist-get entry :name))
         (values (mapcar (lambda (parameter)
                           (let ((value (supertag-superchat--value parameter args)))
                             (when (and (plist-get parameter :required) (null value))
                               (error "%s needs %s" (supertag-superchat--tool-name entry)
                                      (plist-get parameter :name)))
                             value))
                         (plist-get entry :parameters))))
    (when (member name '("query" "day"))
      (setf (nth 1 values)
            (min supertag-superchat-max-nodes
                 (or (nth 1 values)
                     (if (equal name "query")
                         supertag-superchat-query-limit
                       supertag-superchat-max-nodes)))))
    (supertag-api-json
     (supertag-superchat--trim name (apply (plist-get entry :function) values)))))

(defun supertag-superchat--entries ()
  "Return the catalog entries offered as tools: those that only read."
  (cl-remove-if-not (lambda (entry) (eq (plist-get entry :effect) :read))
                    (supertag-api-catalog)))

(defun supertag-superchat--enable ()
  "Define one Superchat tool for each read function of the API."
  (dolist (entry (supertag-superchat--entries))
    (superchat-tool-define
     (supertag-superchat--tool-name entry)
     :class 'read
     :description (or (cdr (assoc (plist-get entry :name)
                                  supertag-superchat--descriptions))
                      (plist-get entry :description))
     :args (supertag-superchat--args entry)
     :function (let ((entry entry))
                 (lambda (args) (supertag-superchat--call entry args))))))

(defun supertag-superchat--disable ()
  "Remove the tools `supertag-superchat--enable' defined."
  (dolist (entry (supertag-superchat--entries))
    (superchat-tool-remove (supertag-superchat--tool-name entry))))

(defun supertag-superchat-define ()
  "Define the Superchat plugin `supertag'.
Superchat's plugin module must be loaded."
  (superchat-plugin-define
   'supertag
   :doc "Read the person's Supertag vault: query, node, schema, day."
   :enable #'supertag-superchat--enable
   :disable #'supertag-superchat--disable))

(declare-function superchat-plugin-enable "superchat-plugin" (name))
(declare-function superchat-plugin-disable "superchat-plugin" (name))

;;;###autoload
(defun supertag-superchat-enable ()
  "Offer Supertag's read tools to Superchat.
They are offered now when Superchat's plugin module is loaded, and as soon
as it loads otherwise; calling this without Superchat does nothing."
  (with-eval-after-load 'superchat-plugin
    (supertag-superchat-define)
    (superchat-plugin-enable 'supertag)))

(defun supertag-superchat-disable ()
  "Take Supertag's tools away from Superchat."
  (when (featurep 'superchat-plugin)
    (superchat-plugin-disable 'supertag)))

;;; Asking about one note

(defvar superchat-llm-provider)
(defvar superchat-llm-model)
(defvar supertag-view-node--current-node-id)
(declare-function superchat-tape-new-name "superchat-tape" ())
(declare-function superchat-tape-scope-of "superchat-tape" (directory))
(declare-function superchat-chat-open "superchat-chat" (tape &optional scope))
(declare-function superchat-chat-send "superchat-chat" (text &optional origin))
(declare-function supertag-view-stream--current-node-id "supertag-view-stream" ())
(declare-function supertag-view-node--current-entity-id "supertag-view-node" ())

(defcustom supertag-superchat-ask-default "Respond to this note."
  "What `supertag-superchat-ask' asks when the question is left empty."
  :type 'string
  :group 'supertag-superchat)

(defun supertag-superchat--node-here ()
  "Return the id of the node at point in a Stream, Node View or Org buffer."
  (cond
   ((derived-mode-p 'supertag-view-stream-mode)
    (supertag-view-stream--current-node-id))
   ((derived-mode-p 'supertag-view-node-mode)
    supertag-view-node--current-node-id)
   ((derived-mode-p 'org-mode)
    ;; lazy-require: the view loads only for a person who asks from Org.
    (require 'supertag-view-node)
    (supertag-view-node--current-entity-id))))

(defun supertag-superchat--chat-ready ()
  "Load Superchat 2's chat, or signal a `user-error' that says what is missing."
  (unless (and
           ;; lazy-require: Superchat is optional, loaded when a question is asked.
           (require 'superchat-chat nil t)
               (fboundp 'superchat-chat-send)
               (fboundp 'superchat-chat-open))
    (user-error "Asking about a note needs Superchat 2 on the load path")))

(defun supertag-superchat--model-label ()
  "Return the provider and model a question goes to, as PROVIDER/MODEL."
  (format "%s/%s"
          (or (bound-and-true-p superchat-llm-provider) "no provider")
          (or (bound-and-true-p superchat-llm-model) "no model")))

(defun supertag-superchat--quote (text)
  "Return TEXT as quoted lines."
  (concat "> " (replace-regexp-in-string "\n" "\n> " text t t)))

(defun supertag-superchat-ask-text (node-id question)
  "Return the request that asks QUESTION about the node NODE-ID.
It carries the note itself, its text cut at
`supertag-superchat-content-limit', so the model can answer without a
tool call; the id lets it read more with the Supertag tools."
  (let* ((node (supertag-api-node node-id))
         (content (string-trim (or (plist-get node :content) "")))
         (cut (> (length content) supertag-superchat-content-limit))
         (tags (mapconcat (lambda (tag) (concat "#" (plist-get tag :name)))
                          (plist-get node :tags) " "))
         (fields (cl-loop for (key value) on (plist-get node :properties) by #'cddr
                          collect (format "%s: %s"
                                          (string-remove-prefix ":" (format "%s" key))
                                          value))))
    (string-join
     (delq nil
           (list (cond ((string-empty-p (string-trim question))
                        supertag-superchat-ask-default)
                       ;; A chat takes a line that starts with / as a command.
                       ((string-prefix-p "/" (string-trim question))
                        (concat "Question: " (string-trim question)))
                       (t (string-trim question)))
                 ""
                 (format "The note (Supertag node %s%s):" node-id
                         (if-let* ((file (plist-get node :file)))
                             (format ", in %s" file)
                           ""))
                 ""
                 (supertag-superchat--quote
                  (string-join
                   (delq nil
                         (list (string-trim (concat "* " (plist-get node :title) "  " tags))
                               (and fields (string-join fields "\n"))
                               (and (not (string-empty-p content))
                                    (if cut
                                        (substring content 0 supertag-superchat-content-limit)
                                      content))))
                   "\n"))
                 (and cut "")
                 (and cut "The note's text is cut here; supertag_node gives the rest.")))
     "\n")))

;;;###autoload
(defun supertag-superchat-ask (node-id question)
  "Ask Superchat QUESTION about the node NODE-ID, in a chat of its own.
Interactively, the node is the one at point in a Stream, the one a Node
View shows, or the Org heading at point.  The note's title, fields and
text are sent to the model the prompt names; nothing is written to the
note.  Each call starts a new conversation, continued in its chat buffer.
The Supertag tools are turned on, so the model can read other notes."
  (interactive
   (let ((id (or (supertag-superchat--node-here)
                 (user-error "No Supertag node here"))))
     (supertag-superchat--chat-ready)
     (list id
           (read-string
            (format "Ask %s (sends this note's text) about %s: "
                    (supertag-superchat--model-label)
                    (truncate-string-to-width
                     (or (plist-get (supertag-api-node id) :title) "") 40 nil nil t))))))
  (supertag-superchat--chat-ready)
  (let* ((text (supertag-superchat-ask-text node-id question))
         (file (plist-get (supertag-api-node node-id) :file))
         (default-directory (if file (file-name-directory file) default-directory))
         (origin (append (list :buffer (if file (file-name-nondirectory file) (buffer-name)))
                         (and file (list :file file))
                         (list :mode "org-mode" :node node-id)))
         (buffer (superchat-chat-open (superchat-tape-new-name)
                                      (superchat-tape-scope-of default-directory))))
    (supertag-superchat-enable)
    (pop-to-buffer buffer)
    (superchat-chat-send text origin)
    buffer))

(with-eval-after-load 'superchat-plugin
  (supertag-superchat-define))

(provide 'supertag-superchat)
;;; supertag-superchat.el ends here
