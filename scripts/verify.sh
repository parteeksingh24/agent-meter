#!/bin/zsh
set -euo pipefail

project_root="${0:A:h:h}"
cd "$project_root"

git diff --check
for script in "$project_root"/scripts/*.sh; do
  IFS= read -r shebang < "$script"
  case "$shebang" in
    *bash*) bash -n "$script" ;;
    *zsh*) zsh -n "$script" ;;
    *sh) sh -n "$script" ;;
    *)
      echo "verify.sh: unsupported shebang in $script: $shebang" >&2
      exit 1
      ;;
  esac
done
./scripts/test.sh "$@"
./scripts/package.sh "$@"

app_dir="$project_root/.build/Agent Meter.app"
plutil -lint "$app_dir/Contents/Info.plist"
codesign --verify --deep --strict "$app_dir"
info="$app_dir/Contents/Info.plist"
test "$(plutil -extract CFBundleIdentifier raw -o - "$info")" = "io.github.parteeksingh24.AgentMeter"
test "$(plutil -extract CFBundleName raw -o - "$info").app" = "${app_dir:t}"
test "$(plutil -extract CFBundleDisplayName raw -o - "$info")" = "Agent Meter"
test -x "$app_dir/Contents/MacOS/$(plutil -extract CFBundleExecutable raw -o - "$info")"
# Without it the app prices no model, so every estimated cost day reads as missing
test -f "$app_dir/Contents/Resources/AgentTray_AgentTrayCore.bundle/model-pricing.json"
# SIL OFL 1.1 and MIT require shipping license notices alongside bundled fonts and dependencies
test -f "$app_dir/Contents/Resources/AgentTray_AgentTray.bundle/Fonts/Inter-LICENSE.txt"
test -f "$app_dir/Contents/Resources/AgentTray_AgentTray.bundle/Fonts/GeistMono-LICENSE.txt"
test -f "$app_dir/Contents/Resources/Licenses/GRDB-LICENSE.txt"
test -f "$app_dir/Contents/Resources/Licenses/Zstd-LICENSE.txt"
test -f "$app_dir/Contents/Resources/Licenses/AgentMeter-LICENSE.txt"
test -f "$app_dir/Contents/Resources/Licenses/THIRD-PARTY-NOTICES.txt"
# Release binaries must not leak local checkout paths in debug symbol tables
if nm -ap "$app_dir/Contents/MacOS/AgentMeter" 2>/dev/null | grep -Fq "$project_root"; then
  echo "verify.sh: packaged binary still contains local build path $project_root" >&2
  exit 1
fi

echo "Tests, release build, bundle metadata, and signature passed."
