# Mac Cleaner

A minimal, offline macOS 26 (Tahoe) system cleaner and app uninstaller built with Swift 6, SwiftUI Liquid Glass, ServiceManagement, and XPC.

Mac Cleaner performs exactly two jobs:

1. **Cleanup**: Scan and remove user and system caches, logs, developer/Xcode artifacts, Mail downloads, old installers, and Trash.
2. **Uninstaller**: Discover installed third-party and Mac App Store applications, inspect their associated leftover files with confidence scoring, and move selected apps and leftovers safely to the Trash.

## Requirements

- macOS 26 (Tahoe) or later (Universal: Apple silicon `arm64` and Intel `x86_64`)
- Xcode 26+ (for `xcodebuild`) or Swift 6.3+ Command Line Tools

## Building & Testing

### Option A: Using Xcode (`xcodebuild`)

```bash
xcodebuild -scheme MacCleaner -configuration Release build
```

Build Release, run the `MacCleanerCoreTests` tests, and verify the produced bundle (compiled `Assets.car` app icon, compiled string catalog, universal binaries, embedded helper `__TEXT,__info_plist`, helper entitlements and hardened runtime after `CodeSignOnCopy`, embedded LaunchDaemon plist, strict signature, matching Team IDs):

```bash
./Scripts/verify-xcode-build.sh
```

The same bundle checks run against a Command Line Tools build with `./Scripts/verify-xcode-build.sh --app "build/Mac Cleaner.app"` (Xcode-only checks such as `Assets.car` are skipped).

### Option B: Using Swift Command Line Tools (No Xcode.app or Apple Account Required)

Run all Swift Testing unit tests:

```bash
./Scripts/run-tests.sh
```

Build a universal `Mac Cleaner.app` bundle (`arm64` + `x86_64`) in `build/Mac Cleaner.app`:

```bash
./Scripts/build-app.sh release universal
```

Package an ad-hoc signed universal DMG (`build/Mac Cleaner-<version>.dmg`) containing `Mac Cleaner.app` and an `Applications` symlink (no Developer ID signing or notarization):

```bash
./Scripts/package-dmg.sh
```

> **Note on ad-hoc signed DMG / app builds:**
> - On first launch, macOS Gatekeeper blocks double-clicking an ad-hoc signed app that is not notarized; open it with **right-click (Control-click) → Open** (or allow it in **System Settings → Privacy & Security**).
> - System-level Cleanup categories (`System Caches`, `System Logs`) and root-owned Uninstaller leftovers stay locked in ad-hoc builds because registering the privileged helper requires an Apple Developer signing identity.

## Signing Configuration

By default, builds use ad-hoc signing (`CODE_SIGN_IDENTITY = -`) so the project compiles and runs locally without an Apple Developer account. In ad-hoc mode, user-level Cleanup and Uninstaller features work normally while system-level cleanup and root-owned uninstaller items remain locked.

To sign with your Apple Development or Developer ID certificate (required for `SMAppService.daemon` and XPC code signing verification):

1. Copy the template config:
   ```bash
   cp Config/Signing.example.xcconfig Config/Signing.xcconfig
   ```
2. Edit `Config/Signing.xcconfig` (gitignored) with your Team ID and signing identity, for local testing:
   ```text
   CODE_SIGN_STYLE = Automatic
   DEVELOPMENT_TEAM = YOURTEAMID
   CODE_SIGN_IDENTITY = Apple Development
   ```
   or for distribution:
   ```text
   CODE_SIGN_STYLE = Manual
   DEVELOPMENT_TEAM = YOURTEAMID
   CODE_SIGN_IDENTITY = Developer ID Application
   ```
3. Rebuild the project.

The scripts resolve `CODE_SIGN_IDENTITY` (or a `SIGNING_IDENTITY` environment variable) to exactly one valid keychain certificate and sign by its SHA-1 hash; they stop with a list of candidates when the identity is missing or ambiguous. After signing, they check that the app and the helper share one Team ID, which the helper's XPC code signing requirement depends on.

## Notarized Release (Developer ID)

With a `Developer ID Application` identity configured:

1. Store notary credentials in the keychain once (uses an app-specific password):
   ```bash
   xcrun notarytool store-credentials MacCleanerNotary --apple-id <apple-id> --team-id <team-id>
   ```
2. Build, sign, notarize, and staple:
   ```bash
   ./Scripts/notarize.sh
   ```

The script signs the app and helper with hardened runtime and a secure timestamp, notarizes and staples `build/Mac Cleaner.app`, packages it into a signed `build/Mac Cleaner-<version>.dmg`, notarizes and staples the DMG, and checks that Gatekeeper accepts the app, the DMG, and the app inside the mounted DMG as notarized Developer ID content. On a rejected submission it prints the notary log. Set `NOTARY_PROFILE` to use a different keychain profile name.

## Installing & Approving the Privileged Helper

Mac Cleaner never registers its privileged helper at launch. The helper (`com.sajad.MacCleaner.Helper`) is only requested when you explicitly enable a system-level cleanup category, uninstall an app with root-owned leftovers, or click **Install** in **Settings → System Cleanup Helper**.

If macOS displays **Needs approval**:

1. Open **Settings** (`⌘,`) in Mac Cleaner or click **Approve…**.
2. In **System Settings → General → Login Items & Extensions**, enable **Mac Cleaner**.

You can unregister the helper at any time from **Settings → System Cleanup Helper → Uninstall**.

## Granting Full Disk Access

Full Disk Access lets Mac Cleaner inspect TCC-protected user folders (such as Mail Downloads, Safari, and sandboxed app Containers).

1. Open **System Settings → Privacy & Security → Full Disk Access** (or click **Open System Settings** on the onboarding sheet).
2. Enable **Mac Cleaner**.

Mac Cleaner continues operating normally without Full Disk Access and marks inaccessible categories as locked.

## Dry-Run Mode & Audit Logs

Launch Mac Cleaner with `-dryRun YES` to run the full scan → review → confirm → act pipeline without deleting or moving any files:

```bash
"./build/Mac Cleaner.app/Contents/MacOS/MacCleaner" -dryRun YES
```

Every Cleanup and Uninstaller action (deleted, trashed, skipped with reason, or dry-run) is written to:

```text
~/Library/Logs/MacCleaner/<ISO-8601 timestamp>.log
```

## Keyboard Shortcuts

- `⌘R`: Scan (Cleanup) / Refresh inventory (Uninstaller)
- `⌘⌫`: Clean or Uninstall selection (opens confirmation sheet)
- `⌘F`: Search installed applications (Uninstaller)
- `⌘,`: Open Settings
