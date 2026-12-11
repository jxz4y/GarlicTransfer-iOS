# Garlic Diagnostics (developer)

The shared catalog is App/Resources/DiagnosticCatalog.json. Codes are stable, independent of the app language and never reused for another meaning. Existing activity text is retained and recognized events receive severity and a code at display/export time. Exports use the original diagnostic text (English for app-generated messages) rather than the UI translation. Unknown events remain unchanged. The app's existing credential and personal-data redaction stays in place. This is initial coverage, not a complete taxonomy. The local Save Editor is not yet usable and has no active error code.

The bot is a separate opt-in service, not the existing outbound build notification workflow. Use a dedicated Discord application and bot, invite it to your support server with the bot and applications.commands scopes and minimal permissions. No message-content intent is required. Run from this checkout:

    python3 -m venv .venv
    .venv/bin/pip install -r SupportBot/requirements.txt
    # Set DISCORD_DIAGNOSTICS_TOKEN and DISCORD_DIAGNOSTICS_GUILD_ID in the host's secret environment.
    .venv/bin/python SupportBot/bot.py

Never commit or paste a bot token. Guild commands register only at startup. The service requires an always-on host and explicit Discord installation. The existing GitHub notification bot and its secrets are untouched. The workflow tests command registration without connecting.

Commands: /error, /diagnose, /report, /build, /status, /knownissues. Responses are ephemeral. /diagnose and /report accept only user-selected UTF-8 text files up to 256 KiB. The bot does not store, echo or forward raw logs or accept saves. Discord still handles uploaded attachments, so review logs before sending. No external AI service is used. Legacy text matches are hints, not definitive diagnoses. Current bot explanations are English; the five app UI languages are unchanged. /build covers recent developer run numbers using the existing build offset 88, and /status only checks the public statistics endpoint. Open issue links are not confirmed bugs. No privileged GitHub or GarlicSaves credentials are needed.

Run local tests: python3 -m unittest discover -s SupportBot -p 'test_*.py'.
