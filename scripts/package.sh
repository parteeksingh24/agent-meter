#!/bin/zsh
set -euo pipefail

project_root="${0:A:h:h}"
cd "$project_root"

dev_build=false
universal=false
archive=false
swift_args=()
while (( $# > 0 )); do
  case "$1" in
    --dev) dev_build=true; shift ;;
    --universal) universal=true; shift ;;
    --archive) archive=true; shift ;;
    --) shift; swift_args+=("$@"); break ;;
    *) swift_args+=("$1"); shift ;;
  esac
done

if [[ "$dev_build" == true && ( "$universal" == true || "$archive" == true ) ]]; then
  echo "package.sh: --dev cannot be combined with --universal or --archive" >&2
  exit 2
fi

if [[ "$dev_build" == true ]]; then
  app_dir="$project_root/.build/Agent Meter Dev.app"
else
  app_dir="$project_root/.build/Agent Meter.app"
fi
contents_dir="$app_dir/Contents"

if [[ -d "$app_dir" ]]; then
  rm -rf "$app_dir"
fi

mkdir -p "$contents_dir/MacOS" "$contents_dir/Resources"

if [[ "$universal" == true ]]; then
  for triple in arm64-apple-macosx x86_64-apple-macosx; do
    swift build -c release --triple "$triple" "${swift_args[@]}"
  done
  arm_dir="$(swift build -c release --triple arm64-apple-macosx --show-bin-path "${swift_args[@]}")"
  x64_dir="$(swift build -c release --triple x86_64-apple-macosx --show-bin-path "${swift_args[@]}")"
  lipo -create "$arm_dir/AgentTray" "$x64_dir/AgentTray" -output "$contents_dir/MacOS/AgentMeter"
  archs="$(lipo -archs "$contents_dir/MacOS/AgentMeter")"
  for expected_arch in arm64 x86_64; do
    if [[ " $archs " != *" $expected_arch "* ]]; then
      echo "package.sh: universal binary missing $expected_arch (got: $archs)" >&2
      exit 1
    fi
  done
  resource_dir="$arm_dir"
else
  swift build -c release "${swift_args[@]}"
  resource_dir="$(swift build -c release --show-bin-path "${swift_args[@]}")"
  cp "$resource_dir/AgentTray" "$contents_dir/MacOS/AgentMeter"
fi

# Strip local STABS debug paths from the packaged release executable before signing
strip -S "$contents_dir/MacOS/AgentMeter"

cp "$project_root/Resources/Info.plist" "$contents_dir/Info.plist"
if [[ "$dev_build" == true ]]; then
  plutil -replace CFBundleIdentifier -string "io.github.parteeksingh24.AgentMeter.dev" "$contents_dir/Info.plist"
  plutil -replace CFBundleName -string "Agent Meter Dev" "$contents_dir/Info.plist"
  plutil -replace CFBundleDisplayName -string "Agent Meter Dev" "$contents_dir/Info.plist"
fi
cp "$project_root/Resources/AppIcon.icns" "$contents_dir/Resources/AppIcon.icns"
cp -R "$resource_dir/GRDB_GRDB.bundle" "$contents_dir/Resources/"
cp -R "$resource_dir/AgentTray_AgentTray.bundle" "$contents_dir/Resources/"
cp -R "$resource_dir/AgentTray_AgentTrayCore.bundle" "$contents_dir/Resources/"

mkdir -p "$contents_dir/Resources/Licenses"
grdb_license=""
for candidate in \
  "${resource_dir:h:h}/checkouts/GRDB.swift/LICENSE" \
  "$project_root/.build/checkouts/GRDB.swift/LICENSE"
do
  if [[ -f "$candidate" ]]; then
    grdb_license="$candidate"
    break
  fi
done
if [[ -z "$grdb_license" ]]; then
  echo "package.sh: GRDB.swift LICENSE file not found" >&2
  exit 1
fi
cp "$grdb_license" "$contents_dir/Resources/Licenses/GRDB-LICENSE.txt"
cp "$project_root/Sources/CZstd/LICENSE" "$contents_dir/Resources/Licenses/Zstd-LICENSE.txt"
cp "$project_root/LICENSE" "$contents_dir/Resources/Licenses/AgentMeter-LICENSE.txt"
cp "$project_root/Resources/Licenses/THIRD-PARTY-NOTICES.txt" "$contents_dir/Resources/Licenses/THIRD-PARTY-NOTICES.txt"

for required in \
  "$contents_dir/Resources/AgentTray_AgentTrayCore.bundle/model-pricing.json" \
  "$contents_dir/Resources/AgentTray_AgentTray.bundle/Fonts/Inter-LICENSE.txt" \
  "$contents_dir/Resources/AgentTray_AgentTray.bundle/Fonts/GeistMono-LICENSE.txt" \
  "$contents_dir/Resources/Licenses/GRDB-LICENSE.txt" \
  "$contents_dir/Resources/Licenses/Zstd-LICENSE.txt" \
  "$contents_dir/Resources/Licenses/AgentMeter-LICENSE.txt" \
  "$contents_dir/Resources/Licenses/THIRD-PARTY-NOTICES.txt"
do
  test -f "$required"
done

codesign --force --sign - "$app_dir"

if [[ "$archive" == true ]]; then
  version="$(plutil -extract CFBundleShortVersionString raw "$contents_dir/Info.plist")"
  archive_name="AgentMeter-${version}-macos-adhoc.zip"
  archive_path="$project_root/.build/$archive_name"
  tmp_zip="$project_root/.build/.${archive_name}.$$"
  rm -f "$tmp_zip" "$archive_path" "${archive_path}.sha256"
  ditto -c -k --sequesterRsrc --keepParent "$app_dir" "$tmp_zip"
  mv "$tmp_zip" "$archive_path"
  (
    cd "$project_root/.build"
    shasum -a 256 "$archive_name" > "${archive_name}.sha256"
    shasum -a 256 -c "${archive_name}.sha256" >/dev/null
  )
  echo "$archive_path"
  echo "${archive_path}.sha256"
else
  echo "$app_dir"
fi
