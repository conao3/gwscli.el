# Stage 1 audit

Base `465b48cd292fe6eb1d509d890080970c20fb8e9f`. Full review covers the four package modules, test and demo Lisp, fake CLI, schema scripts, fixtures, build definitions and workflows. All findings await independent review.

## S01 Load assertion cannot detect a missing feature

`test/gwscli-tests.el:31,97`

The top-level require already fails if gwscli is absent. The featurep assertion always passes after successful loading. The option and error checks remain independent.

## S02 Cancellation assertion also passes on normal completion

`test/gwscli-tests.el:345-351,593-599`

The helper waits for zero running calls before checking that same counter. Suppress the kill hook and allow the fast fake to finish to test this blind spot. Check token cancellation immediately on buffer death.

## S03 Fixture dates still depend on the wall clock

`test/gwscli-tests.el:353-372,561-574,749-761`

The demo pins the CLI date and calendar today only. Mail compares with real today at gwscli-mail.el:176 and switches to HH:MM on a fixture date. The agenda uses current-time at gwscli-calendar.el:325 and places NOW before the review if the clock precedes it. Pin both clocks for deterministic expectations.

## S04 Two fake log readers

`test/gwscli-tests.el:48-54,378-384`

Both helpers expand a filename under the fake directory, check existence, read the file and split nonempty lines. A shared reader can take the basename and preserve nil for missing logs.

## S05 Messages accessor only forwards an alist lookup

`gwscli-mail.el:128-130`

The helper returns the messages field without defaults or transformation. Check whether the shared representation boundary justifies retaining it across all callers.

## S06 Private temporary file macro has no runtime caller

`gwscli.el:130-142`

Only test/gwscli-tests.el invokes this macro. AGENTS.md specifies its permission and cleanup guarantees. Confirm intended use before considering any removal.

## S07 Event detail buffers collide across calendars

`gwscli-calendar.el:495-505,529-550`

Open event same under calendars a and b. Both calls return the same buffer and the first now reports key (b . same). A pending reload can overwrite the second view. Use the calendar and event IDs together as in the agenda.

## S08 Mixed time offsets reverse message order

`gwscli-mail.el:132-136,774-776`

For 2026-03-02T01:00:00+02:00 and 2026-03-02T00:00:00Z the latest helper selects the first timestamp, one hour earlier in UTC. The viewer uses the same string ordering. Compare parsed instants with a defined missing-date fallback.

## S09 Failed schema download can replace a valid fixture

`test/fetch-schema:9-16`

The shell sees only the final pipeline status. On empty input jq without -e can exit successfully, allowing mv to install an empty file. Require successful download and validated nonempty output before replacement.

## Exclusions

No redundant explanatory comments or slow fixed sleeps identified. The 10 ms process waits service callbacks. The hanging child in fake-gwscli is the intended timeout and cancellation target. No code or tests are removed.
