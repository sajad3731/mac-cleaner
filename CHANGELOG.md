# Changelog

All notable changes to this project are documented here. The format follows [Keep a Changelog](https://keepachangelog.com/en/1.1.0/).

## [Unreleased]

- Cleanup: Trash is shown as locked when Mac Cleaner has no Full Disk Access, instead of as empty.

## [1.0.2]

- Cleanup: "Skip caches of running apps" now sees every running process. It used to check only about a quarter of them.
- Cleanup: exclusions and the running-app rule are applied again when cleaning, so an app opened after the scan keeps its cache.
- Cleanup: excluding a path inside a cache folder now protects it. Before, the whole folder was still deleted. Path exclusions ignore case and also work below `/private/var`.
- Cleanup: never deletes files on a volume that is mounted inside a folder being cleaned.
- Cleanup: finds the Bun, npx, and Yarn Berry caches. npx and Yarn Berry start unchecked because projects and tools can run from them; so does the Cypress cache.
- Cleanup: protected Apple system caches are also skipped in `/Library/Caches`.
- Cleanup: scanning no longer opens the "install developer tools" dialog on Macs without Xcode, and a hanging `simctl` no longer blocks a scan.
- Uninstaller: uninstalling an app leaves the data of installed apps whose bundle ID extends it (Chrome and Chrome Canary) alone.
- Uninstaller: gives apps up to five seconds to quit, and does not remove an app that is still running after a force quit.
- Uninstaller: moving root-owned items to the Trash no longer changes the owner of hard-linked files.
- Uninstaller: dropping a large app no longer freezes the window.
- App Updater: ignores links in update feeds that are not web addresses.
- Menu bar: the last scan figure goes down after a cleanup.

## [1.0.1]

- App Permissions: entries of apps that are no longer installed now say so, instead of showing a raw `tccutil` error.
- Privacy: cleaning Safari data checks for Full Disk Access first and explains the failure when it is missing.

## [1.0.0]

First public release.

- Cleanup, Uninstaller, App Updater, Trash Bins, Login Items, Background Items, App Permissions, Malware Finder, Privacy, Maintenance, and Performance sections.
- Optional privileged helper for system-wide cleanup.
- Dry-run mode and per-action audit logs.
- Universal build (Apple silicon and Intel). Not notarized yet.
