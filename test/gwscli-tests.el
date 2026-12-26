;;; gwscli-tests.el --- Tests for gwscli -*- lexical-binding: t; -*-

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

;; Offline deterministic `cort' test suite for `gwscli'.  Subprocess tests
;; invoke `test/fake-gwscli' with placeholder fixtures under `test/fixtures'
;; without touching the network or real Google accounts.

;;; Code:

(require 'cort)
(require 'gwscli)
(require 'gwscli-calendar)
(require 'gwscli-dashboard)
(require 'gwscli-mail)

(defvar gwscli-tests--directory
  (file-name-directory (or load-file-name buffer-file-name))
  "Directory containing `gwscli-tests.el' and `fake-gwscli'.")

(defun gwscli-tests--fixture (name)
  "Return the string contents of fixture file NAME."
  (let ((path (expand-file-name (concat "fixtures/" name)
                                gwscli-tests--directory)))
    (with-temp-buffer
      (insert-file-contents path)
      (buffer-string))))

(defun gwscli-tests--calls (dir)
  "Return the recorded `fake-gwscli' invocations in DIR as a list of lines."
  (let ((calls-file (expand-file-name "calls" dir)))
    (when (file-exists-p calls-file)
      (with-temp-buffer
        (insert-file-contents calls-file)
        (split-string (buffer-string) "\n" t)))))

(defun gwscli-tests--catch (thunk)
  "Call THUNK and return `(error SYMBOL DATA)' when it signals an error."
  (condition-case err
      (progn
        (funcall thunk)
        nil)
    (error (list 'error (car err) (cdr err)))))

(defun gwscli-tests--catch-symbol (thunk)
  "Call THUNK and return the signaled error symbol, or nil if none."
  (condition-case err
      (progn
        (funcall thunk)
        nil)
    (error (car err))))

(defmacro gwscli-tests--with-fake (dir mode &rest body)
  "Run BODY using `test/fake-gwscli' in MODE with DIR recording invocations."
  (declare (indent 2))
  `(let* ((,dir (make-temp-file "gwscli-tests-" t))
          (process-environment
           (append (list (concat "GWSCLI_FAKE_DIR=" ,dir)
                         (concat "GWSCLI_FAKE_MODE=" (or ,mode "ok")))
                   process-environment))
          (gwscli-program
           (expand-file-name "fake-gwscli" gwscli-tests--directory)))
     (unwind-protect
         (progn ,@body)
       (delete-directory ,dir t))))

(defun gwscli-tests--wait-error (vow)
  "Wait for VOW and return any signaled error form, or nil on fulfillment."
  (condition-case err
      (progn
        (vow-wait vow 5)
        nil)
    (error err)))

;;; Package load and user options

(cort-deftest gwscli/load-and-defaults
  '((:equal (featurep 'gwscli) t)
    (:equal gwscli-program "gwscli")
    (:equal gwscli-process-timeout 30)
    (:equal gwscli-process-max 6)
    (:equal (get 'gwscli-error 'error-conditions)
            '(gwscli-error error))))

;;; Argument validation and outbound mail blocking

(cort-deftest gwscli/validate-args
  '((:equal (gwscli--validate-args
             '("gmail" "search_threads" "--query" "in:inbox"))
            '("gmail" "search_threads" "--query" "in:inbox"))
    (:equal (gwscli--validate-args
             '("gmail" "search_threads" "--query" "send"))
            '("gmail" "search_threads" "--query" "send"))
    (:equal (gwscli--validate-args
             '("calendar" "list_events" "--maxResults" "20"))
            '("calendar" "list_events" "--maxResults" "20"))
    (:equal (gwscli-tests--catch-symbol
             (lambda () (gwscli--validate-args '("gmail" "send_message"))))
            'user-error)
    (:equal (gwscli-tests--catch-symbol
             (lambda () (gwscli--validate-args '("gmail" "send"))))
            'user-error)
    (:equal (gwscli-tests--catch-symbol
             (lambda () (gwscli--validate-args '("gmail" "SendDraft"))))
            'user-error)
    (:equal (gwscli-tests--catch-symbol
             (lambda () (gwscli--validate-args '("gmail" "reply" "--messageId=m"))))
            'user-error)
    (:equal (gwscli-tests--catch-symbol
             (lambda () (gwscli--validate-args '("gmail" "forward" "--messageId=m"))))
            'user-error)
    (:equal (gwscli-tests--catch-symbol
             (lambda () (gwscli--validate-args '("gmail" "create_filter"))))
            'user-error)
    (:equal (gwscli-tests--catch-symbol
             (lambda () (gwscli--validate-args '("gmail" "--query" "send_message"))))
            'user-error)
    (:equal (gwscli-tests--catch-symbol
             (lambda () (gwscli--validate-args '("auth" "login"))))
            'user-error)
    (:equal (gwscli-tests--catch-symbol
             (lambda () (gwscli--validate-args '("gmail" "create_draft" "--body=a\0b"))))
            'user-error)
    (:equal (gwscli-tests--catch-symbol
             (lambda () (gwscli--validate-args '("send_message"))))
            'user-error)
    (:equal (gwscli-tests--catch-symbol
             (lambda ()
               (gwscli--validate-args
                '("gmail" "list_labels" "--oauth_token" "dummy-token"))))
            'user-error)
    (:equal (gwscli-tests--catch-symbol
             (lambda ()
               (gwscli--validate-args
                '("gmail" "list_labels" "--oauth_token=dummy-token"))))
            'user-error)
    (:equal (gwscli-tests--catch-symbol
             (lambda ()
               (gwscli--validate-args
                '("gmail" "list_labels" "--OAUTH-TOKEN=dummy-token"))))
            'user-error)
    (:equal (gwscli-tests--catch-symbol
             (lambda () (gwscli--validate-args nil)))
            'user-error)
    (:equal (gwscli-tests--catch-symbol
             (lambda () (gwscli--validate-args '("gmail" 42))))
            'user-error)))

(cort-deftest gwscli/forbid-send
  '((:equal (commandp #'gwscli--forbid-send) t)
    (:equal (gwscli-tests--catch-symbol
             (lambda () (gwscli--forbid-send)))
            'user-error)
    (:equal (gwscli-tests--catch-symbol
             (lambda () (gwscli--forbid-send 'draft-buffer)))
            'user-error)))

;;; MCP and JSON response decoder

(cort-deftest gwscli/decode-response
  '((:equal (gwscli--decode-response
             "{\"threads\":[{\"id\":\"t-1\",\"from\":\"you@example.com\"}]}"
             0)
            '((threads ((id . "t-1") (from . "you@example.com")))))
    (:equal (gwscli--decode-response
             (gwscli-tests--fixture "ok-empty.json")
             0)
            '((threads)))
    (:equal (gwscli--decode-response "[]" 0)
            nil)
    (:equal (gwscli--decode-response "[\"alpha\",\"beta\"]" 0)
            '("alpha" "beta"))
    (:equal (gwscli-tests--catch
             (lambda ()
               (gwscli--decode-response
                (gwscli-tests--fixture "mcp-error.json")
                0)))
            '(error gwscli-error
                    ("Quota exceeded for you@example.com" 0 mcp-error)))
    (:equal (gwscli-tests--catch
             (lambda ()
               (gwscli--decode-response
                (gwscli-tests--fixture "mcp-error.json")
                1)))
            '(error gwscli-error
                    ("Quota exceeded for you@example.com" 1 mcp-error)))
    (:equal (gwscli-tests--catch
             (lambda ()
               (gwscli--decode-response
                "{\"result\":{\"isError\":true,\"content\":[{\"type\":\"text\",\"text\":\"Token expired\"}]}}"
                1)))
            '(error gwscli-error
                    ("Token expired" 1 mcp-error)))
    (:equal (gwscli-tests--catch
             (lambda ()
               (gwscli--decode-response
                (gwscli-tests--fixture "ok-empty.json")
                1
                "Authentication failed\n")))
            '(error gwscli-error
                    ("Authentication failed" 1 exit-error)))
    (:equal (gwscli-tests--catch
             (lambda ()
               (gwscli--decode-response
                (gwscli-tests--fixture "invalid-json.txt")
                0)))
            '(error gwscli-error
                    ("gwscli returned invalid JSON" 0 invalid-json)))
    (:equal (gwscli-tests--catch
             (lambda ()
               (gwscli--decode-response
                (gwscli-tests--fixture "invalid-json.txt")
                1
                "Connection reset\n")))
            '(error gwscli-error
                    ("Connection reset" 1 invalid-json)))
    (:equal (gwscli-tests--catch
             (lambda ()
               (gwscli--decode-response "   " 0)))
            '(error gwscli-error
                    ("gwscli returned empty JSON output" 0 invalid-json)))))

;;; URL validation, single-line sanitization, header escaping, and #o600 temp files

(cort-deftest gwscli/validate-url
  '((:equal (gwscli--safe-url-p "https://mail.google.com/mail/u/0/#inbox/1") t)
    (:equal (gwscli--safe-url-p "http://calendar.google.com/calendar") t)
    (:equal (gwscli--safe-url-p "javascript:alert(1)") nil)
    (:equal (gwscli--safe-url-p "file:///etc/passwd") nil)
    (:equal (gwscli--safe-url-p "data:text/html,<h1>x</h1>") nil)
    (:equal (gwscli--safe-url-p "https://") nil)
    (:equal (gwscli--safe-url-p "https://example.com/\u202eevil") nil)
    (:equal (gwscli--validate-url "https://example.com/thread/42")
            "https://example.com/thread/42")
    (:equal (gwscli-tests--catch-symbol
             (lambda () (gwscli--validate-url "javascript:alert(1)")))
            'user-error)
    (:equal (gwscli-tests--catch-symbol
             (lambda () (gwscli--validate-url "file:///etc/hosts")))
            'user-error)))

(cort-deftest gwscli/sanitize-and-escape
  '((:equal (gwscli--sanitize-oneline "  Subject\r\n  line two\nline three  ")
            "Subject line two line three")
    (:equal (gwscli--sanitize-oneline "col1\t\tcol2")
            "col1 col2")
    (:equal (gwscli--sanitize-oneline "a\u0000b\u0007c\u001bd\u007fe\u0085f")
            "abcdef")
    (:equal (gwscli--sanitize-oneline
             "report\u202apdf\u202b\u202c\u202d\u202e-\u2066id\u2067\u2068\u2069\u200e\u200f\u061c.txt")
            "reportpdf-id.txt")
    (:equal (gwscli--escape-header-line "50% off / 100% ready")
            "50%% off / 100%% ready")
    (:equal (gwscli--escape-header-line "Save 20%\r\n\u202enow")
            "Save 20%% now")))

(cort-deftest gwscli/with-temp-file
  '((:equal (let (recorded-path recorded-mode)
              (gwscli--with-temp-file path
                (setq recorded-path path
                      recorded-mode (logand (file-modes path) #o777)))
              (list recorded-mode (file-exists-p recorded-path)))
            (list #o600 nil))
    (:equal (let (recorded-path)
              (ignore-errors
                (gwscli--with-temp-file path
                  (setq recorded-path path)
                  (error "Simulated failure")))
              (and (stringp recorded-path)
                   (not (file-exists-p recorded-path))))
            t)
    (:equal (let (recorded-path)
              (gwscli--with-temp-file path
                (setq recorded-path path)
                (setq path nil))
              (file-exists-p recorded-path))
            nil)))

;;; Offline fake-gwscli subprocess harness

(cort-deftest gwscli/fake-gwscli-harness
  '((:equal (gwscli-tests--with-fake dir "ok"
              (list (vow-wait (gwscli--exec '("gmail" "search_threads" "--query" "in:inbox")) 5)
                    (gwscli-tests--calls dir)))
            '(((threads ((id . "thread-1")
                         (from . "you@example.com")
                         (snippet . "Project review"))))
              ("gmail search_threads --query in:inbox")))
    (:equal (gwscli-tests--with-fake dir "empty"
              (vow-wait (gwscli--exec '("gmail" "search_threads" "--query" "label:none")) 5))
            '((threads)))
    (:equal (gwscli-tests--with-fake dir "empty-array"
              (vow-wait (gwscli--exec '("calendar" "list_events")) 5))
            nil)
    (:equal (gwscli-tests--with-fake dir "mcp-error"
              (gwscli-tests--wait-error (gwscli--exec '("gmail" "search_threads"))))
            '(gwscli-error "Quota exceeded for you@example.com" 1 mcp-error))
    (:equal (gwscli-tests--with-fake dir "mcp-error-0"
              (gwscli-tests--wait-error (gwscli--exec '("gmail" "search_threads"))))
            '(gwscli-error "Quota exceeded for you@example.com" 0 mcp-error))
    (:equal (gwscli-tests--with-fake dir "exit-1-clean-json"
              (gwscli-tests--wait-error (gwscli--exec '("gmail" "trash_thread" "--id" "t-1"))))
            (list 'gwscli-error "gwscli exited with code 1" 1 'exit-error))
    (:equal (gwscli-tests--with-fake dir "invalid-json"
              (gwscli-tests--wait-error (gwscli--exec '("gmail" "get_thread" "--id" "t-1"))))
            (list 'gwscli-error "gwscli returned invalid JSON" 0 'invalid-json))
    (:equal (gwscli-tests--with-fake dir "ok"
              (let ((gwscli-program (expand-file-name "no-such-gwscli" dir)))
                (car (cddr (cdr (gwscli-tests--wait-error
                                 (gwscli--exec '("gmail" "list_labels"))))))))
            'program-not-found)
    (:equal (gwscli-tests--with-fake dir "ok"
              (list (gwscli-tests--catch-symbol
                     (lambda () (gwscli--exec '("gmail" "send_message"))))
                    (gwscli-tests--calls dir)))
            '(user-error nil))))

;;; Shared helpers for asynchronous views

(defvar gwscli-tests--argvs nil
  "Argument lists of every call that the views made.")

(advice-add 'gwscli--exec :before
            (lambda (args &rest _) (push args gwscli-tests--argvs)))

(defun gwscli-tests--settle ()
  "Wait until no gwscli call is running and every callback has run."
  (let ((deadline (+ (float-time) 10)))
    (while (or (> gwscli--running 0) gwscli--queue vow--jobs-head)
      (when (> (float-time) deadline)
        (error "Calls did not settle"))
      (accept-process-output nil 0.01))))

(defmacro gwscli-tests--with-demo (dir &rest body)
  "Run BODY with demo fixtures pinned to 2026-03-02 in UTC.
DIR records the invocations.  Buffers made by BODY are killed."
  (declare (indent 1))
  `(let ((buffers (buffer-list))
         (gwscli-mail--labels nil)
         (gwscli-mail--changes (make-hash-table :test #'equal))
         (gwscli-calendar--pending (make-hash-table :test #'equal))
         (inhibit-message t))
     (set-time-zone-rule "UTC0")
     (unwind-protect
         (gwscli-tests--with-fake ,dir "demo"
           (let ((process-environment
                  (append '("TZ=UTC0" "GWSCLI_FAKE_TODAY=2026-03-02")
                          process-environment)))
             (cl-letf (((symbol-function 'gwscli-calendar--today)
                        (lambda () "2026-03-02"))
                       ((symbol-function 'gwscli--display-time)
                        (lambda () (encode-time 0 0 12 4 3 2026 t))))
               (save-window-excursion
                 ,@body))))
       (set-time-zone-rule nil)
       (dolist (buffer (buffer-list))
         (unless (memq buffer buffers)
           (with-current-buffer buffer (set-buffer-modified-p nil))
           (kill-buffer buffer))))))

(defun gwscli-tests--answers (dir)
  "Return the approval answers that `fake-gwscli' recorded in DIR."
  (let ((file (expand-file-name "answers" dir)))
    (and (file-exists-p file)
         (with-temp-buffer
           (insert-file-contents file)
           (split-string (buffer-string) "\n" t)))))

(defun gwscli-tests--rows ()
  "Return the lines of the current list without properties or padding."
  (mapcar (lambda (line)
            (replace-regexp-in-string "  +" " | " (string-trim-right line)))
          (split-string (buffer-substring-no-properties (point-min) (point-max))
                        "\n" t)))

(defun gwscli-tests--footer ()
  "Return the footer text of the current list."
  (substring-no-properties (overlay-get gwscli--footer 'after-string)))

(defun gwscli-tests--visible ()
  "Return the visible text of the current buffer."
  (let ((position (point-min))
        (parts nil))
    (while (< position (point-max))
      (let ((next (next-single-char-property-change position 'invisible)))
        (unless (invisible-p position)
          (push (buffer-substring-no-properties position next) parts))
        (setq position next)))
    (string-join (nreverse parts))))

;;; Flags, error envelopes, and error categories

(cort-deftest gwscli/flags
  '((:equal (gwscli--flags '(:threadId "t" :labelIds ("A" "B") :allDay t
                                       :pageSize 50 :pageToken nil))
            '("--threadId=t" "--labelIds=A" "--labelIds=B" "--allDay"
              "--pageSize=50"))
    (:equal (gwscli--flags '(:body "--oauth_token=x"))
            '("--body=--oauth_token=x"))
    (:equal (gwscli-tests--catch-symbol
             (lambda ()
               (gwscli--exec (list "gmail" "create_draft"
                                   (concat "--body=" (make-string 130000 ?a))))))
            'user-error)))

(cort-deftest gwscli/error-envelope-on-stderr
  '((:equal (cddr (gwscli-tests--catch
                   (lambda ()
                     (gwscli--decode-response
                      "" 1 (gwscli-tests--fixture "errors/invalid-token.txt")))))
            '(("Request had invalid authentication credentials. Expected OAuth 2 access token, login cookie or other valid authentication credential. See https://developers.google.com/identity/sign-in/web/devconsole-project."
               1 mcp-error)))
    (:equal (cddr (gwscli-tests--catch
                   (lambda ()
                     (gwscli--decode-response
                      "{}" 0 "prompt {x} (Options: a): {\n \"isError\": true}"))))
            '(("gwscli reported an MCP error" 0 mcp-error)))
    (:equal (gwscli--decode-response "" 0 "" t) nil)
    (:equal (car (cddr (gwscli-tests--catch
                        (lambda () (gwscli--decode-response "" 1 "" t)))))
            '("gwscli exited with code 1" 1 exit-error))))

(cort-deftest gwscli/error-category
  '((:equal (mapcar (lambda (name)
                      (gwscli-tests--with-fake dir (concat "error-" name)
                        (gwscli--error-category
                         (gwscli-tests--wait-error
                          (gwscli--exec '("gmail" "list_labels"))))))
                    '("invalid-token" "no-token" "network" "unknown-flag"))
            '(auth auth network usage))
    (:equal (mapcar (lambda (message)
                      (gwscli--error-category
                       (list 'gwscli-error message 1 'mcp-error)))
                    '("Request had insufficient authentication scopes."
                      "Quota exceeded for quota metric"
                      "Gmail API has not been used in project 1 before"
                      "Something else"))
            '(scope quota service unknown))
    (:equal (mapcar (lambda (kind)
                      (gwscli--error-category (list 'gwscli-error "x" nil kind)))
                    '(timeout denied program-not-found invalid-json))
            '(timeout denied program schema))
    (:equal (string-match-p "gwscli auth login gmail calendar"
                            (gwscli--error-text
                             '(gwscli-error "no valid cached token found" 1 exit-error)))
            35)))

;;; Process control and approvals

(cort-deftest gwscli/read-closes-stdin
  '((:equal (gwscli-tests--with-fake dir "stdin-eof"
              (vow-wait (gwscli--exec '("gmail" "list_labels")) 5))
            '((eof . t)))))

(cort-deftest gwscli/approval
  '((:equal (gwscli-tests--with-fake dir "approval"
              (let* ((question nil)
                     (gwscli--approval-function
                      (lambda (prompt) (setq question prompt) t)))
                (list (vow-wait (gwscli--call "gmail" "trash_thread" '(:threadId "t")) 5)
                      question
                      (gwscli-tests--answers dir))))
            '(nil "[gmail trash_thread] Allow this app to use trash_thread? "
                  ("ALLOW_ONCE")))
    (:equal (gwscli-tests--with-fake dir "approval"
              (let ((gwscli--approval-function #'ignore))
                (list (gwscli-tests--wait-error
                       (gwscli--call "calendar" "delete_event" '(:eventId "e")))
                      (gwscli-tests--answers dir))))
            '((gwscli-error "The action was not approved" 1 denied)
              ("DENY_ONCE")))
    (:equal (gwscli-tests--with-fake dir "approval"
              (let ((gwscli--approval-function (lambda (_) (signal 'quit nil))))
                (gwscli-tests--wait-error
                 (gwscli--call "gmail" "trash_thread" '(:threadId "t")))
                (gwscli-tests--answers dir)))
            '("DENY_ONCE"))
    (:equal (gwscli-tests--with-fake dir "approval"
              (let ((token (vow-token-create))
                    (gwscli--approval-function (lambda (_) t)))
                (setq gwscli--approval-function
                      (lambda (_) (vow-token-cancel token) t))
                (list (car (gwscli-tests--wait-error
                            (gwscli--call "gmail" "trash_thread" '(:threadId "t")
                                          token)))
                      (gwscli-tests--answers dir))))
            '(vow-cancelled nil))
    (:equal (gwscli-tests--with-fake dir "approval"
              (let ((gwscli--approval-function (lambda (_) (error "Asked"))))
                (list (gwscli--error-category
                       (gwscli-tests--wait-error
                        (gwscli--exec '("gmail" "list_labels"))))
                      (gwscli-tests--answers dir))))
            '(unknown nil))))

(cort-deftest gwscli/process-control
  '((:equal (gwscli-tests--with-fake dir "hang"
              (let ((gwscli-process-timeout 0.05))
                (cadddr (gwscli-tests--wait-error
                         (gwscli--exec '("gmail" "list_labels"))))))
            'timeout)
    (:equal (gwscli-tests--with-fake dir "hang"
              (let* ((gwscli-process-max 1)
                     (token (vow-token-create))
                     (vows (list (gwscli--exec '("gmail" "list_labels") :token token)
                                 (gwscli--exec '("gmail" "list_labels") :token token)))
                     (before (list gwscli--running (length gwscli--queue))))
                (vow-token-cancel token)
                (list before
                      (mapcar (lambda (vow) (car (gwscli-tests--wait-error vow))) vows)
                      gwscli--running gwscli--queue)))
            '((1 1) (vow-cancelled vow-cancelled) 0 nil))
    (:equal (gwscli-tests--with-fake dir "empty"
              (let ((gwscli-process-max 2))
                (list (vow-wait (vow-all (mapcar (lambda (_)
                                                   (gwscli--exec '("gmail" "list_labels")))
                                                 (number-sequence 1 5)))
                                5)
                      gwscli--running)))
            '((((threads)) ((threads)) ((threads)) ((threads)) ((threads))) 0))))

;;; Remote HTML

(cort-deftest gwscli/insert-html
  '((:equal (with-temp-buffer
              (gwscli--insert-html
               "<p>Hi <a href=\"https://example.com/a\">ok</a> <a href=\"javascript:x\">bad</a>&#x202e;</p><img src=\"https://example.com/p.png\" alt=\"photo\"><img src=\"data:image/png;base64,AAAA\" alt=\"inline\">")
              (goto-char (point-min))
              (list untrusted-content
                    (string-search "\u202e" (buffer-string))
                    (progn (search-forward "ok")
                           (get-text-property (1- (point)) 'shr-url))
                    (progn (search-forward "bad")
                           (list (get-text-property (1- (point)) 'shr-url)
                                 (get-text-property (1- (point)) 'face)
                                 (get-text-property (1- (point)) 'keymap)))
                    (and (search-forward "photo" nil t) t)
                    (cl-loop for position from (point-min) below (point-max)
                             thereis (get-text-property position 'display))))
            '(t nil "https://example.com/a" (nil nil nil) t nil))
    (:equal (gwscli--sanitize-text "a\r\nb\u202e\tc\u0007") "a\nb\tc")))

;;; Mail

(cort-deftest gwscli-mail/list
  '((:equal (gwscli-tests--with-demo dir
              (gwscli-mail "in:inbox")
              (let ((searching (list mode-line-process (gwscli-tests--footer))))
                (gwscli-tests--settle)
                (list searching
                      mode-line-process
                      (gwscli-tests--rows)
                      (gwscli-tests--footer))))
            '((":searching" "Searching...\n")
              nil
              ("2026-03-02 Ben Ortiz (2) | inbox,Work | Release checklist 100% ready"
               "2026-03-01 佐藤 空 | inbox,starred | 来週のランチ 🍜"
               "2026-01-05 billing@example.com | inbox | Your January invoice")
              "End of search results.\n"))
    (:equal (gwscli-tests--with-demo dir
              (setenv "GWSCLI_FAKE_MODE" "empty")
              (gwscli-mail "label:none")
              (gwscli-tests--settle)
              (gwscli-tests--footer))
            "No threads match label:none.\n")
    (:equal (gwscli-tests--with-demo dir
              (gwscli-mail "in:inbox")
              (gwscli-tests--settle)
              (setenv "GWSCLI_FAKE_MODE" "mcp-error")
              (revert-buffer)
              (gwscli-tests--settle)
              (list (length (gwscli-tests--rows))
                    (get-text-property 0 'face (overlay-get gwscli--footer 'after-string))
                    (string-prefix-p "Quota exceeded" (gwscli-tests--footer))))
            '(3 error t))
    (:equal (gwscli-tests--with-demo dir
              (gwscli-mail "in:inbox")
              (let* ((token gwscli-mail--token)
                     (before (vow-token-cancelled token)))
                (kill-buffer)
                (prog1 (list before (vow-token-cancelled token))
                  (gwscli-tests--settle))))
            '(nil t))))

(cort-deftest gwscli-mail/date-order
  '((:equal (with-temp-buffer
              (let* ((thread '((messages
                                ((id . latest) (date . "2026-03-02T00:00:00Z"))
                                ((id . earlier) (date . "2026-03-02T01:00:00+02:00"))
                                ((id . missing))
                                ((id . invalid) (date . "bad"))
                                ((id . tie) (date . "2026-03-01T23:00:00Z")))))
                     (gwscli-mail--thread (cons 0 thread))
                     seen)
                (cl-letf (((symbol-function 'gwscli-mail--insert-message)
                           (lambda (message _index unfold)
                             (push (list (alist-get 'id message) unfold) seen))))
                  (gwscli-mail--render-thread))
                (list (alist-get 'id (gwscli-mail--latest thread)) (nreverse seen))))
            '(latest ((missing nil) (invalid nil) (earlier nil) (tie nil) (latest t))))
    (:equal (with-temp-buffer
              (setq gwscli-mail--threads
                    '((0 (id . "a"))
                      (0 (id . "b") (messages ((date . "2026-03-01T00:00:00Z"))))
                      (0 (id . "a") (messages ((date . "2026-03-02T00:00:00Z"))))))
              (let* ((rows (gwscli-mail--rows))
                     (before (gwscli-mail--row-older-p (car rows) (cadr rows))))
                (setq gwscli-mail--threads (cdr gwscli-mail--threads))
                (gwscli-mail--rows)
                (list before (gwscli-mail--row-older-p (cadr rows) (car rows)))))
            '(t t))))

(cort-deftest gwscli-mail/archive-and-restore
  '((:equal (gwscli-tests--with-demo dir
              (gwscli-mail "in:inbox")
              (gwscli-tests--settle)
              (goto-char (point-min))
              (gwscli-mail-archive)
              (let ((pending (car (gwscli-tests--rows)))
                    (line (line-number-at-pos)))
                (gwscli-tests--settle)
                (let ((archived (car (gwscli-tests--rows)))
                      (after (line-number-at-pos)))
                  (goto-char (point-min))
                  (let ((face (get-text-property (point) 'face)))
                    (gwscli-mail-restore)
                    (gwscli-tests--settle)
                    (list pending line archived after face
                          (car (gwscli-tests--rows)))))))
            '("2026-03-02 Ben Ortiz (2) | archiving,inbox,Work Release checklist 100% ready"
              2
              "2026-03-02 Ben Ortiz (2) | archived,Work | Release checklist 100% ready"
              2 gwscli-done
              "2026-03-02 Ben Ortiz (2) | inbox,Work | Release checklist 100% ready"))
    (:equal (gwscli-tests--with-demo dir
              (gwscli-mail "in:inbox")
              (gwscli-tests--settle)
              (goto-char (point-min))
              (let ((gwscli--approval-function #'ignore))
                (gwscli-mail-trash)
                (gwscli-tests--settle))
              (list (car (gwscli-tests--rows)) (gwscli-tests--answers dir)))
            '("2026-03-02 Ben Ortiz (2) | inbox,Work | Release checklist 100% ready"
              ("DENY_ONCE")))
    (:equal (gwscli-tests--with-demo dir
              (gwscli-mail "in:inbox")
              (gwscli-tests--settle)
              (goto-char (point-min))
              (let ((gwscli--approval-function #'always))
                (gwscli-mail-trash)
                (gwscli-tests--settle))
              (revert-buffer)
              (gwscli-tests--settle)
              (car (gwscli-tests--rows)))
            "2026-03-02 Ben Ortiz (2) | inbox,Work | Release checklist 100% ready")))

(cort-deftest gwscli-mail/thread
  '((:equal (gwscli-tests--with-demo dir
              (gwscli-mail "in:inbox")
              (gwscli-tests--settle)
              (goto-char (point-min))
              (gwscli-mail-open)
              (gwscli-tests--settle)
              (let ((folded (gwscli-tests--visible)))
                (goto-char (point-min))
                (gwscli-mail-toggle-fold)
                (list header-line-format
                      untrusted-content
                      folded
                      (and (string-search "To: you@example.com\n\nThe checklist"
                                          (gwscli-tests--visible))
                           t)
                      (progn (gwscli-mail-next-message)
                             (alist-get 'id (get-text-property
                                             (point) 'gwscli-mail-message)))
                      (progn (gwscli-mail-previous-message) (point))
                      (progn (search-forward "[3 quoted lines]")
                             (gwscli-mail-toggle-fold)
                             (and (string-match-p "ready for review\\.\n *\n? *Aiko"
                                                  (gwscli-tests--visible))
                                  t)))))
            '("Release checklist 100%% ready (inbox, unread, Work)"
              t
              "Aiko Tanaka  2026-03-01 01:15\nBen Ortiz  2026-03-02 00:20  unread\nFrom: Ben Ortiz <ben@example.com>\nTo: you@example.com\nCc: aiko@example.com\nAttachment: rollback.pdf (application/pdf)\n\nI added the rollback steps. The plan is in the release plan.\n\nteam photo\n\nunsafe link\n\n* Tag the release\n* Watch the error rate\n\n[3 quoted lines]\n\nBen\n\n"
              t "m-2" 1 t))))

(cort-deftest gwscli-mail/draft
  '((:equal (gwscli-tests--with-demo dir
              (gwscli-mail-compose)
              (goto-char (point-min))
              (end-of-line)
              (insert "Ben Ortiz <ben@example.com>, aiko@example.com")
              (message-goto-subject)
              (insert "Plan")
              (message-goto-body)
              (insert "Hello")
              (gwscli-mail-save-draft)
              (gwscli-tests--settle)
              (let ((first (list gwscli-mail--draft-id (buffer-modified-p))))
                (insert " again")
                (gwscli-mail-save-draft)
                (gwscli-tests--settle)
                (message-goto-subject)
                (delete-region (- (point) 4) (point))
                (list first
                      (gwscli-tests--catch-symbol #'gwscli-mail-save-draft)
                      (string-search "Sending is disabled" header-line-format)
                      (mapcar (lambda (args)
                                (seq-remove (lambda (arg) (string-prefix-p "--body" arg))
                                            args))
                              (reverse (take 2 gwscli-tests--argvs))))))
            '(("d-1" nil) user-error 21
              (("gmail" "create_draft" "--to=ben@example.com" "--to=aiko@example.com"
                "--subject=Plan")
               ("gmail" "update_draft" "--draftId=d-1" "--to=ben@example.com"
                "--to=aiko@example.com" "--subject=Plan"))))
    (:equal (gwscli-tests--with-demo dir
              (gwscli-mail-compose)
              (list (gwscli-tests--catch-symbol
                     (lambda () (run-hooks 'message-send-hook)))
                    (gwscli-tests--catch-symbol
                     (lambda () (funcall message-send-mail-function)))
                    (gwscli-tests--catch-symbol
                     (lambda () (funcall send-mail-function)))
                    (key-binding (kbd "C-c C-c"))
                    (key-binding (kbd "C-x C-s"))
                    (key-binding (kbd "C-c C-k"))
                    (command-remapping 'message-send-and-exit)
                    (gwscli-tests--catch-symbol #'gwscli-mail-save-draft)))
            '(user-error user-error user-error
                         gwscli-mail-save-draft gwscli-mail-save-draft
                         gwscli-mail-discard-buffer gwscli-mail-save-draft
                         user-error))
    (:equal (gwscli-tests--with-demo dir
              (let ((user-mail-address "you@example.com"))
                (set-buffer (gwscli-mail--open-id "t-release"))
                (gwscli-tests--settle)
                (goto-char (point-max))
                (forward-line -1)
                (gwscli-mail-reply-all)
                (gwscli-mail-save-draft)
                (gwscli-tests--settle)
                (reverse (take 2 gwscli-tests--argvs))))
            (let ((fields '("--to=ben@example.com" "--cc=aiko@example.com"
                            "--subject=Re: Release checklist 100% ready"
                            "--body=\n\nOn 2026-03-02 00:20, Ben Ortiz wrote:\n> I added the rollback steps.\n> \n>> The checklist is ready for review.\n>>\n>> Aiko\n")))
              (list `("gmail" "create_draft" ,@fields "--replyToMessageId=m-2")
                    `("gmail" "update_draft" "--draftId=d-1" ,@fields))))
    (:equal (gwscli-tests--with-demo dir
              (gwscli-mail-compose)
              (goto-char (point-min))
              (end-of-line)
              (insert "not-an-address")
              (gwscli-tests--catch-symbol #'gwscli-mail-save-draft))
            'user-error)))

;;; Calendar

(cort-deftest gwscli-calendar/agenda
  '((:equal (gwscli-tests--with-demo dir
              (gwscli-calendar)
              (gwscli-tests--settle)
              (list (mapcar (lambda (row)
                              (replace-regexp-in-string
                               "\\`[0-9:]+ | ---- now ----.*" "NOW" row))
                            (gwscli-tests--rows))
                    (gwscli-tests--footer)))
            '(("2026-03-02 Monday"
               "all day | チーム予定 | オフサイト"
               "09:00-10:30 Personal | Write the design note"
               "13:00-14:00 チーム予定 | no reply | Release review (Room 3)"
               "NOW"
               "2026-03-03 Tuesday"
               "all day | チーム予定 | オフサイト"
               "15:00-16:00 Personal | Dentist (Main Street 5)")
              "End of events from 2026-03-02 to 2026-03-08.\n"))
    (:equal (gwscli-tests--with-demo dir
              (gwscli-calendar)
              (gwscli-tests--settle)
              (gwscli-calendar-forward)
              (gwscli-tests--settle)
              (list gwscli-calendar--start (gwscli-tests--footer)))
            '("2026-03-09" "End of events from 2026-03-09 to 2026-03-15.\n"))
    (:equal (gwscli-tests--with-demo dir
              (setenv "GWSCLI_FAKE_MODE" "error-no-token")
              (gwscli-calendar)
              (gwscli-tests--settle)
              (string-prefix-p "failed to obtain token source" (gwscli-tests--footer)))
            t)
    (:equal (gwscli-tests--with-demo dir
              (let ((gwscli-calendar-ids '("you@example.com" "missing@example.com")))
                (gwscli-calendar)
                (gwscli-tests--settle)
                (list (length gwscli-calendar--events)
                      (and (string-match-p "^missing@example.com: "
                                           (gwscli-tests--footer))
                           t))))
            '(2 t))))

(cort-deftest gwscli-calendar/event-identity
  '((:equal (gwscli-tests--with-demo dir
              (pcase-let* ((a '(((id . "a")) (id . "same")))
                           (b '(((id . "b")) (id . "same")))
                           (first (gwscli-calendar--event-buffer a))
                           (second (gwscli-calendar--event-buffer b))
                           (`(,pending ,resolve ,_) (vow-with-resolvers)))
                (with-current-buffer first
                  (cl-letf (((symbol-function 'gwscli--call)
                             (lambda (&rest _) pending)))
                    (let* ((reload (gwscli-calendar--load-event))
                           (token gwscli-calendar--token)
                           (again (gwscli-calendar--event-buffer a)))
                      (funcall resolve '((id . "same") (summary . "stale")))
                      (vow-wait reload 1)
                      (list (eq first second) (eq first again)
                            (vow-token-cancelled token)
                            (equal a gwscli-calendar--event)
                            (with-current-buffer second
                              (equal b gwscli-calendar--event))))))))
            '(nil t t t t))))

(cort-deftest gwscli-calendar/time-input
  '((:equal (gwscli-calendar--parse-input "2026-03-02 09:30") '("2026-03-02" "09:30"))
    (:equal (gwscli-calendar--parse-input " 2026-03-02 ") '("2026-03-02"))
    (:equal (mapcar (lambda (input)
                      (gwscli-tests--catch-symbol
                       (lambda () (gwscli-calendar--parse-input input))))
                    '("2026-02-31" "2026-03-02 25:00" "2026-03-02 09:75" "tomorrow" ""))
            '(user-error user-error user-error user-error user-error))
    (:equal (gwscli-calendar--time-flags "2026-03-31" "2026-03-31")
            '(:startTime "2026-03-31T00:00:00" :endTime "2026-04-01T00:00:00" :allDay t))
    (:equal (gwscli-tests--with-demo dir
              (gwscli-calendar--time-flags "2026-03-02 09:00" "2026-03-02 10:00"))
            '(:startTime "2026-03-02T09:00:00+00:00" :endTime "2026-03-02T10:00:00+00:00"))
    (:equal (mapcar (lambda (times)
                      (gwscli-tests--catch-symbol
                       (lambda () (apply #'gwscli-calendar--time-flags times))))
                    '(("2026-03-02" "2026-03-01")
                      ("2026-03-02 09:00" "2026-03-02 09:00")
                      ("2026-03-02 09:00" "2026-03-02")))
            '(user-error user-error user-error))))

(cort-deftest gwscli-calendar/operations
  '((:equal (gwscli-tests--with-demo dir
              (gwscli-calendar)
              (gwscli-tests--settle)
              (gwscli--goto-row '(event "team@example.com" "e-review" "2026-03-02"))
              (setq gwscli-tests--argvs nil)
              (cl-letf (((symbol-function 'y-or-n-p) #'ignore))
                (gwscli-calendar-respond "accepted"))
              (let ((pending (and (string-search "replying" (buffer-string)) t)))
                (gwscli-tests--settle)
                (list pending
                      (car (last gwscli-tests--argvs))
                      (string-search "replying" (buffer-string)))))
            '(t ("calendar" "respond_to_event" "--calendarId=team@example.com"
                 "--eventId=e-review" "--responseStatus=accepted"
                 "--notificationLevel=NONE")
                nil))
    (:equal (gwscli-tests--with-demo dir
              (gwscli-calendar)
              (gwscli-tests--settle)
              (gwscli--goto-row '(event "you@example.com" "e-focus" "2026-03-02"))
              (setq gwscli-tests--argvs nil)
              (cl-letf (((symbol-function 'y-or-n-p) #'always)
                        (gwscli--approval-function #'always))
                (gwscli-calendar-delete)
                (gwscli-tests--settle))
              (list (car (last gwscli-tests--argvs)) (gwscli-tests--answers dir)))
            '(("calendar" "delete_event" "--calendarId=you@example.com"
               "--eventId=e-focus" "--notificationLevel=NONE")
              ("ALLOW_ONCE")))
    (:equal (gwscli-tests--with-demo dir
              (setq gwscli-tests--argvs nil)
              (gwscli-calendar-create
               "Trip" (gwscli-calendar--time-flags "2026-03-04" "2026-03-05") nil "")
              (gwscli-tests--settle)
              gwscli-tests--argvs)
            '(("calendar" "create_event" "--summary=Trip" "--notificationLevel=NONE"
               "--startTime=2026-03-04T00:00:00" "--endTime=2026-03-06T00:00:00"
               "--allDay")))
    (:equal (gwscli-tests--with-demo dir
              (gwscli-calendar)
              (gwscli-tests--settle)
              (gwscli--goto-row '(event "you@example.com" "e-dentist" "2026-03-03"))
              (setq gwscli-tests--argvs nil)
              (let ((inputs '("Dentist" "2026-03-03 15:00" "2026-03-03 16:30"
                              "Main Street 5")))
                (cl-letf (((symbol-function 'read-string)
                           (lambda (&rest _) (pop inputs))))
                  (gwscli-calendar-edit)))
              (gwscli-tests--settle)
              (car (last gwscli-tests--argvs)))
            '("calendar" "update_event" "--calendarId=you@example.com"
              "--eventId=e-dentist" "--startTime=2026-03-03T15:00:00+00:00"
              "--endTime=2026-03-03T16:30:00+00:00" "--notificationLevel=NONE"))
    (:equal (gwscli-tests--with-demo dir
              (gwscli-calendar)
              (gwscli-tests--settle)
              (gwscli--goto-row '(event "team@example.com" "e-review" "2026-03-02"))
              (gwscli-calendar-open)
              (let ((text (buffer-string)))
                (revert-buffer)
                (gwscli-tests--settle)
                (list (substring-no-properties text) header-line-format)))
            '("Release review\n\nWhen:      2026-03-02 13:00 to 14:00\nCalendar:  チーム予定\nWhere:     Room 3\nMeeting:   https://meet.google.com/abc-defg-hij\nOrganizer: Aiko Tanaka <aiko@example.com>\nGuest:     Aiko Tanaka <aiko@example.com> (accepted)\nGuest:     you@example.com (no reply)\nLink:      https://calendar.google.com/calendar/event?eid=e-review\n\nAgenda: open the agenda\n"
              "Release review (moved)"))))

;;; Dashboard and bookmarks

(cort-deftest gwscli-dashboard/sync
  '((:equal (gwscli-tests--with-demo dir
              (gwscli-mail "in:inbox")
              (gwscli-tests--settle)
              (let ((list (current-buffer)))
                (gwscli-dashboard)
                (gwscli-tests--settle)
                (gwscli--goto-row '(thread . "t-lunch"))
                (gwscli-mail-archive)
                (gwscli-tests--settle)
                (list (length (seq-filter (lambda (row) (string-search "archived" row))
                                          (gwscli-tests--rows)))
                      (with-current-buffer list (nth 1 (gwscli-tests--rows)))
                      (gwscli-tests--footer))))
            '(1 "2026-03-01 佐藤 空 | archived,starred | 来週のランチ 🍜"
                "End of search results.\nEnd of events from 2026-03-02 to 2026-03-03.\n"))
    (:equal (gwscli-tests--with-demo dir
              (gwscli-dashboard)
              (gwscli-tests--settle)
              (gwscli--goto-row '(event "team@example.com" "e-review" "2026-03-02"))
              (gwscli-dashboard-open)
              major-mode)
            'gwscli-calendar-event-mode)))

(cort-deftest gwscli/bookmarks
  '((:equal (gwscli-tests--with-demo dir
              (mapcar (lambda (open)
                        (funcall open)
                        (gwscli-tests--settle)
                        (let ((record (funcall bookmark-make-record-function))
                              (mode major-mode))
                          (kill-buffer)
                          (bookmark-handle-bookmark record)
                          (gwscli-tests--settle)
                          (eq mode major-mode)))
                      (list (lambda () (gwscli-mail "in:inbox"))
                            (lambda () (set-buffer (gwscli-mail--open-id "t-release")))
                            #'gwscli-calendar
                            #'gwscli-dashboard)))
            '(t t t t))))

;;; Contract with the public tool schemas

(defun gwscli-tests--schema (service)
  "Return the recorded tool schemas of SERVICE."
  (json-parse-string (gwscli-tests--fixture (format "schema/%s.json" service))
                     :object-type 'alist :false-object nil))

(cort-deftest gwscli/schema-contract
  '((:equal (cl-loop for (service . actions) in gwscli--actions
                     for schema = (gwscli-tests--schema service)
                     append (cl-loop for (action . access) in actions
                                     for tool = (alist-get (intern action) schema)
                                     unless (and tool
                                                 (eq (eq access 'read)
                                                     (alist-get 'readOnly tool)))
                                     collect action))
            nil)
    (:equal (cl-loop for name in '(send_message reply forward)
                     collect (and (alist-get name (gwscli-tests--schema "gmail"))
                                  (gwscli-tests--catch-symbol
                                   (lambda ()
                                     (gwscli--validate-args
                                      (list "gmail" (symbol-name name)))))))
            '(user-error user-error user-error))
    (:equal (let ((seen nil)
                  (unknown nil))
              (gwscli-tests--with-demo dir
                (setq gwscli-tests--argvs nil)
                (gwscli-dashboard)
                (gwscli-tests--settle)
                (gwscli--goto-row '(thread . "t-lunch"))
                (gwscli-mail-toggle-star)
                (gwscli-mail--open-id "t-release")
                (gwscli-calendar-create
                 "Trip" (gwscli-calendar--time-flags "2026-03-04" "2026-03-05")
                 "you@example.com" "Kyoto")
                (gwscli-mail--store-draft "d" '(:to ("a@example.com") :cc ("b@example.com")
                                                    :bcc ("c@example.com")
                                                    :subject "s" :body "b"))
                (gwscli--goto-row '(event "team@example.com" "e-review" "2026-03-02"))
                (cl-letf (((symbol-function 'y-or-n-p) #'always))
                  (gwscli-calendar-respond "tentative" "Maybe"))
                (gwscli-tests--settle))
              (pcase-dolist (`(,service ,action . ,flags) gwscli-tests--argvs)
                (let ((input (alist-get 'input
                                        (alist-get (intern action)
                                                   (gwscli-tests--schema service)))))
                  (cl-pushnew action seen :test #'equal)
                  (dolist (flag flags)
                    (let ((name (and (string-match "\\`--\\([^=]+\\)" flag)
                                     (match-string 1 flag))))
                      (unless (assq (intern name) input)
                        (push (list action name) unknown))))))
              (list unknown (sort seen)))
            '(nil ("create_event" "get_thread" "list_calendars" "list_events"
                   "list_labels" "respond_to_event" "search_threads"
                   "unlabel_thread" "update_draft")))))

;;; gwscli-tests.el ends here
