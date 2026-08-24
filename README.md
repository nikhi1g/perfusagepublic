# perf_usage

`perf_usage` is a native macOS system monitor with a compact desktop overlay for
CPU, memory, network, disk, thermal, swap, and process activity.

The primary application is the Swift app in `native/`. A small Python prototype
is retained in the repository for experimentation.

## Requirements

- macOS 15 or newer
- Full Xcode, including `xcodebuild` (Command Line Tools alone are not enough)
- Apple Silicon or Intel Mac
- `xcodegen` is optional when using the checked-in Xcode project. Install it
  with Homebrew when editing `native/project.yml`:

```bash
brew install xcodegen
```

The native app is intentionally unsandboxed because process-level CPU and
memory statistics require APIs that the macOS app sandbox restricts. It does
not capture the screen and does not require Screen Recording permission.

## Install with Homebrew

The project maintains a third-party Homebrew tap while the cask is being
stabilized:

```bash
brew install --cask nikhi1g/homebrew-tap/perfusage
open -a PerfUsage
```

Homebrew installs the app but does not silently add it to Login Items. Enable
Start at Login from macOS System Settings after confirming the app works.

The current public release is the test channel. The production release
workflow becomes Gatekeeper-clean after the repository's Developer ID and
notarization secrets are configured.

## Build from source

```bash
git clone https://github.com/nikhi1g/perfusagepublic.git
cd perfusagepublic
./native/build.sh
```

The build produces `dist/PerfUsage.app`. It does not install, launch, or stop
any existing application.

By default the build uses the current Mac's architecture and ad-hoc signing.
To build a universal package instead:

```bash
ARCHS="arm64 x86_64" ./native/package.sh
```

To use an Apple Developer signing identity, provide signing settings in the
environment without committing them to the repository:

```bash
DEVELOPMENT_TEAM="<your-team-id>" \
CODE_SIGN_IDENTITY="<your-signing-identity>" \
./native/build.sh
```

## Install and run

Installation is a separate, explicit step:

```bash
./native/install.sh
open /Applications/PerfUsage.app
```

The installer refuses to replace a running copy. Quit the existing app first,
then run the installer again. To remove the installed app:

```bash
rm -rf /Applications/PerfUsage.app
```

For automatic startup, add `/Applications/PerfUsage.app` under System Settings
→ General → Login Items.

## Release package

Build a universal app and create both a ZIP and drag-to-Applications DMG:

```bash
ARCHS="arm64 x86_64" ./native/package.sh
cat dist/SHA256SUMS
```

The archive is written to `dist/` and contains only the application bundle.
`native/release.sh` is the distribution-only path: it requires Developer ID
signing and App Store Connect notarization credentials, then staples the
notarization ticket to the DMG. Never commit those credentials.

Direct downloads should use the signed, notarized DMG from GitHub Releases.
The ZIP remains useful for automation and source-build testing.

## Optional integrations and privacy

The core monitor reads local macOS performance and process statistics. Optional
usage panels can read credentials from the current user's existing Keychain or
local tool configuration and request read-only provider status data. No API key,
OAuth token, certificate, or private signing material is stored in this
repository or embedded by the default build.

If those local credentials are absent, the optional panels remain unavailable;
they are not required to build or run the monitor. The app does not send model
prompts or completions as part of its usage refreshes.

The Gemini/Google refresh path reads `GOOGLE_OAUTH_CLIENT_ID` and
`GOOGLE_OAUTH_CLIENT_SECRET` from the launch environment when a token must be
refreshed. These values are optional and must be supplied by each user without
committing them.

The app may inspect local tool logs when the related integration is enabled.
Those logs stay on the user's Mac. The project does not include sample logs,
account data, or telemetry collection code.

## Development

`native/project.yml` is the source of truth for the native Xcode project. After
editing it, regenerate the project when `xcodegen` is installed:

```bash
cd native
xcodegen generate
```

Run the native tests and the governor integration check:

```bash
cd native
xcodebuild -quiet \
  -project PerfUsage.xcodeproj \
  -scheme PerfUsage \
  -configuration Debug \
  -destination 'platform=macOS' \
  CODE_SIGN_STYLE=Manual \
  CODE_SIGN_IDENTITY=- \
  DEVELOPMENT_TEAM= \
  test
cd ..
./tests/omp_governor_integration.sh
```

The integration test uses an isolated local workload and does not contact a
model provider.

The integration check skips cleanly when the optional local
`omp-caffeinate.sh` governor is not installed. Set `GOVERNOR` to its path to
run the full check.

## Repository layout

| Path | Purpose |
| --- | --- |
| `native/PerfUsage/` | SwiftUI/AppKit application |
| `native/Shared/` | Performance, process, network, and usage data sources |
| `native/Tests/` | XCTest coverage |
| `native/build.sh` | Build and verify without side effects |
| `native/install.sh` | Explicit local installation |
| `native/package.sh` | Release archive and checksum generation |
| `tests/` | Shell-level integration checks |
| `monitor/` | Python prototype implementation |

## License

See `LICENSE`.
