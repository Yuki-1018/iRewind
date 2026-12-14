# iRewind

Standalone iOS app (Theos, arm64, iOS 15.0+, bundle id
`com.yuki1018.irewind`) for working with App Store versions on-device:

1. **Downgrade** — search or look up an app, list its historical versions,
   and download the exact chosen version (`externalVersionId`) from Apple
   into `Documents/Downloads`.
2. **Install** — hand a downloaded IPA to iOS (`LSApplicationWorkspace`
   SPI first, then an `itms-services` OTA install served from a loopback
   manifest server). iRewind does not sign IPAs; whether iOS accepts the
   package depends on its existing signature/provisioning.
3. **Decrypt** — generate a decrypt-helper IPA with the target app embedded
   in its bundle, install the helper with your own signing tool
   (AltStore / Sideloadly / TrollStore), and open it: it decrypts the
   target automatically (`mremap_encrypted`) into `Documents/Decrypted`
   and verifies `cryptid == 0`.

The UI is localized in 10 languages (en, ja, zh-Hans, zh-Hant, ko, es,
pt-BR, ru, vi, ar). `Documents` is exposed in the Files app
(`UIFileSharingEnabled`).

## Build

Build host is Linux + [Theos](https://theos.dev) (default `$HOME/theos`,
override with `make THEOS=/path/to/theos`), with the iPhoneOS 26.5 SDK
at `$THEOS/sdks/iPhoneOS26.5.sdk` (copy it from Xcode 26.x, or use a
community SDK mirror). Building against the iOS 26 SDK is what makes
the standard bars and controls adopt Liquid Glass on iOS 26+; the
deployment target remains iOS 15.0.
The embedded engine build also needs Go ≥ 1.26, cmake, pkg-config, curl,
patch, python3 and shasum.

```sh
make fairplay   # fetch the FairPlayed decryption core (see below)
make icons      # decode app icons (stored as base64 text)
make go-bridge  # build the embedded ipatool engine into GoBridge/ (see below)
make            # → .theos/obj/debug/iRewind.app
make package    # → packages/com.yuki1018.irewind_1.0.0_iphoneos-arm.deb
make ipa        # → dist/iRewind-unsigned.ipa
```

`make ipa` packages the debug `.app` with the root `_CodeSignature` and
`embedded.mobileprovision` removed (nested signatures remain); sign it
with your own tool before installing.

### Embedded ipatool engine

Login, version listing fallback and downloads use a vendored
PancakeStore-LE fork of [majd/ipatool](https://github.com/majd/ipatool)
(`ThirdParty/ipatool`, Go; see `ThirdParty/ipatool/VENDORED.md`) compiled
to a c-archive, plus Unicorn 2.1.4 (TCI interpreter, AArch64 guest) to
emulate Apple's ADI/SAP runtime on-device. The archives
(`GoBridge/libPancakeIPATool.a`, `GoBridge/libunicorn.a`) are **not** in
the repository; `make go-bridge` builds them
(`scripts/build-go-bridge.sh`, which downloads Unicorn and applies the
TCI patches).

Building without the archives succeeds but produces a fallback-only app:
`IRGoBridge` detects the missing symbols at runtime (`weak_import`) and
only the hand-written Objective-C MZFinance client is used, which cannot
satisfy the current Store login spec. `make` prints a warning in that
case.

## How it works

### Store protocol

The Go engine implements the current Apple server spec: Store bag,
anisette provisioning, AMD machine-action challenges (RP/SP), SAP
signing and kbsync, by running Apple macOS framework code under Unicorn.
On first sign-in it downloads those frameworks (several hundred MB of
Range requests against Apple's macOS Restore IPSW on Apple's CDN,
SHA-256 verified) and caches them on-device; later sign-ins reuse the
cache. Login and exact-version download (including free-license
acquisition and FairPlay `sinf` preparation) go through this engine.
Its session state is persisted as one Keychain item and handed back on
every call. All bridge calls are serialized.

Version listing tries the MZFinance `volumeStoreDownloadProduct` fast
path first (one request; the response lists every
`externalVersionId`) and falls back to the engine when that fails.
Lists are cached on disk per account+app and refreshed in the
background. Human display versions (`4.9.6`) are filled in
asynchronously for the whole list by `IRVersionHistory`: the Bilin
history API pairs `bundle_version` with `external_identifier`, and the
App Store product page adds exact release dates for the ~25 most
recent versions. Both are best-effort fill-in only — the authoritative
ID list always comes from Apple, and IDs the mapping misses resolve
per-version (Go Info.plist range-read, then MZFinance metadata).

The Objective-C MZFinance client (`IRAuthClient` / `IRStoreClient`) is
the fallback when the engine is absent or fails: public
`itunes.apple.com` search/lookup, and XML-plist POSTs to
`buy.itunes.apple.com` (`volumeStoreDownloadProduct`, `buyProduct` for
free apps). Apple-owned literals for the fallback live in
`iRewind/Store/IREndpoints.{h,m}`.

Credentials: the Apple ID and password are saved in the Keychain for
prefill and auto-relogin, and are kept after sign-out; the 2FA code is
never stored. The app log (`Documents/irewind.log`, visible in Files)
can contain account identifiers and signed download URLs.

### Decryption

`fairplayd` reads binaries inside installed app bundles but not files
in another app's data container, so a downloaded IPA cannot be
decrypted in place. Instead iRewind builds a helper IPA: the target app
is embedded as plain resources under `EmbeddedTarget/<Name>` (no `.app`
suffix, `Watch/` dropped, the main `.sinf` replicated to every
`SinfReplicationPaths` entry) next to iRewind's own executable. You
install the helper with a signing tool so it lands in the system
Bundle container, open it, and it decrypts at launch. A helper run
from a data container (e.g. LiveContainer) cannot work and says so.

The decryption core is [FairPlayed](https://github.com/morzelowski/FairPlayed)'s
`fpcore`, fetched at build time (`make fairplay`, pinned commit +
`patches/fairplayed.patch`) rather than vendored, because upstream
publishes no license. It maps each
encrypted range and remaps it through FairPlay with
`mremap_encrypted`, reads the plaintext back, writes it over the
ciphertext and zeroes `cryptid`. A slice is accepted only when the
remap succeeded, every page read back, and the bytes changed
(entropy / RET-word movement as a supporting signal). ZIP I/O uses the
system `libarchive` (ABI declared in `libarchive_abi.h`, since the SDK
ships no headers). Extraction rejects absolute and `..` paths;
symlink entries are recreated as-is, so only feed it IPAs you trust.

### Install

`IRInstaller` tries `LSApplicationWorkspace` SPI first (each attempt
gets a throwaway copy, since the API consumes the package). On a stock
device a sideloaded app has no install entitlement and SPI is denied;
it works on privileged (TrollStore/jailbreak) setups.

Otherwise it uses OTA: iOS requires the manifest over trusted HTTPS,
so the manifest is generated by the `api.palera.in/genPlist` service.
Only the bundle ID, app name, version and a loopback package URL are
sent to that service; the IPA itself is served from this device
(`IRManifestServer`, `127.0.0.1`, Range/HEAD) and never uploaded. The
package still has to pass iOS signature/provisioning checks, so an
App Store or decrypted IPA may be rejected by installd; the exact
error is shown. The reliable install route is your own signing tool.

## External services

- Apple (`itunes.apple.com`, `buy.itunes.apple.com`,
  `updates.cdn-apple.com`, App Store product pages) — search, login,
  downloads, first-run framework assets.
- Bilin history API (`apis.bilin.eu.org`) — display-version mapping;
  queried by numeric app ID only.
- `api.palera.in` — OTA manifest generation; bundle ID, name, version
  and loopback URL only.

## Layout

```
Makefile                  Theos build; `make go-bridge` builds the engine
Resources/                Info.plist, icons, *.lproj (10 languages)
iRewind/                  Objective-C app (UI, Store, Install, Decrypt, Helper)
scripts/                  go-bridge build, FairPlayed fetch, IPA packaging
patches/                  iRewind deviations applied to fetched FairPlayed
ThirdParty/ipatool/       vendored ipatool fork (Go) — see VENDORED.md
ThirdParty/MBProgressHUD/ vendored progress HUD
ThirdParty/FairPlayed/    decryption core, fetched at build (not in repo)
GoBridge/                 engine archives, built locally (not in repo)
```

## When Apple changes something

1. Server login/download spec (bag/anisette/AMD/SAP) — update
   `ThirdParty/ipatool`, then `make go-bridge && make`. The ObjC
   contract is the four `PancakeIPATool*` JSON C functions.
2. Fallback endpoints or response shape — `IREndpoints.m`, then
   `IRStoreClient.m` parsing.
3. `cryptid` modes — mode table in FairPlayed's `fpcore.h`; bump the
   pinned commit in `scripts/fetch-fairplayed.sh` and refresh the patch.
4. UI text — all `Resources/*.lproj/Localizable.strings` (key sets
   must match across languages).

CI (`.github/workflows/build.yml`) verifies the build on a macOS
runner. Binaries are not distributed; build the IPA yourself.

## License

iRewind's own code is MIT — see `LICENSE`. Third-party components keep
their own licenses; see `THIRD_PARTY_NOTICES.md`. Note that the
embedded Unicorn engine is GPLv2 and is statically linked, so
distributing built binaries carries GPL obligations for the combined
work.
