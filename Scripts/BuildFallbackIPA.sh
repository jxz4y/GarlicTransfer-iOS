#!/usr/bin/env bash
# Independent macOS build using the same gates and commands as ios.yml.
set -euo pipefail
set +x
[[ "${CM_BRANCH:-}" == developer && "${CM_PULL_REQUEST:-false}" == false && -z "${CM_TAG:-}" ]]
export GITHUB_REPOSITORY=jxz4y/GarlicTransfer-iOS
export GITHUB_SHA="$(git rev-parse HEAD)"
[[ "$GITHUB_SHA" == "${CM_COMMIT:-}" ]]
[[ "${CM_REPO_SLUG:-}" == "$GITHUB_REPOSITORY" ]]
[[ "$(uname -s)" == Darwin && "$(uname -m)" == arm64 ]]
xcodebuild -version | tee /dev/stderr | grep -Eq '^Xcode 26([.]|$)'
export RUNNER_TEMP="$(mktemp -d)"
trap 'rm -rf "$RUNNER_TEMP"' EXIT
export GITHUB_ENV="$RUNNER_TEMP/build.env"
export GITHUB_OUTPUT="$RUNNER_TEMP/build.outputs"
export PREPARE=false RELEASE_TYPE=none PUBLISH_VERSION="" PUBLISH_BUILD=""
touch "$GITHUB_ENV" "$GITHUB_OUTPUT"
# The read-only Actions token is used only to retrieve the matching helper.
export GITHUB_RUN_NUMBER="$(python3 Scripts/FetchFallbackHelper.py "$GITHUB_SHA" "$RUNNER_TEMP/local-helper")"
unset GARLIC_ACTIONS_READ_TOKEN
[[ "$GITHUB_RUN_NUMBER" =~ ^[1-9][0-9]*$ ]]
[[ ! -e Payload && ! -e build ]]
# BEGIN SHARED STEP: Verify clean source tree
echo "Verify clean source tree"
(
set -euo pipefail
set -euo pipefail
if git ls-files | grep -Ei '[.](p12|mobileprovision|key|pem|ipa|db|sqlite|sqlite3)$'; then
  echo "::error::Unexpected private database, IPA, or credential file in source tree"
  exit 1
fi
)
# END SHARED STEP

# BEGIN SHARED STEP: Verify bundled legal documents match repository
echo "Verify bundled legal documents match repository"
(
set -euo pipefail
set -euo pipefail
for doc in PRIVACY TERMS SECURITY THIRD_PARTY_NOTICES; do
  if ! cmp "$doc.md" "App/Resources/$doc.md"; then
    echo "::error file=App/Resources/$doc.md::Bundled legal document must exactly match $doc.md"
    exit 1
  fi
done
if ! cmp LICENSE App/Resources/LICENSE.txt; then
  echo "::error file=App/Resources/LICENSE.txt::Bundled license must exactly match LICENSE"
  exit 1
fi
)
# END SHARED STEP

# BEGIN SHARED STEP: Audit localization resources
echo "Audit localization resources"
(
set -euo pipefail
python3 Scripts/AuditLocalization.py
)
# END SHARED STEP

# BEGIN SHARED STEP: Test IPA validation and source generation
echo "Test IPA validation and source generation"
(
set -euo pipefail
python3 -m unittest discover -s Scripts -p 'test_*.py'
)
# END SHARED STEP

# BEGIN SHARED STEP: Swift core tests
echo "Swift core tests"
(
set -euo pipefail
swift test
)
# END SHARED STEP

# BEGIN SHARED STEP: Bundle pinned local PS5 helper
echo "Bundle pinned local PS5 helper"
(
set -euo pipefail
set -euo pipefail
root="https://raw.githubusercontent.com/earthonion/GarlicTransfer/dad7aa1d01efaa408ffa85910e44985a1c5a0b11/poc/local_worker"
mkdir -p App/Resources
curl -fL --retry 2 "$root/garlic-local-worker.elf" -o App/Resources/garlic-local-worker.elf
echo "69d553d2c24a9152bfed9e7dcdb843c85ff63748043f7f60aaf5b41e08740f4d  App/Resources/garlic-local-worker.elf" | shasum -a 256 -c -
curl -fL --retry 2 "$root/LICENSE" -o App/Resources/garlic-local-worker-LICENSE.txt
curl -fL --retry 2 "$root/UPSTREAM.md" -o App/Resources/garlic-local-worker-source.txt
printf '\nCorresponding source: https://github.com/earthonion/GarlicTransfer/tree/dad7aa1d01efaa408ffa85910e44985a1c5a0b11/poc/local_worker\n' >> App/Resources/garlic-local-worker-source.txt
)
# END SHARED STEP

# BEGIN SHARED STEP: Bundle experimental local helper (opt-in)
echo "Bundle experimental local helper (opt-in)"
(
set -euo pipefail
set -euo pipefail
cp "$RUNNER_TEMP/local-helper/garlic-local-worker-experimental.elf" App/Resources/
cp "$RUNNER_TEMP/local-helper/garlic-local-worker-experimental.json" App/Resources/
cp "$RUNNER_TEMP/local-helper/garlic-local-worker-experimental-LICENSE.txt" App/Resources/
cp "$RUNNER_TEMP/local-helper/garlic-local-worker-experimental-source.txt" App/Resources/
printf '\nCorresponding source and build script: https://github.com/%s/tree/%s/Scripts\n' "$GITHUB_REPOSITORY" "$GITHUB_SHA" >> App/Resources/garlic-local-worker-experimental-source.txt
)
# END SHARED STEP

# BEGIN SHARED STEP: Bundle game cover catalogue (optional; no artwork files)
echo "Bundle game cover catalogue (optional; no artwork files)"
(
set -euo pipefail
set -euo pipefail
root="https://raw.githubusercontent.com/sharpemu/sharpemu-site/11a5671ee8fff5d3ab2b509796528f6c1bcfd393"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
mkdir -p App/Resources
if [ "${ENABLE_GAME_COVER_INDEX:-true}" != "true" ]; then
  printf '{}\n' > App/Resources/PS5CoverCatalog.json
  exit 0
fi
if curl -fL --retry 2 --max-time 60 "$root/src/data/games.json" -o "$tmp/games.json" &&
   curl -fL --retry 2 --max-time 30 "$root/LICENSE" -o "$tmp/LICENSE" &&
   (cd "$tmp" && printf '%s\n' \
     'c6e4b4e6396f710e528fe2335f9e4daeaec6d4c042ac7e7a91918a24c0dc5365  games.json' \
     'a62cd52739de55308a9b4e8ca233913a3c27c1c4649dccb4f5cdee08508b51dc  LICENSE' | shasum -a 256 -c -) &&
   python3 Scripts/GenerateGameCoverIndex.py "$tmp/games.json" App/Resources/PS5CoverCatalog.json; then
  cp "$tmp/LICENSE" App/Resources/GameCoverIndex-LICENSE.txt
else
  printf '{}\n' > App/Resources/PS5CoverCatalog.json
  echo "::warning::Game cover catalogue unavailable; the app will use placeholder icons."
fi
)
# END SHARED STEP

# BEGIN SHARED STEP: Bundle application license and source notice
echo "Bundle application license and source notice"
(
set -euo pipefail
set -euo pipefail
cp LICENSE App/Resources/GarlicTransfer-LICENSE.txt
cp THIRD_PARTY_NOTICES.md App/Resources/GarlicTransfer-THIRD-PARTY.txt
printf 'Corresponding source: https://github.com/%s/tree/%s\n' "$GITHUB_REPOSITORY" "$GITHUB_SHA" > App/Resources/GarlicTransfer-source.txt
)
# END SHARED STEP

# BEGIN SHARED STEP: Generate Xcode project
echo "Generate Xcode project"
(
set -euo pipefail
set -euo pipefail
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
curl -fL --retry 2 --max-time 60 https://github.com/yonaskolb/XcodeGen/releases/download/2.46.0/xcodegen.zip -o "$tmp/xcodegen.zip"
echo "4d9e34b62172d645eed6457cac13fc222569974098ef4ee9c3368bedf0196806  $tmp/xcodegen.zip" | shasum -a 256 -c -
unzip -q "$tmp/xcodegen.zip" -d "$tmp"
swift Scripts/GenerateAppIcon.swift
"$tmp/xcodegen/bin/xcodegen" generate
)
# END SHARED STEP

# BEGIN SHARED STEP: Calculate monotonic build number
echo "Calculate monotonic build number"
(
set -euo pipefail
set -euo pipefail
offset="$(awk '$1 == "GARLIC_CI_BUILD_OFFSET:" {print $2}' project.yml)"
[[ "$offset" =~ ^[0-9]+$ && "$GITHUB_RUN_NUMBER" =~ ^[0-9]+$ ]]
number=$((offset + GITHUB_RUN_NUMBER))
version="$(awk '$1 == "MARKETING_VERSION:" {print $2}' project.yml)"
if [[ "$PREPARE" == true ]]; then
  number="$PUBLISH_BUILD"
  version="$PUBLISH_VERSION"
fi
[[ "$number" =~ ^[1-9][0-9]*$ && "$version" =~ ^(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)$ ]]
echo "GARLIC_MARKETING_VERSION=$version" >> "$GITHUB_ENV"
echo "GARLIC_BUILD_NUMBER=$number" >> "$GITHUB_ENV"
echo "Build number: $number"
)
# END SHARED STEP
set -a
source "$GITHUB_ENV"
set +a

# BEGIN SHARED STEP: Prepare pinned embedded Python (developer only)
echo "Prepare pinned embedded Python (developer only)"
(
set -euo pipefail
set -euo pipefail
root="$RUNNER_TEMP/garlic-python-ios"
mkdir -p "$root"
curl -fL --retry 2 --max-time 180 https://github.com/beeware/Python-Apple-support/releases/download/3.13-b19/Python-3.13-iOS-support.b19.tar.gz -o "$RUNNER_TEMP/garlic-python.tar.gz"
echo "f1d27dc103e12726381d23e564dca490ebd5ded1ef3d207dce8cdd2deff1dbb7  $RUNNER_TEMP/garlic-python.tar.gz" | shasum -a 256 -c -
tar -xzf "$RUNNER_TEMP/garlic-python.tar.gz" -C "$root"
test -f "$root/Python.xcframework/ios-arm64/Python.framework/Python"
echo "GARLIC_PYTHON_SUPPORT=$root" >> "$GITHUB_ENV"
)
# END SHARED STEP
set -a
source "$GITHUB_ENV"
set +a

# BEGIN SHARED STEP: Build device app without signing
echo "Build device app without signing"
(
set -euo pipefail
set -euo pipefail
args=()
if [[ -n "${GARLIC_PYTHON_SUPPORT:-}" ]]; then
  args+=("FRAMEWORK_SEARCH_PATHS=$(printf '%s' "$GARLIC_PYTHON_SUPPORT/Python.xcframework/ios-arm64")" 'OTHER_LDFLAGS=$(inherited) -framework Python' 'GCC_PREPROCESSOR_DEFINITIONS=$(inherited) GARLIC_PYTHON_RUNTIME=1' 'LD_RUNPATH_SEARCH_PATHS=$(inherited) @executable_path/Frameworks')
fi
xcodebuild -project GarlicTransferIOS.xcodeproj -scheme GarlicTransferIOS -configuration Release -sdk iphoneos -destination 'generic/platform=iOS' -derivedDataPath build CODE_SIGNING_ALLOWED=NO CODE_SIGNING_REQUIRED=NO CODE_SIGN_IDENTITY='' ARCHS=arm64 MARKETING_VERSION="$GARLIC_MARKETING_VERSION" CURRENT_PROJECT_VERSION="$GARLIC_BUILD_NUMBER" "${args[@]}"
)
# END SHARED STEP

# BEGIN SHARED STEP: Install embedded Python into developer app before signing
echo "Install embedded Python into developer app before signing"
(
set -euo pipefail
set -euo pipefail
python3 Scripts/PackageSaveEditorPython.py "$GARLIC_PYTHON_SUPPORT" build/Build/Products/Release-iphoneos/GarlicTransferIOS.app
)
# END SHARED STEP

# BEGIN SHARED STEP: Restore standard PNG icon resources and verify before signing
echo "Restore standard PNG icon resources and verify before signing"
(
set -euo pipefail
python3 Scripts/VerifyAppIcons.py --prepare-app build/Build/Products/Release-iphoneos/GarlicTransferIOS.app
)
# END SHARED STEP

# BEGIN SHARED STEP: Ad-hoc sign and package IPA
echo "Ad-hoc sign and package IPA"
(
set -euo pipefail
mkdir -p Payload
cp -R build/Build/Products/Release-iphoneos/GarlicTransferIOS.app Payload/
test -f Payload/GarlicTransferIOS.app/GarlicTransferIOS
/usr/bin/lipo Payload/GarlicTransferIOS.app/GarlicTransferIOS -verify_arch arm64
set -euo pipefail
# On-device signers need a Mach-O signature to replace. Sign nested code first.
app=Payload/GarlicTransferIOS.app
find "$app" -depth \( -name '*.framework' -o -name '*.dylib' -o -name '*.appex' \) -print0 |
  while IFS= read -r -d '' item; do /usr/bin/codesign --force --sign - --timestamp=none "$item"; done
/usr/bin/codesign --force --sign - --timestamp=none "$app"
/usr/bin/codesign --verify --deep --strict "$app"
/usr/bin/codesign -dv "$app" 2>&1 | grep 'Signature=adhoc' >/dev/null
plist=Payload/GarlicTransferIOS.app/Info.plist
version="$(/usr/libexec/PlistBuddy -c 'Print :GarlicBuildVersion' "$plist")"
number="$(/usr/libexec/PlistBuddy -c 'Print :GarlicBuildNumber' "$plist")"
[[ "$version" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ && "$number" =~ ^[0-9]+$ ]]
[[ "$number" == "$GARLIC_BUILD_NUMBER" && "$version" == "$GARLIC_MARKETING_VERSION" ]]
[[ "$(/usr/libexec/PlistBuddy -c 'Print :CFBundleVersion' "$plist")" == "$number" ]]
artifact="GarlicTransfer-iOS-${version}"
if [[ "$PREPARE" == true ]]; then
  filename="$(PYTHONPATH=Scripts python3 -c 'import sys; from PublishingPreview import public_ipa_name; print(public_ipa_name(*sys.argv[1:]))' "$version" "$number" "$RELEASE_TYPE")"
  artifact="${filename%.ipa}"
fi
if [[ -n "$(find Payload -type l -print)" ]]; then
  echo "::error::Application contains symbolic links before packaging"
  exit 1
fi
/usr/bin/zip -qry "${artifact}.ipa" Payload
unzip -t "${artifact}.ipa"
if unzip -Z1 "${artifact}.ipa" | grep -Ei '[.](db|sqlite|sqlite3|p12|mobileprovision|pem|key)$'; then
  echo "::error::Unexpected private data or credential file in IPA"
  exit 1
fi
python3 Scripts/IPADistribution.py "${artifact}.ipa" --version "$version" --build "$number"
python3 Scripts/VerifyAppIcons.py --ipa "${artifact}.ipa"
echo "artifact=${artifact}" >> "$GITHUB_OUTPUT"
echo "build_number=${number}" >> "$GITHUB_OUTPUT"
echo "marketing_version=${version}" >> "$GITHUB_OUTPUT"
)
# END SHARED STEP

mkdir -p fallback-artifacts
ipa="GarlicTransfer-iOS-${GARLIC_MARKETING_VERSION}.ipa"
mv "$ipa" fallback-artifacts/
(
  cd fallback-artifacts
  shasum -a 256 "$ipa" > "$ipa.sha256"
  printf 'Source: %s\nGitHub run number: %s\nBuild: %s\nProvider: Codemagic Xcode 26\n' "$GITHUB_SHA" "$GITHUB_RUN_NUMBER" "$GARLIC_BUILD_NUMBER" > provenance.txt
)
