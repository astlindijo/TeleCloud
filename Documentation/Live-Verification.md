# Signed Finder and Telegram acceptance

Use a dedicated private test channel and an authorized account. Keep a copy of every input outside the File Provider directory. The automated tests exercise mocked storage and transport. Run this checklist to verify the signed and provisioned app against macOS and Telegram.

1. Build and launch the signed arm64 application. Confirm the app and extension have the same App Group and Keychain group. Use `codesign` as described in the README.
2. Complete Telegram authentication including 2FA on a test account if enabled. Test the connection, verify the app offers a private channel, and register the Finder domain.
3. Open **TeleCloud** in Finder **Locations**, create a folder, and copy a test file into it. Verify the private channel contains a TeleCloud block document and journal record. Repeat using a file larger than 32 MiB.
4. Under **Immediately**, confirm that the uploaded file becomes online-only and retains its name, size and dates. Rename, move, then copy it in Finder. Check both entries. Keep a document open during an eviction attempt and verify the contents remain usable. Close it and verify eviction retries. Repeat with unsaved changes.
5. Quit the app. Open the dataless file in Finder, then run `shasum -a 256` on the resulting file and the original. The two hashes must match. Try Quick Look on a supported file type.
6. Reopen TeleCloud. Confirm activity and usage persist. Select **Back Up Metadata Now** in **Backup and Recovery**, then rename a disposable file. Run **Rebuild Local Metadata…** and verify the rename, hierarchy, identifier stability, contents, and hashes. For an encrypted file, test an exported key restoration on a separate, freshly configured test environment with the first writer disconnected.
7. Disconnect the network during an upload and restore it. Confirm pending changes eventually synchronize with no duplicate logical file. Attempt a stale modification and verify the established remote version is preserved. Try an offline open for a materialized file and for a dataless file.
8. Delete a disposable copy using Finder. Confirm the entry disappears and a tombstone journal record is written. Clearing Finder downloads must leave remote records intact.
9. Mark a file **Keep Downloaded**. Verify it remains readable offline across restart and **Remove Local Downloads…**. Restore connectivity and select **Allow Online-Only**. Check that eviction resumes.
10. Try each delay and the size policy on disposable downloads. Check deadlines across a restart and verify that the oldest eligible files are released first. Hold **Option** while dragging an external test file into TeleCloud and confirm the source remains intact.

11. Set concurrent upload blocks to three and download blocks to two. Transfer a file larger than 96 MiB, cancel at a batch boundary, restart and retry. Compare checksums. Test both a paused upload and a queued download across network restoration.
12. Make a stale content edit on a disposable version. Verify a single conflict copy preserves the stale bytes and another retry does not duplicate it. Verify a scheduled backup appears once after changes. A second check with no edits should leave the backup count unchanged.
13. Run **Check for Unused Blocks…** and cancel any confirmation. Confirm no messages changed. Permanent deletion needs separate approval for a disposable fixture. Never test it on an account containing important files.

If registration fails, check app location, System Settings extension approval, embedded extension bundle metadata, and both provisioning profiles. If sign-in fails, confirm the bundled `libtdjson.dylib` is arm64 and signed by the same team, and confirm both targets have access to their shared Keychain group. Keep screenshots, codes, and secrets out of shared logs.
