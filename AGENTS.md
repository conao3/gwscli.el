# AGENTS.md

`gwscli.el` is an Emacs Lisp package for reading, organizing, and drafting Gmail messages and Google Calendar events through Google's official Google Workspace CLI (`gwscli`, https://developers.google.com/workspace/guides/workspace-cli).

## Layout

- `gwscli.el`: user options, the structured error type (`gwscli-error`) with its categories and advice (`gwscli--error-category`, `gwscli--error-text`), the action allowlist (`gwscli--actions`, `gwscli--validate-args`), response decoding (`gwscli--decode-response`), subprocess execution with a queue, cancellation, and approvals (`gwscli--exec`, `gwscli--call`), sanitization and URL validation, `shr` rendering (`gwscli--insert-html`), and the shared list view helpers (`gwscli--print-list`, `gwscli--set-footer`).
- `gwscli-mail.el`: Gmail search list, folded thread viewer, label/archive/trash actions, and `message-mode` draft composition.
- `gwscli-calendar.el`: multi-calendar agenda buffer, event detail buffer, and event creation/update/deletion/response commands.
- `gwscli-dashboard.el`: combined list of Gmail threads and upcoming events. It reuses the buffer-local state, loaders, and row functions of the mail and calendar modules.
- `test/gwscli-tests.el`: offline deterministic `cort` test suite. Test files never call `(provide ...)`.
- `test/gwscli-demo.el`: demo driver, active only with `GWSCLI_GUI_DEMO=1`. `make demo` opens it, and `make screenshots` writes `docs/assets/screenshot-*.png` (needs a display such as `xvfb-run`).
- `test/fake-gwscli` and `test/fixtures/`: offline stand-in executable and placeholder fixtures (`example.com` addresses only). `demo/` holds normal responses with date placeholders. `errors/` holds the standard error output of the real `gwscli` without a valid account.
- `test/fetch-schema`, `test/schema.jq`, and `test/fixtures/schema/`: names and types of the public MCP tool schemas (`tools/list`, no credentials). `make schema` captures them again, and `gwscli/schema-contract` checks every action and flag against them.
- `Keg`, `Makefile`, `flake.nix`, `.github/workflows/ci.yml`, `.github/workflows/release.yml`, `.github/workflows/actions.lock`: reproducible build, lint, minimum-Emacs check (`31.1`), Nix package check, and tag/release automation.

## Verification

Run the full verification suite inside the Nix development shell:

```sh
nix develop --command make check
nix build --no-link
nix fmt -- --ci
nix flake check
```

`make check` runs:

1. `make lint`: `keg lint` (`package-lint`, byte-compilation with warnings treated as errors, and `checkdoc`).
2. `make test`: deterministic offline `cort` tests using `test/fake-gwscli` (zero network access and zero fixed `sleep` waits).
3. `make version-check`: `elsmith` inspection confirming no symbols require an Emacs newer than `31.1` (with an explicit failure guard when `SRCS` is empty).

Releases are dispatched manually from `master` via `.github/workflows/release.yml`:

```sh
gh workflow run release.yml -f version_bump=minor
```

## gwscli Protocol

- Successful calls print JSON on standard output. Failures exit with status 1 and print either an `isError` envelope or an `Error:` line on **standard error**, after notices such as the `GWSCLI_OAUTH_TOKEN` line; standard output stays empty.
- An approval prompt is written to standard error without a final newline and ends with `(Options: ...):`. `gwscli--exec` answers each prompt once with `ALLOW_ONCE` or `DENY_ONCE`; quitting counts as a denial, and the timeout is suspended while Emacs asks.
- Read actions run with standard input closed, so an unexpected prompt fails instead of hanging. Write actions keep it open.
- Killing a buffer cancels its reads. A write that already runs continues, because stopping it would leave its result unknown.
- `update_draft` keeps the old value of an empty field, and `create_draft` with `--replyToMessageId` appends the original message to the body. A reply is therefore created and then updated, so that the draft equals the buffer.
- Array flags are repeated once per element. Build flags with `gwscli--flags`, which uses the `--name=value` form.
- `gwscli` has one account per OS user, no draft deletion, and no Gmail attachment download. Do not emulate these, for example by trashing the thread of a draft.

## Security Boundaries

| Boundary | Enforcement mechanism | Verification |
| :--- | :--- | :--- |
| No mail sending | `gwscli--validate-args` permits only the actions in `gwscli--actions`, which must never contain `send_message`, `reply`, `forward`, or `create_filter`; draft buffers bind `send-mail-function`, `message-send-mail-function`, and `message-send-hook` to `gwscli--forbid-send` (`user-error`) and remap send keys to draft saving. | `gwscli/validate-args`, `gwscli/forbid-send`, `gwscli/schema-contract`, `gwscli-mail/draft` |
| No unasked guest email | Calendar changes always pass `--notificationLevel`, and `ALL` only after a confirmation. | `gwscli-calendar/operations` |
| Approval of sensitive actions | `gwscli--exec` never approves without a positive answer from `gwscli--approval-function`. | `gwscli/approval` |
| No CLI OAuth token exposure | `gwscli--validate-args` rejects `--oauth_token` and `--oauth-token` flags so tokens never appear in `ps` output; OAuth setup and storage remain inside `gwscli`. | `gwscli/validate-args` |
| Argument-vector subprocess calls | Spawn external processes exclusively via `make-process` with an argument list (`(cons gwscli-program validated-args)`). Never invoke shell command wrappers. | `gwscli/fake-gwscli-harness` |
| Strict MCP error handling | `gwscli--decode-response` parses JSON with `:false-object nil` and signals `gwscli-error` whenever `isError` is non-nil on standard output or standard error, exit status is non-zero, or JSON is malformed. Never treat exit code `1` as an empty result. | `gwscli/decode-response`, `gwscli/error-envelope-on-stderr`, `gwscli/fake-gwscli-harness` |
| Private `#o600` temporary files | `gwscli--with-temp-file` creates files inside `(with-file-modes #o600 (make-temp-file "gwscli-"))`, enforces `#o600` with `nofollow`, and deletes them in `unwind-protect`. | `gwscli/with-temp-file` |
| Remote HTML and untrusted content | `gwscli--insert-html` sets `untrusted-content` to `t`, binds `shr-inhibit-images` to `t` and `shr-blocked-images` to `"."`, and removes links that fail `gwscli--safe-url-p`. Remote images load only on an explicit user action in that buffer. | `gwscli/insert-html`, `gwscli-mail/thread` |
| URL scheme allowlist | `gwscli--safe-url-p` and `gwscli--validate-url` permit only `http://` and `https://` URLs with a non-empty host and no control/BiDi characters, blocking `javascript:`, `file:`, and `data:`. | `gwscli/validate-url` |
| Control and BiDi sanitization | `gwscli--sanitize-oneline` strips newlines, C0/DEL/C1 control codes, and Unicode BiDi controls (`U+202A`..`U+202E`, `U+2066`..`U+2069`, `U+200E`, `U+200F`, `U+061C`); `gwscli--escape-header-line` escapes `%` to `%%` for `header-line-format`. | `gwscli/sanitize-and-escape` |
| Real-account testing safety | Test error paths and interactive confirmation flows with `test/fake-gwscli` and placeholder fixtures (`you@example.com`). Never run destructive mutations on real user data and never run `calendar respond_to_event` against real organizer invitations. | Manual / GUI verification policy |

## UI Invariants

Preserve these UI invariants in `gwscli-mail.el`, `gwscli-calendar.el`, and `gwscli-dashboard.el`:

- **`tabulated-list` layout and stable row IDs**: place the stretchable column (subject or summary) last, place label/tag columns before the subject, and use immutable `equal`-comparable row IDs so `tabulated-list-print` with `REMEMBER-POS` preserves point after label updates. Sort date columns with a timestamp comparator rather than string comparison and store the full timestamp in `help-echo`. On archive or trash, advance point to the next line immediately at command invocation and dim or strike through the row in place rather than deleting it.
- **No guessed row state**: never infer session mutation states (such as archived) from partial API list attributes (for example Gmail thread label lists reflect the latest message). Record and display state transitions from operations performed explicitly by `gwscli.el`.
- **Loading, empty, end-of-results, and error feedback**: reflect active background work in `mode-line-process` (such as `":searching"`) and show a clear trailing status line with `gwscli--set-footer` (`"Searching..."`, `"No threads match QUERY."`, `"End of search results."`, plus error lines in `error` face). Keep existing rows visible while `g` (`revert-buffer`) reloads.
- **Thread folding and `message-mode` drafts**: represent folded thread messages and citations with per-item symbols in a list-valued `invisible` property and call `(force-window-update (current-buffer))` after changing `buffer-invisibility-spec`. Base draft buffers on `message-mode` with `C-x C-s` updating the same server draft in place, escape `%` via `gwscli--escape-header-line` in `header-line-format`, and block all mail-sending entry points via `gwscli--forbid-send`.
- **Display width, calendar lines, and faces**: measure and pad columns with `string-width` and `truncate-string-to-width` (never character-count `string-pad`) so CJK characters and emoji stay aligned. List all-day events before timed events, draw today's current-time marker with ASCII characters only, and inherit all custom faces from standard Emacs faces without hardcoded colors or `-flag` suffixes.
- **Keybindings, windows, and bookmarks**: inherit `special-mode-map` (`q`, `g`, `?`), leave `C-c <letter>` and `F5` through `F9` free for user bindings, and avoid adding `transient` unless commands require interactive option arguments. Open list views with `pop-to-buffer-same-window` and detail views with `pop-to-buffer` without modifying `display-buffer-alist`, and set buffer-local `revert-buffer-function` and `bookmark-make-record-function`.

## Coding Conventions

- Enable `lexical-binding: t` in every `.el` file. Prefix public symbols with `gwscli-` and internal symbols with `gwscli--` (or `gwscli-mail--`, `gwscli-calendar--`, `gwscli-dashboard--`).
- Keep docstring first lines within 74 characters in imperative mood, with two spaces between sentences.
- Declare interactive `vow-defun` entry points with explicit `;;;###autoload (autoload 'NAME "FILE" "DOC" t)` cookies rather than bare `;;;###autoload` above `vow-defun`, so generated autoload files never evaluate `vow-defun` before `vow` loads.
- Keep `Package-Requires` only in `gwscli.el`, omit `-pkg.el` and attribution trailers or headers, and ensure `keg lint` (`package-lint`, `byte-compile`, `checkdoc`) and `elsmith` `version-check` report zero issues.
- Update `.github/workflows/actions.lock` via `gh actions-lock --no-interactive` whenever any workflow `uses:` entry changes.
- Write all code, comments, commit messages, and documentation in natural English without middle dots (`U+00B7`, `U+30FB`) or em dashes (`U+2014`).
