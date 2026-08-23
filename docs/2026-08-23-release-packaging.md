# 2026-08-23 — Public release packaging

## Goal

Make the native macOS monitor reproducible from a clean clone without carrying
machine-specific identity, credentials, Xcode user data, or internal runtime
logs into the release.

## Release decisions

- `native/project.yml` remains the source of truth.
- The default build targets the current machine architecture and uses ad-hoc
  signing.
- Installation and launching are explicit commands, separate from building.
- Release archives contain only the application bundle and a SHA-256 checksum.
- Developer signing is configured through environment variables and is never
  committed.
- Optional provider integrations continue to use the current user's existing
  local credential stores; no credentials are bundled.

## Verification requirements

- Regenerate the Xcode project when `xcodegen` is available.
- Run native XCTest coverage.
- Run the isolated governor integration test.
- Build and verify the Release application bundle.
- Inspect source, app bundle, and archive for local paths, user data, and
  credential material before publishing.

- Tagged releases also scan full Git history; any historical private marker must
  be removed before publishing a tag.
