# Build prompt: Mac Cleaner (macOS cleaner + uninstaller)

Paste the preamble, then everything from **Prompt** down, into a new Antigravity
agent whose workspace is `~/Projects/Mac Cleaner` (empty except this file).

---

## Preamble for Antigravity

```
Work in planning mode. First produce an implementation plan artifact
(architecture, targets, file layout, milestones, test plan) and stop for my
approval. After I approve, implement it milestone by milestone; at the end of
each milestone build with xcodebuild, run the unit tests, and give me a short
walkthrough artifact of what changed and how I can try it. Respect the
"Hard limits" section at all times, including while testing.
```

---

## Prompt

You are a senior macOS engineer (Swift 6, SwiftUI, AppKit interop,
ServiceManagement, XPC, file system internals) and a product designer who knows
the macOS 26 Human Interface Guidelines and the Liquid Glass design language.
Build a new macOS app from scratch: a minimal, safe alternative to CleanMyMac
that does exactly two jobs and nothing else:

1. **Cleanup**: find and remove system and user caches, logs, and junk files.
2. **Uninstaller**: fully uninstall any apps the user selects, including their
   leftover files.

No malware scanning, no "optimization", no RAM freeing, no maintenance scripts,
no shredder, no ads or upsell. Fewer features done well and safely beats
breadth.

### Platform and stack

- macOS 26 (Tahoe) minimum deployment target. Apple silicon and Intel
  (universal build).
- Xcode project, Swift 6 language mode with strict concurrency, SwiftUI first.
  AppKit only where SwiftUI has no API.
- No third-party dependencies.
- **Not sandboxed** (App Sandbox off; it cannot work sandboxed). Hardened
  Runtime on. Not for the Mac App Store.
- Signing: Apple Development / Developer ID identity read from an
  uncommitted `Signing.xcconfig` (commit a `Signing.example.xcconfig`).
- App display name "Mac Cleaner"; code identifiers (targets, scheme, module, folders) `MacCleaner`.
- Bundle ID prefix `com.sajad.MacCleaner` (helper: `com.sajad.MacCleaner.Helper`).
- String Catalog (`Localizable.xcstrings`) for all user-facing text.

### Design: minimal, latest Apple design system

- Use the macOS 26 Liquid Glass APIs natively: standard `NavigationSplitView`
  sidebar and toolbar (which get glass automatically), `.glassEffect()`,
  `GlassEffectContainer`, `.buttonStyle(.glass)` and `.buttonStyle(.glassProminent)`
  for the primary action. No custom window chrome, no custom colors beyond the
  system accent, no gradients or illustrations.
- SF Symbols only (latest version), with symbol effects where meaningful
  (e.g. `.symbolEffect(.pulse)` while scanning, `.contentTransition(.numericText())`
  for changing sizes).
- Must look right in light, dark, and tinted/clear appearance, and with
  Reduce Transparency and Reduce Motion on. Full VoiceOver labels; full
  keyboard navigation; standard shortcuts (⌘R scan, ⌘⌫ clean/uninstall
  selection, ⌘F search, ⌘, settings).
- Sizes always via `.formatted(.byteCount(style: .file))`.

**Main window** (one window, `NavigationSplitView`):

- Sidebar: `Cleanup`, `Uninstaller`. Nothing else.
- **Cleanup**: empty state is a centered large Scan button with the volume's free
  space under it. During scan: live progress per category, cancellable. Result:
  a list grouped by category (each row: SF Symbol, name, one-line explanation,
  size, checkbox), expandable to individual items (path, size, last modified,
  checkbox). Bottom glass bar: "N GB selected" and a prominent **Clean** button.
  Clean shows a confirmation sheet summarizing what goes where (permanent vs
  Trash), then a result view with freed space and any skipped items with reasons.
- **Uninstaller**: searchable list of installed apps (icon, name, version, size,
  last used), multi-select with checkboxes, sort by name/size/last used. Selecting
  apps shows their leftovers in a detail pane as a tree with a checkbox per item
  and a confidence badge. Bottom glass bar: total size and a prominent
  **Uninstall** button. Dragging an `.app` onto the window or the menu bar
  icon selects it for uninstall.

**Menu bar** (`MenuBarExtra`, `.menuBarExtraStyle(.window)`), compact glass panel:

- Startup disk free space (`volumeAvailableCapacityForImportantUsageKey`) with a
  small capacity bar.
- Junk found by the last scan and when it ran; **Scan** and **Clean** buttons
  (Clean opens the main window's confirmation, never cleans silently from the menu).
- "Uninstall an app…" (opens the Uninstaller), "Open Mac Cleaner", "Settings…", "Quit".
- Menu bar icon: SF Symbol, template style.

**Settings** (`Settings` scene, one small pane):

- Launch at login (`SMAppService.mainApp`).
- Show Dock icon (switch activation policy between `.regular` and `.accessory`;
  the menu bar extra is always present).
- Skip caches of running apps (default on).
- Log age threshold (default 7 days) and old-installer age threshold
  (default 30 days).
- Exclusion list (paths and bundle IDs, add/remove).
- System cleanup helper status: Installed / Needs approval / Not installed, with
  the matching button.

### Permissions onboarding

- **Full Disk Access**: needed to read protected folders (Containers, Mail,
  Safari). Detect it by trying to read a TCC-protected path
  (e.g. `~/Library/Safari/Bookmarks.plist` or `~/Library/Containers/com.apple.stocks`).
  If missing, show a one-time sheet with a button that opens
  `x-apple.systempreferences:com.apple.preference.security?Privacy_AllFiles`,
  and re-check when the app becomes active. The app must still work without it
  and mark the categories it could not read.
- **Privileged helper** (for root-level paths): see below. Ask for it only when
  the user first enables a system category or uninstalls an app with root-owned
  files, never at launch.

### Privileged helper

- A separate command-line target installed with
  `SMAppService.daemon(plistName:)`; launchd plist in
  `Contents/Library/LaunchDaemons/`, binary in `Contents/MacOS/`
  (`BundleProgram` key). Handle `.requiresApproval` by calling
  `SMAppService.openSystemSettingsLoginItems()` and explaining why in one line.
  Handle unregister on request (Settings button).
- Communication via `NSXPCConnection` (mach service, `.privileged` option).
  The helper must verify the caller with
  `NSXPCConnection.setCodeSigningRequirement(_:)` (same team ID and app bundle
  ID). The app verifies the helper the same way.
- Narrow, versioned protocol, nothing generic like "run command" or
  "delete any path". Only:
  - `sizeOfItems(paths)`,
  - `removeContents(ofAllowlistedDirectory:)` and `removeItems(paths)` for
    allowlisted roots only,
  - `moveToUserTrash(path, uid)` (moves into `/Users/<user>/.Trash` with a
    unique name and `chown -R` to that user so the user can empty Trash without
    a password),
  - `bootoutLaunchDaemon(plistPath)`, `forgetPackageReceipt(pkgID)`,
  - `version()` (the app reinstalls the helper on mismatch).
- The helper re-validates every path itself (allowlist, no symlink traversal,
  no `..`, resolved real path still under an allowed root) and never trusts the
  app's checks.
- If no signing identity is available (helper cannot register), all root-level
  categories show as locked with a one-line reason; everything else works.

### Cleanup: categories and rules

Scan all categories concurrently (task group, cancellable), sizes via
`URLResourceKey.totalFileAllocatedSizeKey` with prefetched keys, never follow
symlinks during enumeration. Remove the *contents* of cache directories, not the
directories themselves. Default checked state in brackets.

User level (no helper):

| Category | Paths | Default |
|---|---|---|
| User caches | `~/Library/Caches/*` grouped by app (excluding Mac Cleaner itself and running apps when that setting is on) | on |
| User logs | `~/Library/Logs/*` older than the threshold, `~/Library/Logs/DiagnosticReports` | on |
| Temporary caches | `$(getconf DARWIN_USER_CACHE_DIR)` items not modified in 3+ days | off |
| Xcode junk | `~/Library/Developer/Xcode/DerivedData`, `iOS DeviceSupport` (all but the newest per platform), `~/Library/Developer/CoreSimulator/Caches`, unavailable simulators via `xcrun simctl delete unavailable` | on (Archives listed separately, off) |
| Developer caches | npm `~/.npm/_cacache`, pnpm store, Yarn, Gradle `~/.gradle/caches`, CocoaPods, pip, Homebrew (`~/Library/Caches/Homebrew`), Go build cache: only those that exist | on |
| Mail downloads | `~/Library/Containers/com.apple.mail/Data/Library/Mail Downloads` | on |
| Old installers | `.dmg`, `.pkg`, `.zip` installers in `~/Downloads` older than the threshold | off |
| Trash | `~/.Trash` (and the user's trash on mounted volumes) | on |

System level (via helper):

| Category | Paths | Default |
|---|---|---|
| System caches | `/Library/Caches/*` | on |
| System logs | `/Library/Logs/*` older than threshold, `/Library/Logs/DiagnosticReports`, rotated `/private/var/log/*.gz` and `*.bz2`, `/private/var/log/asl/*.asl` | on |

Never touch (hardcoded deny list, enforced in both app and helper):
`/System`, `/usr`, `/bin`, `/sbin`, `/private/var/db`,
`/private/var/vm`, `/private/var/folders/*/*/T` of running sessions,
`~/Library/Keychains`, `~/Library/Mobile Documents`, `~/Library/Mail` (except
Mail Downloads), `~/Library/Messages`, `~/Library/Photos`, any `.photoslibrary`,
iCloud Drive, Time Machine data, app bundles' internals (no language-file
stripping or binary thinning: it breaks code signatures).

Deletion mode: **cache and junk items are deleted permanently** (they regenerate);
the confirmation sheet says so plainly. Trash category empties the Trash.

### Uninstaller: rules

- Inventory: `NSMetadataQuery` for `kMDItemContentType == "com.apple.application-bundle"`
  scoped to `/Applications` and `~/Applications` (recursive), with a direct
  directory scan as fallback when Spotlight is off. Last used from
  `kMDItemLastUsedDate`.
- Exclude Apple system apps: anything on the sealed system volume and any bundle
  satisfying `anchor apple` (check with `SecStaticCode`). Mark App Store apps
  (`Contents/_MASReceipt`) but allow uninstalling them.
- Leftovers, matched by bundle ID first, then by exact app name, then team ID:
  - `~/Library/Application Support/<bundleID|name>`
  - `~/Library/Caches/<bundleID>`, `~/Library/HTTPStorages/<bundleID>`,
    `~/Library/WebKit/<bundleID>`, `~/Library/Cookies/<bundleID>.binarycookies`
  - `~/Library/Preferences/<bundleID>.plist`, `~/Library/Preferences/ByHost/<bundleID>.*.plist`
  - `~/Library/Saved Application State/<bundleID>.savedState`
  - `~/Library/Containers/<bundleID>` and app extension containers whose ID has
    the bundle ID as prefix
  - `~/Library/Group Containers/<teamID>.*` only if no other installed app from
    the same team uses it
  - `~/Library/Logs/<name|bundleID>`
  - `~/Library/LaunchAgents/*<bundleID>*.plist`
  - root (via helper): `/Library/LaunchAgents`, `/Library/LaunchDaemons`,
    `/Library/PrivilegedHelperTools/<bundleID>*`, `/Library/Application Support/<name|bundleID>`,
    package receipts from `pkgutil --pkgs` matching the bundle ID prefix.
- Confidence: bundle ID match = high (checked); name-only or team-only match =
  low (shown, unchecked). Never match on substrings shorter than the full
  bundle ID or full app name.
- Flow per app: if running, ask to quit (`terminate()`, then offer force quit);
  boot out its launch agents (`launchctl bootout gui/<uid> <plist>`) and, via the
  helper, its daemons; then move the app bundle and every checked leftover to
  the Trash (`NSWorkspace.shared.recycle`; for root-owned items, helper
  `moveToUserTrash`); then forget matching package receipts.
- **Uninstalled apps and their leftovers always go to the Trash** (recoverable).
  Result view lists everything moved and anything that failed, with a reason.

### Safety requirements (non-negotiable)

- Scan → review → confirm → act. Nothing is ever deleted without the review
  screen and an explicit confirmation showing the total.
- Every path is standardized and resolved before acting; refuse anything that is
  a symlink pointing outside its category root, contains `..`, or is outside
  the allowlist. Use `lstat`/`O_NOFOLLOW` semantics; re-check right before
  deleting (TOCTOU).
- Skip, never fail the whole run on, files that are locked, in use, or
  permission-denied; report them with a reason.
- Every action (deleted, trashed, skipped + reason) is logged to
  `~/Library/Logs/MacCleaner/<ISO date>.log`; the result view links to it.
- A global **dry-run** mode (launch argument `-dryRun YES`) that runs the full
  flow but only logs what would happen. Used for all development testing.

### Architecture

- `MacCleanerCore` local Swift package (all logic, no UI, unit-testable):
  `PathPolicy` (allow/deny lists, validation), `CleanupRule` +
  `Scanner` (actor), `Cleaner`, `AppInventory`, `LeftoverFinder`,
  `HelperClient`.
- `Shared` target: the XPC protocol and the path policy used by both app and helper.
- `MacCleaner` app target: SwiftUI views and `@Observable` view models.
- `MacCleanerHelper` command-line target.
- Unit tests (Swift Testing) for: path policy (symlink escape, `..`, deny list,
  allowlist edges), rule matching on a fake home directory built in a temp dir,
  leftover matching and confidence (including a fake `.app` with a known
  bundle ID), dry-run output.

### Hard limits for you while building

- Never run the cleaner or uninstaller against my real home folder or system,
  except in dry-run mode. Real deletions only inside temp fixture directories.
- Never run `sudo`, never install the helper yourself, never change system
  settings, TCC, or my login items. I will do those steps.
- Do not delete or modify anything outside `~/Projects/Mac Cleaner`.
- Git is already initialized (branch `main`); you may commit at milestone ends with clear messages. No AI or
  tool attribution anywhere: not in commits, code comments, README, or metadata.
- Do not add analytics, network calls, or update checkers. The app is fully
  offline.

### Milestones

1. Project scaffold (targets, package, xcconfig, String Catalog), main window
   shell, menu bar extra, settings, Liquid Glass styling.
2. Scanner + Cleanup UI with user-level categories, dry-run, logging, tests.
3. Uninstaller: inventory, leftover finder, Trash flow, tests.
4. Privileged helper, XPC, system categories, root-owned leftovers.
5. Polish: accessibility, keyboard shortcuts, empty/error states, README
   (build, sign, install, approve helper, grant Full Disk Access).

Done = `xcodebuild -scheme MacCleaner -configuration Release build` succeeds with
zero warnings, all tests pass, and a dry run of both features on my machine
produces a sensible log.
