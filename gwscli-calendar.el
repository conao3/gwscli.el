;;; gwscli-calendar.el --- Google Calendar agenda through gwscli -*- lexical-binding: t; -*-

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

;; `gwscli-calendar' shows the events of several calendars by day.  Events
;; open in a detail buffer, and commands create, change, delete, and answer
;; them.

;;; Code:

(require 'bookmark)
(require 'cl-lib)
(require 'gwscli)
(require 'subr-x)
(require 'vow)

(defcustom gwscli-calendar-ids nil
  "IDs of the calendars to show, or nil for every calendar in the list."
  :type '(repeat string)
  :group 'gwscli)

(defcustom gwscli-calendar-days 7
  "Number of days that the agenda shows."
  :type '(integer :match (lambda (_ value) (and (integerp value) (< 0 value))))
  :group 'gwscli)

(defvar-local gwscli-calendar--start nil
  "First day of the current agenda as a YYYY-MM-DD string, or nil for today.")

(defvar-local gwscli-calendar--days nil
  "Number of days in the current agenda.")

(defvar-local gwscli-calendar--events nil
  "Events of the current buffer, as (CALENDAR . EVENT) elements.")

(defvar-local gwscli-calendar--calendars nil
  "Calendars that the current agenda has loaded.")

(defvar-local gwscli-calendar--state nil
  "State of the agenda: nil, `loading', `done', or (error . MESSAGE).")

(defvar-local gwscli-calendar--errors nil
  "Error lines of the calendars that could not be loaded.")

(defvar-local gwscli-calendar--token nil
  "Token that cancels the running requests of the current buffer.")

(defvar-local gwscli-calendar--event nil
  "Event shown in the current detail buffer, as (CALENDAR . EVENT).")

(defvar gwscli-calendar--pending (make-hash-table :test #'equal)
  "Running operations by (CALENDAR-ID . EVENT-ID), as status strings.")

;;; Dates

(defun gwscli-calendar--day-time (day &optional offset)
  "Return the start of DAY, a YYYY-MM-DD string, moved by OFFSET days."
  (pcase-let ((`(,_ ,_ ,_ ,date ,month ,year . ,_) (iso8601-parse-date day)))
    (encode-time (list 0 0 0 (+ date (or offset 0)) month year nil -1 nil))))

(defun gwscli-calendar--add-days (day offset)
  "Return DAY, a YYYY-MM-DD string, moved by OFFSET days."
  (format-time-string "%F" (gwscli-calendar--day-time day offset)))

(defun gwscli-calendar--today ()
  "Return today as a YYYY-MM-DD string."
  (format-time-string "%F"))

(defun gwscli-calendar--first-day ()
  "Return the first day of the current agenda."
  (or gwscli-calendar--start (gwscli-calendar--today)))

(defun gwscli-calendar--all-day-p (event)
  "Return non-nil if EVENT lasts whole days."
  (let ((start (alist-get 'start event)))
    (and (alist-get 'date start) (not (alist-get 'dateTime start)))))

(defun gwscli-calendar--boundary (event key)
  "Return the timestamp of the KEY, `start' or `end', of EVENT, or nil."
  (let* ((value (alist-get key event))
         (date (alist-get 'date value)))
    (or (gwscli--parse-time (alist-get 'dateTime value))
        (and date (ignore-errors (gwscli-calendar--day-time date))))))

(defun gwscli-calendar--on-day-p (event day)
  "Return non-nil if EVENT takes place on DAY, a YYYY-MM-DD string."
  (let ((start (gwscli-calendar--boundary event 'start))
        (end (gwscli-calendar--boundary event 'end))
        (day-start (gwscli-calendar--day-time day))
        (day-end (gwscli-calendar--day-time day 1)))
    (and start
         (time-less-p start day-end)
         (or (not (time-less-p start day-start))
             (and end (time-less-p day-start end))))))

(defun gwscli-calendar--when (event)
  "Return the full date and time range of EVENT."
  (let ((start (gwscli-calendar--boundary event 'start))
        (end (gwscli-calendar--boundary event 'end)))
    (if (gwscli-calendar--all-day-p event)
        (let ((first (alist-get 'date (alist-get 'start event)))
              (last (and end (gwscli-calendar--add-days
                              (alist-get 'date (alist-get 'end event)) -1))))
          (if (or (null last) (not (string< first last)))
              (format "%s all day" first)
            (format "%s to %s all day" first last)))
      (concat (gwscli--format-time start)
              (and end
                   (concat " to "
                           (if (equal (format-time-string "%F" start)
                                      (format-time-string "%F" end))
                               (format-time-string "%H:%M" end)
                             (gwscli--format-time end))))))))

(defun gwscli-calendar--day-range (event day)
  "Return the time of EVENT as shown on DAY."
  (if (gwscli-calendar--all-day-p event)
      "all day"
    (let* ((start (gwscli-calendar--boundary event 'start))
           (end (or (gwscli-calendar--boundary event 'end) start)))
      (concat (if (time-less-p start (gwscli-calendar--day-time day))
                  "....."
                (format-time-string "%H:%M" start))
              "-"
              (if (time-less-p (gwscli-calendar--day-time day 1) end)
                  "....."
                (format-time-string "%H:%M" end))))))

;;; Loading

(defun gwscli-calendar--pages (action plist key token &optional items)
  "Return a vow for the KEY elements of all result pages of ACTION.
PLIST holds the flags, TOKEN cancels the requests, and ITEMS are the
elements of the earlier pages."
  (vow-then
   (gwscli--call "calendar" action plist token)
   (lambda (data)
     (let ((items (append items (alist-get key data)))
           (page (alist-get 'nextPageToken data)))
       (if (and (stringp page) (not (string-empty-p page))
                (not (equal page (plist-get plist :pageToken))))
           (gwscli-calendar--pages action
                                   (plist-put (copy-sequence plist) :pageToken page)
                                   key token items)
         items)))))

(defun gwscli-calendar--fetch-calendars (&optional token)
  "Return a vow for the calendars to show, using TOKEN to cancel."
  (vow-then
   (gwscli-calendar--pages "list_calendars" '(:pageSize 250) 'calendars token)
   (lambda (calendars)
     (if gwscli-calendar-ids
         (mapcar (lambda (id)
                   (or (seq-find (lambda (calendar)
                                   (equal (alist-get 'id calendar) id))
                                 calendars)
                       `((id . ,id) (summary . ,id))))
                 gwscli-calendar-ids)
       calendars))))

(defun gwscli-calendar--fetch-events (calendars start days token)
  "Return a vow for the events of CALENDARS for DAYS days from START.
The value has the form (EVENTS . ERRORS).  TOKEN cancels the requests."
  (let ((from (format-time-string "%FT%T%:z" (gwscli-calendar--day-time start)))
        (to (format-time-string "%FT%T%:z"
                                (gwscli-calendar--day-time start days))))
    (vow-then
     (vow-all
      (mapcar
       (lambda (calendar)
         (vow-then
          (gwscli-calendar--pages "list_events"
                                  (list :calendarId (alist-get 'id calendar)
                                        :startTime from
                                        :endTime to
                                        :orderBy "startTime"
                                        :pageSize 250)
                                  'events token)
          (lambda (events)
            (cons (mapcar (lambda (event) (cons calendar event))
                          (seq-remove
                           (lambda (event)
                             (equal (alist-get 'status event) "cancelled"))
                           events))
                  nil))
          (lambda (reason)
            (if (eq (car-safe reason) 'vow-cancelled)
                (vow-rejected reason)
              (cons nil
                    (list (cons 'error
                                (format "%s: %s"
                                        (gwscli-calendar--calendar-name calendar)
                                        (gwscli--error-text reason)))))))))
       calendars))
     (lambda (results)
       (cons (mapcan (lambda (result) (copy-sequence (car result))) results)
             (mapcan (lambda (result) (copy-sequence (cdr result))) results))))))

(defun gwscli-calendar--load ()
  "Load the agenda of the current buffer and render it.
The rows stay visible until the events arrive."
  (let ((buffer (current-buffer))
        (token (vow-token-create))
        (start (gwscli-calendar--first-day))
        (days (or gwscli-calendar--days gwscli-calendar-days)))
    (vow-token-cancel gwscli-calendar--token)
    (setq gwscli-calendar--token token
          gwscli-calendar--state 'loading)
    (gwscli--catch
     (vow-then
      (vow-then
       (gwscli-calendar--fetch-calendars token)
       (lambda (calendars)
         (when (buffer-live-p buffer)
           (with-current-buffer buffer
             (setq gwscli-calendar--calendars calendars)))
         (gwscli-calendar--fetch-events calendars start days token)))
      (lambda (result)
        (when (and (buffer-live-p buffer) (not (vow-token-cancelled token)))
          (with-current-buffer buffer
            (setq gwscli-calendar--events (car result)
                  gwscli-calendar--errors (cdr result)
                  gwscli-calendar--state 'done)
            (funcall gwscli--render-function)))))
     (lambda (reason)
       (when (buffer-live-p buffer)
         (with-current-buffer buffer
           (setq gwscli-calendar--state (cons 'error (gwscli--error-text reason)))
           (funcall gwscli--render-function)))))
    (funcall gwscli--render-function)))

(defun gwscli-calendar--reload-buffers ()
  "Reload every buffer that shows events."
  (dolist (buffer (buffer-list))
    (when (and (local-variable-p 'gwscli-calendar--events buffer)
               (buffer-local-value 'gwscli--render-function buffer))
      (with-current-buffer buffer
        (gwscli-calendar--load)))))

(defun gwscli-calendar--cancel ()
  "Cancel the requests of the current buffer."
  (vow-token-cancel gwscli-calendar--token))

;;; Rows

(defun gwscli-calendar--calendar-name (calendar)
  "Return the one-line display name of CALENDAR."
  (gwscli--sanitize-oneline
   (or (alist-get 'summary calendar) (alist-get 'id calendar))))

(defun gwscli-calendar--self (event)
  "Return the attendee of EVENT that stands for the user, or nil."
  (seq-find (lambda (attendee) (alist-get 'self attendee))
            (alist-get 'attendees event)))

(defun gwscli-calendar--response-name (status)
  "Return the display name of the response STATUS."
  (pcase status
    ("needsAction" "no reply")
    ('nil "")
    (_ status)))

(defun gwscli-calendar--key (item)
  "Return the (CALENDAR-ID . EVENT-ID) key of ITEM."
  (cons (alist-get 'id (car item)) (alist-get 'id (cdr item))))

(defun gwscli-calendar--row (item day)
  "Return the row for ITEM on DAY."
  (pcase-let* ((`(,calendar . ,event) item)
               (key (gwscli-calendar--key item))
               (pending (gethash key gwscli-calendar--pending))
               (response (alist-get 'responseStatus (gwscli-calendar--self event)))
               (face (cond (pending 'gwscli-pending)
                           ((equal response "declined") 'gwscli-done)))
               (location (alist-get 'location event))
               (summary (or (alist-get 'summary event) "(no title)"))
               (name (gwscli-calendar--calendar-name calendar)))
    (list (list 'event (car key) (cdr key) day)
          (vector
           (gwscli--cell (gwscli-calendar--day-range event day) face
                         (gwscli-calendar--when event))
           (gwscli--cell name (or face 'gwscli-pending) name)
           (gwscli--cell (or pending (gwscli-calendar--response-name response))
                         face)
           (gwscli--cell (if (and location (not (string-blank-p location)))
                             (format "%s (%s)" summary location)
                           summary)
                         face)))))

(defun gwscli-calendar--sort-items (items)
  "Return ITEMS with all-day events first, then by start time and title."
  (sort items
        :key (lambda (item)
               (let ((event (cdr item)))
                 (list (if (gwscli-calendar--all-day-p event) 0 1)
                       (float-time (gwscli-calendar--boundary event 'start))
                       (or (alist-get 'summary event) ""))))))

(defun gwscli-calendar--day-rows (day)
  "Return the rows of DAY, with a marker for the current time today."
  (let* ((items (gwscli-calendar--sort-items
                 (seq-filter (lambda (item)
                               (gwscli-calendar--on-day-p (cdr item) day))
                             gwscli-calendar--events)))
         (row (lambda (item) (gwscli-calendar--row item day)))
         (now (gwscli--display-time)))
    (if (equal day (gwscli-calendar--today))
        (let ((before (seq-take-while
                       (lambda (item)
                         (or (gwscli-calendar--all-day-p (cdr item))
                             (time-less-p
                              (gwscli-calendar--boundary (cdr item) 'start) now)))
                       items)))
          (append (mapcar row before)
                  (list (list (list 'now day)
                              (vector (gwscli--cell (format-time-string "%H:%M" now)
                                                    'gwscli-heading)
                                      (gwscli--cell "---- now ----" 'gwscli-heading)
                                      "" "")))
                  (mapcar row (nthcdr (length before) items))))
      (mapcar row items))))

(defun gwscli-calendar--groups ()
  "Return the rows of the current agenda grouped by day.
Only today and days with events appear."
  (cl-loop with start = (gwscli-calendar--first-day)
           for offset below (or gwscli-calendar--days gwscli-calendar-days)
           for day = (gwscli-calendar--add-days start offset)
           for rows = (gwscli-calendar--day-rows day)
           when rows
           collect (cons (propertize
                          (format-time-string "%Y-%m-%d %A"
                                              (gwscli-calendar--day-time day))
                          'face 'gwscli-heading)
                         rows)))

(defun gwscli-calendar--status-lines ()
  "Return the footer lines for the agenda of the current buffer."
  (append
   (pcase gwscli-calendar--state
     ('loading (list "Loading events..."))
     (`(error . ,_) (list gwscli-calendar--state))
     ('done
      (let ((last (gwscli-calendar--add-days
                   (gwscli-calendar--first-day)
                   (1- (or gwscli-calendar--days gwscli-calendar-days)))))
        (list (format (if gwscli-calendar--events
                          "End of events from %s to %s."
                        "No events from %s to %s.")
                      (gwscli-calendar--first-day) last)))))
   gwscli-calendar--errors))

(defun gwscli-calendar--render ()
  "Rebuild the rows of the current agenda."
  (setq tabulated-list-groups (gwscli-calendar--groups)
        mode-line-process (and (eq gwscli-calendar--state 'loading) ":loading"))
  (gwscli--print-list)
  (gwscli--set-footer (gwscli-calendar--status-lines))
  (force-mode-line-update))

(defun gwscli-calendar--current ()
  "Return (CALENDAR . EVENT) for the event at point."
  (or gwscli-calendar--event
      (pcase (tabulated-list-get-id)
        (`(event ,calendar ,id ,_)
         (seq-find (lambda (item)
                     (equal (gwscli-calendar--key item) (cons calendar id)))
                   gwscli-calendar--events)))
      (user-error "No event at point")))

;;; Agenda

(defvar-keymap gwscli-calendar-mode-map
  :doc "Keymap for `gwscli-calendar-mode'."
  :parent (make-composed-keymap special-mode-map tabulated-list-mode-map)
  "RET" #'gwscli-calendar-open
  "f" #'gwscli-calendar-forward
  "B" #'gwscli-calendar-backward
  "." #'gwscli-calendar-today
  "j" #'gwscli-calendar-jump
  "c" #'gwscli-calendar-create
  "e" #'gwscli-calendar-edit
  "d" #'gwscli-calendar-delete
  "r" #'gwscli-calendar-respond
  "b" #'gwscli-calendar-browse
  "w" #'gwscli-calendar-copy-url)

(define-derived-mode gwscli-calendar-mode tabulated-list-mode "Calendar"
  "Major mode for the Google Calendar agenda."
  :interactive nil
  (setq tabulated-list-format
        [("Time" 11 nil) ("Calendar" 18 nil) ("Reply" 10 nil) ("Summary" 0 nil)]
        tabulated-list-sort-key nil)
  (tabulated-list-init-header)
  (setq-local gwscli-calendar--events nil)
  (setq-local gwscli--render-function #'gwscli-calendar--render)
  (setq-local revert-buffer-function (lambda (&rest _) (gwscli-calendar--load)))
  (setq-local bookmark-make-record-function #'gwscli-calendar--bookmark-record)
  (add-hook 'kill-buffer-hook #'gwscli-calendar--cancel nil t))

;;;###autoload
(defun gwscli-calendar (&optional start)
  "Show the Google Calendar agenda from START, a YYYY-MM-DD string.
Without START, the agenda begins today."
  (interactive)
  (let ((buffer (get-buffer-create "*gwscli-calendar*")))
    (with-current-buffer buffer
      (unless (derived-mode-p 'gwscli-calendar-mode)
        (gwscli-calendar-mode))
      (setq gwscli-calendar--start start)
      (gwscli-calendar--load))
    (pop-to-buffer-same-window buffer)))

(defun gwscli-calendar--bookmark-record ()
  "Return a bookmark record for the current agenda."
  `(,(buffer-name)
    (start . ,gwscli-calendar--start)
    (handler . gwscli-calendar-bookmark-jump)))

;;;###autoload
(defun gwscli-calendar-bookmark-jump (bookmark)
  "Open the agenda that BOOKMARK describes."
  (gwscli-calendar (bookmark-prop-get bookmark 'start)))

(defun gwscli-calendar--move (days)
  "Move the current agenda by DAYS days."
  (setq gwscli-calendar--start
        (gwscli-calendar--add-days (gwscli-calendar--first-day) days))
  (gwscli-calendar--load))

(defun gwscli-calendar-forward ()
  "Show the next days."
  (interactive nil gwscli-calendar-mode)
  (gwscli-calendar--move gwscli-calendar-days))

(defun gwscli-calendar-backward ()
  "Show the previous days."
  (interactive nil gwscli-calendar-mode)
  (gwscli-calendar--move (- gwscli-calendar-days)))

(defun gwscli-calendar-today ()
  "Show the agenda from today."
  (interactive nil gwscli-calendar-mode)
  (setq gwscli-calendar--start nil)
  (gwscli-calendar--load))

(defun gwscli-calendar-jump (day)
  "Show the agenda from DAY, a YYYY-MM-DD string."
  (interactive (list (read-string "Go to date (YYYY-MM-DD): ")) gwscli-calendar-mode)
  (pcase (gwscli-calendar--parse-input day)
    (`(,date) (setq gwscli-calendar--start date))
    (_ (user-error "Enter a date as YYYY-MM-DD")))
  (gwscli-calendar--load))

;;; Event details

(defvar-keymap gwscli-calendar-event-mode-map
  :doc "Keymap for `gwscli-calendar-event-mode'."
  :parent special-mode-map
  "e" #'gwscli-calendar-edit
  "d" #'gwscli-calendar-delete
  "r" #'gwscli-calendar-respond
  "b" #'gwscli-calendar-browse
  "w" #'gwscli-calendar-copy-url)

(define-derived-mode gwscli-calendar-event-mode special-mode "Calendar-Event"
  "Major mode for one Google Calendar event."
  :interactive nil
  (setq-local untrusted-content t)
  (setq-local revert-buffer-function
              (lambda (&rest _) (gwscli-calendar--load-event)))
  (setq-local bookmark-make-record-function
              #'gwscli-calendar--event-bookmark-record)
  (add-hook 'kill-buffer-hook #'gwscli-calendar--cancel nil t))

(defun gwscli-calendar--event-buffer (item)
  "Return a detail buffer that shows ITEM."
  (let* ((key (gwscli-calendar--key item))
         (buffer
          (or (seq-find
               (lambda (candidate)
                 (with-current-buffer candidate
                   (and (derived-mode-p 'gwscli-calendar-event-mode)
                        (equal key (gwscli-calendar--key gwscli-calendar--event)))))
               (buffer-list))
              (generate-new-buffer
               (format "*gwscli-event: %s*" (gwscli--sanitize-oneline (cdr key)))))))
    (with-current-buffer buffer
      (unless (derived-mode-p 'gwscli-calendar-event-mode)
        (gwscli-calendar-event-mode))
      (vow-token-cancel gwscli-calendar--token)
      (setq gwscli-calendar--token nil
            mode-line-process nil
            gwscli-calendar--event item)
      (gwscli-calendar--render-event))
    buffer))

(defun gwscli-calendar-open ()
  "Show the details of the event at point."
  (interactive nil gwscli-calendar-mode gwscli-dashboard-mode)
  (pop-to-buffer (gwscli-calendar--event-buffer (gwscli-calendar--current))))

(defun gwscli-calendar--event-bookmark-record ()
  "Return a bookmark record for the current event."
  (pcase-let ((`(,calendar . ,event) gwscli-calendar--event))
    `(,(or (alist-get 'summary event) (buffer-name))
      (calendar . ,(alist-get 'id calendar))
      (event . ,(alist-get 'id event))
      (handler . gwscli-calendar-event-bookmark-jump))))

;;;###autoload
(defun gwscli-calendar-event-bookmark-jump (bookmark)
  "Open the event that BOOKMARK describes."
  (let ((calendar (bookmark-prop-get bookmark 'calendar)))
    (set-buffer (gwscli-calendar--event-buffer
                 `(((id . ,calendar) (summary . ,calendar))
                   . ((id . ,(bookmark-prop-get bookmark 'event))))))
    (gwscli-calendar--load-event)))

(defun gwscli-calendar--load-event ()
  "Load the event of the current detail buffer again."
  (pcase-let ((buffer (current-buffer))
              (token (vow-token-create))
              (`(,calendar . ,event) gwscli-calendar--event))
    (vow-token-cancel gwscli-calendar--token)
    (setq gwscli-calendar--token token
          mode-line-process ":loading")
    (gwscli--catch
     (vow-then
      (gwscli--call "calendar" "get_event"
                    (list :calendarId (alist-get 'id calendar)
                          :eventId (alist-get 'id event))
                    token)
      (lambda (data)
        (when (and (buffer-live-p buffer) (not (vow-token-cancelled token)))
          (with-current-buffer buffer
            (setq mode-line-process nil
                  gwscli-calendar--event (cons calendar data))
            (gwscli-calendar--render-event)))))
     (lambda (reason)
       (when (and (buffer-live-p buffer) (not (vow-token-cancelled token)))
         (with-current-buffer buffer
           (setq mode-line-process nil)
           (force-mode-line-update))
         (message "%s" (gwscli--error-text reason)))))))

(defun gwscli-calendar--person (person)
  "Return the one-line name and address of PERSON."
  (let ((name (alist-get 'displayName person))
        (email (alist-get 'email person)))
    (gwscli--sanitize-oneline
     (if (and name email) (format "%s <%s>" name email) (or name email)))))

(defun gwscli-calendar--insert-field (title value &optional link)
  "Insert a line with TITLE and VALUE unless VALUE is blank.
Make VALUE a link when LINK is non-nil."
  (when (and (stringp value) (not (string-blank-p value)))
    (insert (propertize (format "%-11s" (concat title ":")) 'face 'gwscli-pending))
    (if link
        (gwscli--insert-link value)
      (insert (gwscli--sanitize-oneline value)))
    (insert "\n")))

(defun gwscli-calendar--render-event ()
  "Show the event of the current detail buffer."
  (pcase-let* ((`(,calendar . ,event) gwscli-calendar--event)
               (inhibit-read-only t)
               (conference (alist-get 'conferenceData event))
               (description (alist-get 'description event)))
    (erase-buffer)
    (insert (propertize (gwscli--sanitize-oneline
                         (or (alist-get 'summary event) "(no title)"))
                        'face 'gwscli-heading)
            "\n\n")
    (when (gwscli-calendar--boundary event 'start)
      (gwscli-calendar--insert-field "When" (gwscli-calendar--when event)))
    (gwscli-calendar--insert-field "Calendar"
                                   (gwscli-calendar--calendar-name calendar))
    (gwscli-calendar--insert-field "Where" (alist-get 'location event))
    (gwscli-calendar--insert-field
     "Meeting"
     (or (alist-get 'uri (alist-get 'videoEntryPoint conference))
         (alist-get 'conferenceUrl event))
     t)
    (gwscli-calendar--insert-field
     "Repeats" (string-join (alist-get 'recurrence event) "; "))
    (gwscli-calendar--insert-field
     "Organizer" (gwscli-calendar--person (alist-get 'organizer event)))
    (dolist (attendee (alist-get 'attendees event))
      (gwscli-calendar--insert-field
       "Guest"
       (concat (gwscli-calendar--person attendee)
               (when-let* ((status (alist-get 'responseStatus attendee)))
                 (format " (%s)" (gwscli-calendar--response-name status))))))
    (dolist (attachment (alist-get 'attachments event))
      (gwscli-calendar--insert-field "File" (alist-get 'title attachment))
      (gwscli-calendar--insert-field "" (alist-get 'fileUrl attachment) t))
    (gwscli-calendar--insert-field "Link" (alist-get 'htmlLink event) t)
    (when (and (stringp description) (not (string-blank-p description)))
      (insert "\n")
      (if (and (libxml-available-p) (string-match-p "<[a-zA-Z/]" description))
          (gwscli--insert-html description)
        (insert (gwscli--sanitize-text description) "\n")))
    (setq header-line-format
          (gwscli--escape-header-line (or (alist-get 'summary event) "(no title)")))
    (set-buffer-modified-p nil)
    (goto-char (point-min))))

(defun gwscli-calendar-browse ()
  "Open the event at point in Google Calendar on the web."
  (interactive nil gwscli-calendar-mode gwscli-calendar-event-mode gwscli-dashboard-mode)
  (gwscli--browse (alist-get 'htmlLink (cdr (gwscli-calendar--current)))))

(defun gwscli-calendar-copy-url ()
  "Copy the Google Calendar URL of the event at point."
  (interactive nil gwscli-calendar-mode gwscli-calendar-event-mode gwscli-dashboard-mode)
  (gwscli--copy-url (alist-get 'htmlLink (cdr (gwscli-calendar--current)))))

;;; Event operations

(defun gwscli-calendar--parse-input (string)
  "Parse STRING, a YYYY-MM-DD date with an optional HH:MM time.
Return (DATE) or (DATE TIME), or signal a user error."
  (unless (string-match
           (rx bos (* space)
               (group (= 4 digit) "-" (= 2 digit) "-" (= 2 digit))
               (? (+ (any " T")) (group (= 2 digit) ":" (= 2 digit)))
               (* space) eos)
           string)
    (user-error "Enter a time as YYYY-MM-DD HH:MM, or YYYY-MM-DD for all day"))
  (let* ((date (match-string 1 string))
         (time (match-string 2 string))
         (full (concat date " " (or time "00:00")))
         (parsed (ignore-errors (date-to-time (concat full ":00")))))
    (unless (and parsed
                 (equal (format-time-string "%F" parsed) date)
                 (or (null time) (string-match-p "\\`\\(?:[01][0-9]\\|2[0-3]\\):[0-5]" time)))
      (user-error "No such date or time: %s" (string-trim string)))
    (if time (list date time) (list date))))

(defun gwscli-calendar--time-flags (start end)
  "Return the flags for an event from START to END, two input strings.
Two dates without times make an all-day event that includes END."
  (pcase-let ((`(,start-date ,start-time) (gwscli-calendar--parse-input start))
              (`(,end-date ,end-time) (gwscli-calendar--parse-input end)))
    (cond
     ((and (null start-time) (null end-time))
      (when (string< end-date start-date)
        (user-error "The event ends before it starts"))
      (list :startTime (concat start-date "T00:00:00")
            :endTime (concat (gwscli-calendar--add-days end-date 1) "T00:00:00")
            :allDay t))
     ((and start-time end-time)
      (let ((from (date-to-time (format "%s %s:00" start-date start-time)))
            (to (date-to-time (format "%s %s:00" end-date end-time))))
        (unless (time-less-p from to)
          (user-error "The event must end after it starts"))
        (list :startTime (format-time-string "%FT%T%:z" from)
              :endTime (format-time-string "%FT%T%:z" to))))
     (t (user-error "Give a time for both the start and the end, or for neither")))))

(defun gwscli-calendar--input-times (event)
  "Return the start and end of EVENT as a list of input strings."
  (if (gwscli-calendar--all-day-p event)
      (list (alist-get 'date (alist-get 'start event))
            (gwscli-calendar--add-days (alist-get 'date (alist-get 'end event)) -1))
    (list (gwscli--format-time (gwscli-calendar--boundary event 'start))
          (gwscli--format-time (gwscli-calendar--boundary event 'end)))))

(defun gwscli-calendar--read-times (start end)
  "Read the times of an event with START and END as initial input."
  (let* ((start (read-string "Start (YYYY-MM-DD [HH:MM]): " start))
         (parsed (gwscli-calendar--parse-input start))
         (end (or end
                  (if (cdr parsed)
                      (gwscli--format-time
                       (time-add (date-to-time (concat (string-join parsed " ") ":00"))
                                 3600))
                    (car parsed)))))
    (gwscli-calendar--time-flags
     start (read-string "End (YYYY-MM-DD [HH:MM]): " end))))

(defun gwscli-calendar--notification (event)
  "Return the notification level for a change of EVENT.
Ask whether Google may email the other guests when there are any."
  (if (and (seq-some (lambda (attendee) (not (alist-get 'self attendee)))
                     (alist-get 'attendees event))
           (y-or-n-p "Let Google email the other guests about this? "))
      "ALL"
    "NONE"))

(defun gwscli-calendar--change (item pending action plist done)
  "Run ACTION with the flags PLIST for ITEM and reload the agendas.
PENDING describes the running operation, and DONE is the message to show
once it succeeds."
  (let* ((key (gwscli-calendar--key item))
         (detail gwscli-calendar--event)
         (buffer (current-buffer)))
    (when (gethash key gwscli-calendar--pending)
      (user-error "Another operation on this event is still running"))
    (let ((vow (gwscli--call "calendar" action
                             (append (list :calendarId (car key) :eventId (cdr key))
                                     plist))))
      (puthash key pending gwscli-calendar--pending)
      (gwscli--render-buffers 'gwscli-calendar--events)
      (gwscli--catch
       (vow-then
        vow
        (lambda (_)
          (remhash key gwscli-calendar--pending)
          (message "%s" done)
          (gwscli-calendar--reload-buffers)
          (when (and detail (buffer-live-p buffer))
            (if (equal action "delete_event")
                (kill-buffer buffer)
              (with-current-buffer buffer
                (gwscli-calendar--load-event))))))
       (lambda (reason)
         (remhash key gwscli-calendar--pending)
         (gwscli--render-buffers 'gwscli-calendar--events)
         (message "%s" (gwscli--error-text reason)))))))

(defun gwscli-calendar--read-calendar ()
  "Read a calendar and return its ID, or nil for the primary one."
  (let ((choices (mapcar (lambda (calendar)
                           (cons (gwscli-calendar--calendar-name calendar)
                                 (alist-get 'id calendar)))
                         gwscli-calendar--calendars)))
    (and choices
         (cdr (assoc (completing-read (format-prompt "Calendar" "primary")
                                      choices nil t)
                     choices)))))

(defun gwscli-calendar--day-at-point ()
  "Return the day of the row at point, or today."
  (pcase (tabulated-list-get-id)
    (`(event ,_ ,_ ,day) day)
    (_ (gwscli-calendar--today))))

;;;###autoload
(defun gwscli-calendar-create (summary times &optional calendar location)
  "Create an event called SUMMARY without guests.
TIMES is a plist from `gwscli-calendar--time-flags'.  CALENDAR is a
calendar ID, or nil for the primary calendar.  LOCATION is optional."
  (interactive
   (let ((summary (read-string "Title: ")))
     (list summary
           (gwscli-calendar--read-times (gwscli-calendar--day-at-point) nil)
           (gwscli-calendar--read-calendar)
           (read-string "Location: "))))
  (when (string-blank-p summary)
    (user-error "An event needs a title"))
  (gwscli--catch
   (vow-then
    (gwscli--call "calendar" "create_event"
                  (append (list :summary summary
                                :calendarId calendar
                                :location (and location
                                               (not (string-blank-p location))
                                               location)
                                :notificationLevel "NONE")
                          times))
    (lambda (_)
      (message "Created the event")
      (gwscli-calendar--reload-buffers)))))

(defun gwscli-calendar-edit ()
  "Change the title, time, and location of the event at point."
  (interactive nil gwscli-calendar-mode gwscli-calendar-event-mode gwscli-dashboard-mode)
  (pcase-let* ((item (gwscli-calendar--current))
               (event (cdr item))
               (`(,start ,end) (gwscli-calendar--input-times event))
               (summary (read-string "Title: " (alist-get 'summary event)))
               (times (gwscli-calendar--read-times start end))
               (old-location (or (alist-get 'location event) ""))
               (location (read-string "Location: " old-location))
               (changes
                (append
                 (unless (equal summary (alist-get 'summary event))
                   (list :summary summary))
                 (unless (equal times (gwscli-calendar--time-flags start end))
                   times)
                 (unless (equal location old-location)
                   (list :location location)))))
    (when (or (string-blank-p summary)
              (and (string-blank-p location) (not (string-blank-p old-location))))
      (user-error "Clear a title or a location in Google Calendar on the web"))
    (unless changes
      (user-error "Nothing changed"))
    (gwscli-calendar--change
     item "updating" "update_event"
     (append changes
             (list :notificationLevel (gwscli-calendar--notification event)))
     "Updated the event")))

(defun gwscli-calendar-delete ()
  "Delete the event at point after a confirmation."
  (interactive nil gwscli-calendar-mode gwscli-calendar-event-mode gwscli-dashboard-mode)
  (let* ((item (gwscli-calendar--current))
         (event (cdr item)))
    (when (y-or-n-p (format "Delete \"%s\"? "
                            (gwscli--sanitize-oneline (alist-get 'summary event))))
      (gwscli-calendar--change
       item "deleting" "delete_event"
       (list :notificationLevel (gwscli-calendar--notification event))
       "Deleted the event")
      (unless gwscli-calendar--event
        (forward-line 1)))))

(defun gwscli-calendar-respond (response &optional comment)
  "Answer the invitation at point with RESPONSE.
With a prefix argument, also send COMMENT to the organizer."
  (interactive
   (progn
     (unless (gwscli-calendar--self (cdr (gwscli-calendar--current)))
       (user-error "You are not a guest of this event"))
     (list (completing-read "Response: " '("accepted" "tentative" "declined") nil t)
           (and current-prefix-arg (read-string "Comment: "))))
   gwscli-calendar-mode gwscli-calendar-event-mode gwscli-dashboard-mode)
  (unless (member response '("accepted" "tentative" "declined"))
    (user-error "Unknown response: %s" response))
  (let ((item (gwscli-calendar--current)))
    (gwscli-calendar--change
     item "replying" "respond_to_event"
     (list :responseStatus response
           :responseComment (and comment (not (string-blank-p comment)) comment)
           :notificationLevel (gwscli-calendar--notification (cdr item)))
     (format "Answered the invitation: %s" response))))

(provide 'gwscli-calendar)

;;; gwscli-calendar.el ends here
