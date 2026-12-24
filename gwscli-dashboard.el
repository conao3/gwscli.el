;;; gwscli-dashboard.el --- Mail and calendar dashboard through gwscli -*- lexical-binding: t; -*-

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

;; `gwscli-dashboard' shows Gmail threads and the upcoming events in one
;; list.  Operations on a thread or an event appear in every buffer that
;; shows it.

;;; Code:

(require 'bookmark)
(require 'gwscli)
(require 'gwscli-calendar)
(require 'gwscli-mail)

(defcustom gwscli-dashboard-query "in:inbox is:unread"
  "Gmail search query for the threads in the dashboard."
  :type 'string
  :group 'gwscli)

(defcustom gwscli-dashboard-days 2
  "Number of days of events in the dashboard, starting today."
  :type '(integer :match (lambda (_ value) (and (integerp value) (< 0 value))))
  :group 'gwscli)

(defvar-keymap gwscli-dashboard-mode-map
  :doc "Keymap for `gwscli-dashboard-mode'."
  :parent (make-composed-keymap special-mode-map tabulated-list-mode-map)
  "RET" #'gwscli-dashboard-open
  "d" #'gwscli-dashboard-delete
  "b" #'gwscli-dashboard-browse
  "w" #'gwscli-dashboard-copy-url
  "M" #'gwscli-dashboard-mail
  "C" #'gwscli-calendar
  "+" #'gwscli-mail-load-more
  "a" #'gwscli-mail-archive
  "U" #'gwscli-mail-restore
  "u" #'gwscli-mail-toggle-unread
  "*" #'gwscli-mail-toggle-star
  "l" #'gwscli-mail-add-label
  "L" #'gwscli-mail-remove-label
  "c" #'gwscli-mail-compose
  "e" #'gwscli-calendar-edit
  "r" #'gwscli-calendar-respond)

(define-derived-mode gwscli-dashboard-mode tabulated-list-mode "Dashboard"
  "Major mode for the Gmail and Google Calendar dashboard."
  :interactive nil
  (setq tabulated-list-format
        [("Date" 11 nil) ("From/Calendar" 24 nil) ("State" 16 nil) ("Subject" 0 nil)]
        tabulated-list-sort-key nil)
  (tabulated-list-init-header)
  (setq-local gwscli-mail--threads nil)
  (setq-local gwscli-calendar--events nil)
  (setq gwscli-calendar--days gwscli-dashboard-days)
  (setq-local gwscli--render-function #'gwscli-dashboard--render)
  (setq-local revert-buffer-function (lambda (&rest _) (gwscli-dashboard--load)))
  (setq-local bookmark-make-record-function #'gwscli-dashboard--bookmark-record)
  (add-hook 'kill-buffer-hook #'gwscli-mail--cancel nil t)
  (add-hook 'kill-buffer-hook #'gwscli-calendar--cancel nil t))

(defun gwscli-dashboard--load ()
  "Load both sections of the current dashboard."
  (gwscli-calendar--load)
  (gwscli-mail--load))

(defun gwscli-dashboard--render ()
  "Rebuild the rows of the current dashboard."
  (setq tabulated-list-groups
        (append
         (gwscli-calendar--groups)
         (list (cons (propertize
                      (format "Mail: %s" (gwscli--sanitize-oneline gwscli-mail--query))
                      'face 'gwscli-heading)
                     (sort (mapcar #'gwscli-mail--row gwscli-mail--threads)
                           :lessp #'gwscli-mail--row-older-p
                           :reverse t))))
        mode-line-process (and (or (eq gwscli-mail--state 'loading)
                                   (eq gwscli-calendar--state 'loading))
                               ":loading"))
  (gwscli--print-list)
  (gwscli--set-footer (append (gwscli-mail--status-lines)
                              (gwscli-calendar--status-lines)))
  (force-mode-line-update))

;;;###autoload
(defun gwscli-dashboard ()
  "Show matching Gmail threads and the upcoming events together."
  (interactive)
  (let ((buffer (get-buffer-create "*gwscli-dashboard*")))
    (with-current-buffer buffer
      (unless (derived-mode-p 'gwscli-dashboard-mode)
        (gwscli-dashboard-mode))
      (setq gwscli-mail--query gwscli-dashboard-query)
      (gwscli-dashboard--load))
    (pop-to-buffer-same-window buffer)))

(defun gwscli-dashboard--bookmark-record ()
  "Return a bookmark record for the dashboard."
  `(,(buffer-name) (handler . gwscli-dashboard-bookmark-jump)))

;;;###autoload
(defun gwscli-dashboard-bookmark-jump (_bookmark)
  "Open the dashboard."
  (gwscli-dashboard))

(defun gwscli-dashboard--dispatch (mail calendar)
  "Call the command MAIL on a thread, or CALENDAR on an event."
  (pcase (car-safe (tabulated-list-get-id))
    ('thread (call-interactively mail))
    ('event (call-interactively calendar))
    (_ (user-error "No thread or event at point"))))

(defun gwscli-dashboard-open ()
  "Open the thread or the event at point."
  (interactive nil gwscli-dashboard-mode)
  (gwscli-dashboard--dispatch #'gwscli-mail-open #'gwscli-calendar-open))

(defun gwscli-dashboard-delete ()
  "Trash the thread or delete the event at point."
  (interactive nil gwscli-dashboard-mode)
  (gwscli-dashboard--dispatch #'gwscli-mail-trash #'gwscli-calendar-delete))

(defun gwscli-dashboard-browse ()
  "Open the thread or the event at point on the web."
  (interactive nil gwscli-dashboard-mode)
  (gwscli-dashboard--dispatch #'gwscli-mail-browse #'gwscli-calendar-browse))

(defun gwscli-dashboard-copy-url ()
  "Copy the web address of the thread or the event at point."
  (interactive nil gwscli-dashboard-mode)
  (gwscli-dashboard--dispatch #'gwscli-mail-copy-url #'gwscli-calendar-copy-url))

(defun gwscli-dashboard-mail ()
  "List the threads of the dashboard in their own buffer."
  (interactive nil gwscli-dashboard-mode)
  (gwscli-mail gwscli-mail--query))

(provide 'gwscli-dashboard)

;;; gwscli-dashboard.el ends here
