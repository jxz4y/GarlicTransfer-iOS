# Experimental full Save Garage integration

Developer-only compatibility gate. This does not bundle or launch Save Garage on iOS yet.

Pinned upstream: https://github.com/NotHGM/save-garage/tree/381f458fe8096cbaddc3eef4947fb0f0f3eeedd1 (1.57.0).
The native Python route is preferred over WebAssembly for the full HTTP service, threads, sockets and native dependencies. Upstream already supports process-free execution. The gate tests the upstream mobile mode, character appearance and money editing, then checks the iOS arm64 Python framework and a minimal linked embedding executable. Host tests and linking do not establish phone runtime compatibility.

Next integration requirements: package Python standard-library extensions and compatible crypto dependencies, isolate loopback service with a random session token, restrict native transfer and updater entry points, preserve source saves and use explicit file handoff, retain upstream experimental warnings, and satisfy upstream NOTICE and third-party licenses before bundling any upstream code or assets. No official collaboration or mobile binary is assumed.

The external HTTPS handoff UI is removed. Do not expose an on-device editor control until a usable runtime exists. GarlicTransfer owns all pairing, transfer, authentication and queue operations. The upstream process-free pairing test timed out on both Python 3.14 and 3.13 and is outside the editor integration scope, not a resolved upstream failure. The ARM64 probe previously linked successfully but failed due to lipo argument order. Do not include the experimental runtime in public builds before device testing and license review.

The editor-only API adapter is implemented in Scripts/SaveGarageEditorOnly.py. Boundary unit tests are in Scripts/test_SaveGarageEditorOnly.py. The Experimental toggle is present but disabled until runtime packaging is implemented. No on-device launch is claimed.

## Developer runtime packaging

The developer-only IPA pipeline now downloads and verifies Python Apple Support 3.13-b19, links the native initialization bridge, copies the device standard library and converts its extension modules to individually signable iOS frameworks with reciprocal .fwork and .origin markers. The existing package/signature/size gates apply. No interpreter is initialized by this change. The editor preference remains disabled because the upstream editor and its dependencies are not yet bundled. This change does not alter main, release-candidate, or any save or queue workflow.

Upstream requires cryptography >=41,<45 and psutil >=7,<8. BeeWare's listed CPython 3.13 ARM64 device wheels for cryptography are 3.4.8 and 47.0.0, neither in that range. Do not silently substitute them. Validate a pinned newer dependency against upstream editor tests or cross-compile a reviewed supported version, then test the actual device imports. Review and retain all runtime and upstream component notices, including additional terms and artwork exclusions, before distributing a complete editor. Save Garage v1.57.0 also uses remote licensed 3D assets, which are not part of this bundle.

## Offline boundary and developer device diagnostic

Based on Save Garage by NotHGM (https://github.com/NotHGM/save-garage)

GarlicTransfer's modified integration is unofficial. The editor remains disabled. The separate, explicitly invoked developer diagnostic starts only the packaged CPython interpreter and exercises SSL, SHA-256, sockets without connecting, SQLite in memory, compression and ctypes imports. It neither opens a save nor runs the upstream engine. Success is not an editor availability signal.

The editor-only adapter now installs a process-lifetime Python audit hook after binding its private listener, denies ordinary outbound network and process operations, rejects ambiguous request paths, blocks Python os._exit, removes inherited Save Garage environment settings and rejects hosted credentials in its data directory. This is defense in depth, not a sandbox for arbitrary Python or native code. Native WebView navigation, reviewed extension policy, file boundaries, licensed assets, complete engine bundle and safe edited-copy handoff still remain required.

Portable upstream host tests and the authenticated offline adapter smoke test run on Ubuntu independently of the macOS embedding compilation job. The iOS application build retains all existing validation gates. No runner pool is guaranteed to be available.
