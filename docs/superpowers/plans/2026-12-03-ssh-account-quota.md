# SSH account quota implementation plan

**Goal** Show remote Claude and Codex account quota in the expanded notch.

**Architecture** Add optional typed readings to remote snapshots, ingest them with the host manager, adapt the selected host to the existing quota views and keep live remote state separate from the local cache.

**Tech stack** Swift, Swift Testing, Foundation, POSIX and SwiftUI.

**Spec** [SSH account quotas](../specs/2026-12-03-ssh-account-quota-design.md)

- [x] Add a failing protocol round-trip test. Add the optional account quota fields and test older frames, ranges and expiration.
- [x] Test agent payloads, device-local capture and config preservation. Implement the Claude statusLine cache and the bounded Codex app-server query. Keep the protocol heartbeat independent from account responses.
- [x] Test status propagation and deterministic source selection. Reuse the notch quota views with an explicit remote source and per-agent timestamps.
- [x] Run targeted and full tests, build both platform binaries and verify Ubuntu end to end before committing.

Verification included 1,015 Swift Testing tests and 138 XCTest cases on macOS, the stripped static helper smoke checks on Ubuntu x86_64, and live SSH and accessibility checks on the expanded quota header.
