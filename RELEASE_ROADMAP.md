# GarlicTransfer iOS release roadmap

Candidate branch `release/public-candidate` starts at `3f67731` (`0.4.151`). The supplied audits reviewed `10939fb`. The only intervening change adds `AGENTS.md`. Sources are the supplied Claude partial audit (`Pasted_20markdown.md`) and the consolidated ChatGPT audit (`ChatGPT_GarlicTransfer_Audit(1).md`). Both are static reviews. The prior CI run identified in the ChatGPT audit applies to the audited baseline.

## Release blockers in fix order

| Priority | Finding | Verification and next action |
| --- | --- | --- |
| P0.1 | Single-save result validation (GT-009) | Fixed. Both completion paths validate staged archives before replacing output or setting `done`. Invalid results leave the prior output, original and accepted remote job intact. |
| P0.2 | Processed restore destination account (GT-010) | Fixed. Processed saves must select one target account. The original-catalogue route requires that account to match the destination user row. |
| P0.3 | Encrypted restore image validation (GT-011) | Fixed. Both processed restore routes and disk extraction validate the PS5 image header. Raw and ZIP imports require the same encrypted image marker. |
| P0.4 | Downloaded-original checksum before processing (GT-012) | Fixed. Both routes from a downloaded original to the worker queue verify the staged copy against its recorded SHA-256. Unchanged restore uses the same verifier. |
| P0.5 | Size-limit mismatch (GT-013) | Fixed. Original restore selection, preparation and native preflight enforce the same 80 MiB per-image limit. Processing can still produce larger results for export, and the 512 MiB upload cap remains aggregate. |
| P0.6 | Upload deadline (B2) | Implemented. A 900-second approval window is separate from the extended session bound. Successful socket writes refresh the 60-second idle window. Progress and acknowledgement tests passed. Slow and interrupted PS5 uploads remain hardware gates. |
| P1.1 | Download deadline (B1) | Implemented. Download request and payload clocks are separate. The payload uses a 60-second monotonic I/O idle cutoff with a one-hour hard cap. Deadline and download wire tests passed. Slow and interrupted PS5 downloads remain hardware gates. |
| P1.2 | Remote result size and timeouts (GT-002, B3) | Implemented. Worker downloads cancel when the advertised or received size exceeds the then-current 200 MiB hosted ceiling (subsequently raised to 1 GiB; see the latest archive follow-up) and verify the completed size again. Worker requests and IPA transfers retain idle timeouts with a longer resource bound. Ten worker tests passed. Live throttled transport checks remain open. |
| P1.3 | Credential redaction (GT-001) | Implemented. Diagnostic sinks redact full authorization values, worker and job headers, and known secrets. Worker errors are sanitized before display and truncation. Thirteen privacy and worker tests passed. |
| P1.4 | Public IPA metadata (GT-005) | Implemented. Public and Actions IPAs now share bundle, version, build, arm64 executable and CRC validation. Twenty IPA, disk and save-owner tests passed. Actual signer installation remains a device gate. |
| P1.5 | Retry delay (GT-007) | Implemented. Active waits stop at 120 seconds or the operation deadline. Known-job GET cooldowns remain enforced during the worker client lifetime. Confirmed submission cooldowns continue to persist, and unknown submissions are never retried automatically. Twenty worker and queue tests passed. |

## Hardware checks and follow-up findings

| Source | Current evidence and disposition |
| --- | --- |
| P1 | Blocking accept, read/write and discovery for native transfers, and local worker I/O, now run off the Swift cooperative executor with cancellation. The cancellation regression verifies running work unwinds before returning. Exercise cancellation while awaiting TCP accept, a stalled frame and Oracle key derivation on the lowest-core supported device. |
| P2 | Only disposable private upload staging now uses protection until first unlock. It is deleted when the session ends or the app restarts. Public workspaces, exports and original protection policy stay intact. Lock between two save images and during preparation; repeat after reboot and first unlock. |
| P3 | Keep the device-only unlocked Keychain classes. The foreground session captures credentials before background continuation. Test lock during authorization, accepted worker polling and console transfers, plus launch before first unlock. Consider changing accessibility only if a supported unattended launch genuinely needs credentials. |
| P4 | The UIKit expiration callback already runs synchronously on the main thread. It now ends the short lease inline using `MainActor.assumeIsolated`. Test the short-lease fallback on iOS 17 and continued-task expiration on iOS 26. Confirm cancellation, checkpoint recovery and that an old callback cannot terminate a new lease. |
| B4 | Implemented typed EOF. Only an orderly zero-byte read at a command-record boundary can corroborate the authenticated command acknowledgement. Reset, body EOF and partial header EOF stay unacknowledged. Typed EOF and completion regressions passed. |
| P6 | Verified unchanged against desktop `65fe5f8` in `poc/dt_source.py`: command 0x92 at 4,000,000 bytes skips the body, data channel echoes it. Capture both exchanges on standard PS5 and PS5 Pro, and verify authenticated responses and successful restore. |
| P7 | A nonzero registry response may omit region data. Malformed or interrupted framing aborts the session rather than consuming an ambiguous data stream. On hardware, verify unsupported-region response still permits selection and a broken registry stream preserves the cached catalogue and originals. |
| B5 | Skip the proposed PKCS#7-style validation. The current encoder writes zeros followed by the length byte, so that proposal would reject valid records. |
| S1 | Open product decision. The updater checks the GitHub digest and the IPA identity. Independent authenticity requires a maintainer-controlled signing key outside GitHub release access, a pinned verification key, rotation and recovery ownership, and a decision on enforcement for public and direct-signer paths. No placeholder key was installed. |
| S2 | Existing mitigation verified. The standalone publishing token was removed. Developer controls require a verified maintainer identity, user-supplied Keychain token, explicit confirmation and a main-branch release workflow. Use a fine-grained repository token for maintainer publishing. The feature remains available. |
| S3 | Documented the inherited plaintext helper protocol and the direct-IP trust boundary. Authenticated helper identity requires a coordinated upstream protocol and firmware decision. Verify an incorrect host ID is refused in Sony-discovery mode, and confirm direct IP behavior on an isolated trusted test LAN. |
| S4 | CI rejects fallback to pre-26 Xcode, pins XcodeGen to a verified 2.46.0 archive, and verifies the catalogue and license hashes from the existing pinned source. Catalogue failure still allows placeholders. |
| S5 | Documented Files and Finder access to the app Documents folder and the separate private queue/staging location. Retained File Sharing for imports, exports and IPA handoff. Verify fresh install and share visibility on-device. |
| S6 | Artwork requests are opt-in for fresh installs. Existing explicit preferences and cover functionality remain available. The privacy policy identifies PlayStation’s Store and CDN requests. Verify no cover traffic on a clean install, then enable, fetch and disable again. |
| GT-003, GT-006 | Full scans collect responses during the 4 ms pacing interval and retain every target and the final response window. Cached probes remain fast; lifecycle cancellation stops active probes and guards stale results. Cancellation and scope regressions passed. Compare one and two-console discovery on a /24 and /22, including a late second reply, app backgrounding and auto-reconnect off. |
| P5 | Physical testing confirmed app operation with an Ethernet-connected PS5 and an iPhone on Wi-Fi. USB-C Ethernet on the iPhone or iPad remains untested. Wi-Fi interface binding and IPv6 scope remain in place. Test a USB-C adapter with device Wi-Fi on and off, verify scope selection, and verify VPN interfaces stay excluded before claiming device-side Ethernet support. |
| GT-004, performance notes | ZIP reads share the bounded zlib stream and CRC, without whole-archive array copies. Standard local worker input and output use temporary files. Native uploads verify the full prepared image first, then verify and send individual existing-size wire records. Experimental CoW and ReRegion still have bounded in-memory assembly. Profile 80 MiB restore images, 200 MiB hosted archives and a multi-image transfer on the lowest-memory supported device, including disk-full and cancellation cases. |
| GT-008, maintainability and enhancements | Added executor cancellation, EOF classification and disk worker compatibility regressions. Existing wire, checkpoint recovery, discovery scope, IPA and packaging tests continue in CI. Physical application integration remains open. A full app/UI test target, monolith split, general lint migration, resumable downloads and new network features are outside the targeted changes. |

## Release checklist

Use [PUBLIC_RELEASE_CHECKLIST.md](PUBLIC_RELEASE_CHECKLIST.md) for the full release gate.

- [x] Targeted regressions and macOS CI checks pass for 0.4.23 build 446.
- [x] Candidate 0.4.23 build 446 compiles with Xcode 26.3.
- [ ] Physical PS5 and iOS checks cover disposable saves, checksum failures, wrong accounts, cancellation, interrupted and slow transfers, and in-game verification.
- [ ] Install and verify the exact candidate IPA, including the public update path.
- [ ] Obtain explicit approval before merging or publishing.

## Fix log

- **Independent review, crash recovery** Single and batch results now become immutable generations before the atomic queue checkpoint adopts them. Startup removes abandoned generations only after reading the checkpoint. The interrupted-batch and checkpoint-write failure regression passed on Linux. Physical interruption testing remains open.

- **Independent review, upstream image format** GarlicTransfer source at `65fe5f8` classifies byte 1 as PS4. The PS5 mount path requires the complete 96-byte key at offset `0x800`. General PS5 validation now matches those rules. The experimental CoW path retains its version-2 geometry check. Twenty-four targeted tests passed. Physical save validation remains open.

- **GT-009** Validated single local and hosted results before commit using the existing disk ZIP and workspace readers. Thirteen `SaveOwnerTests` passed on Linux, including corrupt CRC, invalid images, incomplete workspaces and unlinked users. App syntax parsed. Native build, worker compatibility and hardware verification are pending.

- **GT-010** Passed the processed account into the destination catalogue check and made it mandatory for processed restores. Ten `PSNAccountsTests` passed, including mismatched, missing and byte-order cases. Both changed App files parsed. Multi-console and multi-user restores still require hardware verification.

- **GT-011** Applied existing processed-image header checks to restore and result extraction, including older completed results. Kept generic ZIP extraction behavior and matched raw import to wrapped import. Twenty-four targeted tests passed.

- **GT-012** Reused streaming SHA-256 verification before committing original downloads to decrypt or resign. An unusable digest requires a fresh download. Four Linux disk I/O tests passed and App syntax parsed. The new CryptoKit regression for same-length corruption requires the Apple test runner.

- **GT-013** Shared the existing per-image upload limit and rejected oversized originals before transfer preparation. Five wire and size-boundary tests passed.

Candidate verification at 1.2.0: Linux Swift ran 167 tests, with 166 passing. `SkinImportTests.testDeflatedEBTManifest` also failed on the unmodified baseline. The seven IPA distribution tests, localization parity and syntax parsing for changed App files passed. The Apple-only SHA-256 regression passed in native CI. Exact-IPA hardware tests remain open.

The previous candidate targeted marketing version `1.2.0` and keeps bundle identifier `dev.garlictransfer.ios`, build floor 112, and the existing Actions build offset 88. [Native iOS CI run 47639569761](https://github.com/jxz4y/GarlicTransfer-iOS/actions/runs/47639569761) passed for code commit `07597d5`. All 169 macOS Swift core tests passed. Xcode compiled the device app, and CI signed and validated `GarlicTransfer-iOS-1.2.0.ipa` as build 352. The release job was skipped. The IPA SHA-256 is `82f9d121b93aacaeb108ce90f4f6e8f802e8de8eeb499601a9b2eb8501cbdacc`.

The first public release target is now `0.4.23` (tag `v0.4.23`, filename `GarlicTransfer-iOS-0.4.23.ipa`). Preserve the bundle identifier, build floor and CI offset. The actual embedded CI build must exceed the previous build 352. Valid version-tagged public releases take precedence over legacy `ios-build-` development releases, preventing the existing 0.4.100 prerelease from masking the new public version. Earlier developer installations can install the first public IPA manually; legacy migration is not a release requirement. Version, public selection and IPA metadata fixtures are covered by the 0.4.23 CI runs. No merge or publication authorized.

Baseline 0.4.23 CI [47673697529](https://github.com/jxz4y/GarlicTransfer-iOS/actions/runs/47673697529) passed at `0250674` (run 265, build 353). All 169 macOS Swift tests passed. The device app compiled with Xcode 26.3, the IPA was validated, and publication was skipped. The subsequent Discord-only change `8ddb8be` used `[skip ci]`. Baseline raw IPA SHA-256 is `2a165b3b5bcb608799d9764ed388188d12f57c812b5ff8a4983f85a249cdb973`.

The follow-up passes 170 Linux Swift tests, including the previously failing deflated skin fixture, plus seven IPA distribution tests and localization parity. Gitleaks 8.28.0 reported zero findings with output redacted across the reachable local refs. Native run [47675454960](https://github.com/jxz4y/GarlicTransfer-iOS/actions/runs/47675454960) passed 172 macOS Swift tests but caught a missing `await` in the upload handshake. Corrected in `8bbcb18`.

Follow-up native CI [47675860958](https://github.com/jxz4y/GarlicTransfer-iOS/actions/runs/47675860958) passed on `8bbcb18`. All 172 macOS Swift tests passed. CI verified the Xcode 26 toolchain and pinned inputs, built the device app and validated [0.4.23 build 355](https://github.com/jxz4y/GarlicTransfer-iOS/actions/runs/47675860958/artifacts/15998094002). The IPA SHA-256 is `94d6a91c74e896ab2fcbc5bd4a998dc5d014162eb5e7887f3c81f119b3a24dec`. The release job was skipped.

### Exact IPA device sign-off

1. Install on iOS 17 and iOS 26 where available. Check Files/Finder sharing, updater metadata, supported signer handoffs and the artwork toggle on a fresh install.
2. Pair a standard PS5 and PS5 Pro. Verify separate command and data channels, then run discovery with two consoles, a delayed second response and a cancelled or backgrounded scan.
3. Use disposable saves with known checksums. Test original download, unchanged upload, processed restore, wrong-account refusal, in-game loading, and independent saves for two users.
4. Throttle and interrupt a transfer before the first image, between images and during the final acknowledgement. Check that partial header, body EOF and reset produce no success. Lock the phone between images, exercise both background lease paths, and reopen the queue after killing the app during completion.
5. Check resident memory and remaining disk space during 80 MiB restore images and 200 MiB hosted archive processing, plus the largest supported multi-image transfer. Exercise disk-full cleanup and the experimental helper separately.

S1 key ownership and verification enforcement, S3 authenticated helper protocol, P5 USB-C Ethernet on iPhone and iPad, and the remaining rights and maintainer approvals in the public checklist remain open.

## Current release gate decisions

Maintainer decision: recovering jobs after an installation is revoked is not a public release blocker. The documented API binds jobs to the user and installation and provides no remote cancel/delete route. Confirmed credential rejection clears unfinished hosted job records locally, retains input files and completed results, and allows fresh authorization. Check the dashboard before explicitly requeuing retained inputs. Ordinary network errors, unrelated job denials and interrupted requests do not clear the queue. Volunteer Worker and FTP hardware validation are non-blocking experimental follow-up items. Earlier replacement-credential notes below are historical, not current release requirements.

## GarlicSaves API contract follow-up

Verified against the supplied official GarlicSaves API documentation snapshot.

| Finding | Disposition and regression evidence |
| --- | --- |
| Device authorization | Handle 202 and 429 as polling responses, and 400, 403, 404 and 410 as terminal. Use the supplied interval with a three-second minimum, the original code expiry, and a cancellable hard deadline per poll. Request one code per explicit action, with a local 20-per-hour cap per origin during the app process. Persist server request cooldowns, and let the service enforce its per-IP limit. Tests cover statuses, expiry, cancellation and rate limits. |
| Revoked credential recovery | Settings can start fresh authorization. Keep the old credential and all queue data until the same account is proven. For a different installation, verify access to every known exact job with its job token before saving replacement credentials. An unidentified job prevents changing installations. Manual credentials without a recorded identity require resolving bound work first. Tests exercise identity and installation rejection. |
| Recent jobs | The contract guarantees an account-scoped recent list of 50 jobs, but gives no response schema, client correlation ID, or exact request-to-job matching rule. Keep dashboard investigation and the existing locally persisted unconfirmed state. No automatic matching or repeat submission. A mocked malformed PPR creation response verifies one POST only. |
| Chunk retry | The contract describes indexed chunks but provides no guarantee that replaying identical bytes is idempotent, including after a lost reply. Retain 10 MiB chunks and one request per chunk, finalization and creation. Interrupted staging does not create a job. A mocked transport interruption checks one chunk attempt and no subsequent request. |
| Submission rate limits | Save and PPR share the origin's persisted cooldown after an explicit 429 from job creation. A 429 can safely defer the request. Cooldown scope on the server is unspecified, so the client avoids either route during that cooldown while accepted-job polling continues. Tests verify PPR-to-save coordination. |
| Bounded JSON | Cap authorization, creation, upload acknowledgements, account and PPR results at 64 KiB, and job status/log envelopes at 1 MiB. Cancel before retaining oversized response bytes, including chunked delivery with no length header. Preserve the separate ZIP result cap. |
| Polling and statistics | Back off unchanged queued saves from 2 to 10 seconds, reset when queue state changes, and keep the existing 1-second PPR polling. Respect GET cooldowns. Save/PPR submissions per minute reflect arrival rate, while `stats.spm` reflects throughput. The contract supplies no category-specific backlog or capacity guarantees for tuning; keep the existing queue/worker congestion policy and public dashboard behavior. |

[Native iOS CI run 47678025826](https://github.com/jxz4y/GarlicTransfer-iOS/actions/runs/47678025826) passed on `6941908`. All 181 macOS Swift core tests passed, including nine GarlicSaves contract regressions. All 179 Linux Swift core tests, seven IPA distribution tests and localization parity passed. CI compiled the device app and validated [0.4.23 build 356](https://github.com/jxz4y/GarlicTransfer-iOS/actions/runs/47678025826/artifacts/15999607331). The IPA SHA-256 is `40b4e145a9c5034f6feb79110bc3ec7f5026ab303e5fe6837c30a7fca8d70777`. The release job was skipped.

For exact-IPA sign-off, use disposable saves and a test GarlicSaves account. Let a code expire, revoke a key with a job already accepted, then authorize the same account and verify new jobs are available, cleared jobs are not automatically resubmitted and all local inputs/results remain accessible. Try a different account with bound work still present and confirm the app keeps the previous bindings and local originals. Interrupt an upload and a creation response separately and verify neither action causes a second submission. Live recent-job correlation and identical-chunk replay still require an explicit upstream contract. The earlier physical PS5 and iOS checks remain open.

## Independent review of the GarlicSaves follow-up

| Finding | Disposition and regression evidence |
| --- | --- |
| End-to-end hosted deadlines | Pairing creation, status and result requests share the original handshake budget. Save status and ZIP download requests share the existing 30-minute budget. Cap each request by the remaining time and cancel active requests at the monotonic deadline. Interrupted save jobs retain their IDs and tokens, and an interrupted accepted pairing returns its job reference with the error for that handshake. The mock transport stalls active requests and verifies no automatic POST replay. |
| Replacement credential access | Check every distinct outstanding job reference with the replacement key and original job token, even when the installation ID is unchanged. Keychain replacement occurs only after the checks succeed. Unidentified work still prevents changing installations, and outstanding work still requires the original account. The mock rejects the second exact job and verifies the existing tokens are sent. |
| Submission checkpoint writes | Apply a safe submission reset only after the replacement checkpoint is written. A failed accepted-job checkpoint keeps the original job ID and token in memory and writes a protected recovery receipt. Startup can restore the receipt for the matching submitting batch. If both writes fail, keep the app open and resume to retry the checkpoint. An app exit in that state leaves the previous unconfirmed checkpoint, which blocks resubmission. Injected-failure regressions cover both write failures, receipt recovery, and batch metadata preservation. |

Live verification remains open. On the exact IPA, revoke a key with outstanding jobs, reauthorize and verify fresh jobs can be submitted; recovery of jobs from a revoked installation is not required. With disposable saves, interrupt a result download and resume the same job. Simulate a blocked queue checkpoint while leaving room for the receipt, then reopen and confirm the batch resumes with its original job token. The existing physical iOS/PS5, upstream contract, and maintainer approval gates still apply.

[Native iOS CI run 47681697263](https://github.com/jxz4y/GarlicTransfer-iOS/actions/runs/47681697263) passed on `e567ca6`. All 189 macOS Swift core tests passed, including the active ZIP-download deadline regression. All 186 Linux Swift core tests passed. Seven IPA distribution tests and localization parity passed. Xcode 26.3 compiled the device app, and CI validated [0.4.23 build 357](https://github.com/jxz4y/GarlicTransfer-iOS/actions/runs/47681697263/artifacts/16001547017) for `dev.garlictransfer.ios`. The IPA SHA-256 is `fee12b3218cb0a8f3024d8722a10f6ef35f366e528a758b7ac2a96544a3fcb18`. The release job was skipped.

## Physical testing follow-up for 0.4.23 build 357

| Finding | Fix and verification |
| --- | --- |
| Resign submissions grouped on the server but split visually | Saves and Activity reuse the expandable image-batch row for resign and encrypt. The active row uses checkpointed membership, and completed members group by their accepted job and atomic completion timestamp. Rows show the save count, confirmed server job count, status and locally verified completion. Existing batch retry, cancel and remove actions stay attached to the real members. Regression covers unpublished, accepted and completed groups alongside independent jobs. |
| Hosted processing showed generic status and sparse logs | Decode `logs[].msg` from the existing job-status GET. The API documentation lists logs on that response, and upstream GarlicTransfer at `65fe5f8` confirms the message object. Surface the latest real running message and append new messages to Activity, including final failure logs. Deduplicate per job in memory and against retained Activity entries. Redact keys, tokens, job and save identifiers, and known account information before displaying or writing messages. Missing or malformed logs leave normal status available. Preserve existing polling intervals, deadlines and the 1 MiB status response limit. The mocked worker covers accumulated logs, terminal failure, credential redaction and per-job deduplication. |
| Batch encryption worked after enabling the build 357 experimental toggle | Eligible official hosted encryption now uses the tested batch path by default. Preserve same-account and compatible-save matching, current limits, individual fallback, and explicit retry as individual saves after confirmed batch failure. Folder import retains an independent developer-only control. Regression covers eligibility and the existing archive and retry checks. |
| Upload warnings repeated on the screen and at confirmation | Show the skip and backup warning in transfer confirmation. Original restores additionally retain the unchanged-save warning. The existing catalogue warning and destination/account guards still apply. Update the affected strings in all five locales. |

Exact-IPA follow-up remains open. Use disposable saves to verify a resign batch appears as one expandable row before and after completion. Watch decrypt, encrypt and resign progress in Activity, then pause and resume with Privacy Mode enabled. Test eligible encryption with developer access off, incompatible saves falling back individually, and the original and processed transfer confirmations without submitting a restore to the wrong account. Existing live revocation, checkpoint-recovery, in-game verification and approval gates still apply.

[Native iOS CI run 47684510238](https://github.com/jxz4y/GarlicTransfer-iOS/actions/runs/47684510238) passed on `7565aaa`. All 193 macOS and 190 Linux Swift core tests passed, including four new regressions. All seven IPA distribution tests and localization parity passed. Xcode 26.3 built the app, and CI validated [0.4.23 build 361](https://github.com/jxz4y/GarlicTransfer-iOS/actions/runs/47684510238/artifacts/16003140060) for `dev.garlictransfer.ios`. The IPA SHA-256 is `3b8650efe5472c5717bf8dcb6d3d8125266983d59735b01a2fb7bdb1e0bc29ad`. The release job was skipped.

## Final UI polish and network topology

The Upload Saves panel keeps “Waiting for PS5 to continue…” and its spinner after power confirmation. The main console heading reads “Locating PS5…” during discovery before a console is selected. Both messages are localized in English, Spanish, French, Brazilian Portuguese and Simplified Chinese. The changes are limited to display text.

Physical testing reported successful operation with the PS5 connected by Ethernet and the iPhone connected by Wi-Fi. Device-side USB-C Ethernet on iPhone and iPad remains untested. Recheck the two UI states on the exact candidate IPA.

[Native iOS CI run 47685483105](https://github.com/jxz4y/GarlicTransfer-iOS/actions/runs/47685483105) passed on `3d60bfb`. All 193 macOS and 190 Linux Swift core tests passed, plus the seven IPA distribution tests and localization parity. Xcode 26.3 built and CI validated [0.4.23 build 362](https://github.com/jxz4y/GarlicTransfer-iOS/actions/runs/47685483105/artifacts/16002963131) for `dev.garlictransfer.ios`. The IPA SHA-256 is `e8e5e7feed25301bb9c0d68a3fdffccd7f55451f1260d6e6e8b338b356ff8db6`. The release job was skipped.

## Reconciliation with main through 9240164

- Ported the experimental original-image changes from `9b3e127` and `c308f61`, with the five-language guidance from `cbdafd3`. The `v1.7.5-local-ios3` manifest and both `original_cow_reuse` and `original_cow_resize` are required for this local-only path. Existing game files may grow or shrink on the private copy. Linked-original geometry, system files, path shape, protected metadata, capacity, remount and read-back checks still govern whether a result is returned.
- Adopted the `9240164` Actions build comparison and regression. Development artifacts use the embedded build number across a marketing-version reset. Version-tagged public releases keep semantic-version precedence and the existing digest and identity requirements. The candidate was already on `0.4.23`, so project metadata did not need a second change.
- The 5 CoW tree tests and 14 native tests from the pinned upstream helper passed locally. The identical helper sources and build scripts passed both suites and cross-compiled with the pinned SDK in [main helper CI 47683044852](https://github.com/jxz4y/GarlicTransfer-iOS/actions/runs/47683044852/job/146188259311). The default candidate pipeline keeps the proven helper. Variable-size original CoW still needs an opt-in device build and disposable-save growth, shrink, capacity rejection, and in-game verification. Existing exact-IPA, live recovery and approval gates remain open.

[Native iOS CI run 47686871363](https://github.com/jxz4y/GarlicTransfer-iOS/actions/runs/47686871363) passed on `2222f36`. All 194 macOS and 191 Linux Swift core tests passed, including the Actions comparison regression. All seven IPA distribution tests and localization parity passed. Xcode 26.3 built [0.4.23 build 363](https://github.com/jxz4y/GarlicTransfer-iOS/actions/runs/47686871363/artifacts/16003352384) for `dev.garlictransfer.ios`. CI validated IPA SHA-256 `2a0fa1bc6c19b123b14a7acec01d9bac78978f5607cad1736a2609377d304ad6`, bundled the pinned standard helper and skipped the experimental bundle steps and release job.

## Additional Activity and deletion polish

Device feedback requested the same title-based expandable real-job batches for decryption in Activity as for encryption and resigning. Activity now uses the existing checkpointed batch display for all three operations, including accepted and completed batches, with a localized Decrypt batch fallback heading. No submission, grouping eligibility, or recovery rules change. Local deletion completion and partial-cleanup messages no longer repeat the PS5 reassurance; actual deletion and confirmation behavior is unchanged. Native CI and on-device UI retesting remain pending.

Screen recording follow-up: active resign batches displayed the internal phase “Known” in Privacy Mode while Activity logs showed real worker progress. Queue rows now retain safe fixed submission, queue, processing and result-download labels in Privacy Mode; arbitrary hosted worker detail uses a generic processing label in that mode. Existing redacted Activity logs and detailed normal-mode status remain unchanged. Added a targeted display/privacy regression. No changes to job submission, polling, or result verification. Native CI and device retest pending.

## Public publishing preview

The candidate introduces validated custom marketing/build inputs, optional notes and README history preference, a read-only Actions preview, and public updater support for build-specific IPA/checksum pairs under one semantic version tag. Live publishing is deliberately locked in the app pending preview validation and explicit approval; custom version/build dispatches fail closed outside preview. No public release or main merge is authorized. Preview uses the selected candidate source and current main README. Actual append-only release publication, source refresh and README writes remain a separate release gate.

### Approved artifact retention

Development push builds: retain at least the three newest successful IPA/ZIP pairs per branch; automatically prune older matching artifacts only after successful builds. Manual dispatches, previews, helper artifacts, public releases, and workflow records are excluded. Historical artifact links can expire or be pruned. Public publishing (not yet enabled): retain the full per-build changelog, but replace only the previous IPA/checksum assets within the same version tag after the new IPA, checksum and sideload sources have been uploaded and verified. Never delete assets from other version tags. Live cleanup and publication validation remain pending.


Publishing preview supports an optional three-build simulation for an unused stable tag. Synthetic historical entries are explicitly identified; the real release, tag, README and assets are never written. Initial release headings use a plain hyphen; the parser also accepts older em-dash headings.

### Prepared IPA and publication rehearsal

Candidate-only preparation accepts explicit marketing/build metadata, verifies the embedded Info.plist, produces a build-specific IPA and stable sideload metadata, and runs an isolated release transaction rehearsal against synthetic previous assets. No live public release, tag, asset or README writes are performed. A prepared IPA must pass native CI and exact-device testing. Live GitHub promotion of that exact artifact (including non-atomic source replacement and interruption recovery) remains locked until separately reviewed and approved. Manual preparation runs are excluded from development artifact cleanup and ordinary updater artifact selection.

### Release candidate update source

Authorized developer updates now offer Public releases, GitHub Actions (main), and Release candidate builds. The selected Actions branch is persisted separately; existing preferences still select main by default. Candidate lookups are restricted to successful push builds in the standalone repository, verified commit metadata and valid IPA artifacts. Preview and manually prepared custom-number release IPAs stay out of ordinary automatic updates. Existing authentication, checksum/package validation and signer handoffs are retained. Device verification requires a one-time install of the build introducing this source; no main app merge or public release is involved.

### Repeat completed Encrypt/Resign handoffs

Physical testing showed 18 explicitly selected decrypted saves being rejected as matching jobs after the previous encryption batch had completed. The result handoff duplicate predicate now excludes completed jobs while preserving existing failed-job behavior and all pending/accepted/unconfirmed/interrupted duplicate checks. Previous results and source workspaces remain intact; no automatic job replay is added. Regression coverage added; native CI and on-device repeat-batch verification pending.

### Editable generated release notes

The developer publishing screen can generate commit-based changelog bullets into the existing editable notes field through read-only GitHub requests. It follows the preview baseline (current managed stable tag, otherwise latest managed stable release, otherwise recent candidate commits), bounds notes to 4000 UTF-8 bytes and confirms before replacing existing text. Nonblank edited notes are passed unchanged to preview/preparation; blank notes preserve automatic generation. Generated notes are a snapshot of the candidate branch when requested. No live publication is enabled.

### Exact prepared IPA promotion (gated)

Schema-2 preparation manifests bind the exact IPA, checksum, source files, release description, README result, source run/commit, original release asset IDs and tag reference. The promotion preflight (ios.yml, promotion_check_run) has read-only permissions and verifies a successful preparation and rehearsal, artifact archive digests, raw IPA digest, package metadata and current repository state. Schema-1 preparations are deliberately ineligible. The separate promote-public.yml workflow is gated on main, ENABLE_PUBLIC_PROMOTION=true and the exact tested digest confirmation; do not enable it or run it against the public repository until explicitly approved. Promotion requires the prepared source to be an ancestor of the checked-out main commit. It does not move existing tags or rebuild the IPA. The new IPA is verified first; source aliases are staged and old aliases temporarily renamed to deterministic backups, then checksum, description and README are verified before any old IPA/checksum deletion. First publication creates a draft and only publishes after assets and description are verified. Explicit retries of the same prepared run reconcile known asset identities and metadata, including partially completed cleanup. Unknown external changes or unverified upload states stop without automatic replay. GitHub alias renames and README/release writes are not atomic; transient source-link unavailability is possible, and external concurrent changes require manual review. Live adapter unit tests use a fake GitHub transport, not a public release. Preflight, actual GitHub write testing in an isolated repository, review of permissions, updater/UI integration and exact IPA device testing are still required. The app's live publish button remains locked.

## Final security and privacy audit

See [SECURITY_AUDIT.md](SECURITY_AUDIT.md) for the December 7 review of RC build 442 and the remediation candidate. The patch hardens private staging, sensitive diagnostic values and separation of volunteer key entry. At that audit baseline, hosted batching and archive limits were 20 saves and 200 MiB. The later RC increases the file-backed hosted archive/result ceiling to 1 GiB. Exact-IPA hardware and live service checks, independent update signing decisions, repository protections and maintainer approval remain open. Volunteer Worker and FTP remain experimental and are tracked in [their technical documentation](NativeHelper/VOLUNTEER_WORKER.md).

[Native iOS CI](https://github.com/jxz4y/GarlicTransfer-iOS/actions/runs/47766629394) passed for `6268da7`. Xcode 26.3 built [0.4.23 build 446](https://github.com/jxz4y/GarlicTransfer-iOS/actions/runs/47766629394/artifacts/16036716619). The audit records 225 macOS Swift tests, 222 Linux Swift tests, 23 Python checks, 19 native-helper host checks, the near-limit ZIP check and the fresh redacted history scan. The IPA was downloaded again and checked against its CI digest and expected resource inventory. The candidate run skipped promotion, preparation and experimental helper steps. No public release was published.

### Larger hosted save archive candidate
The former 200 MiB file-backed hosted archive bound is now 1 GiB on RC. Keep historical audit evidence tied to its original limits. ReRegion and other buffered paths retain device-memory checks, and native transfer/local helper image limits are unchanged. Synthetic and hardware testing plus server acceptance remain release gates.


## Latest RC checkpoint — December 8, 2026 (EST)

- Target is stable 0.4.23, not a public alpha or beta. Individual unverified features remain experimental.
- [RC run 414](https://github.com/jxz4y/GarlicTransfer-iOS/actions/runs/48202954778) on `fc648f4c32c1c868e02f653542f2526566c110b1` succeeded. Its Swift core, localization, IPA validation, native compile, packaging and name-only personal helper steps passed. Public preparation, source generation, rehearsal and promotion were skipped. The source commit implements the shared compact Home layout for every skin.
- The maintainer reported that everything tested worked. Record specific hardware coverage where available and reuse existing results for unchanged paths. Do not infer boundary, revocation, accessibility or signing-app coverage from the general report.
- RC now bundles a name-only rebuild of the pinned personal helper (`GarlicLocal.elf` process name), not the experimental CoW engine or official volunteer payload. Verify the exact helper manifest, binary, corresponding source and any exposed local workflow. Cross-compilation is not hardware proof.
- The maintainer approved `GarlicTransfer-iOS-0.4.23.ipa` and required independent signing before public promotion. Build-specific version and run evidence remains in the schema-2 manifest, checksum label and sideload metadata. A same-name collision requires review.
- Offline Ed25519 metadata uses OpenSSL 3 for promotion verification and CryptoKit for the in-app public updater. The signature covers repository, bundle, tag, version/build, source run and commit, exact filename, size and raw SHA-256. Stable preparation emits the exact signing text. A reviewed owner public pin is required in the tested IPA, and live promotion requires the signature to verify against a pin present in both the trusted checkout and the exact IPA. No production key is included or stored in GitHub. The developer Actions channel and external signer/source formats are unchanged.
- The owner supplied the pinned public key. OpenSSL validated its DER encoding and the rehearsal now checks the IPA embeds the same pin. Remaining gates include focused verification of the exact keyed IPA, offline signature and hardware sign-off, repository protections and private reporting, legal/branding rights, approved integration, read-only signed promotion check, explicit digest approval and anonymous public verification. See the authoritative public release checklist.


### Repository and upstream preflight — December 8, 2026 (EST)

- Initial upstream [GarlicTransfer PR #70](https://github.com/earthonion/GarlicTransfer/pull/70) merged December 6 at 14:23:29 UTC. Latest standalone synchronization is a separate milestone, not a prerequisite to initial acceptance.
- GitHub reports main and RC unprotected and an empty repository rulesets collection. Owner must configure protections and verify private reporting, environment approvals and `ENABLE_PUBLIC_PROMOTION` separately; no settings changed by this review.
- Releases list empty, target tag `v0.4.23` absent, promotion workflow active. No public write, dispatch or tag created.
- As of the four documentation commits at `bec557472079cc9a835782f8aaaa227827b2b1ac`, main `4160144052180c28a40e0bb886dca230d7ba25f4` was 45 commits ahead of the common ancestor and RC 92 ahead. Reverse comparison identifies 21 Development-side changed files. Focus the reconciliation on the two-tip diff and these Development changes, including the upstream worker review workflow, Discord notifications, local helper and volunteer worker implementation, tests, localization, privacy and technical docs. Preserve ancestry required by promotion and do not integrate without approval. Documentation commits after this checkpoint change counts only.

## December 8 — exact in-app publishing continuation

RC #418 passed native CI on `3e1a8980f52cdaab4db96d6bcd1cdc267d025b05`. The new RC implementation replaces manual run guessing with GitHub's dispatch receipt and exact job tracking, restores the most recent known preparation, exposes verified raw IPA export and retains offline signing. Signed read-only preflight produces an exact identity receipt. Tested-IPA approval rechecks local bytes and package identity, and the final confirmation is bound to the prepared digest.

The new final control requests only the existing main promotion workflow, after rechecking prepared metadata, signature, receipt, owner gate and source ancestry. A durable local journal blocks replay of ambiguous attempts. A successful dispatch is not publication: the app requires a successful promotion job and anonymous verification of signed release metadata and exact tag commit. The server-side main, owner-variable, digest and independent signing gates are unchanged. Variables read is needed for the client-side gate check. Unknown or failed publication requests require manual reconciliation rather than automatic resubmission.

This supersedes the earlier preview-only app description for the new RC source, not the live promotion lock. Native CI, read-only rehearsal, device tests, isolated live-transaction rehearsal and all outstanding release approvals remain required. No live promotion or main reconciliation is authorized.

## December 9 — RC to main integration

The maintainer authorized RC-to-main synchronization. RC #421 passed core tests, localization, native compilation and IPA packaging at `d611be1d215a36bd2416de76287a0efbbea3181d`. The integration retains the current RC source and both parent histories, preserves the Development-only upstream review workflow and combines its tester notification routing with the RC notification implementation. The obsolete Local JB issue template remains removed in accordance with RC. Main-specific CI and hardware verification remain separate. The stable release is not published. Independent signing, exact prepared-IPA approval and the existing live-promotion gates remain unchanged.

## v0.4.25 developer audit and promotion plan

December 11, 2026. Public baseline is [v0.4.24 build 529](https://github.com/jxz4y/GarlicTransfer-iOS/releases/tag/v0.4.24) at `d9738731c1f228e86c7d63261a9b7993b25defca`. Developer [#501](https://github.com/jxz4y/GarlicTransfer-iOS/actions/runs/48922202497) completed at `166e82ba569a78afca6d602ef1aa9fdd2ebf37bb`. The project formula sets its expected build to 589. Job steps record helper, Swift, localization, legal, native app, signing, packaging and both IPA artifact uploads passing. The maintainer's positive testing report covers what they tried.

The developer audit fixes same-installation reauthorization, rechecks saved IPA bytes before app-managed handoff, bounds IPA expansion during CI and verifies the exact bundled catalog. The privacy policy now describes retention after revocation. Added translations for missing labels and the IPA verification error. See [findings](SECURITY_AUDIT.md#v0425-developer-audit) and [active release gates](PUBLIC_RELEASE_CHECKLIST.md#active-release-gates-for-v0425).

Live RC was `e456ed387c73b185906bef67852c90b8cdab5033` and main was `9bb57bc0032a0c3841b7cbc69982941dc7c82636`. The public tag diverges from developer at `043b1a47674ad09e2e73b2b42d1c7475f5ce48a2`. The audit compared the direct source snapshots as well as branch history. The initial two-parent merge calculations had no textual conflicts. RC retains Privacy Mode and rehearsal fixes, and main retains publication history and README updates.

After RC approval, refresh the tips, rehearse integration locally and review both parent diffs. Keep the RC build gates, pinned name-only helper, release history and Discord routing. Retain the equivalent transfer progress wording and coverage already in developer. Keep developer-only runner diagnostics and the undeployed bot outside the public release delta where practical. Verify stable source aliases and the signing key pin. Run RC native CI and schema-2 preparation only after approved integration. Record the exact tested build, source, helper provenance, raw IPA checksum and signer inputs. Main integration and public promotion require separate approvals.

### Verified developer build

[Developer #502](https://github.com/jxz4y/GarlicTransfer-iOS/actions/runs/48928822559) passed Swift core tests, native helper compilation, native app compilation, localization, legal verification, IPA validation, ad-hoc signing and raw and standard IPA uploads. Source `38a31f29c4869f7b9b09db07c80d6c978ce75c32` produced v0.4.25 build 590. The [raw IPA](https://github.com/jxz4y/GarlicTransfer-iOS/actions/runs/48928822559/artifacts/16597172344) is 16,938,748 bytes with independently checked SHA-256 `ba40820b80f9208a879ab22cfcb14138c3b66af9c67a5efc9305016a7f05124f`. The [ZIP artifact](https://github.com/jxz4y/GarlicTransfer-iOS/actions/runs/48928822559/artifacts/16596967785) contains identical IPA bytes. The standard and experimental helper resources in this developer build require different qualification from the pinned name-only public helper. Hardware validation of build 590 remains open.

### Draft public release notes

- PS5 uploads can continue beyond the previous time limit while data is moving.
- The app keeps saves, completed results and job recovery information after authorization problems.
- Selected save exports keep the original PS5 slot names.
- Activity reports include diagnostic codes for recognized issues.

Final wording depends on the exact-IPA checks. The hosted service sets upload and queue limits. Some jobs from a previous authorization may require dashboard review. Personal Jailbreak Helper remains experimental, and device USB-C Ethernet remains unverified. Keep prior installers and source receipts for recovery. If publication fails, close the owner gate, preserve tags and prepared artifacts, and reconcile the existing transaction before any approved correction.

### Approved release-candidate integration

The maintainer approved integrating the reviewed developer changes from `2c5369beae09c638a72f0000a3d444b92b4c2980` into RC, starting at `e456ed387c73b185906bef67852c90b8cdab5033`. The integration preserves both parents, RC rehearsal and notification handling, and the pinned name-only Personal Jailbreak Helper. The diagnostic catalog and app report guidance are included. Development-only diagnostic workflows and the undeployed bot implementation stay on developer. Main integration and public promotion remain separate approvals.

[RC #503](https://github.com/jxz4y/GarlicTransfer-iOS/actions/runs/48930478108) passed on merge commit `531c12c20a5ccf069899884cacca91ff60d9efde`. Local checks passed 49 Python tests, five-language localization parity and workflow lint. GitHub passed Swift core tests, native iOS compilation, helper build, ad-hoc signing and both uploads. The verified [ordinary RC IPA](https://github.com/jxz4y/GarlicTransfer-iOS/actions/runs/48930478108/artifacts/16597977694) reports v0.4.25 build 591 and SHA-256 `f3bd1160c1896f1e31415e356d68e114a6c836e6e477db9f4acc6c4d7b5c8a30`. The raw and ZIP-contained IPA bytes match. The embedded `GarlicLocal.elf` personal helper matches its CI artifact and pinned-source manifest. The independently verified package contains the expected locales, icons, diagnostic catalog, legal copies and update signing pin.

### Verified stable preparation

[Run #504](https://github.com/jxz4y/GarlicTransfer-iOS/actions/runs/48933805956) passed native iOS compilation, Swift tests, the pinned name-only helper build, ad-hoc signing and the publishing rehearsal on `2dcf929cf23e4025762e496eb2bbd076be4dba57`. The [prepared v0.4.25 build 592 IPA](https://github.com/jxz4y/GarlicTransfer-iOS/actions/runs/48933805956/artifacts/16599378682) is 16,832,291 bytes with SHA-256 `fad4bc11806987794bfd1c0d54c46603d851704ddbd4c9447492bf5804e0556d`.

Independent checks compared the raw and ZIP-contained IPA bytes, the release manifest and its 10 isolated failure cases, the sideload source and alias, and the canonical Ed25519 signing payload. The embedded helper SHA-256 is `7335aa6554adb45ce3ced34b935349ae1ee52c0df7db807bb9f5c1d80ff09fdd`. The prepared package preserves five localizations, all 14 diagnostic definitions, legal copies and the public signing pin. The recorded README baseline is `26fdbfc7d391bca1019260bc713169ffd4913862`. Device sign-off on build 592, offline signing and the separate main integration and publication approvals remain open.
