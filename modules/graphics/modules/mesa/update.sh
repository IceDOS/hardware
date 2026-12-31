#!/usr/bin/env nix-shell
#! nix-shell -i bash -p git curl jq nix gnutar python3
# shellcheck shell=bash

set -euo pipefail
shopt -s inherit_errexit

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
PATCHES_DIR="$SCRIPT_DIR/patches"
RC_JSON="$SCRIPT_DIR/rc.json"
GIT_JSON="$SCRIPT_DIR/git.json"
TMP_DIR=$(mktemp -d)
trap 'rm -rf "$TMP_DIR"' EXIT

# Commits on mesa main before the git overlay is bumped. Without a floor every
# commit would rebuild the whole cache.
MIN_GIT_COMMITS="${MIN_GIT_COMMITS:-50}"

NIXPKGS_MESA_PATH="pkgs/development/libraries/mesa"
GITHUB_API="https://api.github.com/repos/NixOS/nixpkgs/contents"
GITLAB_ARCHIVE="https://gitlab.freedesktop.org/mesa/mesa/-/archive"
GITLAB_API="https://gitlab.freedesktop.org/api/v4/projects/mesa%2Fmesa"

info()  { echo "==> $1"; }
error() { echo "ERROR: $1" >&2; exit 1; }

# --- Sync patches from nixpkgs ---
sync_patches() {
  info "Syncing patches from nixpkgs..."
  mkdir -p "$PATCHES_DIR"

  local api_resp
  api_resp=$(curl -sf "$GITHUB_API/$NIXPKGS_MESA_PATH" 2>/dev/null) \
    || error "Failed to fetch nixpkgs mesa directory from GitHub API"

  local patch_urls
  patch_urls=$(echo "$api_resp" | jq -r '.[] | select(.name | endswith(".patch")) | .download_url')

  local new_count=0
  while IFS= read -r url; do
    [ -z "$url" ] && continue
    local name
    name=$(basename "$url")
    local dest="$PATCHES_DIR/$name"

    if [ -f "$dest" ]; then
      local tmp="$TMP_DIR/$name"
      curl -sf "$url" -o "$tmp" || { echo "  WARN: failed to download $name, skipping"; continue; }
      if ! cmp -s "$dest" "$tmp"; then
        info "  Updated: $name"
        cp "$tmp" "$dest"
        new_count=$((new_count + 1))
      fi
    else
      info "  New: $name"
      curl -sf "$url" -o "$dest" || { echo "  WARN: failed to download $name, skipping"; continue; }
      new_count=$((new_count + 1))
    fi
  done <<< "$patch_urls"

  # Remove local patches no longer in nixpkgs
  for existing in "$PATCHES_DIR"/*.patch; do
    [ -f "$existing" ] || continue
    local basename
    basename=$(basename "$existing")
    if ! echo "$patch_urls" | grep -qF "$basename"; then
      info "  Removed stale: $basename"
      rm "$existing"
    fi
  done

  if [ "$new_count" -eq 0 ]; then
    info "  Patches up to date."
  fi
}

# --- Compute SRI hash for a source tarball ---
compute_hash() {
  local path="$1"
  local dir="$TMP_DIR/src"
  rm -rf "$dir"
  mkdir -p "$dir"
  tar -xzf "$path" -C "$dir"
  local roots=("$dir"/*)
  if [ "${#roots[@]}" -eq 1 ] && [ -d "${roots[0]}" ]; then
    dir="${roots[0]}"
  fi
  local hash
  hash=$(nix hash path --sri "$dir")
  [[ "$hash" =~ ^sha256-[A-Za-z0-9+/]{43}=$ ]] || error "Invalid hash for $path: '$hash'"
  echo "$hash"
}

# --- List the crates.io wraps of a source tarball as fetchCrate args ---
# Each pin carries its own list: nixpkgs' wraps.json tracks the release, and
# mesa main adds crates before nixpkgs does.
extract_wraps() {
  local tarball="$1" dir="$TMP_DIR/wraps"
  rm -rf "$dir"
  mkdir -p "$dir"
  tar -xzf "$tarball" -C "$dir" --wildcards --no-wildcards-match-slash '*/subprojects/*.wrap'     || error "No subprojects/*.wrap in $tarball"

  local f url hash pname version sri
  for f in "$dir"/*/subprojects/*.wrap; do
    read -r url hash < <(awk -F' *= *' '
      /^\[/ { sec = $0 }
      sec == "[wrap-file]" && $1 == "source_url" { url = $2 }
      sec == "[wrap-file]" && $1 == "source_hash" { hash = $2 }
      END { print url, hash }' "$f")
    [[ "$url" =~ crates\.io/(api/v1/)?crates/([^/]+)/([^/]+)/download ]] || continue
    pname="${BASH_REMATCH[2]}"
    version="${BASH_REMATCH[3]}"
    sri=$(nix hash convert --hash-algo sha256 --to sri "$hash")
    [[ "$sri" =~ ^sha256-[A-Za-z0-9+/]{43}=$ ]] || error "Invalid wrap hash for $pname: '$sri'"
    jq -n --arg pname "$pname" --arg version "$version" --arg hash "$sri" \
      '{pname: $pname, version: $version, hash: $hash}'
  done | jq -s 'sort_by(.pname)'
}

# --- Write a {version, rev, hash, wraps} overlay pin ---
write_pin() {
  local file="$1" version="$2" rev="$3" hash="$4" wraps="$5"
  jq -n --arg version "$version" --arg rev "$rev" --arg hash "$hash" --argjson wraps "$wraps" \
    '{version: $version, rev: $rev, hash: $hash, wraps: $wraps}' > "$file"
}

# --- Update RC overlay ---
update_rc() {
  info "Finding latest mesa RC tag..."

  local tags
  tags=$(git ls-remote --tags https://gitlab.freedesktop.org/mesa/mesa.git 2>/dev/null) \
    || error "Failed to list mesa tags"

  local latest_rc
  latest_rc=$(echo "$tags" \
    | grep -oP 'refs/tags/mesa-\K[0-9]+\.[0-9]+\.[0-9]+-rc[0-9]+$' \
    | sort -V | tail -1)

  [ -z "$latest_rc" ] && error "No RC tags found"
  info "  Latest RC: $latest_rc"

  # A final release supersedes its own RCs. The $ anchors matter -- without them
  # the "final" pattern also matches the release part of an -rcN tag.
  local latest_final rc_base
  latest_final=$(echo "$tags" \
    | grep -oP 'refs/tags/mesa-\K[0-9]+\.[0-9]+\.[0-9]+$' \
    | sort -V | tail -1)
  rc_base="${latest_rc%%-rc*}"
  if [ -n "$latest_final" ] \
    && [ "$(printf '%s\n%s\n' "$rc_base" "$latest_final" | sort -V | head -1)" = "$rc_base" ]; then
    info "  WARNING: RC $latest_rc superseded by final release $latest_final (mesa.rc falls back to nixpkgs mesa)"
  fi

  local tag="mesa-$latest_rc"
  local current_rev
  current_rev=$(jq -r '.rev // ""' "$RC_JSON" 2>/dev/null || echo "")

  if [ "$tag" = "$current_rev" ]; then
    info "  RC already up to date ($tag)"
    return
  fi

  local tarball_url="$GITLAB_ARCHIVE/$tag/$tag.tar.gz"
  info "  Current: $current_rev"
  info "  Downloading $tarball_url ..."
  curl -sf "$tarball_url" -o "$TMP_DIR/rc.tar.gz" || error "Failed to download RC tarball"

  info "  Computing hash..."
  local hash
  hash=$(compute_hash "$TMP_DIR/rc.tar.gz")
  info "  Hash: $hash"
  local wraps
  wraps=$(extract_wraps "$TMP_DIR/rc.tar.gz")
  write_pin "$RC_JSON" "$latest_rc" "$tag" "$hash" "$wraps"
  info "  RC updated: $latest_rc"
}

# --- Update git overlay ---
update_git() {
  info "Finding latest mesa main branch commit..."

  local git_rev
  git_rev=$(git ls-remote --heads https://gitlab.freedesktop.org/mesa/mesa.git main 2>/dev/null \
    | awk '{print $1}')

  [ -z "$git_rev" ] && error "Could not fetch main branch HEAD"
  info "  Latest main: $git_rev"

  local current_rev
  current_rev=$(jq -r '.rev // ""' "$GIT_JSON" 2>/dev/null || echo "")

  if [ "$git_rev" = "$current_rev" ]; then
    info "  Git already up to date ($git_rev)"
    return
  fi

  # Check minimum interval between git pin bumps.
  local min_interval_str min_interval_sec last_updated now
  min_interval_str=$(python3 -c "
import tomllib
try:
    with open('$SCRIPT_DIR/config.toml', 'rb') as f:
        data = tomllib.load(f)
    print(data.get('updater', {}).get('min-interval', '24h'))
except Exception:
    print('24h')
" 2>/dev/null || echo "24h")

  min_interval_sec=$(python3 -c "
s = '$min_interval_str'.strip().lower()
if s.endswith('h'): print(int(float(s[:-1]) * 3600))
elif s.endswith('d'): print(int(float(s[:-1]) * 86400))
elif s.endswith('m'): print(int(float(s[:-1]) * 60))
else: print(int(float(s)))
" 2>/dev/null || echo 86400)

  if [ -n "$current_rev" ] && [ -f "$GIT_JSON" ]; then
    last_updated=$(git -C "$SCRIPT_DIR" log -1 --format=%ct -- "$GIT_JSON" 2>/dev/null || true)
    [ -n "$last_updated" ] || last_updated=$(stat -c %Y "$GIT_JSON" 2>/dev/null || echo 0)
    now=$(date +%s)
    if [ "$last_updated" -gt 0 ] && [ $((now - last_updated)) -lt "$min_interval_sec" ]; then
      info "  Git pin was updated $(( (now - last_updated) / 3600 ))h ago (< $min_interval_str min-interval); skipping git bump"
      return
    fi
  fi

  # Fail open: if the count cannot be determined (API error, current_rev gone,
  # first-ever seed) we bump.
  if [ -n "$current_rev" ]; then
    local count
    count=$(curl -sf "$GITLAB_API/repository/compare?from=${current_rev}&to=${git_rev}&straight=true" 2>/dev/null \
              | jq -r '.commits | length' 2>/dev/null || echo "")
    if [[ "$count" =~ ^[0-9]+$ ]]; then
      if [ "$count" -lt "$MIN_GIT_COMMITS" ]; then
        info "  Only $count new commit(s) since $current_rev (< $MIN_GIT_COMMITS); skipping git bump"
        return
      fi
      info "  $count new commit(s) since current pin (>= $MIN_GIT_COMMITS)"
    else
      info "  Could not determine commit distance; bumping anyway"
    fi
  fi

  local tarball_url="$GITLAB_ARCHIVE/$git_rev/mesa-$git_rev.tar.gz"
  info "  Current: $current_rev"
  info "  Downloading $tarball_url ..."
  curl -sf "$tarball_url" -o "$TMP_DIR/git.tar.gz" || error "Failed to download git tarball"

  info "  Computing hash..."
  local hash
  hash=$(compute_hash "$TMP_DIR/git.tar.gz")
  info "  Hash: $hash"

  # VERSION lands in the derivation name, so gate it to a safe charset. Anything
  # missing, unreadable or unsafe falls through to the short-rev warning below.
  local git_version version
  git_version=$(tar -xzOf "$TMP_DIR/git.tar.gz" --wildcards --no-wildcards-match-slash '*/VERSION' 2>/dev/null | head -1 | tr -d '\r' || true)
  if [[ "$git_version" =~ ^[A-Za-z0-9._+-]+$ ]]; then
    version="${git_version}-${git_rev:0:7}"
  else
    version="${git_rev:0:7}"
    info "  WARNING: could not read a usable VERSION from source; using bare short rev $version"
  fi
  local wraps
  wraps=$(extract_wraps "$TMP_DIR/git.tar.gz")
  write_pin "$GIT_JSON" "$version" "$git_rev" "$hash" "$wraps"
  info "  Git updated: $version"
}

# --- Main ---
main() {
  echo "Mesa overlay updater"
  echo "===================="

  sync_patches
  update_rc
  update_git

  echo ""
  info "Done. Review changes with: git diff $SCRIPT_DIR"
}

main "$@"
