<p align="center"><img src="docs/assets/telecloud.png" width="144" alt="TeleCloud app icon"></p>

<h1 align="center">TeleCloud</h1>

<p align="center">A Mac folder for your Telegram uploads.</p>
<p align="center"><a href="https://github.com/astlindijo/TeleCloud/releases/latest/download/TeleCloud.dmg"><strong>Download for Mac</strong></a> · <a href="https://astlindijo.github.io/TeleCloud/">Project website</a> · <a href="https://github.com/astlindijo/TeleCloud/releases">Releases</a></p>

TeleCloud is a native SwiftUI app by **Astlin Dijo**. Choose a folder on your Mac and a private Telegram channel. TeleCloud sends files as Telegram documents while the app runs and keeps the originals in place.

**Requirements:** Apple Silicon Mac, macOS 15 or later, and a Telegram account with API credentials. The downloadable build is ad hoc signed and has no Apple notarization. Finder Locations integration requires building and provisioning TeleCloud with Xcode.

## Build and run

The downloadable **TeleCloud.app** works with a regular Mac folder and does not require File Provider provisioning.

1. Open the app and sign in to Telegram with your API ID and hash.
2. Select an existing private channel where you can post, or create a dedicated private channel in TeleCloud.
3. Select **Choose Folder…**, then **Start Uploading…**. Review the folder and channel before confirming.
4. Drop files into the selected folder while TeleCloud runs. Files appear as individual documents in the channel. Originals stay in the folder.

Folder Upload includes existing files and uploads changed contents again. It watches visible files at the selected folder’s top level and skips subfolders, symlinks, empty files and files over 2 GB. It retries interrupted sends and keeps a local upload history. TeleCloud keeps your Telegram session in an encrypted local database and stores its key in the Mac login Keychain. Version 0.1.1 requires one fresh sign-in when upgrading from the temporary sessions in 0.1.0. After a restart, choose your upload folder and channel again. Keep the app running, even with its window closed. The Xcode build can enable Finder and online-only storage with Apple provisioning.

Install full Xcode and select it in **Xcode → Settings → Locations → Command Line Tools**. Open Xcode once to complete its first-run setup. The dependency script fetches pinned TDLib and OpenSSL source and builds both for macOS 15. It uses Git, Make, and Perl from the system and developer tools. Install CMake and gperf if needed. Skip the first two commands when the pinned arm64 library already exists at `Vendor/TDLib/libtdjson.dylib`.

```sh
brew install cmake gperf
./Scripts/build-tdlib.sh
open TeleCloud.xcodeproj
```

1. Open **Signing & Capabilities** for both the **TeleCloud** and **TeleCloudFileProvider** targets. Choose the same Apple Developer team and use automatic signing for development.
2. If the sample bundle IDs are unavailable, set your own reverse-DNS app ID and give the extension the same prefix, e.g. `com.example.TeleCloud.FileProviderExtension`. Use a unique suffix for both shared identifiers in [Shared.xcconfig](Config/Shared.xcconfig). Keep Mac App Group and Keychain identifiers the same for both targets.
3. Confirm the signed targets have the same expanded App Group and Keychain access group. The Team ID-prefixed macOS App Group does not need separate registration. Keychain Sharing needs provisioned entitlement authorization. If the profiles do not authorize the explicit access group, enable Keychain Sharing for both App IDs and regenerate the profiles. [Apple App Groups](https://developer.apple.com/documentation/xcode/accessing-app-group-containers) · [Apple provisioning profile guide](https://developer.apple.com/documentation/technotes/tn3125-inside-code-signing-provisioning-profiles)
4. Choose the **TeleCloud** scheme and **My Mac**, then press **Run**. Keep a single installed development copy of the app during Finder tests.

The same development build can be run from the project root.

```sh
xcodebuild -project TeleCloud.xcodeproj -scheme TeleCloud -configuration Debug \
  -destination 'platform=macOS,arch=arm64' -derivedDataPath DerivedData \
  DEVELOPMENT_TEAM=YOUR_TEAM_ID -allowProvisioningUpdates build
open DerivedData/Build/Products/Debug/TeleCloud.app
```

Set the real Team ID locally. `-allowProvisioningUpdates` uses an already-authorized Xcode account and may create signing assets. For a compile-only build, use `CODE_SIGNING_ALLOWED=NO` in place of the signing arguments.

## Connect Telegram and Finder

1. Get an API ID and API hash from **API development tools** at [my.telegram.org](https://my.telegram.org). Enter both in **Telegram Account**. Complete the phone, verification code, and two-factor steps Telegram presents.
2. Create a dedicated private storage channel in TeleCloud or select one where you can post. Disable Telegram auto-delete. Keep the channel private and retain its messages.
3. Setup registers TeleCloud and opens its root in Finder. Look for **TeleCloud** under **Locations**. If registration needs a retry, select **Register with Finder** in Overview, then **Open in Finder**. If macOS prompts you to enable the extension, use **System Settings → General → Login Items & Extensions**.
4. Copy a small test file into TeleCloud. For a drag from another folder on the same disk, hold **Option** to ask Finder to copy it. After TeleCloud verifies the upload, Finder can release the local contents. Open the placeholder to download the file again.
5. For encrypted content, save the recovery key from **Backup and Recovery** after the first encrypted upload. Store the export offline in a secure location. A different Mac or a clean Keychain needs that key to open existing encrypted files.

## Online-only storage

**Storage → Remove local downloads** defaults to **Immediately**. You can also choose 5 minutes, 30 minutes, 24 hours, or a cache size. The timer starts at verified upload or download. The size policy requests removal of the oldest eligible copies first. Its default target is 10 GB. The separate transfer staging limit controls the size of a single transfer.

TeleCloud downloads uploaded blocks and the journal from Telegram to verify them before releasing staging space or requesting eviction. This adds download traffic roughly equal to the uploaded data. Finder keeps the name, size, and metadata visible. Opening an online-only file requires a connection.

Use **Keep Downloaded** on a file in Finder to keep a local copy on this Mac. **Allow Online-Only** restores automatic removal. TeleCloud retries when macOS reports open files or local edits. If both the app and extension are stopped, pending removals resume on the next activation.

**Remove Local Downloads…** asks Finder to free eligible contents while keeping Telegram data. Older downloads without a verification record require a fresh integrity check. **Delete** in Finder removes the item from the synchronized drive. TeleCloud retains prior committed versions. **Backup and Recovery → Check for Unused Blocks…** can permanently delete only orphaned uploads after a separate confirmation. That operation does not free Finder storage.

## Transfers and backups

- **Settings** sets simultaneous blocks per file from 1 to 4 for each direction. Both default to 1. The optional bandwidth limit paces the average payload across each batch, including verification reads. Telegram controls instantaneous network speed.
- **Sync automatically** checks for journal updates and retries interrupted work while the menu app runs. Disabling it still allows direct Finder requests. **Pause synchronization** stops new transfers and pauses active work at batch boundaries. A journal already being committed may finish.
- **Transfers** lets you stop an upload while retaining the staged file for **Retry Upload**. Canceling a download clears the retry request. Opening the file again starts a new request. Stale Finder content edits produce a separate conflict copy when the original still exists.
- **Metadata backups** defaults to daily. Manual, hourly and weekly are also available. The first check with changes and no previous backup creates a snapshot. Automatic checks skip unchanged revisions. Use **Back Up Metadata Now** to create one on demand.
- **Remote storage** measures current logical file sizes. Telegram history, encryption overhead and metadata documents consume additional space.

For Finder diagnostics, confirm that the app embeds `Contents/PlugIns/TeleCloudFileProvider.appex` and `Contents/Frameworks/libtdjson.dylib`. Use Xcode **Debug → Attach to Process by PID or Name** and select `TeleCloudFileProvider` while Finder is loading it. These commands inspect the signed build and local logs.

```sh
app=DerivedData/Build/Products/Debug/TeleCloud.app
codesign --verify --deep --strict --verbose=2 "$app"
codesign -d --entitlements :- "$app"
codesign -d --entitlements :- "$app/Contents/PlugIns/TeleCloudFileProvider.appex"
log stream --predicate 'subsystem == "com.telecloud.TeleCloud"'
```

## Tests

See the [verification report](Documentation/Verification.md) for the tested environment, results, and remaining signed checks.

```sh
./Scripts/check.sh
```

For a local build without signing or full Xcode, the following commands use Command Line Tools and the existing TDLib binary. The resulting disk image contains the standalone folder uploader. Choose a fresh DMG path for each run.

```sh
./Scripts/build-app.sh
open "Build/Release/TeleCloud.app"
./Scripts/package-dmg.sh "Build/Release/TeleCloud.app" "Build/Verification/TeleCloud Local.dmg"
hdiutil verify "Build/Verification/TeleCloud Local.dmg"
```

The Swift Testing suite uses a file-backed mock for drive operations and an in-process mock TDLib transport for authentication and upload acknowledgements. The check also exercises the actual provider enumerator and action predicates offline. When the dylib is present, it verifies TDLib initialization, the JSON bridge, session locking and shutdown without login. With full Xcode, the check also runs XCTest and compiles the app and provider targets. Run the signed acceptance procedure separately for Finder registration, native cache behavior, and real Telegram traffic.

## Release and DMG

Use Developer ID Application signing and provisioning profiles for the app and extension with the required shared Keychain entitlement. In Xcode, archive the **TeleCloud** scheme with **Product → Archive**. In **Organizer → Distribute App → Developer ID**, export the app with the appropriate signing and profiles. Verify both embedded targets and the TDLib dynamic library before packaging.

With an authorized notarization account, create a local `notarytool` Keychain profile using `xcrun notarytool store-credentials` and supply the profile name to the script. The profile name is a reference, and the credentials stay in Keychain.

```sh
./Scripts/package-dmg.sh /path/to/export/TeleCloud.app /path/to/TeleCloud.dmg TELECLOUD_NOTARY
spctl --assess --type open --context context:primary-signature -v /path/to/TeleCloud.dmg
```

The script checks the app signature and creates a read-only DMG with an Applications link. With a notarization profile, it signs the image using the app’s Developer ID identity, submits it to Apple, and staples the ticket. [Apple distribution packaging](https://developer.apple.com/documentation/xcode/packaging-mac-software-for-distribution)

## Credits and license

Created by **Astlin Dijo**. TeleCloud source is available under the [MIT License](LICENSE). TDLib and OpenSSL retain their own licenses, included with the downloadable app.
