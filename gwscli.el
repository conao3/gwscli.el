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

(require 'cl-lib)
(require 'subr-x)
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

;;; Input sanitization and temporary file boundaries

(defconst gwscli--control-and-bidi-regexp
  "[\u0000-\u001f\u007f-\u009f\u061c\u200e\u200f\u202a-\u202e\u2066-\u2069]+"
  "Regexp matching control characters and Unicode BiDi formatting controls.")

(defun gwscli--sanitize-oneline (string)
  "Return STRING collapsed to one line without control or BiDi characters."
  (let* ((raw (or string ""))
         (collapsed (replace-regexp-in-string
                     "[ \t]*[\r\n\u2028\u2029]+[ \t\r\n\u2028\u2029]*"
                     " "
                     raw))
         (detabbed (replace-regexp-in-string "\t+" " " collapsed))
         (stripped (replace-regexp-in-string
                    gwscli--control-and-bidi-regexp
                    ""
                    detabbed)))
    (string-trim stripped)))

(defun gwscli--escape-header-line (string)
  "Sanitize STRING to one line and escape `%' for `header-line-format'."
  (replace-regexp-in-string "%" "%%" (gwscli--sanitize-oneline string)))

(defun gwscli--safe-url-p (url)
  "Return non-nil if URL is a valid HTTP or HTTPS URL without controls."
  (let ((case-fold-search t))
    (and (stringp url)
         (not (string-match-p
               "[\u0000-\u0020\u007f-\u009f\u061c\u200e\u200f\u202a-\u202e\u2066-\u2069]"
               url))
         (not (null (string-match-p
                     "\\`https?://[^/ \t\r\n?#]+\\(?:[/?#].*\\)?\\'"
                     url))))))

(defun gwscli--validate-url (url)
  "Return URL when it uses HTTP or HTTPS, or signal a user error."
  (if (gwscli--safe-url-p url)
      url
    (user-error "Refusing non-HTTP(S) URL: %s"
                (gwscli--sanitize-oneline
                 (if (stringp url) url (format "%S" url))))))

(defmacro gwscli--with-temp-file (var &rest body)
  "Bind VAR to a private `#o600' temporary file, run BODY, and delete it."
  (declare (indent 1) (debug (symbolp body)))
  (let ((temp (make-symbol "temp-file")))
    `(let* ((,temp (with-file-modes #o600
                     (make-temp-file "gwscli-")))
            (,var ,temp))
       (unwind-protect
           (progn
             (set-file-modes ,temp #o600 'nofollow)
             ,@body)
         (when (file-exists-p ,temp)
           (ignore-errors (delete-file ,temp)))))))

;;; Argument validation and outbound mail blocking

(defun gwscli--forbid-send (&rest _)
  "Signal a user error blocking any attempt to send mail."
  (interactive)
  (user-error "Outbound mail sending is disabled; save a draft instead"))

(defun gwscli--validate-args (args)
  "Validate CLI argument list ARGS and return ARGS when safe.
Signal a user error when ARGS is malformed, passes `--oauth_token', or
invokes a `send'-prefixed action."
  (unless (and (consp args) (proper-list-p args))
    (user-error "Command arguments must be a non-empty list of strings"))
  (let ((case-fold-search t)
        (positional 0)
        (seen-option nil))
    (dolist (arg args)
      (unless (stringp arg)
        (user-error "Invalid non-string gwscli argument: %S" arg))
      (when (string-match-p "\\`--oauth[_-]token\\(?:=\\|\\'\\)" arg)
        (user-error "Passing --oauth_token on the command line is forbidden"))
      (cond
       ((string-prefix-p "-" arg)
        (when (>= positional 1)
          (setq seen-option t)))
       ((and (not seen-option) (< positional 2))
        (setq positional (1+ positional))
        (when (string-prefix-p "send" (downcase arg))
          (user-error "Outbound mail action `%s' is forbidden"
                      (gwscli--sanitize-oneline arg)))))))
  args)

;;; MCP and JSON response decoding

(defun gwscli--alist-p (value)
  "Return non-nil if VALUE is a non-empty association list."
  (and (consp value)
       (proper-list-p value)
       (cl-every #'consp value)))

(defun gwscli--mcp-error-p (data)
  "Return non-nil if decoded JSON DATA carries an MCP `isError' flag."
  (when (gwscli--alist-p data)
    (or (not (null (alist-get 'isError data)))
        (let ((result (alist-get 'result data)))
          (and (gwscli--alist-p result)
               (not (null (alist-get 'isError result))))))))

(defun gwscli--extract-content-text (items)
  "Return the first non-blank text entry from MCP content ITEMS, or nil."
  (when (and (listp items) (proper-list-p items))
    (cl-loop for item in items
             for text = (and (gwscli--alist-p item) (alist-get 'text item))
             when (and (stringp text) (not (string-blank-p text)))
             return text)))

(defun gwscli--extract-error-message (data stderr exit-code)
  "Extract a sanitized error message from decoded DATA, STDERR, and EXIT-CODE."
  (let* ((payload (if (and (gwscli--alist-p data)
                           (gwscli--alist-p (alist-get 'result data)))
                      (alist-get 'result data)
                    data))
         (err-field (and (gwscli--alist-p payload) (alist-get 'error payload)))
         (raw
          (or (and (gwscli--alist-p payload)
                   (gwscli--extract-content-text (alist-get 'content payload)))
              (and (gwscli--alist-p payload)
                   (stringp (alist-get 'message payload))
                   (not (string-blank-p (alist-get 'message payload)))
                   (alist-get 'message payload))
              (and (gwscli--alist-p err-field)
                   (stringp (alist-get 'message err-field))
                   (not (string-blank-p (alist-get 'message err-field)))
                   (alist-get 'message err-field))
              (and (stringp err-field)
                   (not (string-blank-p err-field))
                   err-field)
              (and (stringp stderr)
                   (car (split-string stderr "[\r\n]+" t "[ \t]+")))
              (if (zerop exit-code)
                  "gwscli reported an MCP error"
                (format "gwscli exited with code %d" exit-code)))))
    (gwscli--sanitize-oneline raw)))

(defun gwscli--decode-response (output &optional exit-code stderr)
  "Decode JSON OUTPUT from a gwscli process with EXIT-CODE and STDERR.
Signal `gwscli-error' when OUTPUT is malformed JSON, when the decoded
payload has a non-nil `isError' field, or when EXIT-CODE is non-zero."
  (let ((code (if (null exit-code) 0 exit-code)))
    (unless (integerp code)
      (signal 'gwscli-error
              (list (format "Invalid gwscli exit status: %S" code)
                    code 'invalid-exit-status)))
    (unless (and (stringp output) (not (string-blank-p output)))
      (signal 'gwscli-error
              (list (if (zerop code)
                        "gwscli returned empty JSON output"
                      (gwscli--extract-error-message nil stderr code))
                    code
                    (if (zerop code) 'invalid-json 'exit-error))))
    (let* ((parsed-ok nil)
           (data
            (condition-case nil
                (prog1
                    (json-parse-string output
                                       :object-type 'alist
                                       :array-type 'list
                                       :null-object nil
                                       :false-object nil)
                  (setq parsed-ok t))
              ((json-parse-error json-end-of-file json-trailing-content)
               nil))))
      (unless parsed-ok
        (signal 'gwscli-error
                (list (if (zerop code)
                          "gwscli returned invalid JSON"
                        (gwscli--extract-error-message nil stderr code))
                      code
                      'invalid-json)))
      (when (gwscli--mcp-error-p data)
        (signal 'gwscli-error
                (list (gwscli--extract-error-message data stderr code)
                      code
                      'mcp-error)))
      (unless (zerop code)
        (signal 'gwscli-error
                (list (gwscli--extract-error-message data stderr code)
                      code
                      'exit-error)))
      data)))

;;; Subprocess execution via argument vectors

(defun gwscli--local-directory ()
  "Return a local working directory suitable for spawning `gwscli'."
  (if (and (not (file-remote-p default-directory))
           (file-directory-p default-directory))
      default-directory
    (expand-file-name "~/")))

(defun gwscli--exec (args)
  "Validate ARGS, spawn `gwscli-program', and return a vow for decoded JSON."
  (let ((validated (gwscli--validate-args args))
        (program gwscli-program)
        (timeout gwscli-process-timeout)
        (dir (gwscli--local-directory)))
    (vow-new
     (lambda (resolve reject)
       (let ((default-directory dir)
             stdout stderr process err-pipe timer done)
         (cl-labels
             ((cleanup ()
                (unless done
                  (setq done t)
                  (when timer
                    (cancel-timer timer))
                  (dolist (proc (list process err-pipe))
                    (when (and proc (process-live-p proc))
                      (delete-process proc)))
                  (dolist (buf (list stdout stderr))
                    (when (and buf (buffer-live-p buf))
                      (kill-buffer buf)))))
              (finish (&rest _)
                (when (and process (not done)
                           (not (process-live-p process))
                           (not (process-live-p err-pipe)))
                  (let ((status (process-status process))
                        (code (process-exit-status process))
                        (out (with-current-buffer stdout (buffer-string)))
                        (diag (with-current-buffer stderr (buffer-string))))
                    (cleanup)
                    (if (not (eq status 'exit))
                        (funcall reject
                                 (list 'gwscli-error
                                       (format "gwscli terminated by signal %s" code)
                                       nil
                                       'process-signal))
                      (condition-case err
                          (funcall resolve (gwscli--decode-response out code diag))
                        (gwscli-error
                         (funcall reject err)))))))
              (expire ()
                (unless done
                  (cleanup)
                  (funcall reject
                           (list 'gwscli-error
                                 (format "gwscli timed out after %s seconds" timeout)
                                 nil
                                 'timeout)))))
           (setq stdout (generate-new-buffer " *gwscli stdout*"))
           (setq stderr (generate-new-buffer " *gwscli stderr*"))
           (condition-case err
               (progn
                 (setq err-pipe
                       (make-pipe-process :name "gwscli stderr"
                                          :buffer stderr
                                          :noquery t
                                          :coding 'utf-8-unix
                                          :sentinel #'finish))
                 (setq process
                       (make-process :name "gwscli"
                                     :command (cons program validated)
                                     :buffer stdout
                                     :stderr err-pipe
                                     :connection-type 'pipe
                                     :noquery t
                                     :coding 'utf-8-unix
                                     :sentinel #'finish))
                 (when (and (numberp timeout) (> timeout 0))
                   (setq timer (run-at-time timeout nil #'expire)))
                 (finish))
             (file-missing
              (cleanup)
              (funcall reject
                       (list 'gwscli-error
                             (format "%s was not found; install gwscli or customize `gwscli-program'"
                                     program)
                             nil
                             'program-not-found)))
             (error
              (cleanup)
              (funcall reject err)))))))))

(provide 'gwscli)

;;; gwscli.el ends here
