# AGENTS.md

`gwscli.el` is an Emacs Lisp package (currently in early development) for reading, organizing, and drafting Gmail messages and Google Calendar events through Google's official Google Workspace CLI (`gwscli`, https://developers.google.com/workspace/guides/workspace-cli).

## Layout

- `gwscli.el` (implemented): core user options (`gwscli-program`, `gwscli-process-timeout`, `gwscli-process-max`), structured error type (`gwscli-error`), argument validation (`gwscli--validate-args`), outbound send blocker (`gwscli--forbid-send`), strict MCP/JSON response decoding (`gwscli--decode-response`), HTTP(S) URL validation (`gwscli--safe-url-p`, `gwscli--validate-url`), single-line control/BiDi sanitization (`gwscli--sanitize-oneline`), `header-line-format` `%` escaping (`gwscli--escape-header-line`), private `#o600` temporary files (`gwscli--with-temp-file`), and argument-vector subprocess execution (`gwscli--exec`).
- `gwscli-mail.el` (planned): Gmail search list (`tabulated-list-mode`), folded thread viewer (`shr` HTML rendering), label/archive/trash actions, and `message-mode` draft composition.
- `gwscli-calendar.el` (planned): multi-calendar agenda buffer, event inspection buffer, and event creation/update/response commands.
- `gwscli-dashboard.el` (planned): combined dashboard showing matching Gmail threads and upcoming calendar events with cross-buffer synchronization.
- `test/gwscli-tests.el`: offline deterministic `cort` test suite. Test files never call `(provide ...)`.
- `test/fake-gwscli` and `test/fixtures/`: offline stand-in executable and placeholder JSON fixtures (`you@example.com` only) simulating normal responses, empty results, MCP `isError: true` envelopes, malformed JSON, and non-zero exits without network calls or real Google accounts.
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

## Security Boundaries

| Boundary | Enforcement mechanism | Verification |
| :--- | :--- | :--- |
| No mail sending | `gwscli--validate-args` rejects every `send`-prefixed CLI action; draft buffers must bind `send-mail-function`, `message-send-mail-function`, and `message-send-hook` to `gwscli--forbid-send` (`user-error`) and remap send keys to draft saving. | `gwscli/validate-args`, `gwscli/forbid-send`, `gwscli/fake-gwscli-harness` |
| No CLI OAuth token exposure | `gwscli--validate-args` rejects `--oauth_token` and `--oauth-token` flags so tokens never appear in `ps` output; OAuth setup and storage remain inside `gwscli`. | `gwscli/validate-args` |
| Argument-vector subprocess calls | Spawn external processes exclusively via `make-process` with an argument list (`(cons gwscli-program validated-args)`). Never invoke shell command wrappers. | `gwscli/fake-gwscli-harness` |
| Strict MCP error handling | `gwscli--decode-response` parses JSON with `:false-object nil` and signals `gwscli-error` whenever `isError` is non-nil, exit status is non-zero, or JSON is malformed. Never treat exit code `1` as an empty result. | `gwscli/decode-response`, `gwscli/fake-gwscli-harness` |
| Private `#o600` temporary files | `gwscli--with-temp-file` creates files inside `(with-file-modes #o600 (make-temp-file "gwscli-"))`, enforces `#o600` with `nofollow`, and deletes them in `unwind-protect`. | `gwscli/with-temp-file` |
| Remote HTML and untrusted content | Thread HTML rendering via `shr` must bind `untrusted-content` to `t` and `shr-blocked-images` to `"."` by default, loading remote images only on explicit user action in that buffer. | Planned `gwscli-mail` tests |
| URL scheme allowlist | `gwscli--safe-url-p` and `gwscli--validate-url` permit only `http://` and `https://` URLs with a non-empty host and no control/BiDi characters, blocking `javascript:`, `file:`, and `data:`. | `gwscli/validate-url` |
| Control and BiDi sanitization | `gwscli--sanitize-oneline` strips newlines, C0/DEL/C1 control codes, and Unicode BiDi controls (`U+202A`..`U+202E`, `U+2066`..`U+2069`, `U+200E`, `U+200F`, `U+061C`); `gwscli--escape-header-line` escapes `%` to `%%` for `header-line-format`. | `gwscli/sanitize-and-escape` |
| Real-account testing safety | Test error paths and interactive confirmation flows with `test/fake-gwscli` and placeholder fixtures (`you@example.com`). Never run destructive mutations on real user data and never run `calendar respond_to_event` against real organizer invitations. | Manual / GUI verification policy |

## UI Invariants

When implementing `gwscli-mail.el`, `gwscli-calendar.el`, and `gwscli-dashboard.el`, preserve these UI invariants:

- **`tabulated-list` layout and stable row IDs**: place the stretchable column (subject or summary) last, place label/tag columns before the subject, and use immutable `equal`-comparable row IDs so `tabulated-list-print` with `REMEMBER-POS` preserves point after label updates. Sort date columns with a timestamp comparator rather than string comparison and store the full timestamp in `help-echo`. On archive or trash, advance point to the next line immediately at command invocation and dim or strike through the row in place rather than deleting it.
- **No guessed row state**: never infer session mutation states (such as archived) from partial API list attributes (for example Gmail thread label lists reflect the latest message). Record and display state transitions from operations performed explicitly by `gwscli.el`.
- **Loading, empty, end-of-results, and error feedback**: reflect active background work in `mode-line-process` (such as `":searching"`) and append a clear trailing status line (`"Searching..."`, `"No threads match QUERY."`, `"End of search results."`, plus error lines in `error` face). Keep existing rows visible while `g` (`revert-buffer`) reloads.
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
