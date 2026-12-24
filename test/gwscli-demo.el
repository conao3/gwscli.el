;;; gwscli-demo.el --- Demo of the gwscli views -*- lexical-binding: t; -*-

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

;; Opens the gwscli views with the placeholder data of `test/fake-gwscli'.
;; No network and no Google account is involved.  Run it with `make demo'.
;;
;; The file does nothing unless GWSCLI_GUI_DEMO is 1.  When
;; GWSCLI_DEMO_OUTPUT names a directory, the demo writes one PNG file per
;; view there and exits (`make screenshots').

;;; Code:

(require 'gwscli-calendar)
(require 'gwscli-dashboard)
(require 'gwscli-mail)

(defvar gwscli-demo--directory
  (file-name-directory (or load-file-name buffer-file-name))
  "Directory that contains `fake-gwscli'.")

(defun gwscli-demo--settle ()
  "Wait until every gwscli call has finished."
  (while (or (> gwscli--running 0) gwscli--queue vow--jobs-head)
    (accept-process-output nil 0.01)))

(defun gwscli-demo--open-thread ()
  "Open the first thread of the demo."
  (switch-to-buffer (gwscli-mail--open-id "t-release")))

(defun gwscli-demo--reply ()
  "Write a reply to the last message of the demo thread."
  (gwscli-demo--open-thread)
  (gwscli-demo--settle)
  (goto-char (point-max))
  (forward-line -1)
  (gwscli-mail-reply)
  (delete-other-windows)
  (insert "Thank you, the rollback steps look good.")
  (gwscli-mail-save-draft))

(defun gwscli-demo--open-event ()
  "Open the release review of the demo."
  (gwscli-calendar)
  (gwscli-demo--settle)
  (gwscli--goto-row (list 'event "team@example.com" "e-review"
                          (gwscli-calendar--today)))
  (switch-to-buffer (gwscli-calendar--event-buffer (gwscli-calendar--current))))

(defvar gwscli-demo--views
  '(("dashboard" . gwscli-dashboard)
    ("mail" . (lambda () (gwscli-mail "in:inbox")))
    ("thread" . gwscli-demo--open-thread)
    ("draft" . gwscli-demo--reply)
    ("calendar" . gwscli-calendar)
    ("event" . gwscli-demo--open-event))
  "Demo views as an alist of names and functions that open them.")

(defun gwscli-demo--capture (directory)
  "Write a PNG file of every demo view to DIRECTORY."
  (pcase-dolist (`(,name . ,open) gwscli-demo--views)
    (funcall open)
    (gwscli-demo--settle)
    (message nil)
    (force-window-update)
    (redisplay t)
    (let ((image (x-export-frames nil 'png))
          (coding-system-for-write 'no-conversion))
      (write-region image nil
                    (expand-file-name (format "screenshot-%s.png" name) directory)))))

(defun gwscli-demo-run ()
  "Open the demo, or capture it when GWSCLI_DEMO_OUTPUT is set."
  (setq gwscli-program (expand-file-name "fake-gwscli" gwscli-demo--directory)
        user-mail-address "you@example.com"
        user-full-name "You"
        inhibit-startup-screen t)
  (setenv "GWSCLI_FAKE_MODE" "demo")
  (tool-bar-mode -1)
  (menu-bar-mode -1)
  (scroll-bar-mode -1)
  (if-let* ((output (getenv "GWSCLI_DEMO_OUTPUT")))
      (condition-case err
          (progn
            (setq output (expand-file-name output))
            (set-frame-size nil 100 24)
            (gwscli-demo--capture output)
            (kill-emacs 0))
        (error
         (message "Demo failed: %s" (error-message-string err))
         (kill-emacs 1)))
    (gwscli-dashboard)))

(when (equal (getenv "GWSCLI_GUI_DEMO") "1")
  (add-hook 'emacs-startup-hook #'gwscli-demo-run))

;;; gwscli-demo.el ends here
