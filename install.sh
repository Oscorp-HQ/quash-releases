#!/usr/bin/env bash
# install.sh — install the Quash recorder CLIs (quash-recorder, quash-replay and qr-fwd) from a release.
#
#   curl -fsSL https://studio.quashbugs.com/install.sh | bash
#   curl -fsSL https://studio.quashbugs.com/install.sh | bash -s -- -v <VERSION> -noRoot
#
# This is the copy Studio serves (Studio: public/install.sh, pinned by a unit test). Without -v it installs
# the LATEST release; the download location is QUASH_INSTALL_REPO / QUASH_INSTALL_BASE_URL below.
#
# What it does:
#   - detects the OS/arch (linux amd64/arm64, macOS Apple Silicon natively;
#     an Intel Mac has no native build, so this script provisions/reuses a
#     Lima VM and installs the linux/amd64 build inside it, rather than only
#     pointing at Lima's docs or silently installing an unverified,
#     Rosetta-translated native amd64 binary);
#   - installs BOTH `quash-recorder` and `quash-replay` (replay ships as its
#     own binary; a tester needs both on PATH), and `qr-fwd`, the forwarder
#     `quash-recorder record -c` runs, next to them. A release older than
#     qr-fwd has no archive for it in SHA256SUMS: the rest installs, with a
#     warning;
#   - installs `quash-cluster-agent` too when the release has it: it is what
#     `quash-recorder agent install --platform vm` runs, from beside
#     quash-recorder;
#   - downloads each release tarball and SHA256SUMS, and ALWAYS verifies
#     every tarball's SHA-256 (a mismatch or a missing entry refuses to
#     install, for EITHER binary);
#   - when `cosign` is on PATH, ALSO verifies the Sigstore keyless signature
#     of SHA256SUMS against the release workflow's identity, and REFUSES if
#     the signature files are missing or the signature does not verify;
#   - installs to /usr/local/bin (sudo), or $HOME/.quash/bin with -noRoot.
#
# Env vars (testing/override only — a normal user never needs these):
#   QUASH_INSTALL_DIR             default unset. Install into this directory, without sudo (same as -b;
#                                 `quash-recorder update` sets it to where the running binary is)
#   QUASH_INSTALL_CONNECT_TIMEOUT default 15, seconds to connect, for each download
#   QUASH_INSTALL_MAX_TIME        default 300, seconds for each download attempt (3 retries)
#   QUASH_INSTALL_SPEED_TIME      default 30: an attempt slower than 1 KiB/s for this many seconds is
#                                 given up and retried, so a stalled download does not wait out MAX_TIME
#   QUASH_INSTALL_REPO            default "Oscorp-HQ/quash-releases"
#   QUASH_INSTALL_BASE_URL        default "https://github.com/$QUASH_INSTALL_REPO/releases/download"
#                                 layout: <base>/<version>/<asset> and <base>/<version>/SHA256SUMS; with no -v the
#                                 version is "latest": GitHub's own <repo>/releases/latest/download on the default
#                                 base, <base>/latest/ on any other base (a file:// release dir, a mirror)
#   QUASH_COSIGN_IDENTITY_REGEXP  default: the release workflows of Oscorp-HQ/quash-recorder on a v* tag
#   QUASH_LIMA_INSTANCE           default "quash-cli" — the Lima instance name (Intel Mac only)
#   QUASH_LIMA_TEMPLATE           default "template://default" — the Lima template used to
#                                 provision a fresh instance (Intel Mac only, first run only)
#   QUASH_INSTALL_SELF_URL        default: this script's own URL on Studio (https://studio.quashbugs.com/install.sh) —
#                                 what the Lima VM re-fetches to install itself (Intel Mac only;
#                                 a file:// value lets the Lima VM step be tested without network)
#   QUASH_INSTALL_UNSIGNED_OK     default unset. A REAL release is ALWAYS signed, so the normal
#                                 refusal (cosign on PATH, but SHA256SUMS.sig/.pem are missing)
#                                 stays the default — this var does not touch that. Set to "1"
#                                 ONLY to install a DELIBERATELY unsigned build you built yourself
#                                 (e.g. hack/local-release.sh's output, per the owner's own
#                                 "unsigned is OK locally" direction, DOCS-SELFSERVE "ADDED STEP
#                                 0") on a machine that happens to have cosign on PATH. The
#                                 checksum verification above still runs unconditionally either
#                                 way — this never skips that. An INVALID signature (files
#                                 present but verify-blob fails) still always refuses, regardless
#                                 of this var: it only covers signature files being absent.
set -euo pipefail

# The whole installer is one function, called on the LAST line: a download cut short never reaches
# that call, so a truncated `curl | bash` runs nothing.
main() {

REPO="${QUASH_INSTALL_REPO:-Oscorp-HQ/quash-releases}"
DEFAULT_BASE_URL="https://github.com/${REPO}/releases/download"
BASE_URL="${QUASH_INSTALL_BASE_URL:-$DEFAULT_BASE_URL}"
SELF_URL_DEFAULT="https://studio.quashbugs.com/install.sh"
COSIGN_IDENTITY_REGEXP="${QUASH_COSIGN_IDENTITY_REGEXP:-^https://github\\.com/Oscorp-HQ/quash-recorder/\\.github/workflows/(preview-release|release)\\.yml@refs/tags/v[0-9]}"

VERSION=""
NO_ROOT=false
BIN_DIR_OVERRIDE="${QUASH_INSTALL_DIR:-}"   # -b wins over it

usage() {
  cat <<'USAGE'
usage: install.sh [-v VERSION] [-noRoot] [-b DIR]

  -v VERSION   release version tag to install (default: the latest release, e.g. v0.1.0-preview.1)
  -noRoot      install to $HOME/.quash/bin instead of /usr/local/bin (no sudo)
  -b DIR       install to this exact directory instead (or set QUASH_INSTALL_DIR)
  -h, --help   print this message
USAGE
}

while [ $# -gt 0 ]; do
  case "$1" in
    -v)
      [ $# -ge 2 ] || { echo "install.sh: -v requires a VERSION argument" >&2; usage >&2; exit 2; }
      VERSION="$2"; shift 2 ;;
    -noRoot)
      NO_ROOT=true; shift ;;
    -b)
      [ $# -ge 2 ] || { echo "install.sh: -b requires a DIR argument" >&2; usage >&2; exit 2; }
      BIN_DIR_OVERRIDE="$2"; shift 2 ;;
    -h|--help)
      usage; exit 0 ;;
    *)
      echo "install.sh: unknown argument: $1" >&2
      usage >&2
      exit 2 ;;
  esac
done

# No -v: the latest release. GitHub serves it at <repo>/releases/latest/download/<asset> (no version
# segment); any other base follows the <base>/<version>/ layout with the version "latest".
INNER_NOROOT=""; [ "$NO_ROOT" = "true" ] && INNER_NOROOT=1   # "1" only when the user passed -noRoot
INNER_VERSION="$VERSION"   # what the user asked for ("" = latest); the Lima VM re-run gets exactly this
if [ -z "$VERSION" ]; then
  VERSION="latest"
  if [ "$BASE_URL" = "$DEFAULT_BASE_URL" ]; then
    RELEASE_URL="https://github.com/${REPO}/releases/latest/download"
  else
    RELEASE_URL="${BASE_URL}/latest"
  fi
else
  RELEASE_URL="${BASE_URL}/${VERSION}"
fi

# --- Intel-Mac routing: install inside a Lima Linux VM, never a native/
# Rosetta amd64 build (see the header comment). It checks
# hw.optional.arm64 and, instead of only printing Lima's docs URL and
# exiting, provisions/reuses a Lima instance and
# re-runs THIS SAME install.sh inside it, where `uname` reports Linux/amd64
# natively and the rest of this script's own logic (checksum/cosign
# verification, -noRoot handling) runs unmodified.
install_darwin_intel_via_lima() {
  if ! command -v limactl >/dev/null 2>&1; then
    {
      echo "quash-recorder's native macOS build is Apple Silicon (arm64) only; this Mac reports '$ARCH_RAW'."
      echo "On an Intel Mac, quash-recorder installs itself inside a Lima Linux VM (https://lima-vm.io/) instead of an unverified, Rosetta-translated amd64 binary."
      echo "Install Lima, then re-run this installer:"
      echo "  brew install lima"
    } >&2
    exit 1
  fi
  local instance="${QUASH_LIMA_INSTANCE:-quash-cli}"
  local template="${QUASH_LIMA_TEMPLATE:-template://default}"
  local self_url="${QUASH_INSTALL_SELF_URL:-$SELF_URL_DEFAULT}"
  if ! limactl list -q 2>/dev/null | grep -qx "$instance"; then
    echo "install.sh: provisioning a Lima VM ('$instance') — quash-recorder runs its linux/amd64 build inside Lima on an Intel Mac, never a native/Rosetta build" >&2
    limactl start --name="$instance" --tty=false "$template" >&2
  fi
  echo "install.sh: installing inside Lima VM '$instance' (linux/amd64 — the VM's own architecture on an Intel Mac host)" >&2
  limactl shell "$instance" -- env \
    QUASH_INSTALL_BASE_URL="$BASE_URL" QUASH_INSTALL_REPO="$REPO" QUASH_INSTALL_SELF_URL="$self_url" \
    QUASH_LIMA_INNER_VERSION="$INNER_VERSION" QUASH_LIMA_INNER_NOROOT="$INNER_NOROOT" \
    QUASH_INSTALL_CONNECT_TIMEOUT="${QUASH_INSTALL_CONNECT_TIMEOUT:-}" QUASH_INSTALL_MAX_TIME="${QUASH_INSTALL_MAX_TIME:-}" QUASH_INSTALL_SPEED_TIME="${QUASH_INSTALL_SPEED_TIME:-}" \
    bash -c '
      set -euo pipefail
      tmp="$(mktemp)"
      case "$QUASH_INSTALL_SELF_URL" in
        file://*) cp "${QUASH_INSTALL_SELF_URL#file://}" "$tmp" ;;
        *) curl -fsSL --proto "=https" --tlsv1.2 --connect-timeout "${QUASH_INSTALL_CONNECT_TIMEOUT:-15}" --max-time "${QUASH_INSTALL_MAX_TIME:-300}" --speed-limit 1024 --speed-time "${QUASH_INSTALL_SPEED_TIME:-30}" --retry 3 --retry-delay 2 --retry-connrefused "$QUASH_INSTALL_SELF_URL" -o "$tmp" ||
             { echo "install.sh: could not download $QUASH_INSTALL_SELF_URL — re-run the same command to retry" >&2; exit 1; } ;;
      esac
      bash "$tmp" ${QUASH_LIMA_INNER_VERSION:+-v "$QUASH_LIMA_INNER_VERSION"} ${QUASH_LIMA_INNER_NOROOT:+-noRoot}
    '
  echo "install.sh: installed inside the Lima VM. Use it with: limactl shell $instance -- quash-recorder ..." >&2
  exit 0
}

# --- OS/arch detection --------------------------------------------------
OS_NAME="$(uname -s)"
ARCH_RAW="$(uname -m)"

case "$OS_NAME" in
  Darwin)
    OS=darwin
    IS_ARM64_HW="$(sysctl -n hw.optional.arm64 2>/dev/null || echo 0)"
    if [ "$ARCH_RAW" != "arm64" ] && [ "$IS_ARM64_HW" != "1" ]; then
      install_darwin_intel_via_lima   # never returns: exits 0 (installed inside Lima) or 1 (no limactl)
    fi
    ARCH=arm64
    ;;
  Linux)
    OS=linux
    case "$ARCH_RAW" in
      x86_64|amd64) ARCH=amd64 ;;
      aarch64|arm64) ARCH=arm64 ;;
      *)
        echo "install.sh: unsupported Linux architecture: $ARCH_RAW" >&2
        exit 1
        ;;
    esac
    ;;
  *)
    echo "install.sh: unsupported OS: $OS_NAME (quash-recorder ships linux/amd64, linux/arm64, darwin/arm64 only)" >&2
    exit 1
    ;;
esac

# --- install target -----------------------------------------------------
if [ -n "$BIN_DIR_OVERRIDE" ]; then
  TARGET_DIR="$BIN_DIR_OVERRIDE"
  NEED_SUDO=false
elif [ "$NO_ROOT" = "true" ]; then
  TARGET_DIR="$HOME/.quash/bin"
  NEED_SUDO=false
else
  TARGET_DIR="/usr/local/bin"
  NEED_SUDO=true
fi

# Every binary this installer manages on the user's PATH. qr-trustmerge is
# deliberately NOT here: it is a replay-side helper bind-mounted by CI
# (.github/actions/quash-replay/action.yml's own `trustmerge-bin` input),
# not a general user-facing CLI tool — the brief's own gate names only
# quash-recorder/quash-replay as what must land on PATH.
BINARIES="quash-recorder quash-replay"
# qr-fwd and quash-cluster-agent join them below when the release has them:
# `record -c` looks for qr-fwd next to quash-recorder, then on PATH, and
# `agent install --platform vm` for the agent next to quash-recorder.

WORK_DIR="$(mktemp -d "${TMPDIR:-/tmp}/quash-install.XXXXXX")"
cleanup() { rm -rf "$WORK_DIR"; }
trap cleanup EXIT

SUMS_URL="${RELEASE_URL}/SHA256SUMS"

fetch() {
  # $1 = source URL (http(s):// or file://), $2 = destination path.
  case "$1" in
    file://*)
      cp "${1#file://}" "$2" ;;
    *)
      curl -fsSL --proto "=https" --tlsv1.2 --connect-timeout "${QUASH_INSTALL_CONNECT_TIMEOUT:-15}" --max-time "${QUASH_INSTALL_MAX_TIME:-300}" --speed-limit 1024 --speed-time "${QUASH_INSTALL_SPEED_TIME:-30}" --retry 3 --retry-delay 2 --retry-connrefused -o "$2" "$1" ;;
  esac || {
    echo "install.sh: could not download $1 — re-run the same command to retry" >&2
    return 1
  }
}

fetch "$SUMS_URL" "$WORK_DIR/SHA256SUMS"
# Whether this release has an optional binary is decided by SHA256SUMS alone (the
# signed file): once listed, a missing or wrong archive is a refusal like any other.
listed() {
  awk -v a="$1_${OS}_${ARCH}.tar.gz" '$2 == a || $2 == "*" a { found = 1 } END { exit !found }' "$WORK_DIR/SHA256SUMS"
}
HAS_QR_FWD=false
if listed qr-fwd; then
  HAS_QR_FWD=true
  BINARIES="$BINARIES qr-fwd"
fi
if listed quash-cluster-agent; then
  BINARIES="$BINARIES quash-cluster-agent"
fi
for bin in $BINARIES; do
  asset="${bin}_${OS}_${ARCH}.tar.gz"
  asset_url="${RELEASE_URL}/${asset}"
  echo "install.sh: downloading $asset_url" >&2
  fetch "$asset_url" "$WORK_DIR/$asset"
done

# --- checksum verification: ALWAYS, never skippable, refuse on mismatch —
# for EVERY binary in $BINARIES, not just one. Portable: macOS ships
# `shasum` (no `sha256sum`); Alpine/busybox ships `sha256sum` (no `shasum`).
sha256_of() {
  # Prints the SHA-256 of file $1, computed by whichever tool exists. The digest is COMPARED by this
  # script, never trusted to a tool's `-c` exit code (macOS sha256sum -c exits 0 on a malformed line).
  if command -v sha256sum >/dev/null 2>&1; then
    sha256sum "$1" | awk '{ print $1 }'
  elif command -v shasum >/dev/null 2>&1; then
    shasum -a 256 "$1" | awk '{ print $1 }'
  else
    echo "install.sh: neither sha256sum nor shasum is on PATH — cannot verify the download, refusing to install" >&2
    return 1
  fi
}
for bin in $BINARIES; do
  asset="${bin}_${OS}_${ARCH}.tar.gz"
  # The entries whose file name is EXACTLY this asset (an optional "*" binary marker allowed) and whose
  # digest is a well-formed 64-hex string; anything else is not an entry.
  expected="$(awk -v a="$asset" '($2 == a || $2 == "*" a) && length($1) == 64 && $1 ~ /^[0-9a-fA-F]+$/ { print tolower($1) }' "$WORK_DIR/SHA256SUMS" | sort -u)"
  if [ -z "$expected" ]; then
    echo "install.sh: no valid checksum entry for $asset in SHA256SUMS — refusing to install" >&2
    exit 1
  fi
  if [ "$(printf '%s\n' "$expected" | wc -l | tr -d ' ')" != "1" ]; then
    echo "install.sh: SHA256SUMS lists conflicting checksums for $asset — refusing to install" >&2
    exit 1
  fi
  actual="$(sha256_of "$WORK_DIR/$asset")" || exit 1
  if [ "$actual" != "$expected" ]; then
    echo "install.sh: SHA256 checksum verification FAILED for $asset — refusing to install (the download may be corrupted or tampered with)" >&2
    exit 1
  fi
done
echo "install.sh: checksum OK ($BINARIES)" >&2

# --- cosign verification: when a cosign binary is present on PATH --------
if command -v cosign >/dev/null 2>&1; then
  SIG_URL="${RELEASE_URL}/SHA256SUMS.sig"
  PEM_URL="${RELEASE_URL}/SHA256SUMS.pem"
  if fetch "$SIG_URL" "$WORK_DIR/SHA256SUMS.sig" 2>/dev/null && \
     fetch "$PEM_URL" "$WORK_DIR/SHA256SUMS.pem" 2>/dev/null && \
     [ -s "$WORK_DIR/SHA256SUMS.sig" ] && [ -s "$WORK_DIR/SHA256SUMS.pem" ]; then
    if cosign verify-blob \
        --certificate "$WORK_DIR/SHA256SUMS.pem" \
        --signature "$WORK_DIR/SHA256SUMS.sig" \
        --certificate-identity-regexp "$COSIGN_IDENTITY_REGEXP" \
        --certificate-oidc-issuer "https://token.actions.githubusercontent.com" \
        "$WORK_DIR/SHA256SUMS" >/dev/null 2>&1; then
      echo "install.sh: cosign signature OK" >&2
    else
      echo "install.sh: cosign signature verification FAILED for SHA256SUMS — refusing to install" >&2
      exit 1
    fi
  elif [ "${QUASH_INSTALL_UNSIGNED_OK:-}" = "1" ]; then
    echo "install.sh: cosign is installed but SHA256SUMS.sig/.pem are missing for $VERSION — QUASH_INSTALL_UNSIGNED_OK=1 is set, so proceeding WITHOUT a signature (checksum verification above already ran and passed). Never set this for a real release." >&2
  else
    # Every REAL release is signed. Missing signature files with cosign
    # present means the download source dropped them: refuse rather than
    # silently downgrade to checksum-only (a mirror serving its own
    # SHA256SUMS could otherwise pass the checksum step) — unless the
    # caller explicitly opted in above (a deliberately unsigned local
    # build, never the default).
    echo "install.sh: cosign is installed but SHA256SUMS.sig/.pem are missing for $VERSION — refusing to install (signature stripped or incomplete release; set QUASH_INSTALL_UNSIGNED_OK=1 ONLY for a deliberately unsigned local build)" >&2
    exit 1
  fi
else
  echo "install.sh: cosign not found on PATH — signature NOT verified (checksum verification above ran and passed). Install cosign (https://docs.sigstore.dev) to verify signatures." >&2
fi

mkdir -p "$WORK_DIR/extract"
for bin in $BINARIES; do
  asset="${bin}_${OS}_${ARCH}.tar.gz"
  tar xzf "$WORK_DIR/$asset" -C "$WORK_DIR/extract"
  if [ ! -f "$WORK_DIR/extract/$bin" ]; then
    echo "install.sh: $asset did not contain a $bin binary — refusing to install" >&2
    exit 1
  fi
done

if [ "$NEED_SUDO" = "true" ]; then
  sudo mkdir -p "$TARGET_DIR"
else
  mkdir -p "$TARGET_DIR"
fi
for bin in $BINARIES; do
  if [ "$NEED_SUDO" = "true" ]; then
    sudo install -m 0755 "$WORK_DIR/extract/$bin" "$TARGET_DIR/$bin"
  else
    install -m 0755 "$WORK_DIR/extract/$bin" "$TARGET_DIR/$bin" 2>/dev/null || {
      cp "$WORK_DIR/extract/$bin" "$TARGET_DIR/$bin"
      chmod 0755 "$TARGET_DIR/$bin"
    }
  fi
  echo "install.sh: $bin $VERSION installed to $TARGET_DIR/$bin" >&2
done

if [ "$NO_ROOT" = "true" ] && [ -z "$BIN_DIR_OVERRIDE" ]; then
  case ":${PATH:-}:" in
    *":$TARGET_DIR:"*) ;;
    *)
      echo "install.sh: add $TARGET_DIR to your PATH, e.g.:" >&2
      echo "  echo 'export PATH=\"$TARGET_DIR:\$PATH\"' >> ~/.zshrc" >&2
      ;;
  esac
fi

for bin in quash-recorder quash-replay; do   # qr-fwd has no version command
  "$TARGET_DIR/$bin" version >&2 || true
done

if [ "$HAS_QR_FWD" != "true" ]; then
  echo "install.sh: WARNING: release $VERSION has no qr-fwd, which 'quash-recorder record -c' needs. Install a newer release to record locally." >&2
fi

}

main "$@"
