# TeleCloud architecture

Finder calls an `NSFileProviderReplicatedExtension`. The app registers one domain named TeleCloud. The app and extension each open the same SQLite database through a sandboxed App Group. The main app is not required for a Finder request. The operating system chooses when to launch or stop the extension.

| Component | Responsibility |
| --- | --- |
| `TeleCloudApp` | SwiftUI settings and menu bar, TDLib sign-in, Finder registration, retries while the app runs, recovery |
| `TeleCloudFileProvider` | Finder UUID translation, paged items and changes, Finder progress, materialization and version handling |
| `TeleCloudCore` | SQLite metadata, disk staging, durable commit, bounded chunks, Keychain and optional AES-GCM, recovery |
| `TelegramKit` | Pinned TDLib JSON bridge, private channel checks, authentication, acknowledgements and document transfer |

SQLite uses WAL and full synchronization. UUID-based item IDs survive rename, move and recovery. Metadata and content versions change independently and Finder stores version components and a change anchor. Local database rebuild rotates the anchor epoch. Names are Unicode-normalized and case-insensitively unique within their parent. The provider verifies deletes against both versions. A stale content edit with different bytes creates a sibling conflict copy before reporting the conflict to Finder. The source item, version and content hash identify repeated requests. Metadata-only conflicts stay with Finder for resolution.

## Commit and recovery

1. Serialize mutations with an App Group file lock. Bind a fresh database to the chosen channel only after scanning existing journals.
2. Copy upload input to private staging and store a pending operation in SQLite. Before dispatching a batch, persist its highest uncertain block index. Resolve ambiguous replies by operation and index on retry, including retries with a smaller batch size. After confirmed sends, release the disposable chunk inputs and read back fresh copies. Authenticate encrypted chunks and verify plaintext length and SHA-256 before saving each checkpoint.
3. Upload a versioned journal document to Telegram. Read it back and compare the decoded operation, base revision, previous operation ID, complete manifest, and item metadata. A failed check leaves the staged upload pending.
4. Publish the item changes, record the verified download for eviction, and acknowledge the pending operation in one SQLite transaction. On restart, resolve a previously sent document by its tag before attempting a duplicate upload. Finder create requests have durable idempotency tokens.
5. Save a versioned metadata snapshot on demand or on a configured schedule. Confirm its bytes by fresh readback before recording the backed-up revision. Recovery can seed the local index from the newest snapshot, validate its position against the channel journal, and replay subsequent operations in one SQLite transaction. Without a snapshot, the complete journal is replayed. If JSON decoding of a snapshot fails, recovery can fall back to an earlier checkpoint or replay from the beginning when preceding journal history exists. Recovery fails closed when the replayed history has a gap or the known local head is missing. A clean database cannot tell whether someone deleted the last journal records.

File content is uploaded as documents of up to 32 MiB each, with smaller final chunks. Empty files require only a journal entry. Download on demand uses File Provider's temporary directory and verifies chunk and whole-file hashes before handing the file to Finder. Finder owns the materialized copy and its eviction.

## Transfer scheduling and maintenance

The two processes share a mutation lock and a separate TDLib session lease. One durable mutation is active at a time. Finder queues other dirty files. Each file can use 1–4 concurrent document sends or downloads. Task groups exchange disk URLs, hashes and IDs. CPU-intensive plaintext verification and output assembly remain ordered. The bandwidth setting paces batch completion using the monotonic clock. It includes upload verification traffic, excludes small metadata requests and allows bursts within a batch.

SQLite schema 4 adds a persistent upload suspension flag, backup times and revisions, and a queue of requested file IDs and content versions. The app can cancel an active transfer through the shared database without waiting on the mutation lock. Upload cancellation retains the staging copy. Downloads resume by re-requesting materialization through File Provider. Failed downloads restart at the beginning. The app retries on launch and network restoration and applies exponential backoff to background errors. Telegram upload rate limits persist on the pending operation.

While the menu app runs, automatic maintenance checks the newest confirmed journal about every five minutes. An unchanged head avoids downloading journal files. New contiguous records, including tombstones, apply in one transaction without resetting Finder anchors. A missing or divergent head blocks publication. Detected history or integrity failures clear cached eviction eligibility so the copies stay local until verified again. Only a full rebuild changes the anchor epoch.

Cleanup requires a complete chain matching the local head and no pending operation. It protects all journal and snapshot references, local active chunks and the uncommitted tail after the last journal. Only outgoing, unpinned, confirmed TeleCloud block documents are offered. After the user confirms up to 100 messages, the app rescans and TDLib rechecks the channel, metadata and deletion permissions before revocation. See [TDLib history](https://core.telegram.org/tdlib/docs/classtd_1_1td__api_1_1get_chat_history.html) and [message deletion](https://core.telegram.org/tdlib/docs/classtd_1_1td__api_1_1delete_messages.html).

## Local download lifecycle

SQLite persists content versions, checksums, local download dates, retry deadlines and per-file pins. A local Finder change sequence includes pin updates without changing Telegram revisions. File Provider receives a lazy root policy and an eager, keep-downloaded policy for pinned files.

Both processes serialize eviction with drive mutations. Each request targets one verified UUID. The worker skips pending edits, pins and outdated versions. macOS performs the final open-file, modification and eviction eligibility checks. A failed request retains the file and backs off from two seconds to five minutes. Fresh materializations get a short grace period for the initiating open. The app and extension resume outstanding requests when activated. [Apple File Provider eviction API](https://developer.apple.com/documentation/fileprovider/nsfileprovidermanager/evictitem%28identifier%3Acompletionhandler%3A%29)

For a size policy the worker enumerates Finder's materialized files and counts logical bytes, including protected copies. The limit is a target because pinned and busy files may exceed it. Manual removal can verify pre-upgrade downloads against an isolated reconstruction of Telegram metadata. Local removal leaves Finder's name, placeholder, size, versions, and the Telegram history intact.

## Security and operations

The Telegram API credentials and TDLib database key are held in the shared data-protection Keychain. TDLib keeps its session in the App Group, protected by a process lock and its encrypted database. The app closes its TDLib session after setup so Finder can use the account independently. Transfer errors are redacted and ordinary logs omit filenames, payloads, tokens, and credentials.

Telegram cloud channels are not end-to-end encrypted. Optional AES-256-GCM encrypts file bytes before transmission with a fresh nonce per chunk and authenticates file ID, version, and chunk index. Names, timestamps, size, hashes and hierarchy remain visible in Telegram journal documents. Encryption applies to subsequent file writes. Existing versions stay as originally uploaded. Local materialized files and pending upload staging contain plaintext. Anyone with the exported recovery key and the channel contents can decrypt encrypted files. Losing every copy of the key makes those versions unrecoverable.

TeleCloud can access only Telegram channels the user configures and TDLib authorizes. The app checks the channel's privacy, posting permission, and auto-delete policy. Telegram's account limits, flood controls, channel restrictions, and availability apply. Keep other copies of important data. Follow the [Telegram API terms](https://core.telegram.org/api/terms).

## MVP boundaries

- Use one writer on one Mac. A replacement Mac can recover the drive. Do not edit or delete channel messages manually. The journal is trusted metadata. Checksums detect corruption, and a channel administrator who can replace metadata may also replace unencrypted payloads and hashes.
- The drive reconciles journaled changes. A missing block is an integrity or availability problem. TeleCloud never infers a file deletion from a missing block. It does not continuously audit all remote bytes. Keep an independent backup.
- Recovery and cleanup scan channel history. Journal documents and individual snapshots have a 16 MiB limit. Very large snapshots may fail while smaller journal writes continue. Committed history is retained.
- Finder owns progress and open files. macOS controls the final eviction time. Reopening resident bytes can happen without a provider callback. Scheduled work resumes on the next activation if the app and extension both stop.
- File Provider handles full-file materialization. The complete file and temporary block buffers must fit locally, with a 1 GB free-space reserve and a configurable file staging limit. Telegram may impose additional limits.
- No custom Finder Trash, symlink replication, POSIX permission preservation or synchronization of extended attributes and Finder tags. Package behavior needs live testing.
