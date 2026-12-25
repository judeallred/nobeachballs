# Contributing to No Beachballs

Thanks for helping out. A few things to know before you open a pull request.

Contributions are licensed under the [MIT License](LICENSE), the same as the project.

## Development setup

Requires macOS 14+ and Xcode (or the Swift toolchain).

```sh
make test     # unit + integration tests
make run      # build and open "build/No Beachballs.app"
```

Optionally, run `scripts/setup-local-signing.sh` once. It creates a self-signed code-signing
identity in its own keychain, and local builds sign with it from then on. Without it, builds are
ad-hoc signed, so macOS treats every rebuild as a new app and forgets launch-at-login and any
privacy permissions you granted.

## Standards

- Keep `Sources/NoBeachballsCore` free of UI code; policy changes there need unit tests.
- Anything that pauses or deprioritizes a process must be recorded in the throttle ledger, so a
  crash never leaves processes frozen.
- No third-party dependencies without discussion; any that are added must be permissively licensed.

## Releasing

Releases are automatic: every push to `main` that passes CI publishes a GitHub release with a
universal `No Beachballs.app`, versioned as the previous release with the patch number bumped.
To start a new minor or major series, raise `CFBundleShortVersionString` in
`Resources/Info.plist` (say to `0.2.0`); the next release uses it, and patches count up from there.

The Release workflow signs and notarizes the app once the Developer ID secrets listed in
`.github/workflows/release.yml` are set; until then the build is ad-hoc signed.
