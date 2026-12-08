#!/usr/bin/env bash
# Local macOS build of Ghostty with Quick Terminal tabs (PR #9857).
#
# Branch `local` = adrum/next (the PR + adrum's follow-up fixes)
#                + upstream/main (latest Ghostty)
#                + our own feature branches on the fork (FEATURES below).
# Each feature lives on its own branch in origin (cgrossde/ghostty), so it can
# be updated, rebased or dropped on its own. `local` only ever merges them.
#
#   ./local-build.sh update    merge upstream/main and FEATURES; push to fork
#   ./local-build.sh tabs      review new third-party tab commits (adrum), merge on "y"
#   ./local-build.sh build     build Ghostty.app (ReleaseFast, native arch)
#   ./local-build.sh install   sign a staged copy, then quit Ghostty and swap it into /Applications
#   ./local-build.sh release   sign, notarize and publish the current build as the
#                              cgrossde/tap/ghostty-fork cask (asks before publishing)
#   ./local-build.sh           update, build, install
#
# New feature: branch off `local`, commit, `git push origin <branch>`,
# add it to FEATURES. To drop one, remove it from FEATURES and
# `git revert -m 1 <its merge commit>` on local.
#
# Trust: upstream (ghostty-org) and our own fork merge automatically.
# Third-party code (adrum) is never merged without `tabs`, which shows the
# commits, the files touched outside the Quick Terminal UI, and any lines
# using sensitive APIs, then asks. Anything outside macos/Sources/Features/
# QuickTerminal (Zig, build files, entitlements, plist) deserves a real read.
#
# Merge conflicts: rerere is enabled, so a conflict resolved once is
# replayed automatically next time. Resolve, `git commit`, re-run.
set -euo pipefail
cd "$(dirname "$0")"

TAB_REMOTE=adrum          # https://github.com/adrum/ghostty
TAB_BRANCH=next           # PR branch + fixes; use feat/quickterm-with-tab for the bare PR
FEATURES=(              # branches on origin merged into local, in order
  feat/qt-sidebar
  feat/qt-tab-activity
  feat/scrollback-restore
  fix/links
)
SIGN_IDENTITY="${SIGN_IDENTITY:-Developer ID Application}"
APP=macos/build/ReleaseLocal/Ghostty.app
DEST=/Applications/Ghostty.app
BUILT=macos/build/ReleaseLocal/.local-build-commit
RELEASES_REPO=cgrossde/Releases   # public; holds only the notarized zip
TAP_REPO=cgrossde/homebrew-tap
CASK=ghostty-fork

# Sign an app bundle inside-out with hardened runtime, as upstream's release
# workflow does. A stable identity keeps the Accessibility grant (global
# keybinds) across rebuilds. Pass --timestamp for notarization; local
# installs skip the timestamp server.
sign_app() {
  local app=$1 ts=$2
  local sp="$app/Contents/Frameworks/Sparkle.framework/Versions/B"
  local sign=(codesign --force "$ts" -o runtime -s "$SIGN_IDENTITY")
  for p in "$sp/XPCServices/Downloader.xpc" "$sp/XPCServices/Installer.xpc" \
           "$sp/Autoupdate" "$sp/Updater.app" \
           "$app/Contents/Frameworks/Sparkle.framework" \
           "$app/Contents/PlugIns/DockTilePlugin.plugin"; do
    if [[ -e "$p" ]]; then "${sign[@]}" "$p" 2>/dev/null; fi
  done
  "${sign[@]}" --entitlements macos/Ghostty.entitlements "$app" 2>/dev/null
  codesign --verify --deep --strict "$app"
}

update() {
  [[ "$(git branch --show-current)" == local ]] || { echo "not on branch 'local'" >&2; exit 1; }
  git diff --quiet && git diff --cached --quiet || { echo "working tree not clean" >&2; exit 1; }
  git fetch --quiet upstream
  git merge --no-edit upstream/main
  git fetch --quiet origin
  for f in "${FEATURES[@]}"; do
    if git rev-parse --verify --quiet "origin/$f" >/dev/null; then
      git merge --no-edit "origin/$f"
    else
      echo "skip $f (not on origin yet)"
    fi
  done
  git push --quiet origin local
  git fetch --quiet "$TAB_REMOTE"
  local n; n=$(git rev-list --count --no-merges "local..$TAB_REMOTE/$TAB_BRANCH")
  [[ "$n" == 0 ]] || echo "$n new tab commit(s) from $TAB_REMOTE/$TAB_BRANCH: review with ./local-build.sh tabs"
}

tabs() {
  [[ "$(git branch --show-current)" == local ]] || { echo "not on branch 'local'" >&2; exit 1; }
  git diff --quiet && git diff --cached --quiet || { echo "working tree not clean" >&2; exit 1; }
  git fetch --quiet "$TAB_REMOTE"
  local ref="$TAB_REMOTE/$TAB_BRANCH" base
  base=$(git merge-base local "$ref")
  if [[ "$(git rev-list --count --no-merges "local..$ref")" == 0 ]]; then echo "no new tab commits"; return; fi
  # Upstream commits adrum merged in are already trusted; show only his own work.
  echo "== New commits (excluding upstream merges)"
  git log --oneline --no-merges "local..$ref" --not upstream/main
  echo; echo "== Files touched outside the Quick Terminal UI"
  # Three-dot: only what the branch added since it last shared history with local.
  git diff --stat "local...$ref" -- . ':!macos/Sources/Features/QuickTerminal' ':!README.md' ':!local-build.sh' | tail -20
  echo; echo "== Added lines using sensitive APIs"
  git diff "local...$ref" -- . ':!local-build.sh' | grep '^+' | grep -nE 'Process\(|NSTask|/bin/|osascript|AppleScript|URLSession|https?://|NSWorkspace|FileManager|write\(to|Keychain|SecItem|dlopen|CGEvent|AXIs|entitlement|curl|wget|std\.process|std\.http|ChildProcess|execve' || echo "(none)"
  echo; read -r -p "Merge $ref into local? Full diff: git diff local...$ref  [y/N] " ok
  [[ "$ok" == y ]] || { echo "not merged"; return; }
  git merge --no-edit "$ref"
  git push --quiet origin local
}

zig_bin() {
  # Use the Homebrew Zig matching build.zig.zon's minimum major.minor.
  local want stable formula
  want=$(sed -n 's/.*minimum_zig_version = "\([0-9]*\.[0-9]*\).*/\1/p' build.zig.zon)
  stable=$(brew info --json=v2 zig | python3 -c 'import json,sys;print(json.load(sys.stdin)["formulae"][0]["versions"]["stable"])')
  if [[ "$stable" == "$want".* ]]; then formula=zig; else formula="zig@$want"; fi
  brew list "$formula" >/dev/null 2>&1 || brew install --quiet "$formula" >&2
  echo "$(brew --prefix "$formula")/bin/zig"
}

build() {
  xcrun -sdk macosx metal --version >/dev/null 2>&1 || xcodebuild -downloadComponent MetalToolchain
  local zig; zig=$(zig_bin)
  echo "Building with $("$zig" version) ..."
  "$zig" build -Doptimize=ReleaseFast -Dxcframework-target=native
  # Remember what was built, so release can refuse a stale or dirty build.
  { git rev-parse HEAD; git status --porcelain --untracked-files=no | head -1; } > "$BUILT"
}

install() {
  [[ -d "$APP" ]] || { echo "no build at $APP; run build first" >&2; exit 1; }
  # pgrep misses the running app in some environments; match the
  # installed binary's path with ps instead.
  ghostty_running() { ps -axo comm= | grep -xF "$DEST/Contents/MacOS/ghostty" >/dev/null; }
  local stage=macos/build/install-stage/Ghostty.app
  local log=local-debug/install.log

  if [[ -z "${LOCAL_BUILD_DETACHED:-}" ]]; then
    # Copy and sign a staged app while Ghostty keeps running.
    rm -rf "$(dirname "$stage")"
    mkdir -p "$(dirname "$stage")"
    ditto "$APP" "$stage"

    sign_app "$stage" --timestamp=none
    echo "Signed $stage"

    if ghostty_running; then
      # This script usually runs inside Ghostty (often under Claude Code),
      # and quitting Ghostty takes down everything started from its
      # terminals. Do the swap in its own session, detached from both.
      mkdir -p local-debug
      LOCAL_BUILD_DETACHED=1 nohup python3 -c \
        'import os, sys; os.setsid(); os.execvp(sys.argv[1], sys.argv[1:])' \
        "$0" install >"$log" 2>&1 </dev/null &
      echo "Ghostty quits now and gets replaced; start it again once the log says Installed. Log: $log"
      exit 0
    fi
  else
    trap '' HUP
    osascript -e 'quit app "Ghostty"' || true
    while ghostty_running; do sleep 0.5; done
  fi

  rm -rf "$DEST"
  mv "$stage" "$DEST"
  echo "Installed $DEST ($(git rev-parse --short HEAD))"
}

# Notarize the current build and publish it as a Homebrew cask, the way the
# dotfiles install Ghostty. Credentials come from ~/.config/apple-release.env
# (DEVELOPER_ID, NOTARY_KEY_ID, NOTARY_KEY_PATH, NOTARY_ISSUER_ID), shared
# with the other release scripts. Builds from a clean `local` only, so the
# published commit is on origin.
release() {
  [[ "$(git branch --show-current)" == local ]] || { echo "not on branch 'local'" >&2; exit 1; }
  git diff --quiet && git diff --cached --quiet || { echo "working tree not clean" >&2; exit 1; }
  [[ -d "$APP" ]] || { echo "no build at $APP; run build first" >&2; exit 1; }
  local env_file="${APPLE_RELEASE_ENV:-$HOME/.config/apple-release.env}"
  # shellcheck source=/dev/null
  [[ -f "$env_file" ]] && source "$env_file"
  : "${NOTARY_KEY_ID:?not set (see $env_file)}" "${NOTARY_KEY_PATH:?not set}" "${NOTARY_ISSUER_ID:?not set}"
  [[ -f "$NOTARY_KEY_PATH" ]] || { echo "NOTARY_KEY_PATH does not exist: $NOTARY_KEY_PATH" >&2; exit 1; }
  local identity="${DEVELOPER_ID:-$SIGN_IDENTITY}"

  # The build must be of a clean HEAD, and HEAD must be on origin.
  local sha; sha=$(git rev-parse --short HEAD)
  [[ "$(cat "$BUILT" 2>/dev/null)" == "$(git rev-parse HEAD)" ]] \
    || { echo "the build is not of a clean HEAD ($sha); run build first" >&2; exit 1; }
  git fetch --quiet origin local
  git merge-base --is-ancestor HEAD origin/local || { echo "HEAD is not on origin/local; run update first" >&2; exit 1; }

  # Upstream version plus build time: unique and increasing.
  local base; base=$(sed -nE 's/^ *\.version = "([0-9.]+).*/\1/p' build.zig.zon)
  local version="${base}.$(date -u +%Y%m%d.%H%M)"
  local tag="ghostty-fork-v${version}"
  local out=macos/build/release
  local app="$out/Ghostty.app" zip="$out/Ghostty-fork-${version}.zip"

  rm -rf "$out"; mkdir -p "$out"
  ditto "$APP" "$app"
  SIGN_IDENTITY="$identity" sign_app "$app" --timestamp
  echo "Signed $app"

  ditto -c -k --keepParent "$app" "$out/notarize.zip"
  xcrun notarytool submit "$out/notarize.zip" --wait \
    --key "$NOTARY_KEY_PATH" --key-id "$NOTARY_KEY_ID" --issuer "$NOTARY_ISSUER_ID"
  xcrun stapler staple "$app"
  spctl -a -t exec -vv "$app"
  ditto -c -k --keepParent "$app" "$zip"
  local sha256; sha256=$(shasum -a 256 "$zip" | cut -d' ' -f1)
  echo "Notarized $zip ($version, $sha)"

  read -r -p "Publish $tag to $RELEASES_REPO and update the $CASK cask? [y/N] " a
  [[ "$a" == y ]] || { echo "not published; the zip stays in $out"; return; }

  gh release create "$tag" --repo "$RELEASES_REPO" --title "Ghostty fork $version" \
    --notes "Ghostty built from cgrossde/ghostty@$(git rev-parse HEAD) (branch local). Signed and notarized, Apple Silicon.

    brew install --cask cgrossde/tap/$CASK" "$zip"

  local tap; tap=$(mktemp -d)
  git clone -q --depth 1 "https://github.com/${TAP_REPO}.git" "$tap"
  mkdir -p "$tap/Casks"
  sed -e "s/__VERSION__/$version/g" -e "s/__SHA256__/$sha256/g" \
    -e "s|__URL__|https://github.com/$RELEASES_REPO/releases/download/$tag/Ghostty-fork-$version.zip|" \
    -e "s/__COMMIT__/$sha/g" \
    local-cask.rb.tmpl > "$tap/Casks/$CASK.rb"
  git -C "$tap" add "Casks/$CASK.rb"
  git -C "$tap" commit -q -m "$CASK $version"
  git -C "$tap" -c credential.helper= -c credential.helper='!gh auth git-credential' push -q origin HEAD:main
  rm -rf "$tap"
  echo "Published $tag; \`brew upgrade --cask $CASK\` installs it"
}

case "${1:-all}" in
  update) update ;;
  tabs) tabs ;;
  build) build ;;
  install) install ;;
  release) release ;;
  all) update; build; install ;;
  *) sed -n '2,16p' "$0"; exit 1 ;;
esac
