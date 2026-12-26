# Tools -- linak-control
<!-- CI, build pipeline, API clients, local dev setup. Updated: 2026-04-02 -->

## Build Commands

| Command | What |
|---------|------|
| `make xcode-build-debug` | Build .app bundle (debug) via xcodegen + xcodebuild |
| `make xcode-build` | Build .app bundle (release) |
| `make build` | Build CLI binary via SPM |
| `make test` | Run the full test suite via SPM (incl. perf tests) |
| `scripts/test.sh` | macOS only: build + test (perf tests skipped, `--perf` to include, `--filter <regex>`), log to `_logs/test.log` |
| `./run.sh` | Kill running instance, build debug, launch app |
| `./run.sh --clean` | Same but wipes config (first-run pairing mode) |

## CI (GitHub Actions)

- `ci.yml` — ONE macOS job `CI` (required check): CodeQL init (`build-mode: manual`) → `scripts/test.sh` (build + tests under the tracer, perf timing tests skipped) → CodeQL analyze. Runs on PRs, push to main, weekly. CodeQL steps are `continue-on-error` (not required; fork/Dependabot tokens may not upload). Single job because hosted macOS arm64 runners are scarce — with a separate CodeQL job one of the two regularly got no runner and was cancelled after 15 min. No `codeql.yml` any more (manual build needed: `Package.swift` is not at the repo root, #36), so mmomm-baseline keeps it unmanaged
- `pr-title.yml` — Conventional Commit title check (required)
- Docker container has no Swift toolchain: ask the user to run `scripts/test.sh` on the host, then read `_logs/test.log` (check its `commit:` line matches HEAD and `RESULT:` line)
- Workflow changes can't be pushed from the Docker container (token lacks `workflows`) — push from the host

## Debug Logging

- Debug builds write to `~/Library/Logs/LinakControl/debug.log`
- `FileLog.debug("msg", category: "ble")` -- categories: ble, core, handshake, ui, app
- Log reset on each app launch, capped at 1 MB
- `tail -f ~/Library/Logs/LinakControl/debug.log` for real-time monitoring

## Config Location

- `~/Library/Application Support/LinakControl/config.json`
- Permissions: directory 0700, file 0600
- `./run.sh --clean` deletes this directory

## Xcode Project

- Generated from `project.yml` via xcodegen (`brew install xcodegen`)
- Required for .app bundle (BLE entitlements, Info.plist, login item)
- SPM Package.swift at `LinakControl/Package.swift` for library + tests
- Sole external dependency: `swift-argument-parser` (Apple, for CLI)

## Sandbox (Claude Code)

- `excludedCommands: ["swift", "xcodebuild", "xcrun", "xcodegen", "codesign"]`
- Needs write access to: DerivedData, org.swift.swiftpm caches
- SPM lock files in `.build/` can block tests if background agents leave orphan processes
