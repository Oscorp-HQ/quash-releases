# Quash recorder — releases

Release files for the Quash recorder CLIs: `quash-recorder` records your service's API traffic, and `quash-replay` replays recorded tests. This repository holds release downloads and the install script only.

> **Preview.** `v0.0.x-preview.*` builds are previews. Expect changes.

## Install

Linux (amd64, arm64) and macOS on Apple Silicon:

```sh
curl -fsSL https://studio.quashbugs.com/install.sh | bash
```

- No `-v` installs the latest release. Pin one with `bash -s -- -v v0.0.2-preview.10`.
- `-noRoot` installs to `$HOME/.quash/bin`. Leave it out to install to `/usr/local/bin` (uses `sudo`).
- On an Intel Mac, the script runs the Linux build in a Lima VM and tells you how.
- The same script is in this repository (`install.sh`), if you would rather fetch it from GitHub.

The script always checks the download's SHA-256 against `SHA256SUMS`, and refuses to install on a mismatch. If [`cosign`](https://docs.sigstore.dev/cosign/system_config/installation/) is installed, it also checks the Sigstore signature of `SHA256SUMS`. It refuses to install if that check fails or the signature files are missing.

## Verify by hand

```sh
# in the folder with the downloaded release files
shasum -a 256 -c SHA256SUMS --ignore-missing
cosign verify-blob \
  --certificate SHA256SUMS.pem --signature SHA256SUMS.sig \
  --certificate-identity-regexp '^https://github\.com/Oscorp-HQ/quash-recorder/\.github/workflows/(preview-release|release)\.yml@refs/tags/v[0-9]' \
  --certificate-oidc-issuer https://token.actions.githubusercontent.com \
  SHA256SUMS
```

Each release also carries an SPDX SBOM (`*.spdx.json`) for every binary and container image.

## macOS

The macOS binaries are signed with an Apple Developer ID and notarized by Apple. A copy downloaded in a browser runs without a Gatekeeper warning.

## Licence

Proprietary: see `LICENSE`. Third-party notices are in `NOTICE` and in each archive's `THIRD_PARTY_NOTICES`.
