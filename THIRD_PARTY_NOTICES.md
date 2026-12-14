# Third-party notices

iRewind's own code is MIT (see `LICENSE`). The components below keep
their own licenses.

## Vendored in this repository

- **ipatool** — `ThirdParty/ipatool/`, a PancakeStore-LE fork of
  [majd/ipatool](https://github.com/majd/ipatool). MIT; see
  `ThirdParty/ipatool/LICENSE` and `ThirdParty/ipatool/VENDORED.md`.
  Its Go module dependencies are fetched at build time
  (`ThirdParty/ipatool/go.mod` / `go.sum`); each module keeps its own
  license, included in the module download.
- **MBProgressHUD** — `ThirdParty/MBProgressHUD/`. MIT; see
  `ThirdParty/MBProgressHUD/LICENSE`.
- **FairPlayed** — the decryption core is FairPlayed's `fpcore`
  (https://github.com/morzelowski/FairPlayed). It is **not** included
  in this repository: `scripts/fetch-fairplayed.sh` clones a pinned
  upstream commit at build time and applies `patches/fairplayed.patch`
  (fat-slice alignment compensation and NULL/malloc guards). The
  embedded-target exporter layout in `IRDecryptor`/`IRHelperBuilder`
  also follows FairPlayed's design. The upstream repository contains
  no license file, so no redistribution permission is claimed here.
  This project does not distribute binaries; if you build and share
  one, the fetched code inside it is under whatever terms upstream
  grants.

## Fetched at build time

- **Unicorn engine** 2.1.4 — downloaded by
  `scripts/build-go-bridge.sh` (via
  `ThirdParty/ipatool/tools/prepare-unicorn-tci.sh`, which also applies
  TCI interpreter patches from
  [Naville/unicorn](https://github.com/Naville/unicorn)).
  GPLv2 (with QEMU-derived parts under GPL/LGPL); see
  https://github.com/unicorn-engine/unicorn. Unicorn is statically
  linked into the app, so distributing built binaries (IPA/deb)
  carries GPL obligations for the combined work, including source
  availability for the Unicorn parts and the patches applied.

## Fetched at runtime

- **Apple macOS frameworks** — on first sign-in the embedded engine
  downloads Apple framework binaries from Apple's CDN (macOS Restore
  IPSW) and caches them on-device. They are not part of this
  repository and are not redistributed by it.
- `internal/store/profile/data_generated.go` in the vendored ipatool
  tree is generated metadata derived from an Apple dyld shared cache;
  see `ThirdParty/ipatool/VENDORED.md`.
