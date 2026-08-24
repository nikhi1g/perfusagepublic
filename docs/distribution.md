# macOS distribution

## Artifacts

Each version should publish:

- `PerfUsage-<version>-macos-universal.dmg` — primary human download and
  Homebrew Cask source.
- `PerfUsage-<version>-macos-universal.zip` — automation and fallback download.
- `SHA256SUMS` — checksums for both artifacts.

`native/package.sh` creates unsigned/ad-hoc local test artifacts. It never
installs or launches the app.

`native/release.sh` is the production path. It requires a Developer ID
Application identity and App Store Connect notarization credentials. It signs
without development entitlements, notarizes the ZIP and DMG, staples the
notarization ticket, and runs Gatekeeper checks.

## GitHub Actions secrets

Configure these repository secrets before pushing a release tag:

- `DEVELOPER_ID_CERTIFICATE_P12_BASE64`
- `DEVELOPER_ID_CERTIFICATE_PASSWORD`
- `DEVELOPMENT_TEAM`
- `CODE_SIGN_IDENTITY`
- `NOTARY_PRIVATE_KEY_BASE64`
- `NOTARY_KEY_ID`
- `NOTARY_ISSUER`

The workflow imports the certificate into an ephemeral CI keychain. The
notarization private key is written only to the runner's temporary directory.
No signing material belongs in Git, release assets, or the Homebrew tap.

## Release procedure

1. Configure and verify the GitHub Actions secrets.
2. Update `MARKETING_VERSION` in `native/project.yml`.
3. Run the native tests and local package command.
4. Push a semantic version tag:

```bash
git tag -a v0.1.1 -m "Release perf_usage 0.1.1"
git push origin v0.1.1
```

5. Wait for the `release` workflow to pass.
6. Confirm the DMG is stapled and Gatekeeper accepts it.
7. Update the cask version and SHA-256 in the Homebrew tap.

## Local checks

```bash
ARCHS="arm64 x86_64" ./native/package.sh
codesign --verify --deep --strict dist/PerfUsage.app
hdiutil imageinfo dist/PerfUsage-*.dmg >/dev/null
```

A production artifact additionally requires:

```bash
xcrun stapler validate dist/PerfUsage-*.dmg
spctl --assess --type execute --verbose=4 dist/PerfUsage.app
```

## User expectations

The app is a menu-bar agent and may not show a Dock icon. Installation should
not silently create a Login Item. Users opt into Start at Login from macOS
System Settings after confirming the app works.
