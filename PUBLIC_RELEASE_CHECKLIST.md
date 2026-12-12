# Stable public release checklist

Target stable 0.4.25. Historical audit and hardware evidence applies to the identified builds. Release-candidate promotion, main integration and publication each require approval.

This is the standalone iOS distribution repository. The initial upstream iOS contribution was merged in [GarlicTransfer PR #70](https://github.com/earthonion/GarlicTransfer/pull/70) on December 6, 2026. Latest standalone synchronization is separate. Historical private development data and builds must not be copied into the public project.

## Active release gates for v0.4.25

- [x] Verify public [v0.4.24 build 529](https://github.com/jxz4y/GarlicTransfer-iOS/releases/tag/v0.4.24) at `d9738731c1f228e86c7d63261a9b7993b25defca`. [Developer #501](https://github.com/jxz4y/GarlicTransfer-iOS/actions/runs/48922202497) passed core tests, helper compilation, localization, legal checks, iOS compilation, ad-hoc signing, packaging and both IPA uploads. The maintainer reported that the development build worked.
- [x] Review the v0.4.24-to-developer changes and newly reachable history. See [security findings](SECURITY_AUDIT.md#v0425-developer-audit) and the [promotion plan](RELEASE_ROADMAP.md#v0425-developer-audit-and-promotion-plan).
- [x] [Developer #502](https://github.com/jxz4y/GarlicTransfer-iOS/actions/runs/48928822559) succeeded on `38a31f29c4869f7b9b09db07c80d6c978ce75c32`. Checked Swift tests, native compilation, ad-hoc signing, packaging, legal and localization steps. Downloaded and validated [raw development IPA](https://github.com/jxz4y/GarlicTransfer-iOS/actions/runs/48928822559/artifacts/16597172344), v0.4.25 build 590, 16,938,748 bytes, SHA-256 `ba40820b80f9208a879ab22cfcb14138c3b66af9c67a5efc9305016a7f05124f`. The [ZIP fallback](https://github.com/jxz4y/GarlicTransfer-iOS/actions/runs/48928822559/artifacts/16596967785) matches that raw IPA. Exact-device installation remains open.
- [ ] Confirm optional Discord notification access. The [build-completion notification](https://github.com/jxz4y/GarlicTransfer-iOS/actions/runs/48929925759) reported Discord HTTP 403 for one configured recipient. The iOS build and IPA uploads succeeded independently.
- [x] The maintainer approved RC integration and stable IPA preparation. Integrated the reviewed developer source with both branch histories, RC-specific rehearsal and notifications, the pinned name-only Personal Jailbreak Helper and existing promotion gates. Development-only diagnostic workflows and bot implementation remain on developer.
- [x] [Native RC #503](https://github.com/jxz4y/GarlicTransfer-iOS/actions/runs/48930478108) passed at `531c12c20a5ccf069899884cacca91ff60d9efde`. Independently verified [v0.4.25 build 591](https://github.com/jxz4y/GarlicTransfer-iOS/actions/runs/48930478108/artifacts/16597977694), its ZIP fallback, and the [pinned personal helper and source](https://github.com/jxz4y/GarlicTransfer-iOS/actions/runs/48930478108/artifacts/16598365376). Raw IPA SHA-256 is `f3bd1160c1896f1e31415e356d68e114a6c836e6e477db9f4acc6c4d7b5c8a30`.
- [x] [Stable preparation #504](https://github.com/jxz4y/GarlicTransfer-iOS/actions/runs/48933805956) passed native CI and schema-2 rehearsal at `2dcf929cf23e4025762e496eb2bbd076be4dba57`. Test the [exact v0.4.25 build 592 IPA](https://github.com/jxz4y/GarlicTransfer-iOS/actions/runs/48933805956/artifacts/16599378682), `GarlicTransfer-iOS-0.4.25-b592.ipa`, 16,832,291 bytes, with SHA-256 `fad4bc11806987794bfd1c0d54c46603d851704ddbd4c9447492bf5804e0556d`. Verified bundle `dev.garlictransfer.ios`, iOS/iPadOS 17+, ZIP/raw equality and the stable sideload source and alias. The [rehearsal](https://github.com/jxz4y/GarlicTransfer-iOS/actions/runs/48933805956/artifacts/16599388337) passed 10 isolated failure cases. The [canonical signing payload](https://github.com/jxz4y/GarlicTransfer-iOS/actions/runs/48933805956/artifacts/16599288528) matches the manifest. Sign it offline after device sign-off.
- [ ] Clean install the **exact prepared IPA** and upgrade from public build 529 and the latest developer build. Verify retained saves, results, queue, pairing, PSN profiles, credentials and appearance. Record the build, device, OS, firmware, topology and outcome.
- [ ] Test with disposable fixtures. Cover discovery and manual IP, multiple consoles, download/upload, cancellation, reconnection, finish/reboot and in-game save validity. Earlier PS5 Ethernet with iPhone Wi-Fi worked. Device USB-C Ethernet remains unverified. Exercise the 1 GiB hosted client bound, 80 MiB chunk threshold, low disk, cancellation, result validation and 20-save grouping.
- [ ] Test decrypt, encrypt, resign, supported ReRegion, batch import/export and date-group slot names. Recover an accepted job after app restart, download interruption and reauthorization using a disposable installation. Verify that uncertain submissions are held.
- [ ] Test direct-IP Personal Jailbreak Helper on the firmware 5.50 console, discovery pause/resume, retained pairing, explicit start/stop and Local Oracle on a trusted LAN. Retain the experimental restrictions.
- [ ] Check signed public updates, raw and ZIP development downloads, cancellation and modified local IPA rejection, Feather and LiveContainer, and stable SideStore/AltStore parsing. Check developer and publishing controls with and without permission.
- [ ] On iPhone and iPad, verify Home, the changed picker and settings, five languages, Privacy Mode, diagnostic codes and synthetic redaction, light/dark appearance, large Dynamic Type, VoiceOver and Reduce Motion.
- [ ] Confirm distribution rights for artwork, notices and exact corresponding IPA/helper source, repository protections, private contact and owner gates. Sign the exact prepared metadata offline after device sign-off and verify the read-only preflight.
- [ ] Obtain separate approvals for main integration and publication. Revalidate approved source ancestry and signed preparation. Keep the owner gate disabled while testing. Later authorized publication must reuse the tested IPA and verify anonymous assets, updater and source URLs before disabling the gate again.

Custom-server API improvements and 32-save batches remain deferred pending upstream support. The Diagnostics Discord bot remains undeployed.

## Historical first-release source gate

- [x] Clean source-only migration to a new repository, without the old development commit history, tags or releases.
- [x] Remove obsolete databases and block database and credential files from the build source and IPA.
- [x] Review current text files using targeted credential and personal-data pattern checks.
- [x] Inspect bundled image metadata, font attribution and embedded ZIP test fixtures.
- [x] Replace realistic account and job identifier examples with explicitly synthetic values.
- [x] Preserve the GPL-3.0 license, upstream source attribution and third-party notices.
- [x] Exclude bundled game cover artwork files and third-party EBT logo artwork from default builds.
- [ ] Review rights for the bundled game-cover URL index and opt-in runtime artwork requests before official upstream distribution. The build can exclude the index with ENABLE_GAME_COVER_INDEX=false.
- [x] Use pinned GitHub Actions, minimal job permissions and gated, exact-artifact public promotion.
- [ ] Verify that all public commit author and committer identities are intentional. Review the history of replaced examples and sanitize any private identifiers before making the repository public.
- [x] Run a dedicated secret scanner against the full reachable history. The December 7 [security audit](SECURITY_AUDIT.md) covers the original history. Gitleaks 8.28.0 scanned 73 additional commits with full redaction, including the signing change, across both advertised branches and the existing tag. The single generic-key match is the public fixture in `PublicUpdateTests.swift`. Git advertised no pull refs.
- [ ] Confirm remaining branding permissions with the upstream maintainer, including origin and redistribution rights for Angel Garlic and Enhanced Garlic artwork.
- [ ] Configure branch protection before promotion. December 8 GitHub checks confirmed both main and RC report `protected: false` and the repository rulesets list is empty. Verify private vulnerability reporting, environment approvals and repository secrets separately. Keep the private development archive separate.
- [x] Initial upstream PR #70 merged. Latest standalone synchronization and any additional branding/distribution permissions remain separate.
- [x] December 8 distribution preflight: release list empty, `v0.4.23` tag absent, `promote-public.yml` workflow active. This does not establish owner gate state or live promotion authorization. Recheck at publication.

## Binary release gate

- [x] RC run 414 on `fc648f4c32c1c868e02f653542f2526566c110b1` passed the Swift core, localization, IPA validation, renamed personal-helper and native iOS build steps. See [CI](https://github.com/jxz4y/GarlicTransfer-iOS/actions/runs/48202954778) and [candidate artifact](https://github.com/jxz4y/GarlicTransfer-iOS/actions/runs/48202954778/artifacts/16237925242). Stable preparation, source generation and promotion were skipped. This is not the final schema-2 prepared IPA.
- [x] Maintainer reported that everything tested on the latest candidate worked on December 8, 2026. The specific device, firmware, operations and edge cases were not enumerated. Retain this evidence and avoid repeating unchanged successful workflows unnecessarily.
- [x] RC run 417 on `4350f6d59f46d187df72194bec65759fa78cbc27` passed Swift core tests (including the signed public update checks), localization, IPA validation, renamed personal-helper packaging and native iOS compilation. See [CI](https://github.com/jxz4y/GarlicTransfer-iOS/actions/runs/48220916167) and [raw IPA artifact](https://github.com/jxz4y/GarlicTransfer-iOS/actions/runs/48220916167/artifacts/16246131195). Stable preparation and promotion were skipped.
- [x] On December 8, 2026, the maintainer reported all requested RC #417 checks working after a request to test consecutive save-date deletion, Worker Bug Report, save and settings preservation and normal download, upload, decrypt, encrypt and resign operations. This is maintainer-reported evidence, not an independent device observation or a detailed device/firmware matrix. The later seven-tap row change, compatible-worker live logging, controlled signed update notice and exact prepared IPA remain separate verification tasks.
- [ ] Record the exact keyed stable preparation run, raw IPA SHA-256, source commit and focused hardware sign-off. RC #414 is build 502. Use explicit `marketing_version=0.4.23` and a `build_number` above the last allocated build at dispatch. Use `release_type=stable`, `prepare_public_build=true`, `preview_only=false`, and leave the experimental helper off. Use `update_readme=false` so the approved integration can reconcile both README versions without a stale prepared README write.
- [x] Maintainer selected `GarlicTransfer-iOS-0.4.23.ipa`. Packaging, preview, rehearsal and promotion use that exact name for stable 0.4.23. The checksum label, manifest, source aliases and embedded IPA retain the build identity. A pre-existing asset with the same name or checksum stops preparation for review. Prereleases and other versions keep build-specific preparation names.
- [x] RC #414 personal helper provenance checked. The helper ELF and manifest inside the validated IPA match the [helper CI artifact](https://github.com/jxz4y/GarlicTransfer-iOS/actions/runs/48202954778/artifacts/16236442813). The corresponding code matches the pinned upstream tree at `dad7aa1d01efaa408ffa85910e44985a1c5a0b11` except for the `GarlicLocal.elf` process name. The artifact contains the modified source, matching GPL text, provenance and a generated test cache. Keep exact source and rebuild instructions publicly available independently of expiring CI artifacts.

- [x] Successful Swift core tests and native iOS build on clean candidate source `6268da7`. See [native CI](https://github.com/jxz4y/GarlicTransfer-iOS/actions/runs/47766629394) and [validated 0.4.23 build 446](https://github.com/jxz4y/GarlicTransfer-iOS/actions/runs/47766629394/artifacts/16036716619).
- [x] Physical testing confirmed an Ethernet-connected PS5 with an iPhone on Wi-Fi.
- [ ] USB-C Ethernet on iPhone and iPad remains untested. Validate device-side Ethernet separately before claiming support.
- [ ] On the exact candidate IPA, verify the “Locating PS5…” heading and the Upload Saves waiting label and spinner.
- [ ] Install the exact prepared IPA on supported devices and confirm a data-preserving upgrade from a tested prior RC. Reuse reported working scenarios and add focused evidence for changed Home and accessibility paths, exposed personal helper workflows, and verified public IPA and signer handoffs. Use disposable backups for transfer and job recovery tests.
- [ ] Run the GarlicSaves review checks in [the roadmap](RELEASE_ROADMAP.md#independent-review-of-the-garlicsaves-follow-up) on the exact IPA. Verify confirmed revocation stops hosted processing, clears affected local job records while retaining saved inputs and results, and permits fresh authorization for new jobs. Verify timed-out result and queue checkpoint recovery with valid credentials. Cross-installation job recovery is not a release gate.
- [ ] Recheck the [build 357 device findings](RELEASE_ROADMAP.md#physical-testing-follow-up-for-0423-build-357) on the exact candidate IPA. Cover resign grouping and batch controls, hosted progress and Privacy Mode, default batch encryption with developer access off, and both upload confirmations.
- [x] Experimental helper host tests passed locally. The matching source cross-compiled with the pinned SDK in [native helper CI](https://github.com/jxz4y/GarlicTransfer-iOS/actions/runs/47683044852/job/146188259311).
- [ ] Verify variable-size original CoW on hardware using a separate opt-in build and disposable backups. Include growth, shrink, capacity rejection and in-game loading.
- [ ] Verify that transferred saves work in-game. Local JB Worker, ReRegion and LiveContainer remain experimental or require additional testing.
- [ ] Verify anonymous signed update checks, rejection of unsigned and tampered metadata, raw IPA checksum and identity validation, and signer handoffs. A release must carry a valid signature before promotion. See the signing steps below.
- [ ] Publish the exact tested, ad-hoc signed stable IPA, SHA-256 checksum and stable sideload sources from the reviewed source commit after explicit digest approval.

GitHub Actions builds candidate IPAs without publishing. Live promotion stays disabled until explicitly approved and requires a separate main-branch dispatch confirming the exact prepared IPA digest.

Source publication and a verified binary release are separate milestones. RC #417 passed native CI including the signing changes. Focused verification of the exact prepared IPA and signed update distribution remains outstanding.

### Offline release signing

- [ ] Test the new developer-only prepared release handoff: create a fresh schema-2 preparation with the raw `update-signing.txt` artifact, enter its Actions run ID, verify the displayed version and raw IPA SHA-256, export the exact signing file, sign offline and paste only the Base64 signature. The app checks the signature with its bundled public pins and requests a read-only signed promotion preflight. Confirm the result in Actions. This stage does not enable live promotion, change the main branch or establish final IPA approval. Older preparations without the raw signing artifact require the existing manual workflow.


- [x] Pin the owner-provided Ed25519 public key in `App/Resources/UpdateSigningKeys.txt`. OpenSSL validated the DER key. Its SHA-256 fingerprint is `c5822f1f4318d79327207ba3c042cad2894112013bfd5c7be4c8fa34a082cdeb`. Preparation checks that the packaged IPA contains the same pin.

- [ ] Confirm offline key retention. For new keys or normal rotation, run these commands with OpenSSL 3 on a trusted machine. Use a strong passphrase, keep the encrypted PEM outside the checkout, make an encrypted backup and store the passphrase separately.

  ```sh
  umask 077
  openssl genpkey -algorithm ED25519 -aes-256-cbc -out garlic-update-key.pem
  openssl pkey -in garlic-update-key.pem -pubout -outform DER | openssl base64 -A
  ```

  Put only the public Base64 output in `App/Resources/UpdateSigningKeys.txt`, one key per line, by reviewed RC commit. Verify the fingerprint on the maintainer's machine. The exact stable IPA must contain this pin. GitHub receives public keys and signatures only.

- [ ] Verify the schema-2 rehearsal and raw IPA independently. Compare `openssl dgst -sha256 GarlicTransfer-iOS-0.4.23.ipa` with `manifest.json` and line 11 of `update-signing.txt` in the rehearsal. Check the tag, version, build, run, commit, filename and byte count in the signing text against the tested IPA and CI. Sign that exact file after focused device sign-off.

  ```sh
  openssl pkeyutl -sign -rawin -inkey garlic-update-key.pem -in update-signing.txt -out update-signature.bin
  openssl base64 -A -in update-signature.bin
  ```

  Pass the resulting Base64 signature through `promotion_check_signature` with the exact `promotion_check_run` for read-only verification. Following separate integration and publication approvals, pass the same signature through `update_signature` along with the exact run and `PUBLISH <raw IPA SHA-256>`. The updater verifies the signature, then verifies the downloaded raw IPA digest and package identity. External signer URL handoffs and third-party sideload feeds remain supported. Their fetches and installation are controlled by the receiving apps. Use the locally verified IPA for verified-byte handoff.

- [ ] Keep a tested backup and record recovery ownership. To rotate normally, release a build containing both the old and new public pins while the old signing key is still trusted. Use the new key once users have the overlapping pin. If the only trusted key is lost or compromised, re-establish trust by independently distributing a new IPA and its fingerprint. An existing app cannot safely learn a replacement key from GitHub release metadata alone.

### Integration and promotion gate

- [ ] Obtain explicit approval before touching `main`. Rehearse a two-parent merge off the reviewed tips. The baseline common ancestor is `79335dc60505cabe707410fa05ec826d64d2b77f`. The dry run identified 15 conflicted paths, concentrated in updater, app, legal/local-helper UI, both privacy copies, five localizations and three Volunteer Worker files. Preserve Development Discord and upstream worker review changes and reconcile experimental UI, privacy and helper code without opening restricted RC functionality. Review both resulting parent diffs and preserve both ancestries.
- [ ] After approved integration, verify the exact prepared source is an ancestor of `main`. Review the merged README, rerun read-only signed promotion preflight and verify the release inventory and owner gate. In an isolated repository, verify actual release permissions and GitHub writes before live use. Repository/environment approval and private reporting remain unverified. Leave `ENABLE_PUBLIC_PROMOTION` disabled until explicit publication approval and disable it again after anonymous asset, updater and sideload checks. Preserve the prepared bytes, tag and unrelated assets.

## Non-blocking experimental follow-up

- [ ] Cross-installation accepted-job recovery would require upstream support. No recovery or remote cancellation is promised after revocation.

## Legal, privacy and accessibility release gate

- [x] Client privacy policy, terms of use, security reporting guidance and third-party notices available in the candidate source and bundled legal screen.
- [x] Explain optional external payments, refund/provider responsibility and local versus server deletion; do not guarantee queue speed or unlimited service.
- [ ] Maintainer review and approval of policy text, intended audience, contact/private reporting route, actual jurisdictions and consumer/privacy obligations. Obtain legal review where needed. Do not claim compliance certification.
- [ ] Verify current GarlicSaves checkout pricing, renewal, cancellation and refund policy against displayed copy; verify all service links.
- [x] Compare the client data flows, credential stores and retention paths with the bundled privacy policy. See [SECURITY_AUDIT.md](SECURITY_AUDIT.md).
- [ ] Confirm live removal and revocation behavior, interrupted jobs and the private deletion-request route before public distribution.
- [ ] Verify native screens and external web views for cookies/tracking and consent requirements; no blanket native cookie banner assumed necessary. Review issue-draft consent and optional cover requests.
- [ ] Assess children's privacy applicability, including actual audience and third-party collection; implement required protections if applicable. No unnecessary birth-date collection added. See FTC COPPA guidance: https://www.ftc.gov/business-guidance/resources/complying-coppa-frequently-asked-questions.
- [ ] Audit all SDKs, native helper dependencies, generated IPA resources and privacy-sensitive APIs. Review Apple privacy manifest requirements for any intended distribution channel; do not invent required-reason declarations.
- [ ] Complete physical accessibility verification using [ACCESSIBILITY_AUDIT.md](ACCESSIBILITY_AUDIT.md). Test VoiceOver focus order, labels and selected values, Voice Control, Full Keyboard Access on iPad, large Dynamic Type, Increase Contrast, Differentiate Without Color, Reduce Motion, hit targets and custom skin contrast. Test critical pairing, selection, destructive confirmations, processing, update and legal paths. See https://developer.apple.com/documentation/accessibility/performing-accessibility-testing-for-your-app.
- [ ] Review README/app claims and disclosures (firmware, save compatibility, rates, signer support). Verify no misleading price or renewal messaging, forced donations, fake reviews or unexpected marketing messages. If marketing email is introduced, review consent and opt-out rules first.
- [ ] Finish game-cover URL/artwork and upstream branding review. Confirm font notices and exact corresponding source for each distributed IPA and helper, including build scripts and source SHA for same-tag replacement (GPL-3.0 section 6).
- [ ] Confirm a private security/privacy contact route and maintainer-approved public contact details. Test links on exact release IPA.
- [ ] Keep live promotion disabled until the legal/privacy/accessibility review and other release gates are approved. Candidate documentation is not legal clearance.

### Large save archive follow-up
- [ ] Verify the 1 GiB client-side hosted archive ceiling with a disposable large save batch, live server acceptance, result verification, low disk space and cancellation on supported hardware. Preserve the separate native image and local worker limits.

## December 8 — exact in-app publishing candidate

- [x] RC #418 on `3e1a8980f52cdaab4db96d6bcd1cdc267d025b05` passed core tests, localization, native compilation and IPA validation. [CI evidence](https://github.com/jxz4y/GarlicTransfer-iOS/actions/runs/48227825656). Preparation and promotion checks were skipped. The newest physically tested baseline remains #417.
- [ ] Verify the new app publishing path in native CI and a read-only hardware rehearsal. The app uses GitHub's 2026-03-10 dispatch receipt, follows the exact run and requires successful expected jobs. A remembered preparation ID restores read-only tracking. Raw prepared IPA retrieval revalidates metadata, SHA-256, size and package identity. Signing export stays offline.
- [ ] Verify the signed preflight raw JSON receipt against the run, source, digest and signature, including tampered, expired, failed and skipped cases. Test invalidation when release fields, signature, selected run or authorization changes.
- [ ] Verify explicit tested-IPA approval, exact `PUBLISH <SHA-256>` confirmation and rejection when the owner gate is unavailable or false or the prepared source is not contained in main. Reading the gate requires repository Variables read access. Never enable the gate or dispatch a live promotion for this test.
- [ ] Rehearse restart recovery, ambiguous dispatch, failed or skipped promotion and anonymous exact release verification in a safe test environment. An unresolved publication journal blocks another submission. Manual GitHub reconciliation is required for an unknown or unsuccessful live request. No automatic live retries.
- [ ] Physical checks: automatic volunteer release, live TCP logs, polling/configuration persistence, seven-tap developer menu, signed update notification, exact IPA export and five-language/accessibility review. The official latest release API returned [v1.7.8](https://github.com/earthonion/garlic-worker/releases/tag/v1.7.8), stable, with a published PS5 ELF digest. This is metadata evidence, not an ELF download or hardware test.
- [ ] Repository protections remain outstanding: both main and RC reported unprotected and the ruleset list was empty. Confirm owner-controlled gate, private reporting, isolated write rehearsal, GPL source obligations and legal/branding review separately.

No public promotion was dispatched or authorized. No main changes, key rotation or live gate change.

### CI evidence after implementation batch

- [x] [RC #419](https://github.com/jxz4y/GarlicTransfer-iOS/actions/runs/48229602962) on the earlier checkpoint `3e1a8980f52cdaab4db96d6bcd1cdc267d025b05` completed preparation and publishing rehearsal. GitHub lists the raw IPA, exact signing file, rehearsal archive and stable source artifacts. The [raw IPA](https://github.com/jxz4y/GarlicTransfer-iOS/actions/runs/48229602962/artifacts/16248498885) is 10,636,829 bytes with reported SHA-256 `95f522259916f5f7cf5c50ddf801bb31b9167acc31595c7c9f1898d3e947c689`. This is an older source and is **not** approved for stable publication.
- [x] [RC #420](https://github.com/jxz4y/GarlicTransfer-iOS/actions/runs/48229895039) completed the read-only publishing preview on that same earlier checkpoint.
- [x] RC #421 completed successfully on `d611be1d215a36bd2416de76287a0efbbea3181d`. GitHub job steps confirm core tests, localization audit, native device compilation, IPA validation and packaging. [CI](https://github.com/jxz4y/GarlicTransfer-iOS/actions/runs/48231470533), [raw RC IPA](https://github.com/jxz4y/GarlicTransfer-iOS/actions/runs/48231470533/artifacts/16249269564). GitHub reports raw SHA-256 `5637105515c114d214133727a82b42b9614c77da2b5e515798aeeaf181bccb8d`. Preparation, signed promotion check and public promotion were not exercised by this push build. Hardware testing and exact stable preparation remain outstanding.

## December 9 — RC to main integration

The maintainer authorized RC-to-main synchronization. RC #421 passed core tests, localization, native compilation and IPA packaging at `d611be1d215a36bd2416de76287a0efbbea3181d`. The integration retains the current RC source and both parent histories, preserves the Development-only upstream review workflow and combines its tester notification routing with the RC notification implementation. The obsolete Local JB issue template remains removed in accordance with RC. Main-specific CI and hardware verification remain separate. The stable release is not published. Independent signing, exact prepared-IPA approval and the existing live-promotion gates remain unchanged.
