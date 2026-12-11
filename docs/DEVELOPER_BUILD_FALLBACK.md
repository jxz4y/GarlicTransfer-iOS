# Developer build fallback

GitHub-hosted macOS jobs have repeatedly cancelled before runner assignment. This is not an application compilation diagnosis. Developer pushes try the Xcode 27 image, with a strict Xcode 27 check. The existing Xcode 26 macOS labels are available for explicit developer dispatches. Main and release-candidate runner and toolchain selection remain unchanged.

## Independent Codemagic build (manual only)

1. Connect this repository to a personal Codemagic account and select YAML configuration.
2. In the app's environment variables, create group `garlic_fallback` and a secret named `GARLIC_ACTIONS_READ_TOKEN`. Use a fine-grained GitHub token limited to this repository with Actions read-only and required metadata read access. Do not use a write token.
3. Select the `developer` branch and the GarlicTransfer developer fallback workflow. Start only after the corresponding GitHub push's native-helper job passes.
4. Download the IPA, checksum and provenance from Codemagic artifacts. This is not a public release or an in-app update artifact. The fallback uses the matching GitHub push build number to identify the same source, but the Xcode version and binary can differ. Do not promote this artifact through the normal release workflow.

No Apple developer certificate or provisioning profile is required for the ad-hoc IPA. A compatible device signer is still required to install it.

The fallback uses Xcode 26.6 and verifies the source commit and matching helper's archive digest, file sizes and ELF manifest. It runs the same application build steps, Python tests, Swift tests, localization and legal checks, Python packaging, ad-hoc signing, and IPA validation. Regression tests compare its build commands to the main workflow, so changes must be synchronized. No publishing configuration or automatic triggers are included. This configuration requires initial external account setup and has not yet been executed on Codemagic.
