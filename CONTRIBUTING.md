# Contributing

Thanks for helping improve Mac Cleaner.

## Setup

Requirements: macOS 26 (Tahoe) and Xcode 26+ or Swift 6.3+ Command Line Tools. See [Building & Testing](README.md#building--testing).

```bash
./Scripts/run-tests.sh
./Scripts/build-app.sh release universal
```

## Pull requests

1. Fork the repo and branch from `main`.
2. Keep each pull request to one change. Add or update tests in `Packages/MacCleanerCore` for core logic.
3. Run `./Scripts/run-tests.sh` and make sure it passes.
4. Anything that deletes or moves files must honor dry-run mode and write to the audit log.
5. Never commit `Config/Signing.xcconfig`, certificates, or keys.

## Bugs and ideas

Open an issue using the templates. For security problems, follow [SECURITY.md](SECURITY.md) instead.
