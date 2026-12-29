# Verification report

The local checks ran on Apple Silicon with macOS 27.2.1 and Swift 6.4.2 from Command Line Tools. The application targets macOS 15. The verification script used the installed macOS 26.5 SDK for the SwiftUI app and extension.

| Check | Result |
| --- | --- |
| Swift Testing | 44 tests passed. The disk-backed Telegram mock and in-process transport used no account. |
| File Provider smoke test | Passed with actual enumerator callbacks, SQLite, Finder action predicates, pinning, paginated changes and expired anchors. |
| TDLib runtime | The arm64 1.8.73 dylib initialized, returned a JSON response, enforced the session lease and closed cleanly offline. |
| Swift 6 optimized compile | The app and extension linked with warnings treated as errors. The extension was built with application-extension API checks. |
| Project structure | Property lists and entitlements passed lint. The Xcode project includes all 7 app and 4 extension Swift sources and the extension target dependency. |
| Local app | The ad hoc bundle passed strict signature verification. Native launch displayed editable API ID and secure API hash fields. Entering an invalid ID and submitting showed the local validation message. The form was cleared afterward. |
| Disk images | Both the original hdiutil packaging command and the updated diskutil packaging path produced valid checksums. |

The tests cover interrupted and concurrent block transfers, cancellation, integrity failures, restoration after restart, stale edits and idempotent conflict copies, malformed manifests, orphan cleanup safeguards, automatic snapshots, snapshot decoding failure, journal reconciliation, migration, low disk space and online-only policies.

The updated verification image is `Build/Verification/TeleCloud Connection Test.dmg`. Its SHA-256 digest is `41b7980b7dc12d2cf08bfa31e8feccd3bd0f65ee543267f057963e60148e14f3`. The app icon is packaged in the bundle and the signed extension configuration specifies a Finder sidebar symbol.

## Reproduce

Run from the project root. For the restricted local environment the following command redirects compiler caches to writable temporary storage.

```sh
CLANG_MODULE_CACHE_PATH=/tmp/telecloud-module-cache \
SWIFTPM_MODULECACHE_OVERRIDE=/tmp/telecloud-module-cache \
./Scripts/check.sh --disable-sandbox --manifest-cache none --scratch-path /tmp/telecloud-swift-build
./Scripts/build-app.sh
```

The SwiftPM option applies only to this local test build. The app and provider targets retain their App Sandbox entitlements. On a normal developer installation use `./Scripts/check.sh`. SwiftPM reported inaccessible user caches and missing optional developer framework search paths under Command Line Tools. The Swift Testing suite linked and finished successfully.

## Remaining live checks

Full Xcode, XCTest, Instruments, Developer ID signing and notarization were unavailable. No valid local signing identities were found. The ad hoc verification app deliberately omits shared storage identifiers and cannot activate a real drive. The temporary connection test awaits authorized credentials entered directly in the app. End-to-end file tests require the provisioned build. Finder domain registration, transfer behavior in a signed extension, Quick Look, actual disk reclamation, network recovery and remote backup restoration still require the [live procedure](Live-Verification.md). The app has not been tested on a macOS 15 host.


## Standalone folder upload

The earlier Telegram Connection Test successfully verified a live sign-in with the dedicated test account. The current folder upload build uses a separate temporary session. The offline suite now runs 45 tests, including a file-backed test that exercises stable-file detection, lost upload acknowledgements, restart recovery, duplicate prevention and preservation of local originals.

For a live upload check, launch **TeleCloud.app**, sign in, select a private test channel and choose a newly created empty folder. Confirm **Start Uploading…**, then copy a small non-empty text file into the folder. Check Telegram for the filename and compare the downloaded contents with the original. Restart, select the same channel and folder, and verify it does not send a second copy.
