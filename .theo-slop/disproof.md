# Independent disproof

Reviewed `d6bbc6c216fb5152017659e2475d53ba4aa11e3e`.

6 survived / 4 disproved / 1 vetoed

Totals cover nine audit entries plus one performance and one CI lead. Disproved includes low-value proposals even where the observation is accurate. The nine numbered entries alone yield five survived, three disproved and one vetoed.

All 78 recorded public names and declaration kinds match the four source modules. Preserve signatures, bindings, features, row identities and bookmark handlers. Review covered repository consumers only. Emacs was unavailable, so Lisp conclusions follow source inspection and benchmark statistics use the recorded samples. No fresh Cort run or timing trial.

Victim-sleep veto applies to test/fake-gwscli:138-140. Keep tail -f /dev/null for timeout and cancellation tests. The 0.01 second process waits pump callbacks. No sleep reduction was proposed or counted.

## S01 (disproved) Load assertion cannot detect a missing feature

test/gwscli-tests.el:31,96-101

The top-level require already checks provide. The feature assertion adds no independent missing-module coverage, but deleting one explicit smoke check yields no meaningful improvement. Keep the defaults and error hierarchy checks.

## S02 (survived) Cancellation assertion also passes on normal completion

test/gwscli-tests.el:345-351,514-529,593-599 and gwscli-mail.el:245-264,319-321,504

Without the local kill hook, both demo reads can finish normally. Their callbacks skip a dead buffer and settle already waits for zero running calls. Explicit token cancellation in the queue test cannot detect broken hook wiring. Capture the live mail token before killing the buffer and check the transition to cancelled immediately, then drain callbacks.

## S03 (survived) Fixture dates still depend on the wall clock

test/gwscli-tests.el:353-375,561-574,749-761 and gwscli-mail.el:173-179 and gwscli-calendar.el:318-340

UTC and the fake date leave two real clock reads. On 2026-03-02 UTC the Ben Ortiz row displays 00:20 instead of the expected date. At noon that day NOW precedes the 13:00 review despite the expected order. Normalizing marker text preserves that mismatch. Pin display clocks locally to a later day while retaining the fixture day and real timeout clocks.

## S04 (disproved) Two fake log readers

test/gwscli-tests.el:48-54,378-384 and test/fake-gwscli:10,34

Both readers split nonempty lines and return nil for missing logs. Two callers of the calls helper and seven callers of the answers helper use distinct log names and contracts. Generalizing this tiny idiom adds a filename argument or wrappers with no demonstrated benefit.

## S05 (disproved) Messages accessor only forwards an alist lookup

gwscli-mail.el:128-136,154,200,643,774

Five callers use the same messages accessor for latest selection, labels, subject, header and rendering. Inlining duplicates the field lookup across consumers. No dead path or measured gain.

## S06 (vetoed) Private temporary file macro has no runtime caller

gwscli.el:130-142 and test/gwscli-tests.el:276-296

No production reference was found, but AGENTS.md explicitly requires the private file macro. Three test invocations exercise permissions and cleanup. Preserve the 0600, nofollow and unwind-protect guarantees.

## S07 (survived) Event detail buffers collide across calendars

gwscli-calendar.el:282-297,380-387,495-550 and test/gwscli-demo.el:67

Agenda rows and bookmarks distinguish calendar a from b for event same. Both opens resolve to *gwscli-event: same* and replace the local item. A normal open does not cancel the previous reload, whose success callback checks only buffer liveness. Key detail reuse by both raw IDs and check stale completions. Preserve same-pair reuse and existing bookmark fields.

## S08 (survived) Mixed time offsets reverse message order

gwscli-mail.el:132-136,184-185,224-227,774-787 and gwscli.el:612-615

Both sorts use date strings. Python UTC conversion confirms 2026-03-02T01:00:00+02:00 is 23:00 on March 1, earlier than 2026-03-02T00:00:00Z. Lexical order picks the earlier message as latest and unfolds it last. Parsing after selection cannot fix that. The Gmail schema specifies strings without a UTC-only constraint. Compare instants in both paths and cover ties, missing and invalid dates.

## S09 (survived) Failed schema download can replace a valid fixture

test/fetch-schema:9-19, test/schema.jq, Makefile:77 and test/gwscli-tests.el:925

In a temporary copy with curl exiting 22 without output, the unmodified script exited 0 and reduced calendar and Gmail fixtures from 27725 and 12733 bytes respectively to zero. The shell sees jq success on empty input. Check download status separately and validate a complete nonempty schema before each replacement. Keep prior fixtures on failure.

## 10WH (survived) Index mail timestamps for sorting

.theo-slop/10wh.md, gwscli-mail.el:217-231,274-280,494 and gwscli-dashboard.el:95

Each comparison repeats two linear ID scans and timestamp computations. Recalculation from ten recorded pairs gives a 13.5974x geometric mean and 12.0347x lower 95% endpoint using paired log ratios. The 500-thread unique-ID render includes building the index and checks row properties. Limit the claim to that workload. Preserve first-match semantics for duplicate IDs on initial loads, stable ties, zero fallback, row IDs and interactive re-sorts. Refresh on data changes and recheck equality after S08.

## CI (disproved) Cancel superseded PR runs

.theo-slop/ci-wins.md and .github/workflows/ci.yml, release.yml

No hosted overlap measurements support PR cancellation savings. With no overlap the saving is zero. The Keg comparison excludes cache costs and the Cort median measures one process. Retain both Emacs versions, Nix checks and the separate serialized release. No workflow change qualifies.
