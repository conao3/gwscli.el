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
;; Then start from one of these commands:
;;
;;     M-x gwscli-mail       Search Gmail threads
;;     M-x gwscli-calendar   Show the Google Calendar agenda
;;     M-x gwscli-dashboard  Show both in one buffer
;;
;; Outbound mail sending is intentionally unsupported; composed messages
;; are saved as Gmail drafts only.  `gwscli' keeps one signed-in account
;; per OS user, and this package follows that account.

;;; Code:

(require 'browse-url)
(require 'cl-lib)
(require 'iso8601)
(require 'shr)
(require 'subr-x)
(require 'tabulated-list)
(require 'vow)

(defgroup gwscli nil
  "Gmail and Google Calendar through gwscli."
  :group 'mail
  :link '(url-link :tag "GitHub" "https://github.com/conao3/gwscli.el"))

(defcustom gwscli-program "gwscli"
  "Executable name or path for the gwscli command-line client."
  :type 'string)

(defcustom gwscli-process-timeout 30
  "Maximum time in seconds to wait for a gwscli process, or nil for no limit.
The limit is suspended while Emacs asks for an approval."
  :type '(choice (const :tag "No timeout" nil)
                 (number :tag "Seconds")))

(defcustom gwscli-process-max 6
  "Maximum number of gwscli processes that may run concurrently.
Further calls wait in a queue.  A value of 0 is treated as 1."
  :type 'natnum)

(define-error 'gwscli-error "gwscli command failed")

(defface gwscli-done '((t :inherit shadow :strike-through t))
  "Face for rows whose item was archived, trashed, or deleted.")

(defface gwscli-pending '((t :inherit shadow))
  "Face for rows with a running operation, and for secondary text.")

(defface gwscli-heading '((t :inherit bold))
  "Face for headings and unread rows.")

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

(defconst gwscli--actions
  '(("gmail"
     ("search_threads" . read) ("get_thread" . read)
     ("get_message" . read) ("list_labels" . read)
     ("label_thread" . write) ("unlabel_thread" . write)
     ("trash_thread" . write) ("untrash_thread" . write)
     ("create_draft" . write) ("update_draft" . write))
    ("calendar"
     ("list_calendars" . read) ("list_events" . read)
     ("get_event" . read)
     ("create_event" . write) ("update_event" . write)
     ("delete_event" . write) ("respond_to_event" . write)))
  "Allowed gwscli actions by service, each marked `read' or `write'.")

(defconst gwscli--send-action-regexp
  "\\`\\(?:send\\|reply\\|forward\\)"
  "Regexp matching the gwscli actions that send mail immediately.")

(defun gwscli--action-access (args)
  "Return `read' or `write' for the action that ARGS runs, or nil."
  (cdr (assoc (cadr args) (cdr (assoc (car args) gwscli--actions)))))

(defun gwscli--validate-args (args)
  "Validate CLI argument list ARGS and return ARGS when safe.
Signal a user error when ARGS is malformed, passes `--oauth_token', or
does not start with a service and an action from `gwscli--actions'."
  (unless (and (consp args) (proper-list-p args))
    (user-error "Command arguments must be a non-empty list of strings"))
  (let ((case-fold-search t))
    (dolist (arg args)
      (unless (stringp arg)
        (user-error "Invalid non-string gwscli argument: %S" arg))
      (when (string-search "\0" arg)
        (user-error "Refusing a gwscli argument with a NUL character"))
      (when (string-match-p "\\`--oauth[_-]token\\(?:=\\|\\'\\)" arg)
        (user-error "Passing --oauth_token on the command line is forbidden")))
    (dolist (arg (take 2 args))
      (when (string-match-p gwscli--send-action-regexp arg)
        (user-error "Outbound mail action `%s' is forbidden"
                    (gwscli--sanitize-oneline arg)))))
  (unless (gwscli--action-access args)
    (user-error "Unsupported gwscli action: %s"
                (gwscli--sanitize-oneline (string-join (take 2 args) " "))))
  args)

(defun gwscli--flags (plist)
  "Return command-line flags for PLIST of keywords and values.
A string or number becomes `--name=value', a list repeats the flag for
each element, t becomes `--name', and nil omits the flag."
  (cl-loop for (key value) on plist by #'cddr
           for flag = (concat "--" (substring (symbol-name key) 1))
           append (cond
                   ((null value) nil)
                   ((eq value t) (list flag))
                   (t (mapcar (lambda (item) (format "%s=%s" flag item))
                              (ensure-list value))))))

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

(defun gwscli--stderr-envelope (stderr)
  "Return the MCP error envelope printed in STDERR, or nil.
`gwscli' prints the envelope after any notices and approval prompts."
  (when (stringp stderr)
    (with-temp-buffer
      (insert stderr)
      (goto-char (point-min))
      (let (found)
        (while (and (not found) (re-search-forward "{[ \t\r\n]*\"" nil t))
          (let ((next (point)))
            (goto-char (match-beginning 0))
            (let ((data (ignore-errors
                          (json-parse-buffer :object-type 'alist
                                             :array-type 'list
                                             :null-object nil
                                             :false-object nil))))
              (if (gwscli--mcp-error-p data)
                  (setq found data)
                (goto-char next)))))
        found))))

(defun gwscli--stderr-message (stderr)
  "Return the most specific diagnostic line of STDERR, or nil."
  (when (stringp stderr)
    (let ((lines (split-string stderr "[\r\n]+" t "[ \t]+")))
      (if-let* ((line (seq-find (lambda (line) (string-prefix-p "Error: " line))
                                lines)))
          (string-remove-prefix "Error: " line)
        (seq-find (lambda (line)
                    (not (string-prefix-p "Using the OAuth access token" line)))
                  lines)))))

(defun gwscli--extract-error-message (data stderr exit-code)
  "Extract a sanitized error message from decoded DATA, STDERR, and EXIT-CODE."
  (let* ((payload (if (and (gwscli--alist-p data)
                           (gwscli--alist-p (alist-get 'result data)))
                      (alist-get 'result data)
                    data))
         (err-field (and (gwscli--alist-p payload) (alist-get 'error payload)))
         (text (lambda (value)
                 (and (stringp value) (not (string-blank-p value)) value)))
         (raw
          (or (and (gwscli--alist-p payload)
                   (or (gwscli--extract-content-text (alist-get 'content payload))
                       (funcall text (alist-get 'message payload))))
              (and (gwscli--alist-p err-field)
                   (funcall text (alist-get 'message err-field)))
              (funcall text err-field)
              (gwscli--stderr-message stderr)
              (if (zerop exit-code)
                  "gwscli reported an MCP error"
                (format "gwscli exited with code %d" exit-code)))))
    (gwscli--sanitize-oneline raw)))

(defun gwscli--decode-response (output &optional exit-code stderr allow-empty)
  "Decode JSON OUTPUT from a gwscli process with EXIT-CODE and STDERR.
Signal `gwscli-error' when OUTPUT is malformed JSON, when the decoded
payload or the envelope in STDERR has a non-nil `isError' field, or when
EXIT-CODE is non-zero.  When ALLOW-EMPTY is non-nil, blank OUTPUT of a
successful process decodes to nil."
  (let ((code (if (null exit-code) 0 exit-code)))
    (unless (integerp code)
      (signal 'gwscli-error
              (list (format "Invalid gwscli exit status: %S" code)
                    code 'invalid-exit-status)))
    (when-let* ((envelope (gwscli--stderr-envelope stderr)))
      (signal 'gwscli-error
              (list (gwscli--extract-error-message envelope nil code)
                    code
                    'mcp-error)))
    (if (or (not (stringp output)) (string-blank-p output))
        (unless (and allow-empty (zerop code))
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
      data))))

;;; Error classification

(defconst gwscli--error-categories
  '((scope . "insufficient.*scope\\|scope_insufficient")
    (quota . "quota\\|rate limit\\|resource_exhausted\\|too many requests")
    (service . "service_disabled\\|has not been used in project\\|api is disabled\\|is not enabled")
    (auth . "no valid cached token\\|failed to obtain token\\|invalid authentication credentials\\|invalid_grant\\|token \\(?:has \\)?\\(?:been \\)?\\(?:expired\\|revoked\\)\\|unauthenticated")
    (usage . "unknown command\\|unknown flag\\|invalid argument .* for .* flag\\|required flag")
    (network . "service \"[^\"]*\" is currently unavailable\\|dial tcp\\|no such host\\|connection re\\(?:fused\\|set\\)\\|network is unreachable\\|i/o timeout\\|tls handshake")
    (approval . "user approval\\|approval is required\\|(options: "))
  "Alist of error categories and regexps matching gwscli messages.
The first match wins.")

(defconst gwscli--error-guidance
  '((auth . "Run `gwscli auth login gmail calendar' in a terminal")
    (scope . "Run `gwscli auth login gmail calendar' in a terminal to grant the missing scopes")
    (quota . "The Google Cloud project reached a request limit; the Standard Tier allows 5,000 requests per product per day")
    (service . "Enable the Gmail and Calendar APIs and their MCP services in the Google Cloud project")
    (network . "Check the network connection and retry with `g'")
    (usage . "The gwscli command interface differs from what gwscli.el expects; update both")
    (schema . "The gwscli output differs from what gwscli.el expects; update both")
    (approval . "The action needs an approval that this command cannot give")
    (timeout . "Retry, or customize `gwscli-process-timeout'; a change may still have been applied"))
  "Alist of error categories and advice shown after the message.")

(defun gwscli--error-category (reason)
  "Return the category symbol of the rejection REASON.
Unrecognized `gwscli-error' messages yield `unknown'."
  (pcase reason
    (`(gwscli-error ,message ,_ ,kind)
     (pcase kind
       ('timeout 'timeout)
       ('denied 'denied)
       ('program-not-found 'program)
       (_ (let ((case-fold-search t))
            (or (car (seq-find (lambda (entry) (string-match-p (cdr entry) message))
                               gwscli--error-categories))
                (if (eq kind 'invalid-json) 'schema 'unknown))))))
    (_ 'unknown)))

(defun gwscli--error-text (reason)
  "Return a one-line message with advice for the rejection REASON."
  (let ((message (gwscli--sanitize-oneline
                  (if (eq (car-safe reason) 'gwscli-error)
                      (cadr reason)
                    (error-message-string reason))))
        (advice (alist-get (gwscli--error-category reason)
                           gwscli--error-guidance)))
    (if advice
        (format "%s.  %s." (string-remove-suffix "." message) advice)
      message)))

(defun gwscli--catch (vow &optional function)
  "Call FUNCTION with the reason when VOW is rejected.
FUNCTION defaults to showing the error in the echo area.  Cancelled
calls are ignored."
  (vow-catch vow
             (lambda (reason)
               (unless (eq (car-safe reason) 'vow-cancelled)
                 (if function
                     (funcall function reason)
                   (message "%s" (gwscli--error-text reason)))))))

;;; Subprocess execution via argument vectors

(defvar gwscli--approval-function #'y-or-n-p
  "Function called with a question to approve a sensitive gwscli action.")

(defvar gwscli--running 0
  "Number of running gwscli processes.")

(defvar gwscli--queue nil
  "Functions that start the waiting gwscli calls, oldest first.")

(defconst gwscli--approval-regexp
  "(Options: [^\n]*)[ \t]*:?[ \t\r\n]*\\'"
  "Regexp matching the end of an unanswered gwscli approval prompt.")

(defconst gwscli--argument-limit 120000
  "Maximum size in bytes of one command-line argument.")

(defun gwscli--local-directory ()
  "Return a local working directory suitable for spawning `gwscli'."
  (if (and (not (file-remote-p default-directory))
           (file-directory-p default-directory))
      default-directory
    (expand-file-name "~/")))

(defun gwscli--start-queued ()
  "Start waiting calls while `gwscli-process-max' permits."
  (while (and gwscli--queue (< gwscli--running (max 1 gwscli-process-max)))
    (setq gwscli--running (1+ gwscli--running))
    (funcall (pop gwscli--queue))))

(defun gwscli--release ()
  "Give back the slot of a finished process and start waiting calls."
  (setq gwscli--running (max 0 (1- gwscli--running)))
  (gwscli--start-queued))

(defun gwscli--approval-question (prompt args)
  "Return the question to ask for the gwscli PROMPT raised by ARGS."
  (let* ((text (substring prompt 0 (string-match "(Options: " prompt)))
         (lines (seq-remove
                 (lambda (line)
                   (or (equal line "approval_choice")
                       (string-prefix-p "Using the OAuth access token" line)))
                 (split-string text "[\r\n]+" t "[ \t]+"))))
    (format "[%s] %s "
            (string-join (take 2 args) " ")
            (truncate-string-to-width
             (gwscli--sanitize-oneline (string-join lines " ")) 400 nil nil t))))

(defun gwscli--ask-approval (question)
  "Return non-nil if the user approves QUESTION.
Quitting and errors count as a refusal."
  (let ((enable-recursive-minibuffers t)
        (inhibit-quit nil))
    (condition-case nil
        (funcall gwscli--approval-function question)
      ((quit error) nil))))

(cl-defun gwscli--exec (args &key token allow-empty)
  "Validate ARGS, run `gwscli-program', and return a vow for decoded JSON.
Read actions run with standard input closed.  Write actions keep it open,
and each approval prompt is answered with the user's choice.

Cancelling TOKEN stops a read action, and a write action that is queued
or waits for an approval.  A write action that already runs continues.
ALLOW-EMPTY is passed to `gwscli--decode-response'."
  (let ((validated (gwscli--validate-args args))
        (write (eq (gwscli--action-access args) 'write))
        (program gwscli-program)
        (timeout gwscli-process-timeout)
        (dir (gwscli--local-directory))
        (environment process-environment)
        (path exec-path))
    (dolist (arg validated)
      (when (> (string-bytes arg) gwscli--argument-limit)
        (user-error "The text is too long to pass to gwscli")))
    (vow-new
     (lambda (resolve reject)
       (let ((answered 1)
             start stdout stderr process err-pipe timer started asking denied done)
         (cl-labels
             ((cleanup ()
                (unless done
                  (setq done t)
                  (vow-token-remove token #'cancel)
                  (when timer
                    (cancel-timer timer))
                  (dolist (proc (list process err-pipe))
                    (when (and proc (process-live-p proc))
                      (delete-process proc)))
                  (dolist (buf (list stdout stderr))
                    (when (and buf (buffer-live-p buf))
                      (kill-buffer buf)))
                  (if started
                      (gwscli--release)
                    (setq gwscli--queue (delq start gwscli--queue)))))
              (cancel ()
                (when (or (not write) (not started) asking)
                  (cleanup)
                  (funcall reject (vow-token-reason token))))
              (fail (message code kind)
                (cleanup)
                (funcall reject (list 'gwscli-error message code kind)))
              (finish (&rest _)
                (when (and process (not done)
                           (not (process-live-p process))
                           (not (process-live-p err-pipe)))
                  (let ((status (process-status process))
                        (code (process-exit-status process))
                        (out (with-current-buffer stdout (buffer-string)))
                        (diag (with-current-buffer stderr (buffer-string))))
                    (cond
                     (denied
                      (fail "The action was not approved" code 'denied))
                     ((not (eq status 'exit))
                      (fail (format "gwscli terminated by signal %s" code)
                            nil 'process-signal))
                     (t
                      (cleanup)
                      (condition-case err
                          (funcall resolve
                                   (gwscli--decode-response out code diag allow-empty))
                        (gwscli-error
                         (funcall reject err))))))))
              (expire ()
                (unless done
                  (fail (format "gwscli timed out after %s seconds" timeout)
                        nil 'timeout)))
              (start-timer ()
                (when (and (numberp timeout) (> timeout 0))
                  (setq timer (run-at-time timeout nil #'expire))))
              (watch (proc string)
                (internal-default-process-filter proc string)
                (when (and write (not done) (not asking)
                           (string-match-p gwscli--approval-regexp (prompt)))
                  (setq asking t)
                  (when timer
                    (cancel-timer timer))
                  (run-at-time 0 nil #'ask)))
              (prompt ()
                (with-current-buffer stderr
                  (buffer-substring-no-properties answered (point-max))))
              (ask ()
                (unless done
                  (let ((approved (gwscli--ask-approval
                                   (gwscli--approval-question (prompt) validated))))
                    (unless done
                      (setq asking nil
                            answered (with-current-buffer stderr (point-max)))
                      (unless approved
                        (setq denied t))
                      (start-timer)
                      (ignore-errors
                        (process-send-string
                         process (if approved "ALLOW_ONCE\n" "DENY_ONCE\n")))))))
              (run ()
                (setq started t)
                (setq stdout (generate-new-buffer " *gwscli stdout*"))
                (setq stderr (generate-new-buffer " *gwscli stderr*"))
                (condition-case err
                    (let ((default-directory dir)
                          (process-environment environment)
                          (exec-path path))
                      (setq err-pipe
                            (make-pipe-process :name "gwscli stderr"
                                               :buffer stderr
                                               :noquery t
                                               :coding 'utf-8-unix
                                               :filter #'watch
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
                      (unless write
                        (ignore-errors (process-send-eof process)))
                      (start-timer)
                      (finish))
                  (file-missing
                   (fail (format "%s was not found; install gwscli or customize `gwscli-program'"
                                 program)
                         nil 'program-not-found))
                  (error
                   (cleanup)
                   (funcall reject err)))))
           (if (and token (vow-token-cancelled token))
               (funcall reject (vow-token-reason token))
             (vow-token-add token #'cancel)
             (setq start #'run)
             (setq gwscli--queue (append gwscli--queue (list start)))
             (gwscli--start-queued))))))))

(defun gwscli--call (service action plist &optional token)
  "Run ACTION of SERVICE with flags from PLIST and return a vow.
TOKEN is passed to `gwscli--exec'."
  (gwscli--exec (append (list service action) (gwscli--flags plist))
                :token token
                :allow-empty (member action '("label_thread" "unlabel_thread"
                                              "trash_thread" "untrash_thread"
                                              "delete_event" "respond_to_event"))))

;;; Time values

(defun gwscli--display-time ()
  "Return the current time for date labels and agenda markers."
  (current-time))

(defun gwscli--parse-time (string)
  "Return the Lisp timestamp of ISO 8601 STRING, or nil."
  (and (stringp string)
       (ignore-errors (encode-time (iso8601-parse string)))))

(defun gwscli--format-time (time)
  "Return a full local date and time for TIME, or an empty string."
  (if time (format-time-string "%Y-%m-%d %H:%M" time) ""))

;;; Links and remote HTML

(defun gwscli--browse (url)
  "Open URL in a browser when it uses HTTP or HTTPS."
  (browse-url (gwscli--validate-url url)))

(defun gwscli--copy-url (url)
  "Copy URL to the kill ring when it uses HTTP or HTTPS."
  (kill-new (gwscli--validate-url url))
  (message "Copied %s" url))

(defun gwscli-open-link (&optional event)
  "Open the link at point, or at the mouse EVENT."
  (interactive (list last-nonmenu-event))
  (when (mouse-event-p event)
    (mouse-set-point event))
  (gwscli--browse (get-text-property (point) 'shr-url)))

(defvar-keymap gwscli--link-map
  :doc "Keymap on links in remote content."
  "RET" #'gwscli-open-link
  "<mouse-2>" #'gwscli-open-link)

(defun gwscli--insert-link (url)
  "Insert URL, as a link when it uses HTTP or HTTPS."
  (let ((start (point)))
    (insert (gwscli--sanitize-oneline url))
    (when (gwscli--safe-url-p url)
      (add-text-properties start (point)
                           (list 'shr-url url
                                 'face 'link
                                 'mouse-face 'highlight
                                 'follow-link t
                                 'help-echo url
                                 'keymap gwscli--link-map)))))

(defun gwscli--sanitize-text (string)
  "Return STRING without control or BiDi characters, keeping line breaks."
  (replace-regexp-in-string
   gwscli--control-and-bidi-regexp
   (lambda (match) (replace-regexp-in-string "[^\n\t]" "" match))
   (replace-regexp-in-string "\r\n?" "\n" (or string ""))
   t t))

(defun gwscli--clean-region (start end)
  "Remove unsafe links and characters between START and END."
  (save-excursion
    (save-restriction
      (narrow-to-region start end)
      (goto-char (point-min))
      (while (re-search-forward gwscli--control-and-bidi-regexp nil t)
        (let ((clean (gwscli--sanitize-text (match-string 0))))
          (unless (equal clean (match-string-no-properties 0))
            (replace-match clean t t))))
      (goto-char (point-min))
      (while (not (eobp))
        (let ((next (next-single-property-change (point) 'shr-url nil (point-max)))
              (url (get-text-property (point) 'shr-url)))
          (cond
           ((gwscli--safe-url-p url)
            (put-text-property (point) next 'keymap gwscli--link-map))
           (t
            (remove-list-of-text-properties
             (point) next '(keymap image-url follow-link mouse-face help-echo))
            (when url
              (remove-list-of-text-properties (point) next '(shr-url face)))))
          (goto-char next))))))

(defvar gwscli--quotes nil
  "Markers (START . END) of the rendered quotations, innermost first.")

(defun gwscli--render-blockquote (dom)
  "Render the blockquote DOM and remember where its text is."
  (shr-ensure-paragraph)
  (let ((start (point-marker)))
    (shr-tag-blockquote dom)
    (push (cons start (point-marker)) gwscli--quotes)))

(defun gwscli--mark-quotes ()
  "Put a `gwscli-quote' property on the text of `gwscli--quotes'.
Text in nested quotations gets the value of the outermost one."
  (pcase-dolist (`(,start . ,end) (reverse gwscli--quotes))
    (let ((from (save-excursion (goto-char start) (line-beginning-position)))
          (to (save-excursion
                (goto-char end)
                (skip-chars-backward " \t\n")
                (min (point-max) (1+ (line-end-position))))))
      (when (< from to)
        (put-text-property from to 'gwscli-quote from)))
    (set-marker start nil)
    (set-marker end nil)))

(defun gwscli--insert-html (html &optional images)
  "Insert HTML rendered by `shr' as untrusted content.
Load remote images only when IMAGES is non-nil."
  (setq-local untrusted-content t)
  (let ((start (point))
        (dom (with-temp-buffer
               (setq-local untrusted-content t)
               (insert html)
               (libxml-parse-html-region (point-min) (point-max))))
        (shr-inhibit-images (not images))
        (shr-blocked-images (if images nil "."))
        (shr-cookie-policy nil)
        (shr-use-fonts nil)
        (shr-use-xwidgets-for-media nil)
        (shr-width 80)
        (gwscli--quotes nil)
        (shr-external-rendering-functions
         '((blockquote . gwscli--render-blockquote))))
    (save-restriction
      (narrow-to-region start start)
      (shr-insert-document dom)
      (goto-char (point-max))
      (unless (bolp)
        (insert "\n"))
      (gwscli--mark-quotes)
      (gwscli--clean-region (point-min) (point-max))
      (goto-char (point-max)))))

;;; Shared list views

(defvar-local gwscli--render-function nil
  "Function that rebuilds the rows of the current list buffer.")

(defvar-local gwscli--footer nil
  "Overlay that shows the status lines after the rows.")

(defun gwscli--set-footer (lines)
  "Show LINES after the rows of the current buffer.
Each element is a string, or (error . STRING) for an error line."
  (unless (and gwscli--footer (overlay-buffer gwscli--footer))
    (setq gwscli--footer (make-overlay (point-min) (point-max) nil nil t)))
  (move-overlay gwscli--footer (point-min) (point-max))
  (overlay-put gwscli--footer 'after-string
               (mapconcat (lambda (line)
                            (if (consp line)
                                (propertize (concat (cdr line) "\n") 'face 'error)
                              (propertize (concat line "\n") 'face 'gwscli-pending)))
                          (delq nil lines))))

(defun gwscli--print-list ()
  "Print the rows, keeping each window on the row it shows point on."
  (let ((positions
         (mapcar (lambda (window)
                   (let ((point (window-point window)))
                     (list window
                           (tabulated-list-get-id point)
                           (save-excursion (goto-char point) (current-column))
                           (line-number-at-pos point))))
                 (get-buffer-window-list nil nil t))))
    (tabulated-list-print t)
    (pcase-dolist (`(,window ,id ,column ,line) positions)
      (save-excursion
        (unless (and id (gwscli--goto-row id))
          (goto-char (point-min))
          (forward-line (1- line)))
        (move-to-column column)
        (set-window-point window (point))))))

(defun gwscli--goto-row (id)
  "Move point to the row with ID and return non-nil, or return nil."
  (let ((found nil)
        (origin (point)))
    (goto-char (point-min))
    (while (and (not found) (not (eobp)))
      (if (equal (tabulated-list-get-id) id)
          (setq found t)
        (forward-line 1)))
    (unless found
      (goto-char origin))
    found))

(defun gwscli--render-buffers (variable)
  "Render every list buffer where VARIABLE is buffer-local."
  (dolist (buffer (buffer-list))
    (when (and (local-variable-p variable buffer)
               (buffer-local-value 'gwscli--render-function buffer))
      (with-current-buffer buffer
        (funcall gwscli--render-function)))))

(defun gwscli--cell (string &optional face echo)
  "Return STRING as a one-line cell with FACE and help text ECHO."
  (let ((text (gwscli--sanitize-oneline string)))
    (when face
      (setq text (propertize text 'face face)))
    (if echo (propertize text 'help-echo echo) text)))

(provide 'gwscli)

;;; gwscli.el ends here
