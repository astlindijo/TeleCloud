#!/bin/bash
# Exercise TelegramKit's real JSON bridge without credentials, a database or a login.
set -euo pipefail
cd "$(dirname "$0")/.."
library="${1:-$PWD/Vendor/TDLib/libtdjson.dylib}"
if [[ ! -f "$library" ]]; then
    echo "Build libtdjson.dylib with Scripts/build-tdlib.sh first." >&2
    exit 1
fi
scratch="$(mktemp -d "${TMPDIR:-/private/tmp}/telecloud-tdlib-check.XXXXXX")"
trap 'rm -rf "$scratch"' EXIT
cat > "$scratch/Smoke.swift" <<'SWIFT'
import Darwin
import Foundation

@main
struct TDLibSmoke {
    enum Failure: Error { case lockNotHeld, unexpectedVersion, streamEnded }

    static func main() async throws {
        // A mismatched ABI must fail the build instead of hanging the test runner.
        alarm(20)
        let runtime = try TDJSONRuntime.load(from: URL(fileURLWithPath: CommandLine.arguments[1]))
        let directory = URL(fileURLWithPath: CommandLine.arguments[2], isDirectory: true)
        let (id, updates) = try runtime.connect(lease: TDSessionLease(directory: directory))
        do {
            _ = try TDSessionLease(directory: directory)
            throw Failure.lockNotHeld
        } catch TelegramError.sessionBusy {}

        var requestedVersion = false
        var checkedVersion = false
        let token = UUID().uuidString
        for await update in updates {
            let authorization = update.object("authorization_state")?.type
            if authorization == "authorizationStateWaitTdlibParameters", !requestedVersion {
                requestedVersion = true
                let request = try JSONSerialization.data(withJSONObject: [
                    "@type": "getOption", "name": "version", "@extra": token
                ])
                runtime.send(request, to: id)
            } else if update.string("@extra") == token {
                guard update.type == "optionValueString", update.string("value") == "1.8.73" else {
                    throw Failure.unexpectedVersion
                }
                checkedVersion = true
                runtime.close(id)
            } else if authorization == "authorizationStateClosed", checkedVersion {
                _ = try TDSessionLease(directory: directory)
                print("TDLib 1.8.73 passed offline initialization, JSON response, shutdown and lease checks.")
                return
            }
        }
        throw Failure.streamEnded
    }
}
SWIFT

xcrun swiftc -swift-version 6 -target arm64-apple-macos15 -module-cache-path "$scratch/modules" \
    Sources/TelegramKit/*.swift "$scratch/Smoke.swift" -o "$scratch/smoke"
"$scratch/smoke" "$library" "$scratch/session"
