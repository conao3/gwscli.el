;;; gwscli-mail.el --- Gmail threads and drafts through gwscli -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Naoya Yamashita

;; Author: Naoya Yamashita <conao3@gmail.com>
;; URL: https://github.com/conao3/gwscli.el
;; SPDX-License-Identifier: GPL-3.0-or-later

;; This program is free software: you can redistribute it and/or modify
;; it under the terms of the GNU General Public License as published by
;; the Free Software Foundation, either version 3 of the License, or
;; (at your option) any later version.

;; This program is distributed in the hope that it will be useful,
;; but WITHOUT ANY WARRANTY; without even the implied warranty of
;; MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the
;; GNU General Public License for more details.

;; You should have received a copy of the GNU General Public License
;; along with this program.  If not, see <https://www.gnu.org/licenses/>.

;;; Commentary:

;; `gwscli-mail' lists the Gmail threads that match a query.  Threads open
;; in a folded viewer, and new messages and replies are saved as Gmail
;; drafts.  Nothing in this file sends mail.

;;; Code:

(require 'bookmark)
(require 'cl-lib)
(require 'gwscli)
(require 'mail-extr)
(require 'message)
(require 'subr-x)
(require 'vow)

(defcustom gwscli-mail-query "in:inbox"
  "Gmail search query that `gwscli-mail' offers by default."
  :type 'string
  :group 'gwscli)

(defcustom gwscli-mail-page-size 50
  "Number of threads to request at once, from 1 to 50."
  :type '(integer :match (lambda (_ value) (and (integerp value) (<= 1 value 50))))
  :group 'gwscli)

(defcustom gwscli-mail-own-addresses nil
  "Addresses to leave out of the recipients of a reply to all.
`user-mail-address' is always left out."
  :type '(repeat string)
  :group 'gwscli)

(defvar-local gwscli-mail--query nil
  "Query shown in the current buffer.")

(defvar-local gwscli-mail--threads nil
  "Threads of the current buffer, as (LOADED-AT . THREAD) elements.")

(defvar-local gwscli-mail--next-page nil
  "Token of the next result page, or nil.")

(defvar-local gwscli-mail--omitted 0
  "Number of threads that Google left out of the results.")

(defvar-local gwscli-mail--state nil
  "State of the search: nil, `loading', `done', or (error . MESSAGE).")

(defvar-local gwscli-mail--token nil
  "Token that cancels the running requests of the current buffer.")

(defvar gwscli-mail--changes (make-hash-table :test #'equal)
  "Operations performed on threads in this session, by thread ID.
Each value is a plist with the running operation `:pending', the last
completed `:status', the label IDs `:on' and `:off', and the completion
time `:time'.")

;;; Labels

(defvar gwscli-mail--labels nil
  "Cached labels as (LOADED-AT . LABELS), or nil.")

(defconst gwscli-mail--system-labels
  '("INBOX" "STARRED" "IMPORTANT" "UNREAD")
  "System labels that label commands offer.")

(defun gwscli-mail--fetch-labels (&optional token)
  "Return a vow for the Gmail labels, using a cache of ten minutes.
TOKEN cancels the request."
  (if (and gwscli-mail--labels
           (< (- (float-time) (car gwscli-mail--labels)) 600))
      (vow-resolved (cdr gwscli-mail--labels))
    (vow-then (gwscli--call "gmail" "list_labels" nil token)
              (lambda (data)
                (let ((labels (alist-get 'labels data)))
                  (setq gwscli-mail--labels (cons (float-time) labels))
                  labels)))))

(defun gwscli-mail--label-name (id)
  "Return the display name of the label ID."
  (let ((label (seq-find (lambda (label) (equal (alist-get 'labelId label) id))
                         (cdr gwscli-mail--labels))))
    (if (member id gwscli-mail--system-labels)
        (downcase id)
      (or (alist-get 'name label) id))))

(defun gwscli-mail--read-label (prompt &optional ids)
  "Read a label with PROMPT and return its ID.
Offer only the label IDS when non-nil."
  (let* ((labels (vow-wait (gwscli-mail--fetch-labels)
                           (or gwscli-process-timeout 30)))
         (choices
          (cl-loop for id in (or ids
                                 (append
                                  gwscli-mail--system-labels
                                  (cl-loop for label in labels
                                           when (equal (alist-get 'labelType label) "USER")
                                           collect (alist-get 'labelId label))))
                   collect (cons (gwscli--sanitize-oneline
                                  (gwscli-mail--label-name id))
                                 id)))
         (name (completing-read prompt choices nil t)))
    (or (cdr (assoc name choices))
        (user-error "No label selected"))))

;;; Thread data

(defun gwscli-mail--messages (thread)
  "Return the messages of THREAD."
  (alist-get 'messages thread))

(defun gwscli-mail--message-time (message)
  "Return the timestamp of MESSAGE in seconds, defaulting to zero."
  (let ((time (gwscli--parse-time (alist-get 'date message))))
    (if time (float-time time) 0)))

(defun gwscli-mail--latest (thread)
  "Return the message of THREAD with the latest date."
  (car (sort (gwscli-mail--messages thread)
             :key #'gwscli-mail--message-time
             :reverse t)))

(defun gwscli-mail--name (message address)
  "Return the display name of ADDRESS in MESSAGE, or ADDRESS itself."
  (let ((entry (seq-find (lambda (entry)
                           (equal (alist-get 'emailAddress entry) address))
                         (alist-get 'addressDisplayNames message))))
    (or (alist-get 'displayName entry) address "")))

(defun gwscli-mail--change-applies-p (change loaded-at)
  "Return non-nil if CHANGE is newer than data requested at LOADED-AT."
  (> (or (plist-get change :time) 0) loaded-at))

(defun gwscli-mail--thread-labels (thread loaded-at)
  "Return the label IDs of THREAD requested at LOADED-AT.
Labels changed from Emacs since then are taken into account."
  (let ((labels (seq-uniq
                 (seq-mapcat (lambda (message) (alist-get 'labelIds message))
                             (gwscli-mail--messages thread))))
        (change (gethash (alist-get 'id thread) gwscli-mail--changes)))
    (if (gwscli-mail--change-applies-p change loaded-at)
        (seq-union (seq-difference labels (plist-get change :off))
                   (plist-get change :on))
      labels)))

(defun gwscli-mail--thread-status (thread loaded-at)
  "Return (TEXT . FACE) for operations on THREAD requested at LOADED-AT.
Return nil when no operation is running or recorded."
  (let ((change (gethash (alist-get 'id thread) gwscli-mail--changes)))
    (cond
     ((plist-get change :pending)
      (cons (plist-get change :pending) 'gwscli-pending))
     ((and (plist-get change :status)
           (gwscli-mail--change-applies-p change loaded-at))
      (cons (plist-get change :status) 'gwscli-done)))))

(defun gwscli-mail--format-date (time)
  "Return a short local date for TIME."
  (cond
   ((null time) "")
   ((equal (format-time-string "%F" time)
           (format-time-string "%F" (gwscli--display-time)))
    (format-time-string "%H:%M" time))
   (t (format-time-string "%Y-%m-%d" time))))

(defvar-local gwscli-mail--row-times nil
  "Latest message timestamps by thread ID for the displayed rows.")

(defun gwscli-mail--rows ()
  "Build mail rows and refresh their date sort keys."
  (setq gwscli-mail--row-times (make-hash-table :test #'equal))
  (mapcar (lambda (item) (gwscli-mail--row item gwscli-mail--row-times))
          gwscli-mail--threads))

(defun gwscli-mail--row (item &optional times)
  "Return the row ID and the cells for ITEM of `gwscli-mail--threads'.
Record the first timestamp for each thread ID in TIMES when supplied.
The cells are the date, the sender, the labels, and the subject."
  (pcase-let* ((`(,loaded-at . ,thread) item)
               (id (alist-get 'id thread))
               (latest (gwscli-mail--latest thread))
               (time (gwscli--parse-time (alist-get 'date latest)))
               (status (gwscli-mail--thread-status thread loaded-at))
               (labels (gwscli-mail--thread-labels thread loaded-at))
               (face (cond (status (cdr status))
                           ((member "UNREAD" labels) 'gwscli-heading)))
               (count (alist-get 'messageCount thread))
               (names (cl-loop for id in labels
                               unless (or (equal id "UNREAD")
                                          (string-prefix-p "CATEGORY_" id))
                               collect (gwscli-mail--label-name id)))
               (subject (or (seq-some (lambda (message)
                                        (let ((subject (alist-get 'subject message)))
                                          (and (stringp subject)
                                               (not (string-blank-p subject))
                                               subject)))
                                      (gwscli-mail--messages thread))
                            "(no subject)"))
               (label-text (string-join (if status (cons (car status) names) names)
                                        ",")))
    ;; Match the first occurrence, like `gwscli-mail--find'.
    (when (and times (not (gethash id times)))
      (puthash id (if time (float-time time) 0) times))
    (list (cons 'thread id)
          (vector
           (gwscli--cell (gwscli-mail--format-date time) face
                         (gwscli--format-time time))
           (gwscli--cell (concat
                          (gwscli-mail--name latest (alist-get 'sender latest))
                          (if (and count (> count 1)) (format " (%d)" count) ""))
                         face (gwscli--sanitize-oneline (alist-get 'sender latest)))
           (gwscli--cell label-text (or face 'gwscli-pending)
                         (gwscli--sanitize-oneline label-text))
           (gwscli--cell subject face
                         (gwscli--sanitize-oneline (alist-get 'snippet latest)))))))

(defun gwscli-mail--find (id)
  "Return the element of `gwscli-mail--threads' for the thread ID."
  (seq-find (lambda (item) (equal (alist-get 'id (cdr item)) id))
            gwscli-mail--threads))

(defun gwscli-mail--row-older-p (left right)
  "Return non-nil if the thread of row LEFT is older than that of RIGHT."
  (< (gethash (cdar left) gwscli-mail--row-times 0)
     (gethash (cdar right) gwscli-mail--row-times 0)))

;;; Searching

(defun gwscli-mail--load (&optional more)
  "Search for `gwscli-mail--query' and render the current buffer.
Append the next page when MORE is non-nil; otherwise replace the threads.
The rows stay visible until the results arrive."
  (let* ((buffer (current-buffer))
         (time (float-time))
         (token (vow-token-create))
         (search
          (progn
            (vow-token-cancel gwscli-mail--token)
            (setq gwscli-mail--token token
                  gwscli-mail--state 'loading)
            (gwscli--call "gmail" "search_threads"
                          (list :query gwscli-mail--query
                                :pageSize gwscli-mail-page-size
                                :pageToken (and more gwscli-mail--next-page))
                          token))))
    (gwscli--catch
     (vow-then
      (gwscli-mail--fetch-labels token)
      (lambda (_)
        (when (buffer-live-p buffer)
          (with-current-buffer buffer
            (funcall gwscli--render-function)))))
     #'ignore)
    (gwscli--catch
     (vow-then
      search
      (lambda (data)
        (when (and (buffer-live-p buffer) (not (vow-token-cancelled token)))
          (with-current-buffer buffer
            (let ((new (mapcar (lambda (thread) (cons time thread))
                               (alist-get 'threads data)))
                  (omitted (cl-loop
                            for entry in (alist-get 'omittedReasonCounts
                                                    (alist-get 'omittedContent data))
                            sum (or (alist-get 'omittedCount entry) 0)))
                  (page (alist-get 'nextPageToken data)))
              (setq gwscli-mail--threads
                    (if more
                        (seq-uniq (append gwscli-mail--threads new)
                                  (lambda (left right)
                                    (equal (alist-get 'id (cdr left))
                                           (alist-get 'id (cdr right)))))
                      new)
                    gwscli-mail--omitted (if more
                                             (+ gwscli-mail--omitted omitted)
                                           omitted)
                    gwscli-mail--next-page (and page
                                                (not (string-empty-p page))
                                                page)
                    gwscli-mail--state 'done)
              (funcall gwscli--render-function))))))
     (lambda (reason)
       (when (buffer-live-p buffer)
         (with-current-buffer buffer
           (setq gwscli-mail--state (cons 'error (gwscli--error-text reason)))
           (funcall gwscli--render-function)))))
    (funcall gwscli--render-function)))

(defun gwscli-mail--status-lines ()
  "Return the footer lines for the search of the current buffer."
  (append
   (pcase gwscli-mail--state
     ('loading (list "Searching..."))
     (`(error . ,_) (list gwscli-mail--state))
     ('done
      (list (cond
             (gwscli-mail--next-page "More threads are available; press + to load them.")
             (gwscli-mail--threads "End of search results.")
             (t (format "No threads match %s."
                        (gwscli--sanitize-oneline gwscli-mail--query)))))))
   (and (> gwscli-mail--omitted 0)
        (list (format "Google left out %d threads, for example suspected spam."
                      gwscli-mail--omitted)))))

(defun gwscli-mail--render ()
  "Rebuild the rows of the current thread list."
  (setq tabulated-list-entries (gwscli-mail--rows)
        mode-line-process (and (eq gwscli-mail--state 'loading) ":searching"))
  (gwscli--print-list)
  (gwscli--set-footer (gwscli-mail--status-lines))
  (force-mode-line-update))

(defun gwscli-mail--cancel ()
  "Cancel the requests of the current buffer."
  (vow-token-cancel gwscli-mail--token))

(defun gwscli-mail-load-more ()
  "Load the next page of threads."
  (interactive nil gwscli-mail-mode gwscli-dashboard-mode)
  (cond
   ((eq gwscli-mail--state 'loading) (user-error "A search is already running"))
   ((null gwscli-mail--next-page) (user-error "No more threads"))
   (t (gwscli-mail--load t))))

;;; Thread operations

(defvar-local gwscli-mail--thread nil
  "Thread shown in the current viewer buffer, as (LOADED-AT . THREAD).")

(defun gwscli-mail--current ()
  "Return (LOADED-AT . THREAD) for the thread at point."
  (or gwscli-mail--thread
      (pcase (tabulated-list-get-id)
        (`(thread . ,id) (gwscli-mail--find id)))
      (user-error "No thread at point")))

(defun gwscli-mail--thread-buffers-update ()
  "Show the current state of the threads in every buffer."
  (gwscli--render-buffers 'gwscli-mail--threads)
  (dolist (buffer (buffer-list))
    (when (buffer-local-value 'gwscli-mail--thread buffer)
      (with-current-buffer buffer
        (gwscli-mail--thread-header)))))

(defun gwscli-mail--change (action pending plist &optional labels)
  "Run ACTION on the thread at point and record the change.
PENDING describes the running operation.  PLIST holds what changes once
it succeeds: `:status', `:on', and `:off'.  Pass the label IDS in LABELS."
  (let* ((id (alist-get 'id (cdr (gwscli-mail--current))))
         (old (gethash id gwscli-mail--changes)))
    (when (plist-get old :pending)
      (user-error "Another operation on this thread is still running"))
    (let ((vow (gwscli--call "gmail" action (list :threadId id :labelIds labels))))
      (puthash id (plist-put (copy-sequence old) :pending pending)
               gwscli-mail--changes)
      (gwscli-mail--thread-buffers-update)
      (gwscli--catch
       (vow-then
        vow
        (lambda (_)
          (let ((on (plist-get plist :on))
                (off (plist-get plist :off)))
            (puthash id
                     (list :status (if (plist-member plist :status)
                                       (plist-get plist :status)
                                     (plist-get old :status))
                           :on (seq-union (seq-difference (plist-get old :on) off) on)
                           :off (seq-union (seq-difference (plist-get old :off) on) off)
                           :time (float-time))
                     gwscli-mail--changes))
          (gwscli-mail--thread-buffers-update)))
       (lambda (reason)
         (if old
             (puthash id old gwscli-mail--changes)
           (remhash id gwscli-mail--changes))
         (gwscli-mail--thread-buffers-update)
         (message "%s" (gwscli--error-text reason)))))))

(defun gwscli-mail--change-and-advance (action pending plist &optional labels)
  "Call `gwscli-mail--change' and move to the next row at once.
ACTION, PENDING, PLIST and LABELS are passed on."
  (gwscli-mail--change action pending plist labels)
  (unless gwscli-mail--thread
    (forward-line 1)))

(defun gwscli-mail-archive ()
  "Archive the thread at point by removing the Inbox label."
  (interactive nil gwscli-mail-mode gwscli-mail-thread-mode gwscli-dashboard-mode)
  (gwscli-mail--change-and-advance
   "unlabel_thread" "archiving" '(:status "archived" :off ("INBOX")) '("INBOX")))

(defun gwscli-mail-trash ()
  "Move the thread at point to the Trash.
Google asks for an approval of each thread."
  (interactive nil gwscli-mail-mode gwscli-mail-thread-mode gwscli-dashboard-mode)
  (gwscli-mail--change-and-advance
   "trash_thread" "trashing" '(:status "trashed")))

(defun gwscli-mail-restore ()
  "Undo the archive or trash operation on the thread at point.
Only operations performed from Emacs in this session can be undone."
  (interactive nil gwscli-mail-mode gwscli-mail-thread-mode gwscli-dashboard-mode)
  (pcase (plist-get (gethash (alist-get 'id (cdr (gwscli-mail--current)))
                             gwscli-mail--changes)
                    :status)
    ("archived"
     (gwscli-mail--change "label_thread" "restoring"
                          '(:status nil :on ("INBOX")) '("INBOX")))
    ("trashed"
     (gwscli-mail--change "untrash_thread" "restoring" '(:status nil)))
    (_ (user-error "Emacs did not archive or trash this thread"))))

(defun gwscli-mail--toggle-label (label)
  "Add or remove the LABEL ID on the thread at point."
  (pcase-let ((`(,loaded-at . ,thread) (gwscli-mail--current)))
    (if (member label (gwscli-mail--thread-labels thread loaded-at))
        (gwscli-mail--change "unlabel_thread" "updating"
                             (list :off (list label)) (list label))
      (gwscli-mail--change "label_thread" "updating"
                           (list :on (list label)) (list label)))))

(defun gwscli-mail-toggle-unread ()
  "Mark the thread at point as read, or as unread when it is read."
  (interactive nil gwscli-mail-mode gwscli-mail-thread-mode gwscli-dashboard-mode)
  (gwscli-mail--toggle-label "UNREAD"))

(defun gwscli-mail-toggle-star ()
  "Star the thread at point, or remove its star."
  (interactive nil gwscli-mail-mode gwscli-mail-thread-mode gwscli-dashboard-mode)
  (gwscli-mail--toggle-label "STARRED"))

(defun gwscli-mail-add-label ()
  "Add a label to the thread at point."
  (interactive nil gwscli-mail-mode gwscli-mail-thread-mode gwscli-dashboard-mode)
  (gwscli-mail--current)
  (let ((label (gwscli-mail--read-label "Add label: ")))
    (gwscli-mail--change "label_thread" "updating"
                         (list :on (list label)) (list label))))

(defun gwscli-mail-remove-label ()
  "Remove a label from the thread at point."
  (interactive nil gwscli-mail-mode gwscli-mail-thread-mode gwscli-dashboard-mode)
  (pcase-let* ((`(,loaded-at . ,thread) (gwscli-mail--current))
               (labels (seq-difference (gwscli-mail--thread-labels thread loaded-at)
                                       '("DRAFT" "SENT" "TRASH" "SPAM" "CHAT"))))
    (unless labels
      (user-error "This thread has no removable label"))
    (let ((label (gwscli-mail--read-label "Remove label: " labels)))
      (gwscli-mail--change "unlabel_thread" "updating"
                           (append (and (equal label "INBOX")
                                        '(:status "archived"))
                                   (list :off (list label)))
                           (list label)))))

(defun gwscli-mail-browse ()
  "Open the thread at point in Gmail on the web."
  (interactive nil gwscli-mail-mode gwscli-mail-thread-mode gwscli-dashboard-mode)
  (gwscli--browse (alist-get 'viewUrl (cdr (gwscli-mail--current)))))

(defun gwscli-mail-copy-url ()
  "Copy the Gmail URL of the thread at point."
  (interactive nil gwscli-mail-mode gwscli-mail-thread-mode gwscli-dashboard-mode)
  (gwscli--copy-url (alist-get 'viewUrl (cdr (gwscli-mail--current)))))

;;; Thread list

(defvar-keymap gwscli-mail-mode-map
  :doc "Keymap for `gwscli-mail-mode'."
  :parent (make-composed-keymap special-mode-map tabulated-list-mode-map)
  "RET" #'gwscli-mail-open
  "s" #'gwscli-mail-search
  "+" #'gwscli-mail-load-more
  "a" #'gwscli-mail-archive
  "d" #'gwscli-mail-trash
  "U" #'gwscli-mail-restore
  "u" #'gwscli-mail-toggle-unread
  "*" #'gwscli-mail-toggle-star
  "l" #'gwscli-mail-add-label
  "L" #'gwscli-mail-remove-label
  "c" #'gwscli-mail-compose
  "b" #'gwscli-mail-browse
  "w" #'gwscli-mail-copy-url)

(define-derived-mode gwscli-mail-mode tabulated-list-mode "Gmail"
  "Major mode for the Gmail threads that match a query."
  :interactive nil
  (setq tabulated-list-format
        [("Date" 10 gwscli-mail--row-older-p)
         ("From" 24 t)
         ("Labels" 20 t)
         ("Subject" 0 t)]
        tabulated-list-sort-key '("Date" . t))
  (tabulated-list-init-header)
  (setq-local gwscli-mail--threads nil)
  (setq-local gwscli--render-function #'gwscli-mail--render)
  (setq-local revert-buffer-function (lambda (&rest _) (gwscli-mail--load)))
  (setq-local bookmark-make-record-function #'gwscli-mail--bookmark-record)
  (add-hook 'kill-buffer-hook #'gwscli-mail--cancel nil t))

;;;###autoload
(defun gwscli-mail (query)
  "List the Gmail threads that match QUERY."
  (interactive
   (list (read-string (format-prompt "Gmail query" gwscli-mail-query)
                      nil 'gwscli-mail-history gwscli-mail-query)))
  (let ((buffer (get-buffer-create
                 (format "*gwscli-mail: %s*" (gwscli--sanitize-oneline query)))))
    (with-current-buffer buffer
      (unless (derived-mode-p 'gwscli-mail-mode)
        (gwscli-mail-mode))
      (setq gwscli-mail--query query)
      (gwscli-mail--load))
    (pop-to-buffer-same-window buffer)))

(defvar gwscli-mail-history nil
  "History of Gmail queries.")

(defun gwscli-mail-search (query)
  "List the Gmail threads that match QUERY, starting from the current one."
  (interactive
   (list (read-string "Gmail query: " gwscli-mail--query 'gwscli-mail-history))
   gwscli-mail-mode)
  (gwscli-mail query))

(defun gwscli-mail--bookmark-record ()
  "Return a bookmark record for the current thread list or thread."
  (let ((id (alist-get 'id (cdr gwscli-mail--thread))))
    `(,(buffer-name)
      ,@(if id `((thread . ,id)) `((query . ,gwscli-mail--query)))
      (handler . gwscli-mail-bookmark-jump))))

;;;###autoload
(defun gwscli-mail-bookmark-jump (bookmark)
  "Open the thread list or the thread that BOOKMARK describes."
  (if-let* ((id (bookmark-prop-get bookmark 'thread)))
      (set-buffer (gwscli-mail--open-id id))
    (gwscli-mail (bookmark-prop-get bookmark 'query))))

;;; Thread viewer

(defvar-local gwscli-mail--images nil
  "Non-nil if the current thread viewer may load remote images.")

(defvar-local gwscli-mail--thread-id nil
  "ID of the thread that the current viewer shows.")

(defvar-keymap gwscli-mail-thread-mode-map
  :doc "Keymap for `gwscli-mail-thread-mode'."
  :parent special-mode-map
  "TAB" #'gwscli-mail-toggle-fold
  "RET" #'gwscli-mail-toggle-fold
  "n" #'gwscli-mail-next-message
  "p" #'gwscli-mail-previous-message
  "a" #'gwscli-mail-archive
  "d" #'gwscli-mail-trash
  "U" #'gwscli-mail-restore
  "u" #'gwscli-mail-toggle-unread
  "*" #'gwscli-mail-toggle-star
  "l" #'gwscli-mail-add-label
  "L" #'gwscli-mail-remove-label
  "r" #'gwscli-mail-reply
  "R" #'gwscli-mail-reply-all
  "c" #'gwscli-mail-compose
  "I" #'gwscli-mail-load-images
  "b" #'gwscli-mail-browse
  "w" #'gwscli-mail-copy-url)

(define-derived-mode gwscli-mail-thread-mode special-mode "Gmail-Thread"
  "Major mode for reading one Gmail thread."
  :interactive nil
  (setq-local untrusted-content t)
  (setq buffer-invisibility-spec nil)
  (setq-local revert-buffer-function (lambda (&rest _) (gwscli-mail--load-thread)))
  (setq-local bookmark-make-record-function #'gwscli-mail--bookmark-record)
  (add-hook 'kill-buffer-hook #'gwscli-mail--cancel nil t))

(defun gwscli-mail-open ()
  "Open the thread at point."
  (interactive nil gwscli-mail-mode gwscli-dashboard-mode)
  (pop-to-buffer (gwscli-mail--open-id
                  (alist-get 'id (cdr (gwscli-mail--current))))))

(defun gwscli-mail--open-id (id)
  "Return a viewer buffer that loads the thread ID."
  (let ((buffer (get-buffer-create
                 (format "*gwscli-thread: %s*" (gwscli--sanitize-oneline id)))))
    (with-current-buffer buffer
      (unless (derived-mode-p 'gwscli-mail-thread-mode)
        (gwscli-mail-thread-mode))
      (setq gwscli-mail--thread-id id)
      (gwscli-mail--load-thread))
    buffer))

(defun gwscli-mail--load-thread ()
  "Load the thread of the current viewer."
  (let ((buffer (current-buffer))
        (time (float-time))
        (token (vow-token-create)))
    (vow-token-cancel gwscli-mail--token)
    (setq gwscli-mail--token token
          mode-line-process ":loading")
    (unless gwscli-mail--thread
      (let ((inhibit-read-only t))
        (erase-buffer)
        (insert (propertize "Loading...\n" 'face 'gwscli-pending))))
    (gwscli--catch
     (vow-then
      (gwscli--call "gmail" "get_thread"
                    (list :threadId gwscli-mail--thread-id
                          :messageFormat "FULL_CONTENT")
                    token)
      (lambda (data)
        (when (buffer-live-p buffer)
          (with-current-buffer buffer
            (setq mode-line-process nil
                  gwscli-mail--thread (cons time data))
            (gwscli-mail--render-thread)))))
     (lambda (reason)
       (when (buffer-live-p buffer)
         (with-current-buffer buffer
           (setq mode-line-process nil)
           (let ((inhibit-read-only t)
                 (text (gwscli--error-text reason)))
             (if gwscli-mail--thread
                 (message "%s" text)
               (erase-buffer)
               (insert (propertize (concat text "\n") 'face 'error))))))))))

(defun gwscli-mail--thread-header ()
  "Update the header line of the current thread viewer."
  (pcase-let* ((`(,loaded-at . ,thread) gwscli-mail--thread)
               (status (gwscli-mail--thread-status thread loaded-at))
               (labels (mapcar #'gwscli-mail--label-name
                               (gwscli-mail--thread-labels thread loaded-at))))
    (setq header-line-format
          (gwscli--escape-header-line
           (concat (or (alist-get 'subject (car (gwscli-mail--messages thread)))
                       "(no subject)")
                   (and status (format " [%s]" (car status)))
                   (and labels (format " (%s)" (string-join labels ", "))))))
    (force-mode-line-update)))

(defun gwscli-mail--hide (start end symbol)
  "Let SYMBOL control the visibility of the text between START and END.
Symbols already present on the text are kept."
  (let ((position start))
    (while (< position end)
      (let ((next (next-single-property-change position 'invisible nil end)))
        (put-text-property position next 'invisible
                           (append (ensure-list
                                    (get-text-property position 'invisible))
                                   (list symbol)))
        (setq position next)))))

(defun gwscli-mail--fold (symbol fold)
  "Hide the text controlled by SYMBOL when FOLD is non-nil, or show it."
  (setq buffer-invisibility-spec
        (if fold
            (seq-union buffer-invisibility-spec (list (cons symbol t)))
          (remove (cons symbol t) buffer-invisibility-spec)))
  (force-window-update (current-buffer)))

(defun gwscli-mail--mark-citations (start end)
  "Mark runs of three or more lines quoted with `>' from START to END."
  (save-excursion
    (goto-char start)
    (while (re-search-forward "^\\(?:>.*\n\\)\\{3,\\}" end t)
      (put-text-property (match-beginning 0) (match-end 0)
                         'gwscli-quote (match-beginning 0)))))

(defun gwscli-mail--fold-citations (start end prefix)
  "Fold the quotations between START and END.
PREFIX makes the invisibility symbols unique."
  (save-excursion
    (let ((end (copy-marker end))
          (index 0))
      (goto-char start)
      (while (let ((quote (if (get-text-property (point) 'gwscli-quote)
                              (point)
                            (next-single-property-change (point) 'gwscli-quote
                                                         nil end))))
               (and (< quote end) (goto-char quote)))
        (let* ((quote-end (copy-marker
                           (next-single-property-change (point) 'gwscli-quote
                                                        nil end)))
               (symbol (intern (format "%s-quote-%d" prefix index)))
               (heading (point)))
          (setq index (1+ index))
          (insert (propertize (format "[%d quoted lines]"
                                      (count-lines heading quote-end))
                              'face 'gwscli-pending
                              'gwscli-mail-fold symbol))
          (let ((body (point)))
            (insert "\n")
            (gwscli-mail--hide body (1- quote-end) symbol))
          (gwscli-mail--fold symbol t)
          (goto-char quote-end))))))

(defun gwscli-mail--insert-recipients (message)
  "Insert the address lines of MESSAGE."
  (pcase-dolist (`(,title . ,addresses)
                 `(("From" . ,(ensure-list (alist-get 'sender message)))
                   ("To" . ,(alist-get 'toRecipients message))
                   ("Cc" . ,(alist-get 'ccRecipients message))
                   ("Bcc" . ,(alist-get 'bccRecipients message))))
    (when addresses
      (insert (propertize (concat title ": ") 'face 'gwscli-pending)
              (mapconcat
               (lambda (address)
                 (let ((name (gwscli-mail--name message address)))
                   (gwscli--sanitize-oneline
                    (if (equal name address)
                        address
                      (format "%s <%s>" name address)))))
               addresses ", ")
              "\n"))))

(defun gwscli-mail--insert-message (message index unfold)
  "Insert MESSAGE, whose position in its thread is INDEX.
Show its body when UNFOLD is non-nil."
  (let* ((start (point))
         (symbol (intern (format "gwscli-mail-message-%d" index)))
         (time (gwscli--parse-time (alist-get 'date message)))
         (html (alist-get 'htmlBody message)))
    (insert (propertize
             (format "%s  %s%s"
                     (gwscli--sanitize-oneline
                      (gwscli-mail--name message (alist-get 'sender message)))
                     (gwscli--format-time time)
                     (if (member "UNREAD" (alist-get 'labelIds message))
                         "  unread" ""))
             'face 'gwscli-heading
             'gwscli-mail-fold symbol
             'gwscli-mail-heading t))
    (let ((body (point)))
      (insert "\n")
      (gwscli-mail--insert-recipients message)
      (dolist (attachment (alist-get 'attachments message))
        (insert (propertize "Attachment: " 'face 'gwscli-pending)
                (gwscli--sanitize-oneline
                 (format "%s (%s)"
                         (or (alist-get 'filename attachment) "unnamed")
                         (or (alist-get 'mimeType attachment) "unknown type")))
                "\n"))
      (insert "\n")
      (let ((content (point)))
        (if (and (stringp html) (not (string-blank-p html))
                 (libxml-available-p))
            (gwscli--insert-html html gwscli-mail--images)
          (insert (string-trim-right
                   (gwscli--sanitize-text
                    (or (alist-get 'plaintextBody message)
                        (alist-get 'snippet message)
                        "")))
                  "\n")
          (gwscli-mail--mark-citations content (point)))
        (gwscli-mail--fold-citations content (point) symbol))
      (goto-char (point-max))
      (insert "\n")
      (gwscli-mail--hide body (1- (point)) symbol)
      (gwscli-mail--fold symbol (not unfold)))
    (put-text-property start (point) 'gwscli-mail-message message)))

(defun gwscli-mail--render-thread ()
  "Show the thread of the current viewer.
Fold every message that is read, except the last one."
  (let* ((inhibit-read-only t)
         (messages (sort (gwscli-mail--messages (cdr gwscli-mail--thread))
                         :key #'gwscli-mail--message-time))
         (last (car (last messages)))
         (target nil))
    (erase-buffer)
    (setq buffer-invisibility-spec nil)
    (seq-do-indexed
     (lambda (message index)
       (let ((unfold (or (eq message last)
                         (member "UNREAD" (alist-get 'labelIds message)))))
         (when (and unfold (not target))
           (setq target (point)))
         (gwscli-mail--insert-message message index unfold)))
     messages)
    (unless messages
      (insert (propertize "This thread has no messages to show.\n"
                          'face 'gwscli-pending)))
    (set-buffer-modified-p nil)
    (goto-char (or target (point-min)))
    (dolist (window (get-buffer-window-list nil nil t))
      (set-window-point window (point)))
    (gwscli-mail--thread-header)))

(defun gwscli-mail-toggle-fold ()
  "Fold or unfold the message or the quotation at point."
  (interactive nil gwscli-mail-thread-mode)
  (let ((symbol (or (get-text-property (line-beginning-position) 'gwscli-mail-fold)
                    (save-excursion
                      (beginning-of-line)
                      (gwscli-mail--heading-backward)
                      (get-text-property (point) 'gwscli-mail-fold)))))
    (unless symbol
      (user-error "Nothing to fold here"))
    (let ((fold (not (member (cons symbol t) buffer-invisibility-spec))))
      (gwscli-mail--fold symbol fold)
      (when (and fold (invisible-p (point)))
        (gwscli-mail--heading-backward)))))

(defun gwscli-mail--heading-backward ()
  "Move to the closest message heading at or before point."
  (beginning-of-line)
  (while (not (or (get-text-property (point) 'gwscli-mail-heading) (bobp)))
    (goto-char (previous-single-property-change (point) 'gwscli-mail-heading
                                                nil (point-min)))
    (beginning-of-line)))

(defun gwscli-mail-next-message ()
  "Move to the next message heading."
  (interactive nil gwscli-mail-thread-mode)
  (let ((position (next-single-property-change
                   (line-end-position) 'gwscli-mail-heading)))
    (unless position
      (user-error "No next message"))
    (goto-char position)))

(defun gwscli-mail-previous-message ()
  "Move to the previous message heading."
  (interactive nil gwscli-mail-thread-mode)
  (let ((origin (line-beginning-position)))
    (gwscli-mail--heading-backward)
    (when (= (point) origin)
      (when (bobp)
        (user-error "No previous message"))
      (forward-line -1)
      (gwscli-mail--heading-backward))))

(defun gwscli-mail-load-images ()
  "Load the remote images of this thread.
Senders can notice that you opened the message."
  (interactive nil gwscli-mail-thread-mode)
  (unless gwscli-mail--thread
    (user-error "The thread is not loaded yet"))
  (setq gwscli-mail--images t)
  (gwscli-mail--render-thread))

;;; Drafts

(defvar-local gwscli-mail--draft-id nil
  "ID of the Gmail draft that the current buffer updates, or nil.")

(defvar-local gwscli-mail--reply-to nil
  "ID of the message that the current draft replies to, or nil.")

(defvar-local gwscli-mail--saved nil
  "Fields of the draft as Gmail holds them, or nil.")

(defvar-local gwscli-mail--saving nil
  "Non-nil while the current draft is being saved.")

(defvar-keymap gwscli-mail-draft-mode-map
  :doc "Keymap for `gwscli-mail-draft-mode'."
  :parent message-mode-map
  "C-x C-s" #'gwscli-mail-save-draft
  "C-c C-c" #'gwscli-mail-save-draft
  "C-c C-s" #'gwscli-mail-save-draft
  "C-c C-k" #'gwscli-mail-discard-buffer
  "<remap> <save-buffer>" #'gwscli-mail-save-draft
  "<remap> <message-send>" #'gwscli-mail-save-draft
  "<remap> <message-send-and-exit>" #'gwscli-mail-save-draft
  "<remap> <message-dont-send>" #'gwscli-mail-save-draft
  "<remap> <message-kill-buffer>" #'gwscli-mail-discard-buffer
  "<remap> <mml-attach-file>" #'gwscli-mail-refuse-attachment
  "<remap> <mml-attach-buffer>" #'gwscli-mail-refuse-attachment
  "<remap> <mml-attach-external>" #'gwscli-mail-refuse-attachment)

(define-derived-mode gwscli-mail-draft-mode message-mode "Gmail-Draft"
  "Major mode for writing a Gmail draft.
\\<gwscli-mail-draft-mode-map>\\[gwscli-mail-save-draft] saves the draft in Gmail.
Sending from Emacs is disabled; send the draft from Gmail."
  :interactive nil
  (setq-local send-mail-function #'gwscli--forbid-send)
  (setq-local message-send-mail-function #'gwscli--forbid-send)
  (add-hook 'message-send-hook #'gwscli--forbid-send -100 t)
  (setq-local message-auto-save-directory nil))

(defun gwscli-mail-refuse-attachment ()
  "Explain that drafts cannot carry attachments."
  (interactive nil gwscli-mail-draft-mode)
  (user-error "Attachments are not supported; add them to the draft in Gmail"))

(defun gwscli-mail--addresses (header)
  "Return the plain addresses in the HEADER string."
  (when (and header (not (string-blank-p header)))
    (mapcar
     (lambda (entry)
       (let ((address (cadr entry)))
         (unless (and address (string-match-p "\\`[^@ \t\n]+@[^@ \t\n]+\\'" address))
           (user-error "Invalid address in: %s" (gwscli--sanitize-oneline header)))
         address))
     (mail-extract-address-components header t))))

(defun gwscli-mail--draft-fields ()
  "Return the fields of the current draft buffer as a flag plist."
  (save-excursion
    (save-restriction
      (widen)
      (message-narrow-to-headers)
      (let ((to (gwscli-mail--addresses (message-fetch-field "To")))
            (cc (gwscli-mail--addresses (message-fetch-field "Cc")))
            (bcc (gwscli-mail--addresses (message-fetch-field "Bcc")))
            (subject (message-fetch-field "Subject")))
        (widen)
        (message-goto-body)
        (let ((body (buffer-substring-no-properties (point) (point-max))))
          (list :to to :cc cc :bcc bcc
                :subject (and subject (not (string-blank-p subject)) subject)
                :body (and (not (string-blank-p body)) body)))))))

(defun gwscli-mail--check-cleared (fields)
  "Signal a user error if FIELDS clear a field that Gmail holds.
The Gmail draft update keeps the old value of an empty field."
  (cl-loop for (key value) on gwscli-mail--saved by #'cddr
           when (and value (null (plist-get fields key)))
           do (user-error "Gmail keeps the old value of an empty %s; clear it in Gmail"
                          (substring (symbol-name key) 1))))

(defun gwscli-mail--draft-header (state)
  "Show STATE in the header line of the current draft."
  (setq header-line-format
        (gwscli--escape-header-line
         (format "Gmail draft: %s.  Sending is disabled; C-x C-s saves the draft."
                 state)))
  (force-mode-line-update))

(defun gwscli-mail--store-draft (id fields)
  "Return a vow for the draft ID updated with FIELDS."
  (gwscli--call "gmail" "update_draft" (append (list :draftId id) fields)))

(defun gwscli-mail-save-draft ()
  "Save the current buffer as a Gmail draft.
The first save creates the draft, and later ones update it."
  (interactive nil gwscli-mail-draft-mode)
  (when gwscli-mail--saving
    (user-error "The draft is still being saved"))
  (let* ((buffer (current-buffer))
         (tick (buffer-chars-modified-tick))
         (fields (gwscli-mail--draft-fields))
         (reply gwscli-mail--reply-to)
         (created
          (lambda (data)
            (let ((id (alist-get 'id data)))
              (unless (and (stringp id) (not (string-empty-p id)))
                (signal 'gwscli-error
                        (list "gwscli returned no draft ID" 0 'invalid-json)))
              (when (buffer-live-p buffer)
                (with-current-buffer buffer
                  (setq gwscli-mail--draft-id id)))
              ;; Creating a reply appends the original message on the server,
              ;; so the update makes the draft match this buffer.
              (if reply (gwscli-mail--store-draft id fields) data))))
         (vow (progn
                (gwscli-mail--check-cleared fields)
                (unless (cl-loop for (_ value) on fields by #'cddr thereis value)
                  (user-error "The draft is empty"))
                (if gwscli-mail--draft-id
                    (gwscli-mail--store-draft gwscli-mail--draft-id fields)
                  (vow-then
                   (gwscli--call "gmail" "create_draft"
                                 (append fields (list :replyToMessageId reply)))
                   created)))))
    (setq gwscli-mail--saving t)
    (gwscli-mail--draft-header "saving")
    (gwscli--catch
     (vow-then
      vow
      (lambda (_)
        (when (buffer-live-p buffer)
          (with-current-buffer buffer
            (setq gwscli-mail--saving nil
                  gwscli-mail--saved fields)
            (when (= tick (buffer-chars-modified-tick))
              (set-buffer-modified-p nil))
            (gwscli-mail--draft-header "saved")))
        (message "Saved the Gmail draft")))
     (lambda (reason)
       (when (buffer-live-p buffer)
         (with-current-buffer buffer
           (setq gwscli-mail--saving nil)
           (gwscli-mail--draft-header "not saved")))
       (message "%s" (gwscli--error-text reason))))))

(defun gwscli-mail-discard-buffer ()
  "Close the draft buffer without saving.
A draft that was already saved stays in Gmail."
  (interactive nil gwscli-mail-draft-mode)
  (when (or (not (buffer-modified-p))
            (y-or-n-p "Discard the unsaved changes? "))
    (let ((saved gwscli-mail--draft-id))
      (set-buffer-modified-p nil)
      (kill-buffer)
      (when saved
        (message "The saved draft remains in Gmail")))))

(defun gwscli-mail--draft-buffer (name headers body &optional reply-to)
  "Show a draft buffer called NAME with HEADERS and BODY.
HEADERS is an alist of names and values.  REPLY-TO is the ID of the
message that the draft answers."
  (let ((buffer (generate-new-buffer name)))
    (with-current-buffer buffer
      (pcase-dolist (`(,header . ,value) headers)
        (insert header ": " (gwscli--sanitize-oneline value) "\n"))
      (insert mail-header-separator "\n" body)
      (gwscli-mail-draft-mode)
      (setq gwscli-mail--reply-to reply-to)
      (gwscli-mail--draft-header "not saved")
      (set-buffer-modified-p nil)
      (if reply-to
          (message-goto-body)
        (goto-char (point-min))
        (end-of-line)))
    (pop-to-buffer buffer)))

;;;###autoload
(defun gwscli-mail-compose ()
  "Write a new message and save it as a Gmail draft."
  (interactive)
  (gwscli-mail--draft-buffer "*gwscli-draft*"
                             '(("To" . "") ("Subject" . ""))
                             "\n"))

(defun gwscli-mail--own-address-p (address)
  "Return non-nil if ADDRESS belongs to the user."
  (seq-some (lambda (own) (and own (string-equal-ignore-case own address)))
            (cons user-mail-address gwscli-mail-own-addresses)))

(defun gwscli-mail--reply-recipients (message all)
  "Return (TO . CC) for a reply to MESSAGE.
Include every recipient when ALL is non-nil."
  (let* ((sender (alist-get 'sender message))
         (own (or (member "SENT" (alist-get 'labelIds message))
                  (gwscli-mail--own-address-p (or sender ""))))
         (to (if own
                 (alist-get 'toRecipients message)
               (ensure-list sender)))
         (others (and all
                      (append (unless own (alist-get 'toRecipients message))
                              (alist-get 'ccRecipients message)))))
    (cons to
          (seq-remove (lambda (address)
                        (or (gwscli-mail--own-address-p address)
                            (seq-contains-p to address #'string-equal-ignore-case)))
                      (seq-uniq others #'string-equal-ignore-case)))))

(defun gwscli-mail--citation (message)
  "Return the quoted body of MESSAGE with an attribution line."
  (let ((body (string-trim (gwscli--sanitize-text
                            (or (alist-get 'plaintextBody message)
                                (alist-get 'snippet message)))
                           "\n+")))
    (format "\n\nOn %s, %s wrote:\n%s\n"
            (gwscli--format-time (gwscli--parse-time (alist-get 'date message)))
            (gwscli--sanitize-oneline
             (gwscli-mail--name message (alist-get 'sender message)))
            (mapconcat (lambda (line)
                         (concat (if (string-prefix-p ">" line) ">" "> ") line))
                       (split-string body "\n")
                       "\n"))))

(defun gwscli-mail-reply (&optional all)
  "Write a draft that replies to the message at point.
With a prefix argument ALL, address every recipient."
  (interactive "P" gwscli-mail-thread-mode)
  (let ((message (get-text-property (point) 'gwscli-mail-message)))
    (unless message
      (user-error "No message at point"))
    (pcase-let ((`(,to . ,cc) (gwscli-mail--reply-recipients message all))
                (subject (or (alist-get 'subject message) "")))
      (gwscli-mail--draft-buffer
       "*gwscli-reply*"
       `(("To" . ,(string-join to ", "))
         ,@(and cc `(("Cc" . ,(string-join cc ", "))))
         ("Subject" . ,(if (string-match-p "\\`[ \t]*re:" (downcase subject))
                           subject
                         (concat "Re: " subject))))
       (gwscli-mail--citation message)
       (alist-get 'id message)))))

(defun gwscli-mail-reply-all ()
  "Write a draft that replies to every recipient of the message at point."
  (interactive nil gwscli-mail-thread-mode)
  (gwscli-mail-reply t))

(provide 'gwscli-mail)

;;; gwscli-mail.el ends here
