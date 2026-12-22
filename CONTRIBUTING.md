# Contributing

## Prerequisites

- macOS with Xcode that includes Swift 6.2 or later and an iOS Simulator
- Python 3.9 or later

## Verify a change

```sh
scripts/verify.sh
```

This is what CI runs. It builds and tests the package, checks the public API and `API.md`, and
builds the example apps and device tests.

- Testing conventions and device tests: [TESTING.md](TESTING.md)
- Release steps: [publishing.md](publishing.md)

Commit messages and pull request titles follow Conventional Commits.
