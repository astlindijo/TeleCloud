# TeleCloud

- Target Apple Silicon and macOS 15 or later. Keep Swift Package Manager builds available from Command Line Tools and Xcode builds available for the app and extension.
- Check File Provider signatures against the local SDK. Use the shared core package for drive semantics and preserve Finder's stable UUIDs and version contracts.
- A File Provider request must be serviceable with the main application closed. Share durable state through the App Group and shared Keychain. Serialize access to the TDLib session and drive mutations across processes.
- Test offline with the file-backed mock. Live Telegram and Finder tests require explicit account authorization and a properly signed app. Keep credentials, TDLib state, and encryption keys out of diagnostics and source control.
- Use SQLite migrations and transactionally persist item changes and anchors. Preserve the order and identity of Telegram journal commits.
- Prefer `Scripts/check.sh` for local checks, and follow the release and live-test instructions in the README.
