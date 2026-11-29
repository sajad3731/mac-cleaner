# Mac Cleaner

[![CI](https://github.com/sajad3731/mac-cleaner/actions/workflows/ci.yml/badge.svg)](https://github.com/sajad3731/mac-cleaner/actions/workflows/ci.yml) [![License: MIT](https://img.shields.io/badge/License-MIT-blue.svg)](LICENSE) [![Release](https://img.shields.io/github/v/release/sajad3731/mac-cleaner)](https://github.com/sajad3731/mac-cleaner/releases/latest)

An offline macOS 26 (Tahoe) system cleaner, app manager, and maintenance tool built with Swift 6, SwiftUI Liquid Glass, ServiceManagement, and XPC. The only feature that uses the network, App Updater, is off until you turn it on.

Sections:

1. **Cleanup**: Scan and remove user and system caches, logs, developer/Xcode artifacts, Mail downloads, old installers, and Trash.
2. **Uninstaller**: Discover installed third-party and Mac App Store applications, inspect their associated leftover files with confidence scoring, and move selected apps and leftovers safely to the Trash.
3. **App Updater**: Find newer versions of your apps from their developers' Sparkle feeds, the Mac App Store, and Homebrew casks. Off until **Settings → Network → Check for app updates online** is turned on.
4. **Trash Bins**: Show your Trash and the Trash of each mounted drive with item counts and sizes, and permanently delete all of a bin or only the items you pick.
5. **Login Items**: List the apps that open at login (System Settings → Login Items → Open at Login) and remove them from that list. Apps are not deleted.
6. **Background Items**: List third-party launch agents and daemons grouped by app, turn them off or on, and move their launch files to the Trash. Items whose program no longer exists are flagged as broken.
7. **App Permissions**: List what third-party apps were allowed or denied in Privacy & Security (Camera, Microphone, Screen Recording, Accessibility, Full Disk Access, Automation, folders, and more), and reset selected permissions so the app has to ask again.
8. **Malware Finder**: Offline scan of launch agents and daemons, login items, apps, Downloads, root helper tools, authorization plug-ins, legacy StartupItems, and cron jobs, using Apple's on-disk XProtect signatures, a built-in list of known adware and unwanted programs, and code-signing checks. Flagged items move to the Trash. It does not replace a full antivirus.
9. **Privacy**: Remove browsing history, cookies, and form history of Safari, Chrome, Edge, Brave, Arc, Vivaldi, Opera, Chromium, and Firefox, plus macOS recent items and download history. Bookmarks and saved passwords are never touched.
10. **Maintenance**: Run fixed system tasks: flush the DNS cache, free up RAM (`purge`), rebuild Launch Services, reset Quick Look and font caches, thin local Time Machine snapshots, verify the startup disk, and reindex Spotlight.
11. **Performance**: Live memory (used, app, wired, compressed, cached, swap, pressure), CPU load, and uptime, with the heaviest processes by CPU or memory and Quit / Force Quit for your own apps and processes.

## Requirements

- macOS 26 (Tahoe) or later (Universal: Apple silicon `arm64` and Intel `x86_64`)
- Xcode 26+ (for `xcodebuild`) or Swift 6.3+ Command Line Tools (only to build from source)

## Install

1. Download `Mac Cleaner-<version>.dmg` from the [latest release](https://github.com/sajad3731/mac-cleaner/releases/latest).
2. Open the DMG and drag **Mac Cleaner** into **Applications**.
3. The release build is not notarized yet, so macOS blocks the first launch. Right-click the app, choose **Open**, then confirm. Or remove the quarantine flag once:

   ```bash
   xattr -dr com.apple.quarantine "/Applications/Mac Cleaner.app"
   ```

4. Optional: approve the privileged helper and grant Full Disk Access for system-wide cleanup. See [Installing & Approving the Privileged Helper](#installing--approving-the-privileged-helper) and [Granting Full Disk Access](#granting-full-disk-access).

To build from source instead, see [Building & Testing](#building--testing).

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

Also run the read-only live checks against this Mac (scans every category, inventories installed apps, finds leftovers, lists launchd jobs and login items, and dry-runs Cleanup, Uninstaller, and Background Items removal; any mutating call fails the test):

```bash
MACCLEANER_LIVE_SMOKE=1 ./Scripts/run-tests.sh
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
> - System-level Cleanup categories (`System Caches`, `System Logs`) stay locked in ad-hoc builds because registering the privileged helper requires an Apple Developer signing identity. The Uninstaller still removes root-owned apps and leftovers: macOS asks for an administrator password once per uninstall instead.

## Signing Configuration

By default, builds use ad-hoc signing (`CODE_SIGN_IDENTITY = -`) so the project compiles and runs locally without an Apple Developer account. In ad-hoc mode, user-level Cleanup and Uninstaller features work normally and system-level cleanup stays locked. Root-owned uninstaller items (for example an app installed by a `.pkg` as `root:admin`, its LaunchDaemons and `/Library/Application Support` folders) go through one administrator authorization (`osascript … with administrator privileges`) per uninstall.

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

### How the Uninstaller removes root-owned items

1. It quits the app, boots its launch agents out of your GUI domain, and stops its user-owned background processes.
2. It sends every root-level step in one batch: boot out LaunchDaemons, stop root-owned processes that run from the items being removed, move root-owned items to your Trash (re-owned to you so emptying the Trash needs no password), and forget package receipts. With the helper installed and every step supported by it, no password is asked; otherwise macOS asks for an administrator password once.
3. It moves your user-owned items to the Trash. A failure on one item never blocks the others; the results screen lists every failure with its reason, and **Done** reloads the list from disk.

Besides bundle-ID matches, the Uninstaller finds vendor files stored under other names (for example Logi Options+ in `/Library/Application Support/Logitech.localized` and `/Library/Application Support/Logi`) from the `Program` paths of the app's launchd jobs, vendor folders named after the bundle ID's vendor, and bundles in the Applications folders signed by the same team. Folders named like the app are checked by default; other vendor items, including other apps from the same developer, are listed unchecked.

## Granting Full Disk Access

Full Disk Access lets Mac Cleaner inspect TCC-protected user folders (such as Mail Downloads, Safari, and sandboxed app Containers).

1. Open **System Settings → Privacy & Security → Full Disk Access** (or click **Open System Settings** on the onboarding sheet).
2. Enable **Mac Cleaner**.

Mac Cleaner continues operating normally without Full Disk Access and marks inaccessible categories as locked.

## Trash Bins

Trash Bins lists `~/.Trash` and `/Volumes/<drive>/.Trashes/<uid>` for every writable mounted drive. Deleting goes through the same path checks and audit log as Cleanup and cannot be undone. Reading `~/.Trash` needs Full Disk Access; without it the bin is shown as locked.

## Login Items & Background Items

- **Login Items** reads and edits the Open at Login list through System Events. On first use macOS asks to allow Mac Cleaner to control System Events; if that is declined, allow it in **System Settings → Privacy & Security → Automation**.
- **Background Items** lists the plists in `~/Library/LaunchAgents`, `/Library/LaunchAgents`, and `/Library/LaunchDaemons` (Apple's `com.apple.*` jobs are skipped), with each job's enabled and running state from `launchctl`.
- **Turning a job off** writes launchd's persistent override (`launchctl disable`) and boots the job out, so it stays off after a restart and can be turned back on. Agents change in your own `gui/<uid>` domain without a password; daemons live in the `system` domain, so macOS asks for an administrator password.
- **Removing a job** boots it out and moves its plist to the Trash. Root-owned plists and daemons go through one administrator authorization (or the helper, when installed). The app that installed a job may add it back the next time it runs; turn the job off instead to keep it off.

## App Permissions & Privacy

- **App Permissions** reads the user and system TCC databases (`~/Library/Application Support/com.apple.TCC/TCC.db` and `/Library/Application Support/com.apple.TCC/TCC.db`) read-only, so it needs Full Disk Access. Apple's own apps and tools are hidden. **Reset** runs `tccutil reset <service> <bundle ID>`; permissions stored in the system database ask for an administrator password once. Command-line tools listed by path cannot be reset by `tccutil` and link to System Settings instead.
- **Privacy** only deletes these files: Chromium `History`, `Visited Links`, `Top Sites`, `Shortcuts`, and `Cookies`; Firefox `cookies.sqlite` and `formhistory.sqlite` (never `places.sqlite`, which also holds bookmarks); Safari `History.db` and `Cookies.binarycookies`; the Recent Documents, Applications, Servers, and Hosts lists; and `com.apple.LaunchServices.QuarantineEventsV2`. A browser's items are skipped while it is running. Nothing is selected by default. Safari's history files are the only exception to the `~/Library/Safari` deny rule, through a dedicated path-check context.

## Malware Finder

- **Offline only.** No file, hash, or name leaves the Mac. Signature checks run with network access disabled.
- **XProtect:** reads Apple's legacy signature file (`/Library/Apple/System/Library/CoreServices/XProtect.bundle/Contents/Resources/XProtect.plist`), which macOS keeps updated, and matches its SHA-1 identities and byte patterns (including `??` and `*` wildcards) with Match / MatchAll / MatchAny logic. Rule shapes it cannot read are skipped, never treated as matches. Byte rules run on code that is not signed by an identified developer and on everything in Downloads; notarized code was already scanned by Apple. The YARA rules in the same bundle need a YARA engine and are not used.
- **Heuristics:** launch jobs that use an Apple name but run non-Apple code, run scripts (`sh -c`, `osascript`, `curl`), run programs from hidden or temporary folders, or run programs that are unsigned, ad-hoc signed, or signed by an unknown certificate; broken signatures; root helpers without a Developer ID; authorization plug-ins; StartupItems; cron jobs. Homebrew, MacPorts, Nix, and common developer folders (`~/.local`, `~/.nvm`, `~/.cargo`, and others) are rated low risk.
- **Speed:** resources are never hashed, and main executables over 64 MB are checked for certificate and structure only; macOS hashes them itself at launch.
- **Removing:** launch jobs are booted out and their plists, apps, and files go to the Trash (root-owned items with one administrator authorization), so a false positive can be put back. Findings can be ignored; cron jobs and authorization plug-ins are reported for removal by hand.

## App Updater

- **Opt-in network.** Nothing is contacted until **Check for app updates online** is on (Settings → Network, or the button in the section). Requests use an ephemeral session (no cookies or cache) with a generic `MacCleaner-UpdateCheck/1.0` user agent.
- **Sparkle:** reads each app's `SUFeedURL` (https only), skips channel (beta) items and items whose `sparkle:minimumSystemVersion` is newer than this macOS, and compares `sparkle:version` with `CFBundleVersion` the way Sparkle does. **Open App** launches the app so its own updater installs the signed update; Mac Cleaner never installs updates itself.
- **App Store:** looks each App Store app up by bundle ID at `itunes.apple.com/lookup` for this Mac's region, then the US store, and opens the app's App Store page.
- **Homebrew:** runs `brew outdated --cask --greedy` and `brew info --cask --installed` with `HOMEBREW_NO_AUTO_UPDATE=1`, maps casks to apps by bundle name, ignores pinned casks, and trusts the app's own version when it updated itself past Homebrew's record. **Copy Command** copies `brew upgrade --cask <token>`.
- Apps with none of these sources are counted as unchecked.

## Maintenance & Performance

- Every maintenance task is a fixed command list with absolute tool paths; nothing typed by the user reaches a shell. Tasks that need root (Flush DNS Cache, Free Up RAM, Thin Time Machine Snapshots, Reindex Spotlight) run in one administrator-authorized script, so macOS asks for the password once per run. Each task's last output lines are shown in the results, and the last successful run date is remembered.
- Rebuild Launch Services runs `lsregister -r -f -all local,system,user` and `lsregister -gc`; it never deletes the database. Verify Startup Disk runs `diskutil verifyVolume /`, which is read-only.
- Performance samples every two seconds while the section is visible. Memory follows Activity Monitor's "Memory Used" (app memory + wired + compressed). Only your own processes are listed; macOS processes and those that keep the session running (Finder, Dock, WindowServer, loginwindow, and others) cannot be quit from here.

## Dry-Run Mode & Audit Logs

Launch Mac Cleaner with `-dryRun YES` to run the full scan → review → confirm → act pipeline without deleting or moving any files:

```bash
"./build/Mac Cleaner.app/Contents/MacOS/MacCleaner" -dryRun YES
```

Every action in every section (deleted, trashed, turned off or on, skipped with reason, or dry-run) is written to:

```text
~/Library/Logs/MacCleaner/<ISO-8601 timestamp>.log
```

## Keyboard Shortcuts

- `⌘R`: Scan (Cleanup) / Refresh (all other sections)
- `⌘⌫`: Clean, Empty, Uninstall, Remove, or Reset selection (asks for confirmation first)
- `⌘F`: Search installed applications (Uninstaller)
- `⌘,`: Open Settings

## Contributing & License

See [CONTRIBUTING.md](CONTRIBUTING.md) and [SECURITY.md](SECURITY.md). Released under the [MIT License](LICENSE).
