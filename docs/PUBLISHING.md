# Publishing MacRemote source

MacRemote is published on GitHub with complete source, build instructions and contributor documentation. Binary distribution is a separate release milestone after dependency-license and signing reviews.

## GitHub publication checklist

1. Publish the new standalone **main** branch, containing a single curated root commit. Previous local engineering history is backed up **outside the repository** and must never be pushed.
2. Before publishing, review tracked files and commit metadata, third-party notices, and run python3 tools/check-public-source.py. Do not add development-history backups to this repository.
3. Enable GitHub Actions, private vulnerability reporting and, when available, secret scanning and branch protection. Release only through the reviewed version-tag workflow described below.
4. Keep LICENSE, THIRD_PARTY_NOTICES.md, SECURITY.md, CONTRIBUTING.md, bilingual README and the GitHub issue templates in the published tree.
5. Once the GitHub repository URL is known, update clone instructions and repository-specific links. Verify source tests and dependencies on a clean machine.

Only main is intended for public push. Avoid git push --all, git push --mirror or unreviewed tags.

## Ad-hoc DMG distribution

The release build disables both FFmpeg and SWScale in FreeRDP. The bundled binary is checked for libavcodec, libavutil, libswscale, libx264 and libx265, and license texts are included in the App bundle. Do not upload previous Homebrew FFmpeg-derived developer builds.

Use tools/package-dmg.py to validate architecture, Ad-hoc code signing, the dynamic library list and license texts, then create and verify a compressed DMG. GitHub Actions builds both arm64 and x86_64 on their respective native macOS runners. Only upload binaries when the per-architecture jobs pass.

Ad-hoc builds cannot be notarized. Explain the macOS Privacy & Security > Open Anyway first-launch workflow in release notes. Developer ID signing, notarization and broader integration testing remain future work.

## Automated signed releases

The **Signed macOS Release** workflow builds and tests both native architectures
without signing credentials, then signs the artifacts on separate hosted macOS
runners using the fixed Ahang Open Source Release Signing identity. The signing
certificate fingerprint is pinned; a missing or incorrect identity fails the job.
Only the signing step receives the repository Actions secrets
`MACREMOTE_SIGNING_P12_BASE64` and `MACREMOTE_SIGNING_P12_PASSWORD`.
The temporary keychain and trust settings are removed when signing finishes.
Do not run this workflow on untrusted code or allow unreviewed release tags.

- Manual workflow dispatch on public main: builds, signs and audits both DMGs
  without publishing a Release.
- Push a reviewed tag `vX.Y.Z-preview.N` (prerelease) or `vX.Y.Z` (release),
  pointing to a commit on public main. The version must match CMake and Info.plist.
- Once both builds and signing/package audits pass, the workflow verifies SHA-256
  checksums and creates a draft Release, uploads both DMGs and checksums, then
  publishes it. Existing releases are never overwritten.
- If an upload fails, inspect any draft before rerunning; delete or finish only
  the incomplete draft explicitly. Ordinary main pushes only run source checks.

The fixed self-signed certificate is not an Apple Developer ID certificate; these
releases are not notarized. The original manual ad-hoc DMG workflow remains
available for development diagnostics.

## Current quality baseline

- Local full build previously passed 11/11 native tests, Swift port-preferences tests, Mach-O dependency relocation and code signing.
- GitHub Actions runs source checks and a native ARM64/Intel DMG build workflow; end-to-end hardware behavior still requires manual verification.
- Windows mstsc connected in Classic graphics mode previously; full regression testing of the latest standalone App remains open.

## Repository security

Never commit runtime credentials, server certificates, private configuration files, personal screen recordings, local IP addresses or personal host paths. The public-source check detects several high-confidence accidental disclosures; it is not a substitute for review before publication.
