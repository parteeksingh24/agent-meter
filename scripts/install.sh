#!/bin/zsh
set -euo pipefail

project_root="${0:A:h:h}"
export PATH="/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"
export GIT_TERMINAL_PROMPT=0
export GH_PROMPT_DISABLED=1
export LC_ALL=C
export GIT_SSH_COMMAND='ssh -o BatchMode=yes -o ConnectTimeout=15'
umask 022

cap_log() {
  /usr/bin/perl -e '
use strict;
use Fcntl qw(:DEFAULT :flock SEEK_SET SEEK_END);
my ($path, $rotate) = @ARGV;
my $limit = 1048576;
open my $lock, ">>", "$path.lock" or die $!;
while (1) {
  my $count = sysread(STDIN, my $chunk, 8192);
  defined $count or die $!;
  flock($lock, LOCK_EX) or die $!;
  if ($rotate && -f $path && -s $path > $limit - $count) {
    rename $path, "$path.1" or die $!;
    truncate("$path.1", $limit) or die $! if -s "$path.1" > $limit;
  }
  sysopen my $out, $path, O_RDWR | O_CREAT, 0600 or die $!;
  my $size = -s $out;
  if ($size > $limit - $count) {
    my $keep = $limit - 65536;
    seek($out, $size - $keep, SEEK_SET) or die $!;
    read($out, my $tail, $keep);
    truncate($out, 0) or die $!;
    seek($out, 0, SEEK_SET);
    print $out $tail;
  }
  seek($out, 0, SEEK_END);
  print $out $chunk;
  close $out or die $!;
  flock($lock, LOCK_UN);
  last unless $count;
}
' -- "$@"
}

say() { print -r -- "$(date '+%F %T') $*"; }
fail() { say "$*" >&2; exit 1; }
plist_value() { /usr/bin/plutil -extract "$2" raw -o - "$1"; }

read_identity() {
  local info="$1/Contents/Info.plist"
  app_name="$(plist_value "$info" CFBundleName)"
  app_executable="$(plist_value "$info" CFBundleExecutable)"
  app_id="$(plist_value "$info" CFBundleIdentifier)"
  [[ -n "$app_name" && "$app_name" != */* && "$app_name" != .* ]] || fail "Invalid bundle name."
  [[ -n "$app_executable" && "$app_executable" != */* ]] || fail "Invalid bundle executable."
  [[ "$app_id" == [A-Za-z0-9]* && "$app_id" != *[^A-Za-z0-9.-]* ]] || fail "Invalid bundle identifier."
  destination="/Applications/$app_name.app"
  staging="/Applications/.$app_id.staging.app"
}

git_remote() {
  if [[ "$origin_url" == https://* ]] && command -v gh >/dev/null; then
    /usr/bin/perl -e 'alarm 120; exec @ARGV or die $!' git -c credential.helper= -c 'credential.helper=!gh auth git-credential' "$@"
  else
    /usr/bin/perl -e 'alarm 120; exec @ARGV or die $!' git "$@"
  fi
}

running_pids() {
  /usr/bin/osascript -l JavaScript - "${1:-$app_id}" <<'JXA' || return 1
ObjC.import('AppKit');
function run(argv) {
  const apps = $.NSRunningApplication.runningApplicationsWithBundleIdentifier(argv[0]);
  const pids = [];
  for (let i = 0; i < apps.count; i++) pids.push(apps.objectAtIndex(i).processIdentifier);
  return pids.join('\n');
}
JXA
}

quit_app() {
  local pids
  pids="$(running_pids "${1:-$app_id}")" || return 1
  [[ -n "$pids" ]] || return 0
  /usr/bin/osascript -l JavaScript - "${1:-$app_id}" <<'JXA' || return 1
ObjC.import('AppKit');
function run(argv) {
  const apps = $.NSRunningApplication.runningApplicationsWithBundleIdentifier(argv[0]);
  for (let i = 0; i < apps.count; i++) apps.objectAtIndex(i).terminate;
}
JXA
  local deadline=$(( SECONDS + 20 ))
  while true; do
    pids="$(running_pids "${1:-$app_id}")" || return 1
    [[ -n "$pids" ]] || break
    (( SECONDS < deadline )) || { say "The app did not quit within 20 seconds. Quit it and retry."; return 1; }
    sleep 0.5
  done
}

open_healthy() {
  /usr/bin/open "$destination" || return 1
  local pid="" deadline=$(( SECONDS + 10 ))
  while [[ -z "$pid" ]]; do
    pid="$(running_pids)" || return 1
    (( SECONDS < deadline )) || return 1
    [[ -n "$pid" ]] || sleep 0.5
  done
  local attempt
  for attempt in {1..10}; do
    # Check the same process, so a crash followed by a relaunch cannot pass
    sleep 0.5
    /bin/kill -0 ${(f)pid} 2>/dev/null || return 1
  done
  say "Opened $app_name. Health check passed."
}

preflight() {
  local source="$1" directory required available
  local -a directories=(/Applications)
  [[ -w /Applications && ! -L "$destination" && ! -L "$staging" ]] || fail "The destination is not writable or is a symlink."
  [[ ! -e "$destination" || ( -d "$destination" && -w "$destination" ) ]] || fail "The installed app is not writable."
  required=$(du -sk "$source" | awk '{print $1}')
  if [[ "${2:-}" != recovery ]]; then
    directories+=("$install_state")
    required=$(( required + 102400 ))
    [[ ! -d "$previous_path" ]] || required=$(( required + $(du -sk "$previous_path" | awk '{print $1}') ))
  fi
  for directory in "${directories[@]}"; do
    available="$(df -Pk "$directory" | awk 'END {print $4}')"
    (( available >= required )) || fail "Not enough free disk space at $directory, need ${required} KiB."
  done
}

write_state() {
  print -r -- "$2" >"$1.tmp" || return 1
  mv -f "$1.tmp" "$1"
}

finish_transaction() {
  if [[ -d "$transaction/previous.app" ]]; then
    rm -rf "$last_good" || return 1
    mv "$transaction/previous.app" "$last_good" || return 1
  fi
  [[ ! -f "$transaction/previous.sha" ]] || mv -f "$transaction/previous.sha" "$install_state/last-good.sha" || return 1
  local field
  for field in sha path; do
    [[ ! -f "$transaction/target.$field" ]] || mv -f "$transaction/target.$field" "$install_state/installed.$field" || return 1
  done
  rm -rf "$transaction" "$staging"
}

recover_transaction() {
  recovered_commit=false
  rm -rf "$staging" || return 1
  [[ -d "$transaction" ]] || return 0
  if [[ -f "$transaction/committed" ]]; then
    finish_transaction || return 1
    recovered_commit=true
    say "Finished the interrupted committed operation. Request will not be repeated."
    return 0
  fi
  if [[ -f "$transaction/swapping" ]]; then
    destination="$(cat "$transaction/target.path")" || return 1
    app_id="$(cat "$transaction/target.id")" || return 1
    local failed_path="$destination"
    quit_app || return 1
    if [[ -d "$transaction/previous.app" ]]; then
      read_identity "$transaction/previous.app" || return 1
      destination="$(cat "$transaction/previous.path")" || return 1
      rm -rf "$staging" || return 1
      preflight "$transaction/previous.app" recovery
      ditto "$transaction/previous.app" "$staging" || return 1
      chmod 755 "$staging" || return 1
      codesign --verify --deep --strict "$staging" || return 1
      quit_app || return 1
      rm -rf "$failed_path" "$destination" || return 1
      mv "$staging" "$destination" || return 1
      write_state "$install_state/installed.sha" "$(cat "$transaction/previous.sha")" || return 1
      write_state "$install_state/installed.path" "$destination" || return 1
      say "Restored the previous app after an interrupted or failed installation."
      [[ ! -f "$transaction/reopen" ]] || open_healthy || return 1
    else
      rm -rf "$failed_path" || return 1
      rm -f "$install_state/installed.sha" "$install_state/installed.path" || return 1
      say "Removed the failed first installation. No previous app exists."
    fi
  fi
  rm -rf "$transaction" "$staging" || return 1
}

install_bundle() {
  local source="$1" sha="$2" reopen="$3"
  read_identity "$source"
  [[ "$mode" != --update || "$app_id" == "$expected_id" ]] || fail "STOPPED: built bundle ID differs from $expected_id."
  local previous_path="$(cat "$install_state/installed.path" 2>/dev/null || true)"
  [[ -n "$previous_path" && -d "$previous_path" ]] || previous_path="$destination"
  [[ "$previous_path" == /Applications/*.app && "${previous_path:h}" == /Applications && ! -L "$previous_path" ]] || fail "Unexpected previous app path."
  preflight "$source"
  ditto "$source" "$staging"
  chmod 755 "$staging"
  codesign --verify --deep --strict "$staging"
  [[ -x "$staging/Contents/MacOS/$app_executable" ]] || fail "The staged executable is missing."
  [[ ! -d "$destination" || "$(plist_value "$destination/Contents/Info.plist" CFBundleIdentifier)" == "$app_id" ]] || fail "The destination belongs to another app."
  local previous_id="$app_id" pids
  [[ ! -d "$previous_path" ]] || previous_id="$(plist_value "$previous_path/Contents/Info.plist" CFBundleIdentifier)"
  pids="$(running_pids "$previous_id")" || return 1
  [[ "$reopen" != running ]] || { reopen=false; [[ -z "$pids" ]] || reopen=true; }
  mkdir -p "$transaction"
  write_state "$transaction/target.sha" "$sha"
  write_state "$transaction/target.path" "$destination"
  write_state "$transaction/target.id" "$app_id"
  [[ "$reopen" != true ]] || touch "$transaction/reopen"
  if [[ -d "$previous_path" ]]; then
    ditto "$previous_path" "$transaction/previous.partial"
    codesign --verify --deep --strict "$transaction/previous.partial"
    write_state "$transaction/previous.sha" "$(cat "$install_state/installed.sha" 2>/dev/null || true)"
    write_state "$transaction/previous.path" "$previous_path"
    mv "$transaction/previous.partial" "$transaction/previous.app"
  fi
  quit_app "$previous_id" || { rm -rf "$transaction" "$staging"; return 1; }
  [[ "$previous_id" == "$app_id" ]] || quit_app
  touch "$transaction/swapping"
  rm -rf "$previous_path" "$destination"
  mv "$staging" "$destination"
  codesign --verify --deep --strict "$destination"
  if ! open_healthy; then
    [[ "$mode" != --update ]] || write_state "$cache/rejected.sha" "$sha"
    say "The new app failed its health check. Rolling back."
    recover_transaction
    return 1
  fi
  touch "$transaction/committed"
  finish_transaction
  # Commit first: the new app passed its check, so a failed quit must not roll it back
  [[ "$reopen" != false ]] || quit_app || say "The new app passed its health check but didn't quit. Left it running."
  [[ "$previous_path" == "$destination" ]] || say "Retired $previous_path to $last_good."
  say "Installed ${sha:-unknown commit} at $destination."
}

check_clone() {
  [[ -d "$checkout/.git" && ! -L "$checkout" ]] || fail "Refusing an unexpected updater clone."
  [[ "$(git -C "$checkout" rev-parse --show-toplevel)" == "$checkout" ]] || fail "Refusing an unexpected clone root."
  [[ "$(git -C "$checkout" remote get-url origin)" == "$origin_url" ]] || fail "Refusing an unexpected clone origin."
  [[ -z "$(git -C "$checkout" status --porcelain --untracked-files=all)" ]] || fail "Refusing a dirty updater clone."
  local branch="$(git -C "$checkout" symbolic-ref --quiet --short HEAD || true)"
  [[ -z "$branch" || "$branch" == main ]] || fail "Refusing an unexpected updater branch."
  git -C "$checkout" merge-base --is-ancestor HEAD refs/remotes/origin/main || fail "Refusing a clone with commits outside origin/main."
}

update_once() {
  origin_url="$(plist_value "$cache/config.plist" Origin)"
  [[ ! -f "$cache/stopped" ]] || { say "STOPPED: bundle ID changed. Install manually and rerun --auto."; return 0; }
  check_clone
  cd "$checkout"
  if ! git_remote fetch --quiet origin main; then
    say "Fetch failed or timed out. Check network access and repository authentication. Kept the installed app."
    return 0
  fi
  local sha="$(git rev-parse refs/remotes/origin/main)"
  if [[ "$sha" == "$(cat "$cache/rejected.sha" 2>/dev/null || true)" ]]; then
    say "Skipped rejected ${sha:0:7}. Waiting for origin/main to move."
    return 0
  fi
  git checkout --quiet --detach "$sha"
  local checkout_id="$(plist_value "$checkout/Resources/Info.plist" CFBundleIdentifier)"
  if [[ "$checkout_id" != "$expected_id" ]]; then
    write_state "$cache/stopped" "$checkout_id"
    say "STOPPED: checkout bundle ID $checkout_id differs from $expected_id. Install manually and rerun --auto."
    return 0
  fi
  # Refresh the runner only for the same app, so a renamed checkout's script can't bypass the stop stamp
  if [[ -f "$checkout/scripts/install.sh" ]]; then
    cp "$checkout/scripts/install.sh" "$cache/runner.sh.tmp"
    mv -f "$cache/runner.sh.tmp" "$cache/runner.sh"
  fi
  if [[ "$sha" == "$(cat "$install_state/installed.sha" 2>/dev/null || true)" && -d "$destination" ]]; then
    say "up to date at ${sha:0:7}"
    return 0
  fi
  # On-battery 20% floor and nominal thermal state are the maintenance limits in xpc/activity.h
  local ps="" percent="" on_ac=0
  ps="$(/usr/bin/pmset -g ps)" || ps=""
  [[ "${ps%%$'\n'*}" == *'AC Power'* ]] && on_ac=1
  if [[ "$ps" =~ "[[:space:]]([0-9]+)%;" ]]; then
    percent="$match[1]"
  fi
  if (( on_ac == 0 )); then
    if [[ -z "$percent" ]]; then
      say "Deferred ${sha:0:7}: power source unknown. The next scheduled check retries."
      return 0
    fi
    if (( percent < 20 )); then
      say "Deferred ${sha:0:7}: battery at ${percent}%, below 20%. The next scheduled check retries."
      return 0
    fi
  fi
  local low_power
  if ! low_power="$(/usr/bin/osascript -l JavaScript -e 'ObjC.import("Foundation"); $.NSProcessInfo.processInfo.isLowPowerModeEnabled')" || [[ "$low_power" != false ]]; then
    say "Deferred ${sha:0:7}: Low Power Mode is enabled or could not be checked."
    return 0
  fi
  local thermal
  if ! thermal="$(/usr/bin/osascript -l JavaScript -e 'ObjC.import("Foundation"); $.NSProcessInfo.processInfo.thermalState')" || [[ "$thermal" != 0 ]]; then
    say "Deferred ${sha:0:7}: thermal state is not nominal or could not be checked."
    return 0
  fi
  say "Building ${sha:0:7} at background priority."
  local build_result=0
  : >"$cache/verify.log"
  /usr/sbin/taskpolicy -b /bin/zsh "$checkout/scripts/verify.sh" 2>&1 | cap_log "$cache/verify.log" || build_result=$?
  if (( build_result != 0 )); then
    say "Verification failed at ${sha:0:7}. See $cache/verify.log." >&2
    return "$build_result"
  fi
  local built_name="$(plist_value "$checkout/Resources/Info.plist" CFBundleName)"
  install_bundle "$checkout/.build/$built_name.app" "$sha" running
}

setup_auto() {
  read_identity "$project_root/.build/$(plist_value "$project_root/Resources/Info.plist" CFBundleName).app"
  [[ "$app_id" == "$expected_id" ]] || fail "Verify and install this checkout before enabling auto mode."
  [[ "$cache" != *[[:space:]]* ]] || fail "Auto mode needs a home directory path without spaces."
  origin_url="$(git -C "$project_root" remote get-url origin)"
  if [[ -e "$checkout" ]]; then
    check_clone
  else
    rm -rf "$cache/clone.partial"
    if ! git_remote clone --quiet "$origin_url" "$cache/clone.partial"; then
      rm -rf "$cache/clone.partial"
      say "Clone failed or timed out. Kept the installed app; retry --auto."
      exit 0
    fi
    mv "$cache/clone.partial" "$checkout"
  fi
  launchctl bootout "gui/$(id -u)/$label" 2>/dev/null || true
  rm -f "$cache/stopped"
  cp "$snapshot" "$cache/runner.sh.tmp"
  mv -f "$cache/runner.sh.tmp" "$cache/runner.sh"
  plutil -create xml1 "$cache/config.plist.tmp"
  plutil -insert Origin -string "$origin_url" "$cache/config.plist.tmp"
  plutil -insert Name -string "$app_name" "$cache/config.plist.tmp"
  mv -f "$cache/config.plist.tmp" "$cache/config.plist"
  mkdir -p "${agent_plist:h}"
  plutil -create xml1 "$agent_plist.tmp"
  plutil -insert Label -string "$label" "$agent_plist.tmp"
  plutil -insert ProgramArguments -json "[]" "$agent_plist.tmp"
  plutil -insert ProgramArguments.0 -string /bin/zsh "$agent_plist.tmp"
  plutil -insert ProgramArguments.1 -string "$cache/runner.sh" "$agent_plist.tmp"
  plutil -insert ProgramArguments.2 -string --update "$agent_plist.tmp"
  plutil -insert ProgramArguments.3 -string "$expected_id" "$agent_plist.tmp"
  plutil -insert RunAtLoad -bool YES "$agent_plist.tmp"
  plutil -insert StartCalendarInterval -json '[{"Hour":0,"Minute":0},{"Hour":4,"Minute":0},{"Hour":8,"Minute":0},{"Hour":12,"Minute":0},{"Hour":16,"Minute":0},{"Hour":20,"Minute":0}]' "$agent_plist.tmp"
  plutil -insert ExitTimeOut -integer 120 "$agent_plist.tmp"
  plutil -insert ProcessType -string Background "$agent_plist.tmp"
  plutil -insert LowPriorityIO -bool YES "$agent_plist.tmp"
  plutil -insert AssociatedBundleIdentifiers -json "[]" "$agent_plist.tmp"
  plutil -insert AssociatedBundleIdentifiers.0 -string "$expected_id" "$agent_plist.tmp"
  plutil -lint "$agent_plist.tmp"
  mv -f "$agent_plist.tmp" "$agent_plist"
  say "Auto mode configured: $label. Log: $HOME/Library/Logs/$app_name Updater.log"
}

if [[ "${1:-}" == --worker ]]; then
  project_root="$2"
  mode="$3"
  expected_id="$4"
  snapshot="$0"
else
  mode="${1:-install}"
  case "$mode" in
    install|--auto|--rollback|--uninstall-auto) (( $# <= 1 )) || fail "Unexpected arguments." ;;
    --update) (( $# <= 2 )) || fail "Unexpected arguments." ;;
    *) fail "Usage: ./scripts/install.sh [--auto | --rollback | --uninstall-auto | --update]" ;;
  esac
  expected_id="${2:-$(plist_value "$project_root/Resources/Info.plist" CFBundleIdentifier)}"
  snapshot=""
fi
[[ "$expected_id" == [A-Za-z0-9]* && "$expected_id" != *[^A-Za-z0-9.-]* ]] || fail "Invalid bundle identifier."
cache="$HOME/Library/Caches/$expected_id"
checkout="$cache/updater"
install_state="$HOME/Library/Application Support/AgentMeterInstaller.noindex"
transaction="$install_state/transaction"
last_good="$install_state/last-good.app"
label="$expected_id.updater"
agent_plist="$HOME/Library/LaunchAgents/$label.plist"
mkdir -p "$install_state" "$cache"
chmod 700 "$install_state" "$cache"

if [[ -z "$snapshot" ]]; then
  # zsh reads scripts lazily. Exec an immutable copy before checkout or runner replacement
  snapshot="$(mktemp "$install_state/run.XXXXXX")"
  cp "$0" "$snapshot"
  exec /bin/zsh "$snapshot" --worker "$project_root" "$mode" "$expected_id"
fi

app_id="$expected_id"
if [[ -f "$cache/config.plist" && ( "$mode" == --update || "$mode" == --uninstall-auto ) ]]; then
  app_name="$(plist_value "$cache/config.plist" Name)"
else
  app_name="$(plist_value "$project_root/Resources/Info.plist" CFBundleName)"
fi
destination="/Applications/$app_name.app"
staging="/Applications/.$app_id.staging.app"
if [[ "$mode" == --update ]]; then
  log="$HOME/Library/Logs/$app_name Updater.log"
  mkdir -p "${log:h}"
  print -rn -- '' | cap_log "$log" rotate
  exec > >(cap_log "$log" rotate) 2>&1
fi

zmodload zsh/system
[[ -f "$install_state/lock" ]] || touch "$install_state/lock"
lock_wait=0
[[ "$mode" != --uninstall-auto ]] || lock_wait=10
if ! zsystem flock -t "$lock_wait" -f lock_fd "$install_state/lock" 2>/dev/null; then
  rm -f "$snapshot"
  say "Another installer or updater holds the lock. Skipping."
  [[ "$mode" != --uninstall-auto ]] || exit 1
  exit 0
fi

cleanup() {
  local result=$?
  trap - EXIT
  if (( result != 0 )) && [[ -d "$transaction" ]]; then
    recover_transaction || say "Recovery could not finish. Retry the installer before opening the app."
  fi
  rm -f "$snapshot"
  exit "$result"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
recover_transaction
if [[ "$recovered_commit" == true && ( "$mode" == install || "$mode" == --rollback || "$mode" == --update ) ]]; then
  exit 0
fi

case "$mode" in
  install)
    cd "$project_root"
    ./scripts/verify.sh
    built_name="$(plist_value "$project_root/Resources/Info.plist" CFBundleName)"
    sha="$(git rev-parse HEAD)"
    [[ -z "$(git status --porcelain --untracked-files=all)" ]] || sha=""
    install_bundle "$project_root/.build/$built_name.app" "$sha" true
    ;;
  --rollback)
    [[ -d "$last_good" ]] || fail "No last-good app exists."
    install_bundle "$last_good" "$(cat "$install_state/last-good.sha" 2>/dev/null || true)" true
    ;;
  --auto)
    setup_auto
    if [[ -f "$agent_plist" ]]; then
      zsystem flock -u "$lock_fd"
      launchctl bootstrap "gui/$(id -u)" "$agent_plist"
      say "Auto mode loaded: $label."
    fi
    ;;
  --update) update_once ;;
  --uninstall-auto)
    launchctl bootout "gui/$(id -u)/$label" 2>/dev/null || true
    rm -f "$agent_plist" "$agent_plist.tmp"
    rm -rf "$cache"
    say "Auto mode removed. Kept the installed app and last-good backup."
    ;;
esac
