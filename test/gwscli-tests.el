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

;;; gwscli-tests.el ends here
