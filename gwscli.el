;;; gwscli.el --- Gmail and Google Calendar via gwscli -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Naoya Yamashita

;; Author: Naoya Yamashita <conao3@gmail.com>
;; Version: 0.0.1
;; Keywords: mail, calendar
;; Package-Requires: ((emacs "31.1") (vow "0.0.1"))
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

;; gwscli.el provides an Emacs frontend for reading, organizing, and
;; drafting Gmail messages and Google Calendar events through Google's
;; official Google Workspace CLI (`gwscli').
;;
;; Set up OAuth credentials and log in with `gwscli' outside Emacs first:
;;
;;     gwscli auth setup --oauth_client_file=/path/to/client_secret.json
;;     gwscli auth login gmail calendar
;;
;; Outbound mail sending is intentionally unsupported; composed messages
;; are saved as Gmail drafts only.

;;; Code:

(require 'vow)

(defgroup gwscli nil
  "Gmail and Google Calendar through gwscli."
  :group 'mail
  :link '(url-link :tag "GitHub" "https://github.com/conao3/gwscli.el"))

(defcustom gwscli-program "gwscli"
  "Executable name or path for the gwscli command-line client."
  :type 'string)

(defcustom gwscli-process-timeout 30
  "Maximum time in seconds to wait for a gwscli process, or nil for no limit."
  :type '(choice (const :tag "No timeout" nil)
                 (number :tag "Seconds")))

(defcustom gwscli-process-max 6
  "Maximum number of gwscli processes that may run concurrently."
  :type 'natnum)

(define-error 'gwscli-error "gwscli command failed")

(provide 'gwscli)

;;; gwscli.el ends here
