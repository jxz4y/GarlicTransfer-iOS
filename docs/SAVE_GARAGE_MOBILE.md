# Experimental full Save Garage integration

Developer-only compatibility gate. This does not bundle or launch Save Garage on iOS yet.

Pinned upstream: https://github.com/NotHGM/save-garage/tree/381f458fe8096cbaddc3eef4947fb0f0f3eeedd1 (1.57.0).
The native Python route is preferred over WebAssembly for the full HTTP service, threads, sockets and native dependencies. Upstream already supports process-free execution. The gate tests the upstream mobile mode, character appearance and money editing, then checks the iOS arm64 Python framework and a minimal linked embedding executable. Host tests and linking do not establish phone runtime compatibility.

Next integration requirements: package Python standard-library extensions and compatible crypto dependencies, isolate loopback service with a random session token, restrict native transfer and updater entry points, preserve source saves and use explicit file handoff, retain upstream experimental warnings, and satisfy upstream NOTICE and third-party licenses before bundling any upstream code or assets. No official collaboration or mobile binary is assumed.

The external HTTPS handoff UI is removed. Do not expose an on-device editor control until a usable runtime exists. GarlicTransfer owns all pairing, transfer, authentication and queue operations. The upstream process-free pairing test timed out on both Python 3.14 and 3.13 and is outside the editor integration scope, not a resolved upstream failure. The ARM64 probe previously linked successfully but failed due to lipo argument order. Do not include the experimental runtime in public builds before device testing and license review.

The editor-only API adapter is implemented in Scripts/SaveGarageEditorOnly.py. Boundary unit tests are in Scripts/test_SaveGarageEditorOnly.py. The Experimental toggle is present but disabled until runtime packaging is implemented. No on-device launch is claimed.
