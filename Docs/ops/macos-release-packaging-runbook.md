# macOS Release Packaging Runbook

Last verified: 2026-08-12

This runbook records the only supported release packaging path for SkyBridge
Compass Pro on macOS. Its purpose is to prevent four regressions that are easy
to reintroduce:

- shipping the smaller native `SkyBridgeCompassMac` app bundle instead of the
  SwiftPM executable runtime bundle
- shipping a bundle that looks like it contains WebRTC but is missing the app
  executable/resources required by the WebRTC path
- replacing the correct app icon with an inset or cached icon variant
- fixing only `Contents/Info.plist` while the executable still embeds a stale
  Info.plist, which macOS TCC will crash on launch
- shipping a Mac-side P2P fix without proving the signed, notarized app can
  reconnect to the same iPhone after Bonjour/name/OS-version metadata drift

## Golden Command

Use the release script as the entry point:

Set `SKYBRIDGE_BUILD_JOBS=2` to bound both SwiftPM and Xcode build concurrency.
The optional value must be a decimal integer from 1 through 64 without leading
zeroes. An unset value preserves the build tools' existing defaults; an empty or
invalid value fails before the producer starts work.

If the network cannot reliably reach Apple's accelerated upload endpoint, set
`SKYBRIDGE_NOTARYTOOL_UPLOAD_ENDPOINT=standard` before starting the producer. This
selects `notarytool --no-s3-acceleration` for the initial upload; it does not retry
an upload with an unknown outcome. The default is `accelerated`. An existing
submission must still be reconciled by its ID before another upload.

```bash
: "${SKYBRIDGE_RELEASE_BUILD_ID:?set an approved positive numeric build id}"
export SKYBRIDGE_BUILD_JOBS=2
Scripts/build_dmg.sh \
  --build-id "$SKYBRIDGE_RELEASE_BUILD_ID" \
  --notarize-app \
  --notarize-dmg \
  --require-notarization
```

For an already-built Release product, this reuse path is allowed:

```bash
: "${SKYBRIDGE_RELEASE_BUILD_ID:?set the build id already stamped into the app}"
Scripts/build_dmg.sh \
  --build-id "$SKYBRIDGE_RELEASE_BUILD_ID" \
  --skip-build \
  --notarize-dmg \
  --require-notarization
```

The successful output artifacts are:

```text
dist/SkyBridge Compass Pro.app
dist/SkyBridgeCompassPro-1.0.2.dmg
~/Desktop/SkyBridgeCompassPro-1.0.2.dmg
```

## Correct Build Source

The release app must be assembled from an explicit Release executable product.
The default release path uses SwiftPM Release because Xcode Package schemes can
emit ambiguous macOS/Catalyst destination warnings on Xcode 26:

```text
.build/arm64-apple-macosx/release/SkyBridgeCompassApp
SkyBridgePackagingBuildSource = swiftpm_release
SkyBridgePackagingBuildScheme = SkyBridgeCompassApp
SkyBridgePackagingBuildConfiguration = Release
```

An Xcode workspace Release executable remains valid when the destination is
warning-free:

```text
.swiftpm/xcode/package.xcworkspace
scheme: SkyBridgeCompassApp
configuration: Release
product: ~/Library/Developer/Xcode/DerivedData/SkyBridgeCompassPro-Release/Build/Products/Release/SkyBridgeCompassApp
```

The native Xcode app target `SkyBridgeCompassMac` is not the release runtime.
It may be built to provide the Widget extension, but its `.app` bundle must not
be copied as the final app. The bad-signature smell is an app around 126 MB with
an 83 MB main binary. The expected release smell is an app around 175-180 MB
with a 113 MB main binary.

The final app Info.plist must record a release provenance:

```text
SkyBridgePackagingBuildSource = swiftpm_release or xcode_release
SkyBridgePackagingBuildScheme = SkyBridgeCompassApp
SkyBridgePackagingBuildConfiguration = Release
SkyBridgePackagingBuildProductPath = .../SkyBridgeCompassApp
```

## Mandatory Payload

The final `.app` must contain all of these:

```text
Contents/MacOS/SkyBridgeCompassApp
Contents/Frameworks/WebRTC.framework
Contents/Resources/SkyBridgeCompassApp_SkyBridgeCompassApp.bundle
Contents/Resources/SkyBridgeCompassApp_SkyBridgeCore.bundle
Contents/PlugIns/SkyBridgeCompassWidgetsExtension.appex
Contents/Library/LaunchDaemons/com.skybridge.PowerMetricsHelper/com.skybridge.PowerMetricsHelper
Contents/Library/LaunchDaemons/com.skybridge.PowerMetricsHelper.plist
```

WebRTC must be both linked by the executable and present under
`Contents/Frameworks`:

```bash
otool -L "dist/SkyBridge Compass Pro.app/Contents/MacOS/SkyBridgeCompassApp" | rg WebRTC
test -e "dist/SkyBridge Compass Pro.app/Contents/Frameworks/WebRTC.framework/Versions/A/WebRTC"
```

The executable must include the standard Frameworks rpath:

```bash
otool -l "dist/SkyBridge Compass Pro.app/Contents/MacOS/SkyBridgeCompassApp" \
  | awk '/LC_RPATH/{flag=1;next} flag&&/path/{print;flag=0}'
```

Expected rpaths include:

```text
@executable_path/../Frameworks
@executable_path/../lib
```

## TCC Privacy Plist Rule

`Sources/SkyBridgeCompassApp/Info.plist` is the source of truth for both the
outer app plist and the executable-embedded plist. Do not patch only
`dist/.../Contents/Info.plist` or `/Applications/.../Contents/Info.plist`.

The executable itself must contain these keys:

```text
NSBluetoothAlwaysUsageDescription
NSLocalNetworkUsageDescription
NSCameraUsageDescription
NSMicrophoneUsageDescription
NSLocationWhenInUseUsageDescription
```

Verify with:

```bash
strings -a "dist/SkyBridge Compass Pro.app/Contents/MacOS/SkyBridgeCompassApp" \
  | rg "NSBluetoothAlwaysUsageDescription|NSLocalNetworkUsageDescription|NSCameraUsageDescription|NSMicrophoneUsageDescription|NSLocationWhenInUseUsageDescription"
```

If the app crashes with a report saying:

```text
Namespace TCC
The app's Info.plist must contain an NSBluetoothAlwaysUsageDescription key
```

the fix is to rebuild `SkyBridgeCompassApp` from
`Sources/SkyBridgeCompassApp/Info.plist`, not to edit the installed app bundle.

## Correct Icon Assets

The canonical macOS icon artwork source lives in:

```text
Sources/SkyBridgeCompassApp/Resources/AppIconMaster.png
```

Generate derived assets only through:

```bash
Scripts/regenerate_app_icons.sh
```

For the cross-platform macOS/iOS icon invariants, see
`Docs/ops/app-icon-asset-governance.md`. The important split is that macOS keeps
the recovered transparent pre-rounded artwork, while iOS launcher icons must be
generated as opaque full-square PNGs from the cropped alpha bounding box.

Correct derived assets as verified on 2026-05-31:

```text
979d15acb9367e86256d383e0c9f6d27e2e6e17725664178703672c9164c5c82  Sources/SkyBridgeCompassApp/Resources/AppIconMaster.png
979d15acb9367e86256d383e0c9f6d27e2e6e17725664178703672c9164c5c82  Sources/SkyBridgeCompassApp/Resources/AppIcon.png
979d15acb9367e86256d383e0c9f6d27e2e6e17725664178703672c9164c5c82  Sources/SkyBridgeCompassApp/Resources/AppIconDock.png
979d15acb9367e86256d383e0c9f6d27e2e6e17725664178703672c9164c5c82  Sources/SkyBridgeCompassApp/Resources/AppIcon.icon/Assets/Image.png
bd2c0d852163d99f2ff683f5c5767f24419770d832e5f82d244d9af24d3d77e6  Sources/SkyBridgeCompassApp/Resources/AppIcon.icns
bd2c0d852163d99f2ff683f5c5767f24419770d832e5f82d244d9af24d3d77e6  Sources/SkyBridgeCompassApp/Resources/AppIconDock.icns
270943495835f20e8520e72c14fa4b41d013e7b2f73038b91c2bb3882b96f76c  Sources/SkyBridgeCompassApp/Resources/AppIcon.icon/icon.json
```

`AppIconMaster.png` is the recovered canonical artwork source. `AppIcon.png`,
`AppIconDock.png`, `BrandIcon.png`, `app_icon.png`,
`Assets.xcassets/BrandIcon.imageset/BrandIcon.png`, and
`AppIcon.icon/Assets/Image.png` are generated outputs. Those PNG outputs must be
byte-for-byte identical after regeneration. The visually correct icon is the
blue-bottom compass icon recovered from the historical `979d15ac...` app-icon
artifact. If Finder shows a smaller icon nested inside another rounded
rectangle, reject that build and regenerate from `AppIconMaster.png`.

Both `AppIcon.icns` and `AppIconDock.icns` are generated compatibility outputs
and must include 512x512 and 1024x1024 representations.

The packaged macOS app plist must point at the precomposed ICNS:

```text
CFBundleIconFile = AppIcon.icns
```

For the packaged macOS app, the correct runtime icon path is:

```text
Sources/SkyBridgeCompassApp/Resources/AppIconMaster.png
  -> Scripts/regenerate_app_icons.sh
  -> Sources/SkyBridgeCompassApp/Resources/AppIcon.icns
  -> SkyBridge Compass Pro.app/Contents/Resources/AppIcon.icns
  -> CFBundleIconFile = AppIcon.icns
  -> LaunchServices / NSApplication.shared.applicationIconImage
```

`Sources/SkyBridgeCompassApp/Resources/AppIcon.icon` and
`Sources/SkyBridgeCompassApp/Resources/Assets.xcassets` are source inputs only.
They must stay in source control, but they must not be copied into
`SkyBridge Compass Pro.app/Contents/Resources/`. The final app bundle should
contain only the full-size precomposed `AppIcon.icns` plus runtime
`BrandIcon.png` for visible brand UI; it must not contain flattened Icon Composer
source files such as `icon.json` or `Image.png`, raw PNG aliases, or asset
catalog sources.

Do not set `NSApplication.shared.applicationIconImage` from bundled
`AppIcon.png`, `AppIcon.icns`, `AppIconDock.png`, or `AppIconDock.icns` in the
packaged app startup path. The launched app icon should come back through
LaunchServices as `NSApplication.shared.applicationIconImage` after
`CFBundleIconFile = AppIcon.icns` resolves the precomposed ICNS.

Do not recover icons from `/Applications`, Finder cache, temporary DMG staging
folders, or old `dist` bundles.

## Release Verification

After packaging, run the readiness gate:

```bash
Scripts/check_macos_release_readiness.sh \
  --require-notarization \
  --launch-timeout 30 \
  --steady-state 8 \
  --app-path "dist/SkyBridge Compass Pro.app" \
  --dmg-path "dist/SkyBridgeCompassPro-1.0.2.dmg" \
  --connectivity-artifact-dir "Artifacts/<real-device-connectivity-matrix>" \
  --p2p-remote-artifact-dir "Artifacts/<real-device-p2p-remote-smoke>" \
  --webrtc-remote-artifact-dir "Artifacts/<real-device-webrtc-remote-smoke>" \
  --file-transfer-artifact-dir "Artifacts/<real-device-file-transfer-smoke>"
```

For publication on the existing stable Mac update feed, dispatch these workflows in order and retain the physically tested candidate bytes.

1. `macos-release-readiness.yml` creates `macos-signed-release-candidate` and its immutable
   `macos-release-candidate.json` identity.
2. `real-device-release-gate.yml` accepts only four artifacts that contain that exact identity.
3. `macos-release-publish.yml` revalidates all four identities and publishes the original
   candidate bytes behind the `macos-production-release` approval environment.

### Major product deliveries and supported-version interoperability

**0.1.0 beta 1** starts the supported release line. Qualify the signed candidates
on macOS, iOS, Android, Windows and Linux. The 1.x releases, the 15:11 iPad
build and their maintenance backports are retired. For each supported platform
pair, record both installed image identities and versions. Exercise P2P and
WebRTC in each direction. Once a previous release is explicitly supported,
also test both upgrade orders. From the ordinary app, choose files and a
recipient, reject a mismatched six-digit comparison, confirm the matching
comparison, remember the device, restart both apps, reconnect and approve the
files. Interrupt an active batch, observe a nonzero resume offset and verify
that subsequent files stay bound to the original authenticated device. Match
each sender receipt against the size and SHA-256 of the file read from the
recipient's storage. Keep the two endpoint records with each candidate.
For a WebRTC invitation issued by either side, also enter the code after the
configured connection timeout has elapsed while the displayed invitation is
still valid. Confirm the remembered peer can establish a fresh authenticated
session and deliver a file.

For the signed Mac and iPad, compare digests of the pairing policy and peer
trust stores before and after selecting “remember” on one screen and “numbers
do not match” on the other. Both snapshots must match their starting values.
On a fresh invitation, leave both comparison screens open for at least 16 seconds
before confirming and remembering on both devices. Restart both apps for each
invitation direction. Check the original signing identity, observe both screens
through file admission, and verify a file and its receipt in each direction.

For the first LAN reconnect, let the iPad initiate and wait for the Mac to
authenticate the inbound PQC session. Restart the iPad app, discover its new
advertisement, then invoke `crossnet connect-nearby` once. Record the actual
network transport, signer match and number of outbound handshake attempts.
The first handshake must succeed. Keep identifiers and public-key comparisons
on the test runner and export the match results without invitation codes or
comparison digits. Record elapsed times without retaining the code.
For beta 1, select `qualification_release=0.1.0-beta.1` in the protected
evidence workflow. Supply the current Mac candidate, sealed iOS archive identity
and installed IPA, plus `approved-interop-products/candidate.apk`. The runner
checks the APK with `apksigner`, `aapt` and `SKYBRIDGE_ANDROID_RELEASE_SIGNERS`.
Mac/iPad and Mac/Android each contribute six transfers, recorded on both
endpoints. Send one file each way over P2P, and one each way over WebRTC for
each invitation issuer. Mac-issued WebRTC on iPad also requires the first
return after the forward receipt in the same session, with both files at least
393,217 bytes. Keep the release pending until the remaining device pairs and
the signed CLI have passed their normal entry points.

Each endpoint writes a schema version 2 capture. The Mac/iPad files use
`current`, `runs` and `physicalChecks`. The Mac/Android files use `candidate`,
`runs` and the local `firstPairing` record. Each row names the physical route,
invitation issuer, direction, identities, signed images, attempt count and
pairing prompt count. The sending endpoint verifies the remote receipt against
the source and the receiving endpoint hashes the saved file. Keep invitations,
comparison digits, keys and file contents out of the records.

#### Stable update feed

Record the coordinated **product version** alongside each platform's
**distribution version and build** in the release notes. An update offered to
existing installations on this feed must have a tested upgrade path. The signed Mac updater compares the marketing
version before the build. A stable Mac candidate older than the published
marketing version therefore fails the release gate, even with a higher build.
Preserve the App Store version sequence for the existing iOS record, Android
versionCode, Windows package upgrade ordering, Linux package ordering and the
published CLI tags. Assigning the product version does not renumber those
artifacts. [App Store Connect version requirements](https://developer.apple.com/help/app-store-connect/update-your-app/create-a-new-version/)

Before handing over a major product update, run **both P2P and WebRTC on physical devices** with the signed products users will install. Exercise the two candidates together. For each previous release supported on this feed, also qualify the candidate Mac with the supported Android and the supported Mac with the candidate Android. A missing or failing combination blocks major delivery. Keep PQC, identity binding, per-file approval and authenticated receipts enabled throughout. Keep the failed evidence when investigating a regression.

For a coordinated Mac/Android delivery, both the protected evidence handoff and the Mac publish workflow compare the candidate to published non-prerelease Mac versions. Crossing a major version requires paired captures inside the existing connectivity evidence artifact. For a designated major update within the same SemVer major, select `major_product_update` in the handoff and publish workflows to require the same captures. Builds with the same marketing version can be useful for diagnosis but do not establish compatibility with a previously shipped version.

If the shipping Android APK has not changed, supply the identical shipped APK in both slots and exercise the four distinct combinations. On the protected runner place the release-approved artifacts in `$EVIDENCE_ROOT/approved-interop-products/{candidate.apk,previous.apk,previous-macos.dmg}`. Provide the Android SDK `apksigner` and `aapt` on PATH and set the protected environment variable `SKYBRIDGE_ANDROID_RELEASE_SIGNERS` to the approved distribution certificate SHA-256 digests. Staging verifies signatures, package ID, versions and APK bytes. The runner also verifies the previous DMG against the GitHub release asset digest, verifies its signed app and compares its CDHash. These installation artifacts stay on the runner.

Each endpoint's tester records the normal product session separately on the protected runner. Obtain the Mac CDHash from the installed signed app and the Android SHA-256 from the installed base APK after comparing its signing certificate to the distribution certificate. Use the concrete versions and builds of the release candidate and supported baseline. For each route and version pair, send a fresh test file. Record the authenticated identity on each endpoint, the negotiated suite, the actual file transfer UUID, the sender's verified completion receipt and an independent readback from the receiver's Downloads. For WebRTC, exercise mismatch, bilateral confirmation, remembering, restarting both apps and reconnecting without another pairing request.

The stable feed uses `mac-android-interop-macos.json` and `mac-android-interop-android.json`. Each contains `schemaVersion` (1), `platform` (`macos` or `android`), `candidate`, `previous` and `runs`. Each build records its `version`, `build` and `image` as strings. Each run records the following fields.

| Fields | Source |
| --- | --- |
| `transfer`, `transport`, `localImage`, `peerImage` | Canonical transfer UUID, observed P2P or WebRTC route (`p2p` or `webrtc`) and the image identifiers of the installed pair. |
| `localIdentity`, `peerIdentity`, `suite` | Digests of the authenticated signing identities and the exact negotiated PQC suite. Use the same redaction for the two ends. |
| `direction`, `bytes`, `sha256` | On send, the original file; on receive, the saved file read back from disk. Direction is `send` or `receive`. |
| `ackBytes`, `ackSha256` (sender only) | Size and digest verified against the remote completion ACK for this transfer and authenticated session. |

The protected runner is responsible for the provenance of the two captures. The validator checks their consistency, required version combinations, exact candidate identity and published Mac baseline. It does not operate the devices. Keep connection codes, six-digit comparisons, file contents and keys out of the evidence files.

The evidence and publication workflows read back the GitHub environment configuration both
before entering the protected job and after approval. Their explicit `single-maintainer`
policy requires `billlza` (GitHub user ID `149552943`) as the only reviewer and permits that
maintainer to approve a run they initiated. This is owner approval, not independent review.
The release owner authorized this policy on 2026-09-13 for `release-real-device-evidence`
and `macos-production-release`. Other environments retain the independent-review policy.
Missing environments, missing or unexpected reviewers, administrator bypass, and unrestricted
deployment policies all fail closed. Configure protected branches before enabling deployment;
GitHub permits all branches under a protected-branches policy if no branch protection exists.
Self-approval does not waive candidate identity, signing, notarization, provenance, or any
physical acceptance requirement.

The local notice-panel and local WebRTC probes are diagnostics. They are not separate release
artifacts and cannot replace notice/approval evidence from the normal P2P/WebRTC product session.

This gate runs the Rust CLI operator check-surface coverage threshold
(`>=88%`), the Mac/iOS connectivity matrix check, real-device performance
checks for P2P remote and file transfer, and a `leaks` scan against the
launched app process. The 88% threshold is an
operator check-surface gate, not Rust line or branch coverage.

Useful manual size and payload check:

```bash
du -sh \
  "dist/SkyBridge Compass Pro.app" \
  "dist/SkyBridge Compass Pro.app/Contents/MacOS/SkyBridgeCompassApp" \
  "dist/SkyBridge Compass Pro.app/Contents/Frameworks/WebRTC.framework" \
  "dist/SkyBridge Compass Pro.app/Contents/Resources/SkyBridgeCompassApp_SkyBridgeCompassApp.bundle" \
  "dist/SkyBridgeCompassPro-1.0.2.dmg"
```

Expected scale from the 2026-05-12 known-good package:

```text
175M  dist/SkyBridge Compass Pro.app
113M  dist/SkyBridge Compass Pro.app/Contents/MacOS/SkyBridgeCompassApp
26M   dist/SkyBridge Compass Pro.app/Contents/Frameworks/WebRTC.framework
14M   dist/SkyBridge Compass Pro.app/Contents/Resources/SkyBridgeCompassApp_SkyBridgeCompassApp.bundle
68M   dist/SkyBridgeCompassPro-1.0.2.dmg
```

Size is a smell, not the contract. The contract is the build source metadata,
the linked/present WebRTC framework, the app resource bundle, the embedded TCC
keys, signing validity, notarization/stapling, and launch smoke.

## Update Discovery Contract

The in-app Check for Updates flow is backed by a GitHub Releases manifest, not
a placeholder alert. Release builds must point
`SKYBRIDGE_UPDATE_MANIFEST_URL` at the manifest in the explicitly marked Latest
immutable macOS Release:

```text
https://github.com/billlza/Skybridge-Compass/releases/latest/download/macos-stable.json
```

The manifest must be signed with Ed25519. The app verifies the detached
signature with the public keys in
`SKYBRIDGE_UPDATE_MANIFEST_ED25519_PUBLIC_KEYS` before comparing versions or
opening the DMG URL. Unsigned manifests, untrusted key ids, insecure URLs,
non-Developer-ID distributions, and packages not marked notarized are rejected
fail-closed.

The signing private key must live outside the repository, for example in a
release keychain item or a GitHub/self-hosted-runner secret. Do not commit the
private key. The release readiness script also rejects update metadata that is
not a GitHub Releases HTTPS asset or that lacks trusted public-key material.

Operational publishing details live in
[`Docs/ops/macos-update-management.md`](macos-update-management.md).
The supported publisher requires a pre-pushed
`macos-v<semver>-build-<build>` tag bound to the exact source SHA, publishes the
DMG, signed manifest, and public-redacted evidence archive together from a
verified draft, and verifies GitHub release and per-asset attestations after the
single publication transition. It never mutates the legacy `stable` Release or
replaces an asset. Existing clients that still use the legacy stable URL require
an explicit bridge-update or manual-upgrade plan before that manifest expires.

## P2P Identity Drift Gate

P2P release fixes must survive device metadata drift after iOS/macOS updates,
Xcode updates, reboot, and transport changes between Wi-Fi and wired device
tunnels. Treat OS/app version, Bonjour instance text, display labels, and
transport as mutable metadata. They must not become the protocol identity used
for strict PQC trust or KEM bootstrap.

For Mac-side P2P/file-transfer fixes, the release is not accepted until the
signed, notarized DMG has passed the real-device CLI with a Mac-initiated
reconnect transfer:

```bash
SKYBRIDGE_SMOKE_MAC_DMG_PATH="$HOME/Desktop/SkyBridgeCompassPro-1.0.2.dmg" \
SKYBRIDGE_SMOKE_USER_REALISTIC=1 \
SKYBRIDGE_SMOKE_MAC_HOST_MODE=signed-app \
SKYBRIDGE_SMOKE_REQUIRE_MAC_INITIATED_RECONNECT=1 \
SKYBRIDGE_SMOKE_EXPECT_TARGET_SUITE="X-Wing" \
cargo run --manifest-path rust/Cargo.toml -p skybridge -- \
  smoke suite \
  --profile real-device-file-transfer \
  --real-device-id <iOS CoreDevice UDID> \
  --timeout-seconds 1200
```

Required proof markers:

- Mac status log contains `mac-reconnect connect-start`, `mac-reconnect
  connected`, and `mac-reconnect outbound-complete`.
- iOS status log contains `mac-reconnect inbound-complete`.
- Final status contains `success`, `suite=X-Wing`, and `macReconnect=1`.
- If Mac discovery reports `deviceId=- unique=bonjour:...`, strict PQC must
  still recover the trusted KEM record through alias repair. A fallback to
  Classic is a release-blocking regression, even if the transfer path appears
  to connect.

### Classic File-Transfer Session Freshness

Mac-initiated reconnect can leave two valid-looking session sources for the
same iPhone: an older inbound classic-transfer snapshot and the fresh live P2P
connection that just completed X-Wing. File-transfer metadata and receipt HMAC
must be derived from the freshest matching authenticated source. A stale
snapshot must not override a live connection for the same identity and
endpoint.

Regression signature:

- macOS status stops at `mac-reconnect connected` and then fails with
  `receipt_wait_auth_failed`.
- System log shows a tiny TCP transfer, usually metadata out and a failure
  receipt in, rather than full file bytes.
- iOS status remains at `mac-reconnect wait-inbound` and never reaches
  `mac-reconnect inbound-complete`.

The real-device CLI gate above is the authoritative check. Unit coverage must
also keep
`FileTransferManagerSecurityTests.testClassicTransferSessionSourceResolutionPrefersFreshLiveConnectionOverOlderSnapshot`
passing so future route/session refactors do not reintroduce stale-key
selection.

### Mac-Initiated Reconnect Route Binding

Mac reconnect must not treat `host:`, `peer:`, Bonjour names, display names, or
version-decorated labels as stable peer identity. Those values are route hints
only. After the control channel authenticates, the fresh live P2P connection
must publish a classic-transfer session snapshot whose aliases include:

- the authenticated pairing-identity `deviceId`;
- the normalized handshake peer id;
- the Bonjour/endpoint aliases used to dial the target;
- the resolved host/IP currently backing the NWConnection;
- the advertised `fileTransferPort`.

The real-device CLI must log `mac-reconnect outbound-route-probe` before the
Mac reconnect transfer. `mac-reconnect outbound-route-probe missing` followed
by `No Authenticated Route for Target Peer` means the control channel connected
before the authenticated file-transfer route became visible, or the reconnect
target only carried a mutable Bonjour/display alias such as
`bonjour:iPhone@local.`. Route resolution must wait briefly for the fresh route
and then prefer stable authenticated aliases, falling back to the verified
target display name only after alias matching misses. If the first route is
`presence:inbound`, the CLI must fail fast because that means the Mac is about
to replay an old inbound route instead of the fresh authenticated reconnect
session. Keep
`FileTransferManagerSecurityTests.testClassicTransferCandidateForReconnectConnectionCarriesStableIdentityAndResolvedEndpoint`
and
`FileTransferRouteResolutionTests.testActivePeerRoutesPreferAuthenticatedSessionOverInboundPresenceForReconnect`
and
`FileTransferRouteResolutionTests.testResolveActivePeerRoutesFallsBackToPreferredNameWhenReconnectUsesBonjourAlias`
passing.

### Notarization Stapler Reliability

Apple notarization can return `Accepted` while `xcrun stapler staple` times out
against CloudKit. Treat that as an infrastructure retry case, not as a license
to ship an unstapled artifact. `Scripts/notarytool_helpers.sh` retries stapling
before failing; after any retry, independently validate both artifacts:

```bash
xcrun stapler validate "dist/SkyBridge Compass Pro.app"
xcrun stapler validate "dist/SkyBridgeCompassPro-1.0.2.dmg"
```

## Do Not

- Do not publish a bundle copied from `SkyBridgeCompassMac.app`.
- Do not treat a present `WebRTC.framework` alone as proof that WebRTC is
  working; the executable and app resource bundle must also be the correct
  runtime.
- Do not edit only the installed app in `/Applications`.
- Do not patch only the outer `Contents/Info.plist` for TCC keys.
- Do not replace the icon from screenshots, Finder thumbnails, cached icons, or
  old DMG staging output.
- Do not remove `SkyBridgeCompassApp_SkyBridgeCompassApp.bundle` to make the app
  smaller.
