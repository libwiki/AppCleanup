#!/bin/zsh
set -euo pipefail
cd -- "${0:A:h}"

target=arm64-apple-macosx14.0
label=应用清理台
identifier=local.appcleanuptool.desktop
version_file="$PWD/VERSION"
sources=(Sources/*.swift)
defines=()
swift_flags=(-O)
output="$PWD/Build"
mode=${1:-}

case "$mode" in
    ""|--dmg) ;;
    --preview)
        label=应用清理台预览
        identifier=local.appcleanuptool.preview
        sources+=(Verification/Fixtures.swift)
        defines+=(-D APP_PREVIEW)
        swift_flags=(-Onone -g)
        ;;
    *) print -u2 "Usage: $0 [--preview | --dmg]"; exit 2 ;;
esac

if [[ "$mode" != --preview ]]; then
    mkdir -p "$PWD/.build"
    zmodload zsh/system
    touch "$PWD/.build/release-build.lock"
    zsystem flock -f release_build_lock "$PWD/.build/release-build.lock"
fi

version_pattern='^(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)$'
build_number_pattern='^[1-9][0-9]*$'
if ! read -r version build_number extra < "$version_file" ||
   [[ ! "$version" =~ $version_pattern || ! "$build_number" =~ $build_number_pattern || -n "$extra" ]]; then
    print -u2 "VERSION 应包含版本号和构建号，例如：1.3.5 13"
    exit 2
fi

if [[ "$mode" != --preview ]]; then
    version_prefix=${version%.*}
    last_patch=${version##*.}
    patch=$((last_patch + 1))
    # Skip a package already produced if a previous build stopped before saving VERSION.
    while [[ -e "$output/AppCleanup-v$version_prefix.$patch-arm64.dmg" ||
             -L "$output/AppCleanup-v$version_prefix.$patch-arm64.dmg" ]]; do
        (( patch += 1 ))
    done
    version="$version_prefix.$patch"
    build_number=$((build_number + patch - last_patch))
fi

mkdir -p "$output"
staging=$(mktemp -d "$output/staging.XXXXXXXX")
trap '/bin/rm -rf -- "$staging"' EXIT
app="$staging/$label.app"
contents="$app/Contents"
mkdir -p "$contents/MacOS" "$contents/Resources"

xcrun swiftc -swift-version 5 -target "$target" "${swift_flags[@]}" "${defines[@]}" "${sources[@]}" -o "$contents/MacOS/AppCleanup"
xcrun swift Design/MakeIcon.swift "$staging/AppIcon.iconset"
iconutil -c icns "$staging/AppIcon.iconset" -o "$contents/Resources/AppIcon.icns"
cat > "$contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>CFBundleIdentifier</key><string>$identifier</string>
  <key>CFBundleName</key><string>$label</string>
  <key>CFBundleDisplayName</key><string>$label</string>
  <key>CFBundleExecutable</key><string>AppCleanup</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>$version</string>
  <key>CFBundleVersion</key><string>$build_number</string>
  <key>CFBundleIconFile</key><string>AppIcon</string>
  <key>CFBundleDevelopmentRegion</key><string>zh_CN</string>
  <key>LSMinimumSystemVersion</key><string>14.0</string>
  <key>LSApplicationCategoryType</key><string>public.app-category.utilities</string>
  <key>NSHighResolutionCapable</key><true/>
</dict></plist>
PLIST
plutil -lint "$contents/Info.plist"
codesign --force --sign - "$app"
codesign --verify --strict "$app"

if [[ "$mode" == --preview ]]; then
    destination="$output/$label.app"
    if [[ -e "$destination" || -L "$destination" ]]; then
        running_build_commands=$(/bin/ps -axo comm=)
        if /usr/bin/grep -Fqx -- "$destination/Contents/MacOS/AppCleanup" <<< "$running_build_commands"; then
            print -u2 "开发预览仍在运行：$destination"
            exit 1
        fi
        /bin/mv -- "$destination" "$staging/previous.app"
    fi
    /bin/mv -- "$app" "$destination"
    print -r -- "$destination"
    exit 0
fi

dmg_name="AppCleanup-v$version-arm64.dmg"
image="$staging/$dmg_name"
destination="$output/$dmg_name"
background="$staging/安装引导.tiff"
dmg_tools="$PWD/.build/dmg-tools"
dmg_requirements="$PWD/Design/dmg-requirements.txt"
if [[ ! -f "$dmg_tools/.ready" || "$dmg_requirements" -nt "$dmg_tools/.ready" ]]; then
    python3 -m pip install --disable-pip-version-check --no-cache-dir --upgrade --only-binary=:all: --require-hashes \
        --target "$dmg_tools" -r "$dmg_requirements"
    /usr/bin/touch "$dmg_tools/.ready"
fi
xcrun swift Design/MakeInstallerBackground.swift "$background"
PYTHONPATH="$dmg_tools" python3 -m dmgbuild -s Design/dmg-settings.py \
    -D "app=$app" -D "background=$background" "$label · 拖动安装" "$image"
/usr/bin/hdiutil verify -quiet "$image"
print -r -- "$version $build_number" > "$staging/VERSION"
/bin/mv -f -- "$image" "$destination"
if ! /bin/mv -f -- "$staging/VERSION" "$version_file"; then
    /bin/rm -f -- "$destination"
    exit 1
fi

legacy="$output/新版"
old_roots=("$output")
if [[ -d "$legacy" && ! -L "$legacy" ]]; then old_roots+=("$legacy"); fi
running_build_commands=$(/bin/ps -axo comm=)
for old_root in "${old_roots[@]}"; do
    for old_app in "$old_root/$label.app" "$old_root/${label}预览.app"; do
        if [[ -e "$old_app" || -L "$old_app" ]]; then
            if /usr/bin/grep -Fqx -- "$old_app/Contents/MacOS/AppCleanup" <<< "$running_build_commands"; then
                print -u2 "已保留正在运行的旧构建：$old_app"
            else
                /bin/rm -rf -- "$old_app"
            fi
        fi
    done
    /bin/rm -f -- "$old_root/$label-arm64.zip" "$old_root/$label-arm64.dmg"
    for old_dmg in "$old_root"/AppCleanup-v<->.<->.<->-arm64.dmg(N.); do
        if [[ "$old_dmg" != "$destination" ]]; then
            /bin/rm -f -- "$old_dmg"
        fi
    done
done
if [[ -d "$legacy" && ! -L "$legacy" ]]; then
    /bin/rm -f -- "$legacy/.DS_Store"
    /bin/rmdir -- "$legacy" 2>/dev/null || true
fi
print -r -- "$destination"
