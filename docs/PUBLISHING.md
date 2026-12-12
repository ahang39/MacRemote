# Publishing MacRemote source

MacRemote is published on GitHub with complete source, build instructions and contributor documentation. Binary distribution is a separate release milestone after dependency-license and signing reviews.

## GitHub publication checklist

1. Publish the new standalone **main** branch, containing a single curated root commit. Previous local engineering history is backed up **outside the repository** and must never be pushed.
2. Before publishing, review tracked files and commit metadata, third-party notices, and run python3 tools/check-public-source.py. Do not add development-history backups to this repository.
3. Enable GitHub Actions, private vulnerability reporting and, when available, secret scanning and branch protection. Release only through the reviewed version-tag workflow described below.
4. Keep LICENSE, THIRD_PARTY_NOTICES.md, SECURITY.md, CONTRIBUTING.md, bilingual README and the GitHub issue templates in the published tree.
5. Once the GitHub repository URL is known, update clone instructions and repository-specific links. Verify source tests and dependencies on a clean machine.

Only main is intended for public push. Avoid git push --all, git push --mirror or unreviewed tags.

## Signed DMG distribution

The release build disables both FFmpeg and SWScale in FreeRDP. The bundled binary is checked for libavcodec, libavutil, libswscale, libx264 and libx265, and license texts are included in the App bundle. Do not upload previous Homebrew FFmpeg-derived developer builds.

The **Build signed macOS DMG / Release** workflow is the default for personal
tests and standard releases. It uses the fixed Ahang Open Source Release
Signing certificate, checks its fingerprint, audits the signed bundle and
delivers a directly downloadable DMG plus a separate SHA-256 checksum.
The native build uses no signing credentials; only the isolated signing
step receives the existing signing secrets. The signing tools come from
the trusted workflow source, not the test branch. The temporary signing
keychain is removed before running the signed client self-test.

- **Personal test:** dispatch the workflow on main, select a reviewed
  source branch from this repository and the architecture (arm64 by
  default; Intel or both are optional). The workflow resolves the branch
  once to a commit SHA and builds that commit. Only the maintainer may
  dispatch test builds. Final artifact filenames include the tested commit
  abbreviation. Manual dispatch never publishes a Release.
- **Release:** push a reviewed tag `vX.Y.Z-preview.N` (prerelease) or
  `vX.Y.Z` (release) pointing to a commit on public main. The version
  must match CMake and Info.plist. Both native architectures are required.
- Final DMG and checksum artifacts are single files uploaded without ZIP
  wrapping. Internal unsigned build artifacts are not deliverables.
- After both release builds and signing/package audits pass, the workflow
  verifies SHA-256 checksums, creates a draft Release, uploads both DMGs
  and checksums, then publishes it. Existing releases are never overwritten.
- If an upload fails, inspect any draft before rerunning; delete or finish
  only the incomplete draft explicitly. Ordinary main pushes only run
  source checks.

The fixed self-signed certificate is not an Apple Developer ID certificate;
these builds are not notarized. Follow the existing first-launch macOS
Privacy & Security > Open Anyway procedure when needed. Do not sign
untrusted source or unreviewed release tags.

## In-app updates (Sparkle 2)

MacRemote 0.9.0 and newer check the stable GitHub Release's per-architecture
`appcast-arm64.xml` or `appcast-x86_64.xml` attachment. The existing fixed
self-signed code-signing identity is retained. The app embeds the public
Ed25519 update key and requires a signed feed. Sparkle's pinned upstream
distribution is SHA-256 checked, bundled intact and re-signed inside-out.
The outer app disables library validation for this non-Developer-ID
distribution; its code signature and Sparkle's update signatures remain
mandatory release checks.

The stable tag workflow generates and verifies signed appcasts against the
final DMGs before publishing the Release. The private EdDSA key is used only
in the feed-signing step via `MACREMOTE_SPARKLE_ED_KEY`; its local backup is
in the maintainer's Keychain. Do not regenerate it casually. Personal tests
and prerelease tags never publish an update feed. No Pages site or extra
update server is needed.

Both the feed and full DMG must remain available. Increment CFBundleVersion
monotonically for each new release, in both app plists. Supply a nonempty
`docs/releases/vX.Y.Z.md` release note before tagging (use the exact tag name
for previews). It is the single source for the GitHub Release description
and the stable Sparkle update window; missing notes block publication. Keep automatic
checking enabled but installation user-approved to avoid silent session
interruption. An update replaces the entire outer app and its embedded
client. A previously running server is restored on the new build's relaunch.

Users upgrading from versions through 0.9.0 must install the DMG once to
bootstrap or repair Sparkle. The updater requires both SURequireSignedFeed
and SUVerifyUpdateBeforeExtraction; the bundled startup self-test validates
this configuration before publication. The self-signed build remains non-notarized; real
in-place update installation and permission continuity must be verified on
a Mac before claiming end-to-end compatibility.

## Current quality baseline

- Local full build previously passed 11/11 native tests, Swift port-preferences tests, Mach-O dependency relocation and code signing.
- GitHub Actions runs source checks and a native ARM64/Intel DMG build workflow; end-to-end hardware behavior still requires manual verification.
- Windows mstsc connected in Classic graphics mode previously; full regression testing of the latest standalone App remains open.

## Repository security

Never commit runtime credentials, server certificates, private configuration files, personal screen recordings, local IP addresses or personal host paths. The public-source check detects several high-confidence accidental disclosures; it is not a substitute for review before publication.
