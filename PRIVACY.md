# Privacy Policy

Last reviewed: December 11, 2026

This policy explains what GarlicTransfer iOS stores on your device, what it sends to other services and how you can manage your data. Public update checks do not require a GitHub account.

## Console connections and local storage

GarlicTransfer discovers PS5 consoles on your local network and sends transfer requests to the paired console you select. Pairing approval and console catalogue data are stored on your device so you can use the connection again.

Saved PSN account names and IDs, save files, extracted workspaces and job recovery information are also stored locally.

File Sharing is enabled. Saves, workspaces, exports and downloaded IPAs in the app's Documents folder can be accessed through Files or Finder by someone with access to your unlocked device or an authorized computer. Private queue data and upload staging are kept separately in Application Support.

## GarlicSaves and custom servers

When you process a save using GarlicSaves, the app sends the selected files and the target account information needed for the job to the configured HTTPS worker. A custom server receives its own credentials and any requests you direct to it.

If you use the hosted transfer Oracle, the service receives the pairing challenge values needed to derive session keys. Console approval itself stays in your device's Keychain.

Device authorization opens the server's verification page, which may contain a short-lived approval code. An optional network proxy carries supported online connections without adding proxy credentials.

GarlicSaves is an independent service. Its own policies govern server storage, retention, billing and account management. Check its dashboard and policies for details.

If authorization is confirmed as revoked, the app stops hosted work and retains input saves, completed results and local recovery records for accepted or unconfirmed submissions. Reauthorization checks access to known jobs. A new installation may be unable to recover jobs from the previous installation. Revocation handling in the app does not cancel or delete jobs on the server.

## Experimental local processing

The local JB Worker sends jobs and protocol data to your selected console. The compatible upstream helper communicates over an unencrypted local network connection. In Direct IP mode, the app relies on the IP address and firmware you confirm because Sony discovery is optional.

Use this feature only on a private network you trust.

## Optional volunteer worker and FTP

With your explicit consent, the app downloads the pinned official volunteer payload and sends it to your PS5. The worker may process other users' saves and continue running after the app closes. Its default connection uses HTTP, and its emergency stop is unauthenticated.

Experimental FTP requires separate consent. It reads and updates the selected console's worker configuration over an unencrypted private network connection.

You can enter a separately generated volunteer key for setup. The app sends that key only to the selected console, does not persist it or include it in diagnostic logs, and rejects reuse of the currently loaded personal worker key in FTP setup.

Configuration backups on the PS5 may contain worker credentials. Keep them private and never expose FTP, the payload loader or emergency stop port to the internet.

A local launch receipt is retained until you confirm shutdown. A reachable worker port does not establish that the worker is registered with the server.

## Updates and GitHub access

Public update checks contact GitHub without a token. Optional GitHub Actions updates in the developer menu use your token, stored in the device Keychain and sent only to GitHub's API. The app downloads raw Actions IPAs or ZIP archives without forwarding that token. It verifies the download and unpacks ZIP archives locally.

Optional release preview and preparation use the same token if it has the required Actions read and write permissions. The app checks those permissions through a separate workflow that does not run a processing job. Preview and preparation may send version and build numbers and your release notes to GitHub. Live publishing is locked in this candidate. Avoid including private information in release notes.

The former separate publishing token is removed from local Keychain storage. IPA downloads contact GitHub's release storage. If you choose a direct signer handoff, a temporary download URL is sent to the selected app, which controls signing and installation.

## Game artwork

Game cover requests are off by default. If you enable them in Appearance, the app sends a game concept identifier and locale to PlayStation's Store service and retrieves artwork from its content delivery network. Normal connection information, such as your request IP address, is also visible to PlayStation.

The app does not include PSN account IDs, worker credentials or save contents in these requests. Builds can exclude the cover URL index.

## Feedback and diagnostic reports

Submit Feedback opens a GitHub issue draft in your browser. Bug report drafts include your device model, iOS and app versions, build number, Oracle backend and whether the network proxy is enabled. Credentials, account IDs, IP addresses, saves and logs are not automatically attached. GitHub receives the draft URL when you open it. Worker Bug Report opens the upstream garlic-worker issue form without adding device metadata or logs.

Activity history is kept for three hours by default, or until you clear it if you choose that setting. Upload and volunteer histories each retain up to 500 entries and have separate clear controls.

Live Worker Logs connects to TCP port 9089 on the configured private-network PS5 only when you request it. The upstream stream is unencrypted and unauthenticated. New log lines are redacted before display and up to 200 lines remain in memory, cleared when leaving the screen or backgrounding the app. Copying logs is optional and may expose other private information. Never expose this port to the internet.

Diagnostic reports may contain visible device, configuration or tester-supplied information. Review and redact reports before sharing. Never post save archives, credentials or account metadata in public issues.

## Privacy Mode

Privacy Mode masks account names, identifiers, console addresses and diagnostic text in supported views. Console names matching the default PS5-number pattern are displayed as PS5 in supported discovery views. Other console names and save filenames remain visible. Discovery cannot tell whether a name was manually set, so visible names may still contain personal information.

Privacy Mode changes what the app displays. It does not encrypt your files, prevent screenshots or change transfer behavior. System file and share dialogs, keyboard input, external apps and exported files are not covered.

## Managing and deleting your data

- PSN Accounts lets you remove saved account entries.
- Files & Storage and Delete Saves let you remove selected local saves. Use Files to remove exported copies.
- Console controls let you forget paired consoles.
- The developer update screen lets you remove saved GitHub tokens when available.
- Review and clear Activity and diagnostic histories separately.

Queue recovery information and exported copies may be retained independently of individual save deletion. Do not remove active queue data before work is complete or recovery is resolved.

Deleting the app or a local file does not revoke external authorization, delete server data or erase copies stored elsewhere. Revoke unused GarlicSaves installations and GitHub credentials through their respective providers.

## Analytics and external services

The reviewed iOS client does not include a dedicated analytics or advertising SDK. External websites and signing apps may use cookies, tracking or other data processing independently. The native client does not present a general web cookie banner.

Review the provider's privacy and cookie choices when opening external pages. This policy covers the iOS client, not the independent services.

## Children's privacy

GarlicTransfer is a general-purpose console utility and is not designed specifically for children. The reviewed client does not request birth dates. Do not submit children's personal information in saves or feedback without appropriate authority. The operator must assess the actual audience, service relationships and applicable children's privacy obligations before release. This does not replace any required consent.

## Privacy questions and requests

For data held by GarlicSaves, GitHub or another service, use that provider's account or support channel for save, account, retention, billing and deletion requests. The iOS maintainer cannot promise deletion from another service.

For questions about the iOS client, contact the maintainer through the [project repository](https://github.com/jxz4y/GarlicTransfer-iOS) and ask for a private channel without including personal information. The public issue tracker is not a confidential deletion request channel. See the [Security Policy](SECURITY.md) for reporting vulnerabilities.

Material changes to this policy should be documented with the affected release.
