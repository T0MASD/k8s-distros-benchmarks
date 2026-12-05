#!/usr/bin/env bash
# ==============================================================================
# fetch-images.sh — download the golden base images into images/ once.
#
# Every measured VM boots from a copy-on-write overlay of one of these, so a run
# always starts from the same factory state. Downloads are idempotent: an image
# is only fetched if absent, and every one passes a minimum-size check, because
# a truncated qcow2 boots into a mystery failure instead of an obvious one.
#
# Usage:
#   bench/fetch-images.sh                 # everything the benchmark needs
#   bench/fetch-images.sh ubuntu talos    # just these OSes
#   bench/fetch-images.sh --force         # re-download
# ==============================================================================
set -euo pipefail
. "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/lib.sh"

require_versions
need_cmd curl jq qemu-img

FORCE=0
OSS=()
for a in "$@"; do
  case "$a" in
    --force) FORCE=1 ;;
    *) OSS+=("$a") ;;
  esac
done
[ ${#OSS[@]} -gt 0 ] || OSS=(ubuntu talos kairos)   # the benchmark's three bases

mkdir -p "$IMAGES_DIR"

# Floor for the "this download is obviously broken" check. Deliberately low: the
# real truncation guard is the Content-Length comparison below, and a guessed
# floor that is too high fails a perfectly good image — the Kairos ISO shrank
# under 500 MB once and aborted the entire suite on a complete download.
min_size() { printf '1000000'; }

expected_size() { # url -> bytes from Content-Length, 0 if the server hides it
  curl -sIL --max-time "${FETCH_HEAD_TIMEOUT:-60}" "$url" 2>/dev/null \
    | tr -d '\r' | awk 'tolower($1)=="content-length:" && $2+0 > 0 {v=$2} END {print v+0}'
}

fetch() { # dest url [sha256]
  local dest="$1" url="$2" sha="${3:-}" tmp
  local min; min="$(min_size)"
  local want; want="$(expected_size "$url")"
  local human; human="$(numfmt --to=iec "$(stat -c%s "$dest" 2>/dev/null || echo 0)" 2>/dev/null || echo unknown)"

  if [ "$FORCE" != 1 ] && [ -s "$dest" ]; then
    # Trust a cached file only when it is provably the right bytes. The pinned
    # sha256 is checked first because a "latest" URL rotates: re-downloading a
    # good cached image would then fail the pin for no good reason.
    if [ -n "$sha" ] && [ "$(sha256sum "$dest" | awk '{print $1}')" = "$sha" ]; then
      log "$(basename "$dest"): present, sha256 verified ($human)"
      return 0
    elif [ -z "$sha" ] && { [ "$want" = 0 ] || [ "$(stat -c%s "$dest")" = "$want" ]; }; then
      log "$(basename "$dest"): already present ($human)"
      return 0
    else
      warn "$(basename "$dest"): cached copy does not match upstream (sha pin and/or size $want) — re-downloading"
    fi
  fi

  log "downloading $(basename "$dest") from $url"
  tmp="$dest.part"
  curl -fL --retry 3 --retry-delay 5 --progress-bar -o "$tmp" "$url"
  local got; got="$(stat -c%s "$tmp")"
  [ "$got" -ge "$min" ] \
    || { rm -f "$tmp"; die "$(basename "$dest") is only $got bytes — refusing to keep a truncated image"; }
  if [ "$want" != 0 ] && [ "$got" != "$want" ]; then
    rm -f "$tmp"
    die "$(basename "$dest") is $got bytes but upstream reports $want — truncated download, refusing to keep it"
  fi
  if [ -n "$sha" ]; then
    local have
    have="$(sha256sum "$tmp" | awk '{print $1}')"
    [ "$sha" = "$have" ] || { rm -f "$tmp"; die "sha256 mismatch for $(basename "$dest"): want $sha got $have"; }
    log "sha256 verified"
  elif [ "$want" = 0 ]; then
    warn "$(basename "$dest"): no sha256 pin and no Content-Length — size and integrity unverified"
  fi
  mv "$tmp" "$dest"
}

get_ubuntu() {
  local url sha dest
  url="$(lock_get UBUNTU_IMAGE_URL)"; sha="$(lock_get UBUNTU_IMAGE_SHA256)"
  dest="$(base_image ubuntu)"
  [ -n "$url" ] || die "UBUNTU_IMAGE_URL unresolved"
  fetch "$dest" "$url" "$sha"
}

get_fcos() {
  local url dest
  url="$(lock_get FCOS_QCOW2_URL)"; dest="$(base_image fcos)"
  [ -n "$url" ] || die "FCOS_QCOW2_URL unresolved"
  if [ -s "$dest" ]; then log "fcos present"; return 0; fi
  log "downloading Fedora CoreOS $(lock_get FCOS_VERSION)"
  curl -fL --retry 3 --progress-bar "$url" | xz -d > "$dest.tmp"
  qemu-img check "$dest.tmp" >/dev/null 2>&1 || die "downloaded FCOS qcow2 is not a valid image"
  mv "$dest.tmp" "$dest"
}

get_microos() {
  local url dest
  url="$(lock_get MICROOS_QCOW2_URL)"; dest="$(base_image microos)"
  fetch "$dest" "$url"
}

get_flatcar() {
  local url dest
  url="$(lock_get FLATCAR_ISO_URL)"; dest="$(base_image flatcar)"
  fetch "$dest" "$url"
}

get_talos() {
  # Prefer the locally built ISO with the SSH system extension, but only if it
  # was actually built for the version we resolved — the Makefile stamps it.
  # Reusing an older ISO and reporting the new version would quietly measure one
  # Talos while claiming another.
  local dest built_stamp built_ver
  dest="$(base_image talos)"
  built_stamp="$ROOT_DIR/talos/out/.talos-version"
  built_ver="$([ -f "$built_stamp" ] && cat "$built_stamp" || true)"
  if [ -s "$ROOT_DIR/talos/out/metal-amd64.iso" ] && [ "${built_ver:-}" = "$(lock_get TALOS_VERSION)" ]; then
    log "using locally built Talos ISO ($(lock_get TALOS_VERSION), with ssh extension): talos/out/metal-amd64.iso"
    mkdir -p "$IMAGES_DIR"
    ln -sf "$ROOT_DIR/talos/out/metal-amd64.iso" "$dest"
    return 0
  fi
  if [ -L "$dest" ]; then
    warn "dropping stale Talos ISO symlink (built for '${built_ver:-unknown}', need $(lock_get TALOS_VERSION))"
    rm -f "$dest"
  elif [ -f "$dest" ]; then
    rm -f "$dest"
  fi
  # The release asset is metal-amd64.iso (not talos-metal-amd64.iso — that 404s).
  fetch "$dest" "https://github.com/siderolabs/talos/releases/download/$(lock_get TALOS_VERSION)/metal-amd64.iso"
}

get_kairos() {
  local url dest
  url="$(lock_get KAIROS_ISO_URL)"; dest="$(base_image kairos)"
  fetch "$dest" "$url"
}

for os in "${OSS[@]}"; do
  "get_$os"
done

log "base images ready in $IMAGES_DIR"
