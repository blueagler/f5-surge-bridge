# macOS build and release scripts

## Overview

The scripts build one architecture at a time, combine two signed apps into a Universal archive, and prepare public release archives for distribution. Run the commands below from the repository root.

## Interface

| Command | Inputs and output |
| --- | --- |
| `./scripts/build-helpers.sh [arch [out_dir]]` | Builds pinned OpenConnect with static OpenSSL and copies their licenses. `--fingerprint <arch>` prints the native helper cache key. [build-helpers.sh:--fingerprint](./build-helpers.sh) |
| `./scripts/build-app.sh [arch [helpers_dir [app_out]]]` | Compiles the Swift app and Go helper, bundles the executables, bridge and licenses, then signs the app. Defaults to the host architecture and `dist/UWVPN.app`. [build-app.sh:app_out](./build-app.sh) |
| `./scripts/build-universal.sh <archive_dir>` | Reads `UWVPN-macOS-arm64.zip` and `UWVPN-macOS-x86_64.zip` and writes `UWVPN-macOS-universal.zip` beside them. [build-universal.sh:archive_dir](./build-universal.sh) |
| `./scripts/import-signing-keychain.sh` | Imports the CI signing identity into the keychain selected by `UWVPN_KEYCHAIN`, defaulting to `$RUNNER_TEMP/release.keychain-db`. [import-signing-keychain.sh:UWVPN_KEYCHAIN](./import-signing-keychain.sh) |
| `./scripts/notarize-app.sh <archive_dir>` | Uses `UWVPN_NOTARY_PROFILE` in release mode to submit, staple and verify all three archives. [notarize-app.sh:UWVPN_NOTARY_PROFILE](./notarize-app.sh) |

## Invariants

- Native source archives must match their pinned SHA-256. OpenConnect builds with isolated pkg-config lookups. The app build checks all three Mach-O executables for system-only dylibs and compatibility with `LSMinimumSystemVersion`. [build-helpers.sh:fetch_and_verify](./build-helpers.sh) · [build-helpers.sh:PKG_CONFIG_LIBDIR](./build-helpers.sh) · [build-app.sh:binary_minimum](./build-app.sh)
- The app and Swift fixtures use the same recursive source enumeration. Fixtures pass relative paths for the app entry point and any substituted implementation. Source paths are carried in an argument array. [swift-sources.zsh](./swift-sources.zsh)
- Ad-hoc builds record the Git revision and dirty state. A release requires a clean checkout, a matching `vMAJOR.MINOR.PATCH` tag, a positive build number and a Developer ID Application identity. Release signatures require a timestamp and hardened runtime. [build-common.zsh:uwvpn_mode](./build-common.zsh) · [build-common.zsh:uwvpn_write_metadata](./build-common.zsh) · [build-common.zsh:uwvpn_sign_app](./build-common.zsh)
- Universal assembly verifies both input signatures and compares version, build number, revision, dirty state and distribution mode. It checks both architecture slices in each merged executable before signing the bundle. [build-universal.sh:architectures](./build-universal.sh)

## Side Effects

- Native builds cache downloads under `build/src-<arch>/`. The app build replaces the entire `app_out` directory with the new bundle. [build-helpers.sh:work_dir](./build-helpers.sh) · [build-app.sh:app_out](./build-app.sh)
- The CI keychain import sets the user's keychain search list to the build keychain. Notarization sends each app to Apple and replaces each ZIP in turn. After repacking it extracts the ZIP and checks the ticket, Gatekeeper assessment and signature. [import-signing-keychain.sh:list-keychains](./import-signing-keychain.sh) · [notarize-app.sh:final_dir](./notarize-app.sh)

## Verification

Run `python3 tests/build-release.py` to exercise the release gates with test doubles. To verify a local bundle, follow [Build and test](../README.md#build-and-test).
