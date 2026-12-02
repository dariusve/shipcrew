#!/bin/bash
# verify.sh for an iOS app. Builds this checkout, drives it on its own
# simulator with launch arguments, and keeps screenshots as evidence.
#
#   verify.sh doctor                      is the build worth driving?
#   verify.sh build                       build this checkout
#   verify.sh state                       print the checkout's source state
#   verify.sh shoot <name> [opts] -- <launch args>
#       --wait <s>          seconds before the screenshot (default 8)
#       --appearance <m>    light | dark (default light)
#       --at <lat,lon>      simulated location (default: none)
#       --text-size <s>     simctl content size (default large)
#       --keep              reuse the installed app and its data
#   verify.sh replay [name ...]           shoot each name again on this build,
#                                         as today's manifest last recorded it
#   verify.sh cleanup [--delete]          stop the app, shut (or delete) the simulator
#
# Fill in the block below when you copy this into a repo. Every value can
# also be set from the environment, which is how the template is tested.
set -euo pipefail

# ---- This app -------------------------------------------------------------
APP_NAME=${VERIFY_APP_NAME:-SmokeApp}                # used in names only
BUNDLE=${VERIFY_BUNDLE:-com.example.SmokeApp}
PROJECT=${VERIFY_PROJECT:-SmokeApp.xcodeproj}        # or MyApp.xcworkspace
SCHEME=${VERIFY_SCHEME:-SmokeApp}
PRODUCT=${VERIFY_PRODUCT:-$SCHEME}                # <PRODUCT>.app
SIM_DEVICE=${VERIFY_SIM_DEVICE:-iPhone 17 Pro}    # a name from: xcrun simctl list devicetypes
# Paths whose changes make a build stale. Name the source folders: "." also
# counts docs and scripts, and every edit there would force a rebuild.
SOURCE_PATHS=${VERIFY_SOURCE_PATHS:-SmokeApp SmokeApp.xcodeproj}
# Launch arguments every shot needs (skip onboarding, silence prompts).
read -r -a BASE_ARGS <<<"${VERIFY_BASE_ARGS:-}"
# Permissions granted before launch, e.g. "photos camera location-always".
GRANTS=${VERIFY_GRANTS:-photos}
# Simulator locale, e.g. en_GB. Empty leaves the simulator's own.
LOCALE=${VERIFY_LOCALE:-}

# Runs after each clean install, before launch. $1 is the app's data
# container. Copy seed files here if a launch argument reads them.
seed_app() {
  mkdir -p "$1/Documents"
  echo seeded >"$1/Documents/seed.txt"
}
# ---------------------------------------------------------------------------

# This file lives at .claude/skills/verify-<app>/scripts/verify.sh
REPO=${VERIFY_REPO:-$(cd "$(dirname "$0")/../../../.." && pwd)}
# Each checkout (a worktree, a second clone) gets its own simulator and build
# folder, so two of them never install over each other or share a stamp.
KEY=$(printf '%s' "$REPO" | shasum | cut -c1-6)
SLUG=$(echo "$APP_NAME" | tr '[:upper:] ' '[:lower:]-')-$KEY
SIM_NAME=${VERIFY_SIM_NAME:-Verify-$APP_NAME-$KEY}
DERIVED=${VERIFY_DERIVED:-/tmp/verify-$SLUG-dd}
RUN=${VERIFY_RUN:-$REPO/tmp/verify/$(date +%Y-%m-%d)}   # must be git-ignored
APP="$DERIVED/Build/Products/Debug-iphonesimulator/$PRODUCT.app"
STAMP="$DERIVED/verify-stamp.txt"
INSTALLED="$DERIVED/installed.txt"   # "<simulator id> <stamp>" of the installed app
LOCK="$DERIVED.lock"

# What the build was made from: the commit, the list of changed files, the
# diff of tracked files and the contents of untracked ones, so a screenshot
# can never pass for a different state of the code.
source_state() {
  local head files diff untracked
  head=$(git -C "$REPO" rev-parse --short HEAD)
  # shellcheck disable=SC2086
  files=$(git -C "$REPO" status --porcelain -- $SOURCE_PATHS | shasum | cut -c1-8)
  # shellcheck disable=SC2086
  diff=$(git -C "$REPO" diff HEAD -- $SOURCE_PATHS | shasum | cut -c1-8)
  # New files are untracked, so git diff never sees what is in them.
  # shellcheck disable=SC2086
  untracked=$(cd "$REPO" && { git ls-files -z --others --exclude-standard -- $SOURCE_PATHS |
    xargs -0 shasum 2>/dev/null || true; } | shasum | cut -c1-8)
  echo "$head files:$files diff:$diff new:$untracked"
}

# One run at a time per checkout: parallel testers would otherwise uninstall
# each other's app mid-shot. A lock left by a dead process is taken over.
lock() {
  local waited=0 holder
  until mkdir "$LOCK" 2>/dev/null; do
    holder=$(cat "$LOCK/pid" 2>/dev/null || true)
    if [[ -n "$holder" ]] && ! kill -0 "$holder" 2>/dev/null; then
      rm -rf "$LOCK"; continue
    fi
    if [[ $waited -ge 900 ]]; then
      echo "FAIL  $LOCK still held by pid ${holder:-?} after ${waited}s" >&2; exit 1
    fi
    [[ $((waited % 30)) -eq 0 ]] && echo "waiting for another run (pid ${holder:-?}) to finish" >&2
    sleep 1; waited=$((waited + 1))
  done
  echo $$ >"$LOCK/pid"
  trap 'rm -rf "$LOCK"' EXIT
}

sim_udid() {
  xcrun simctl list devices | { grep -F "$SIM_NAME (" || true; } | head -1 |
    sed -E 's/.*\(([0-9A-F-]{36})\).*/\1/'
}

die() { echo "FAIL  $*" >&2; exit 1; }

# Launch arguments go into the manifest as data, never as shell text: each
# one hex-encoded behind an "x" (a lone "x" is an empty argument), separated
# by spaces. Replay decodes them into an array; nothing from the manifest is
# ever run through the shell.
encode_args() {
  local a out=""
  for a in "$@"; do
    out+="x$(printf '%s' "$a" | od -An -tx1 -v | tr -d ' \n') "
  done
  printf '%s' "${out% }"
}

decode_args() {   # $1: an encoded column. Sets ARGS; fails on anything else.
  local re='^x([0-9a-f][0-9a-f])*$' tok a toks=()
  ARGS=()
  read -r -a toks <<<"$1"
  for tok in ${toks[@]+"${toks[@]}"}; do
    [[ "$tok" =~ $re ]] || return 1
    # Not printf -v: on bash 3.2 an empty result there reuses the previous
    # call's, so an empty argument would repeat the one before it. The dot
    # keeps trailing newlines through the command substitution.
    a=$(printf '%b.' "$(printf '%s' "${tok#x}" | sed 's/../\\x&/g')")
    a=${a%.}
    ARGS+=("$a")
  done
}

ensure_sim() {
  UDID=$(sim_udid)
  if [[ -z "$UDID" ]]; then
    # No runtime given: simctl picks the newest one the device supports.
    UDID=$(xcrun simctl create "$SIM_NAME" "$SIM_DEVICE") || die "could not create simulator $SIM_NAME"
    echo "created simulator $SIM_NAME $UDID" >&2
  fi
  [[ -n "$UDID" ]] || die "no simulator id for $SIM_NAME"
  xcrun simctl boot "$UDID" 2>/dev/null || true   # fails when already booted
  xcrun simctl bootstatus "$UDID" -b >/dev/null 2>&1 || true
  if [[ -n "$LOCALE" && "$(xcrun simctl spawn "$UDID" defaults read -g AppleLocale 2>/dev/null)" != "$LOCALE" ]]; then
    xcrun simctl spawn "$UDID" defaults write -g AppleLocale -string "$LOCALE" || die "could not set locale"
    xcrun simctl spawn "$UDID" defaults write -g AppleLanguages -array "${LOCALE%%_*}" || die "could not set language"
    xcrun simctl shutdown "$UDID" 2>/dev/null || true
    xcrun simctl boot "$UDID" || die "could not boot $SIM_NAME"
    xcrun simctl bootstatus "$UDID" -b >/dev/null 2>&1 || true
  fi
}

# Install this build and remember it, so --keep can tell when the app on the
# simulator is an older build than the one the manifest will name.
install_app() {
  xcrun simctl install "$UDID" "$APP" || die "could not install $APP"
  echo "$UDID $(cat "$STAMP")" >"$INSTALLED"
}

cmd_build() {
  local kind=-project
  [[ "$PROJECT" == *.xcworkspace ]] && kind=-workspace
  mkdir -p "$DERIVED"
  rm -f "$STAMP"
  xcodebuild build "$kind" "$REPO/$PROJECT" -scheme "$SCHEME" -configuration Debug \
    -destination 'generic/platform=iOS Simulator' -derivedDataPath "$DERIVED" -quiet
  source_state >"$STAMP"
  echo "built $(cat "$STAMP")"
}

cmd_doctor() {
  local ok=0 udid
  udid=$(sim_udid)
  if [[ -n "$udid" ]]; then echo "ok    simulator $SIM_NAME $udid"; else echo "note  simulator $SIM_NAME missing; shoot makes it"; fi
  if [[ ! -d "$APP" ]]; then
    echo "FAIL  no build at $APP; run: verify.sh build"; ok=1
  elif [[ ! -f "$STAMP" ]]; then
    echo "FAIL  the last build did not finish; run: verify.sh build"; ok=1
  elif [[ "$(cat "$STAMP")" != "$(source_state)" ]]; then
    echo "FAIL  build is from [$(cat "$STAMP")], checkout is [$(source_state)]; run: verify.sh build"; ok=1
  else
    echo "ok    build matches checkout [$(cat "$STAMP")]"
  fi
  # Evidence inside the repo must be ignored, or each shot would change the
  # source state and could be committed by accident.
  if [[ "$RUN" == "$REPO"/* ]] && ! git -C "$REPO" check-ignore -q "$RUN/manifest.tsv"; then
    echo "FAIL  $RUN is not git-ignored; add tmp/ to .gitignore"; ok=1
  fi
  echo "evidence goes to $RUN"
  return $ok
}

# Manifest columns, tab-separated: name, time, build stamp, result ("ok
# <appearance> <text size> <location> <file>" or "CRASHED"), the arguments
# for reading (display only, never run), the arguments encoded for replay.
cmd_shoot() {
  local name=${1:?shoot needs a name}; shift
  [[ "$name" =~ ^[A-Za-z0-9][A-Za-z0-9._-]*$ ]] || die "a shot name is letters, digits, . _ - (got: $name)"
  local shown="" encoded
  [[ $# -gt 0 ]] && shown=$(printf '%q ' "$@")
  encoded=$(encode_args "$@")
  local wait=8 appearance=light where="" size=large keep=0
  while [[ $# -gt 0 && "$1" != "--" ]]; do
    case "$1" in
      --wait) wait=${2:?--wait needs seconds}; shift 2 ;;
      --appearance) appearance=${2:?--appearance needs light or dark}; shift 2 ;;
      --at) where=${2:?--at needs lat,lon}; shift 2 ;;
      --text-size) size=${2:?--text-size needs a size}; shift 2 ;;
      --keep) keep=1; shift ;;
      *) echo "unknown option $1" >&2; exit 2 ;;
    esac
  done
  [[ "${1:-}" == "--" ]] && shift
  cmd_doctor >/dev/null || { cmd_doctor >&2; exit 1; }
  local stamp
  stamp=$(cat "$STAMP")
  ensure_sim
  mkdir -p "$RUN" || die "could not create $RUN"
  xcrun simctl terminate "$UDID" "$BUNDLE" >/dev/null 2>&1 || true
  if [[ $keep -eq 0 ]]; then
    # A clean install per shot: data left by one state must not show in the next.
    xcrun simctl uninstall "$UDID" "$BUNDLE" >/dev/null 2>&1 || true
    install_app
    local container
    container=$(xcrun simctl get_app_container "$UDID" "$BUNDLE" data) || die "no data container for $BUNDLE"
    seed_app "$container"
    for service in $GRANTS; do
      xcrun simctl privacy "$UDID" grant "$service" "$BUNDLE" 2>/dev/null || true
    done
  elif ! xcrun simctl get_app_container "$UDID" "$BUNDLE" app >/dev/null 2>&1; then
    die "--keep needs the app installed on $SIM_NAME; shoot once without --keep first"
  elif [[ "$(cat "$INSTALLED" 2>/dev/null || true)" != "$UDID $stamp" ]]; then
    # --keep keeps the data, not the binary. Installing over the app replaces
    # it and leaves its data container in place.
    echo "note  the app on $SIM_NAME is not this build; installing this one over it (data kept)" >&2
    install_app
  fi
  xcrun simctl ui "$UDID" appearance "$appearance" >/dev/null 2>&1 || true
  xcrun simctl ui "$UDID" content_size "$size" >/dev/null 2>&1 || true
  # The simulator keeps its location between launches; clear it unless asked.
  if [[ -n "$where" ]]; then
    xcrun simctl location "$UDID" set "$where" || die "could not set location $where"
  else
    xcrun simctl location "$UDID" clear >/dev/null 2>&1 || true
  fi
  xcrun simctl status_bar "$UDID" override --time 9:41 --batteryState charged \
    --batteryLevel 100 --cellularMode active --cellularBars 4 --wifiBars 3 >/dev/null 2>&1 || true
  # Never overwrite evidence: a report from an earlier round may cite it.
  local out="$RUN/$name.png" n=2
  while [[ -e "$out" ]]; do out="$RUN/$name-$n.png"; n=$((n + 1)); done
  xcrun simctl launch "$UDID" "$BUNDLE" ${BASE_ARGS[@]+"${BASE_ARGS[@]}"} "$@" >/dev/null ||
    die "could not launch $BUNDLE"
  sleep "$wait" || die "bad --wait: $wait"
  # Read the list whole first: grep -q closing the pipe early fails it under pipefail.
  # The label is UIKitApplication:<bundle>[...]; the bracket stops com.x.App
  # from matching a running com.x.AppWidget.
  local running
  running=$(xcrun simctl spawn "$UDID" launchctl list 2>/dev/null || true)
  if [[ "$running" != *"UIKitApplication:${BUNDLE}["* ]]; then
    printf '%s\t%s\t%s\tCRASHED\t%s\t%s\n' "$name" "$(date +%H:%M:%S)" "$stamp" "$shown" "$encoded" >>"$RUN/manifest.tsv"
    die "the app is not running $wait s after launch (crash?)"
  fi
  xcrun simctl io "$UDID" screenshot --type png "$out" >/dev/null || die "screenshot failed"
  [[ -s "$out" ]] || { rm -f "$out"; die "the screenshot at $out is missing or empty"; }
  printf '%s\t%s\t%s\tok %s %s %s %s\t%s\t%s\n' "$name" "$(date +%H:%M:%S)" "$stamp" \
    "$appearance" "$size" "${where:-no-location}" "$(basename "$out")" "$shown" "$encoded" \
    >>"$RUN/manifest.tsv" || die "could not write $RUN/manifest.tsv"
  echo "$out"
}

# Rerun shots on the current build: after a fix, the states that passed
# before are checked again, not only the one that failed. A shot counts only
# when it exits 0, leaves a non-empty screenshot, and its manifest row names
# that file and the current build.
cmd_replay() {
  local manifest="$RUN/manifest.tsv" name row out rc stamp passed=0 failed=0
  local names=()
  [[ -f "$manifest" ]] || die "no manifest at $manifest"
  cmd_doctor >/dev/null || { cmd_doctor >&2; exit 1; }
  stamp=$(cat "$STAMP")
  if [[ $# -gt 0 ]]; then
    names=("$@")
  else
    while IFS= read -r name; do names+=("$name"); done < <(cut -f1 "$manifest" | awk 'NF && !seen[$0]++')
  fi
  [[ ${#names[@]} -gt 0 ]] || die "nothing to replay in $manifest"
  for name in "${names[@]}"; do
    row=$(awk -F'\t' -v n="$name" '$1 == n { r = $0 } END { print r }' "$manifest")
    if [[ -z "$row" ]]; then
      echo "FAIL  $name: not in $manifest" >&2; failed=$((failed + 1)); continue
    fi
    if [[ $(awk -F'\t' '{ print NF }' <<<"$row") -ne 6 ]] || ! decode_args "$(cut -f6 <<<"$row")"; then
      echo "FAIL  $name: its manifest row has no readable arguments (written before 0.3.0?); shoot it again" >&2
      failed=$((failed + 1)); continue
    fi
    # set -e must be on inside the shot. Called from an if or after ||, bash
    # turns it off, and a failed step would run on and record a pass.
    set +e
    out=$(set -e; cmd_shoot "$name" ${ARGS[@]+"${ARGS[@]}"})
    rc=$?
    set -e
    if [[ $rc -eq 0 && "$out" == "$RUN"/* && -s "$out" ]] &&
      awk -F'\t' -v n="$name" -v s="$stamp" -v f="${out##*/}" \
        '$1 == n && $3 == s { k = split($4, w, " "); if (w[1] == "ok" && w[k] == f) hit = 1 } END { exit !hit }' "$manifest"; then
      echo "ok    $name $out"; passed=$((passed + 1))
    else
      echo "FAIL  $name (exit $rc)" >&2; failed=$((failed + 1))
    fi
  done
  echo "replayed $passed, failed $failed, build [$stamp]"
  [[ $failed -eq 0 ]]
}

cmd_cleanup() {
  UDID=$(sim_udid)
  [[ -z "$UDID" ]] && return 0
  xcrun simctl terminate "$UDID" "$BUNDLE" >/dev/null 2>&1 || true
  xcrun simctl status_bar "$UDID" clear >/dev/null 2>&1 || true
  xcrun simctl shutdown "$UDID" 2>/dev/null || true
  if [[ "${1:-}" == "--delete" ]]; then
    xcrun simctl delete "$UDID"
    echo "deleted $SIM_NAME; evidence kept in $RUN"
  else
    echo "stopped $SIM_NAME; evidence kept in $RUN"
  fi
}

usage() {
  awk 'NR > 1 && /^#/ { sub(/^# ?/, ""); print; next } NR > 1 { exit }' "$0"
}

case "${1:-}" in
  doctor) cmd_doctor ;;
  state) source_state ;;
  build) lock; cmd_build ;;
  shoot) shift; lock; cmd_shoot "$@" ;;
  replay) shift; lock; cmd_replay "$@" ;;
  cleanup) shift; lock; cmd_cleanup "$@" ;;
  *) usage; exit 2 ;;
esac
