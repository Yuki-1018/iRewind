# Vendored ipatool

This directory is a vendored copy of the PancakeStore-LE fork of
[majd/ipatool](https://github.com/majd/ipatool) (MIT, see `LICENSE`),
used as the embedded Store engine. iRewind links only the iOS bridge
(`bridge/ios`, a c-archive exposing Login / ListVersions /
ResolveVersions / Download as JSON C functions) plus the packages it
imports (`pkg/appstore`, `pkg/http`, `pkg/keychain`, `pkg/util`,
`internal/...`).

Trimmed for vendoring: the upstream CLI and MCP server (`cmd/`,
`main.go`), `pkg/log`, `.github/`, upstream README and images, and the
standalone iOS build script. Some `pkg/appstore` functionality (search,
owned-apps, revoke, macOS download) is not reachable from the bridge
but is kept to limit divergence from the fork.

`internal/store/profile/data_generated*.go` is generated data (base64)
derived from an Apple macOS dyld shared cache; it is required at
runtime. It is split across several files (string parts concatenated
in `data_generated.go`) for repository hosting limits; content is
unchanged from the generated original. `internal/store/profilegen/` is its generator, kept for
provenance; regenerating it requires the pinned macOS cache input,
which is not included.

`tools/prepare-unicorn-tci.sh` downloads Unicorn 2.1.4 (SHA-256
pinned) and applies TCI interpreter patches; see
`../../THIRD_PARTY_NOTICES.md` for the licensing note.

When updating: replace this tree with the newer fork, re-apply the
trimming above, run `go mod tidy`, then `make go-bridge && make` from
the repository root.
