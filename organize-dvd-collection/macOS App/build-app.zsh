#!/bin/zsh

set -euo pipefail

script_dir=${0:A:h}
project_root=${script_dir:h}
app_bundle="${DVD_ORGANIZER_APP_OUTPUT:-$project_root/DVD Organizer.app}"
contents="$app_bundle/Contents"

if [[ -e "$app_bundle" ]]; then
  print -u2 "Refusing to overwrite $app_bundle. Set DVD_ORGANIZER_APP_OUTPUT to a new app path."
  exit 1
fi

mkdir -p "$contents/MacOS" "$contents/Resources"

xcrun swiftc \
  -parse-as-library \
  -target arm64-apple-macosx13.0 \
  -framework AppKit \
  -framework SwiftUI \
  -framework WebKit \
  -framework UniformTypeIdentifiers \
  "$script_dir/Sources/DVDOrganizerApp.swift" \
  "$script_dir/Sources/MarketplaceLookup.swift" \
  "$script_dir/Sources/OrganizerRunner.swift" \
  -o "$contents/MacOS/DVD Organizer"

cp "$script_dir/Resources/Info.plist" "$contents/Info.plist"
cp "$project_root/scripts/organize-dvd.zsh" "$contents/Resources/organize-dvd.zsh"
cp "$project_root/scripts/metadata-scraper.py" "$contents/Resources/metadata-scraper.py"
cp "$project_root/scripts/fetch-marketplace-page.applescript" "$contents/Resources/fetch-marketplace-page.applescript"
chmod 755 "$contents/MacOS/DVD Organizer" "$contents/Resources/organize-dvd.zsh" "$contents/Resources/metadata-scraper.py"

codesign --force --sign - --entitlements "$script_dir/Resources/DVD Organizer.entitlements" "$app_bundle"
print "Built $app_bundle"
