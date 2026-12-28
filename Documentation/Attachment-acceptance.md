# Attachment and service-group acceptance record (#97)

Examined main: `d84b7b7a0535f00ada98d98a5b2de2d87975d6b4`.
Tested documentation/help implementation: `a8f5dcb14f3ab3ad03dcb038c6b2c786783b397b`.
This record was appended after those tests; final publication verification and
its exact SHA are recorded in the MissionControl run handoff.
Platform: Darwin arm64, macOS 27.2.1.

## Managed verification

| Operation | ID | Observed result from full log |
| --- | --- | --- |
| Build | `66950c66-8100-4b40-8592-2c7986233118` | Passed, zero reported warnings; incremental, warningsComplete=false |
| Required suites | `264617c2-9b4c-4be0-9a06-c7a9792057b8` | 137 XCTest cases: 131 passed, 6 skipped, 0 failed; partial coverage |
| Unfiltered tests | `5354bffd-7919-4bd8-9dc3-3d79690af79a` | 293 XCTest cases: 283 passed, 10 skipped, 0 failed; plus 9 Swift Testing passes; coversAllTests=true |

Logs use `missioncontrol://build/log?id=<operation-id>` or `mc build-log <operation-id>`.
The managed aggregate undercounts; the table uses full XCTest/Swift Testing summaries.
Syntax passed for both changed Swift files. Lint skipped with zero violations
because no lint is configured. No warning fixes were needed. The compiled
`post draft --help` was executed and the new text checked.

The targeted selection included DaemonManagementTests, CLISecretAccessTests,
DaemonSocketTests, RemoteAdminTests, DraftAttachmentAccessTests,
AttachmentPathAccessTests, InlineAttachmentTests, DraftMarkdownEscapingTests,
DraftReplyAddressTests, DaemonConnectionTests and matching PostDaemon startup/PID tests.

## Acceptance cases on the tested SHA

| Case | Observed result and limit |
| --- | --- |
| Real Unix transport, owner regular/inline attachments, nil/empty paths | Passed with isolated files and fake draft writer; no live mail backend |
| Real TCP/Bonjour transport, HTTP, certificate-verified TLS proxy | Passed attachment refusal with scoped/unscoped API and admin keys; denied paths caused no filesystem processing or fake draft writes |
| Missing session/in-process callers; missing/unreadable/glob/home/whitespace paths | Passed refusal before filesystem processing |
| Effective admin-group peer attachment access | Passed refusal; management access does not grant daemon file reads |
| Attachment-free remote drafts; mail scope/server restrictions | Passed regressions |
| #82/#94 management and HTTPS remote admin | DaemonManagementTests, CLISecretAccessTests and RemoteAdminTests passed |
| Owner parsing, verified settings, path/ACL checks, substitution checks, startup ownership/modes/failures | Socket/connection tests and production helpers passed; same UID locally |
| Real distinct-UID production startup/CLI | Six local tests skipped; missing acceptance on this SHA |
| Live mail | Four tests skipped; no live account configured |

The six local cross-user skips were PostDaemonCrossUserTests:
`testFreshGroupDirectoryAccessMatrix`, `testPrecreatedGroupDirectoryAccessMatrix`,
`testRestrictiveUmaskAccessMatrix`, `testGroupUnsetAccessMatrix`,
`testCrossUserStartupNegativeCases`, `testCrossUserClientReplacementCases`.
No privileged fixture ran locally: the host is Darwin and has no authorized
disposable Linux route. Skips are missing acceptance, not passes.

The four live-account skips were
ConcurrentMailboxAccessLiveTests.testConcurrentRequestsMatchSerialOnes and
LeanFetchLiveTests.testAttachmentMatchesFullDownload,
testListingAndFetchMatchFullDownloads, testWideRangeFetchesOnlyExistingMessages.

## Historical Linux evidence (separate from this run)

[PR #99's final review](https://github.com/Cocoanetics/Post/pull/99#pullrequestreview-6525686855)
reports six cross-user cases passed without skips on source
`88be6533ee7d9dbe155e2e6b18801d1632c2e218`, tested merge
`a113fb619b91640418a96c09dd0e4369bc778fbb`, in the authorized disposable
GitHub-hosted Ubuntu/root Swift 6.4.2 container. An earlier directly linked
[cross-user job](https://github.com/Cocoanetics/Post/actions/runs/52208931253/job/161447929876)
passed six cases on older source `0cbbf53962503ba6fbb938ecc057dc33e13c27d8`,
tested merge `0602cb6cdb3df347452b4ff08fd50bf6bab53b30`.
These are inherited records, not independently downloaded artifact inspection
or a Linux rerun here; local forge CLI authentication was unavailable.

The existing Linux fixture checks:

- Service owner, distinct effective-GID member with/without owner pin,
  supplementary-only refused write with unchanged daemon state, outsider,
  root with/without pin.
- Exact startup modes for fresh/precreated/restrictive-umask/group-unset cases.
- Untrusted directory/endpoint replacement refusal.
- Startup negatives by process exit. Individual refusal reasons were not
  independently confirmed from retained daemon logs.

The documented `sg` invocation itself was not executed locally. Linux runtime,
ACL and distinct-UID behavior on the final publication SHA remain unverified.
Compile-only CI is not runtime test evidence.

The active worker feed was checked before editing: no surviving #82 worker
was found; #96 workers were finished and documentation ownership handed to #97.
No preserved patch was reused (the stash list was empty); the delivered
socket-only implementation and transport tests were read directly.

## Startup refusal assertions (#100)

The fixture now checks each negative start's own `daemon-N.log` after exit,
requiring a nonzero, non-signal exit and the named refusal message with its
path on the same line. It prints the matched lines for acceptance evidence;
a mismatch prints the case, exit status and log. Unprivileged regression tests
cover unrelated errors, wrong paths, signals, empty logs and isolation between
starts. The wrong-owner directory uses 0755 so the service can open it and reach
the ownership check. These assertions strengthen future acceptance runs; they
do not retroactively confirm the historical refusal reasons above. The
privileged fixture was not run locally; observed Linux refusals remain for the
existing cross-user acceptance job to establish.
