#!/bin/zsh
set -euo pipefail

root=${0:A:h:h}
configuration=debug
output="$root/build/micod.app"
for argument in "$@"; do
    case "$argument" in
        debug|release) configuration=$argument ;;
        --install) output=/Applications/micod.app ;;
        *) print -u2 -- "用法：$0 [debug|release] [--install]"; exit 2 ;;
    esac
done

if [[ -n ${MICOD_SIGN_IDENTITY:-} ]]; then
    identity=$MICOD_SIGN_IDENTITY
elif security find-identity -v -p codesigning 2>/dev/null | grep -F '"Caby Local Dev"' >/dev/null; then
    identity="Caby Local Dev"
else
    identity="-"
fi
if [[ "$identity" == "-" ]]; then
    print -u2 -- "本次使用 ad-hoc 签名。重建后，macOS 可能要求重新授权。"
fi

sdk_path=${MICOD_SWIFT_SDK:-}
if [[ -z "$sdk_path" && $(xcode-select -p) == /Library/Developer/CommandLineTools && -d /Library/Developer/CommandLineTools/SDKs/MacOSX26.5.sdk ]]; then
    sdk_path=/Library/Developer/CommandLineTools/SDKs/MacOSX26.5.sdk
fi
build_args=(--package-path "$root/App" --build-system swiftbuild -c "$configuration")
icon_args=(-module-cache-path "$root/App/.build/icon-module-cache")
if [[ -n "$sdk_path" ]]; then
    build_args+=(--sdk "$sdk_path")
    icon_args+=(-sdk "$sdk_path")
fi
swift build "${build_args[@]}" --product MicodApp
swift build "${build_args[@]}" --product micod
binary_dir=$(swift build "${build_args[@]}" --show-bin-path)

mkdir -p "${output:h}"
work=$(mktemp -d "${output:h}/.micod.XXXXXX")
trap 'rm -rf -- "$work"' EXIT
app="$work/micod.app"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Helpers" "$app/Contents/Resources"
cp "$binary_dir/MicodApp" "$app/Contents/MacOS/MicodApp"
cp "$binary_dir/micod" "$app/Contents/Helpers/micod"
cp "$root/Resources/Info.plist.template" "$app/Contents/Info.plist"
ditto "$root/Resources/Licenses" "$app/Contents/Resources/Licenses"
ditto "$root/Resources/AgentIcons" "$app/Contents/Resources/AgentIcons"
swift "${icon_args[@]}" "$root/Scripts/generate_icon.swift" "$app/Contents/Resources/micod.icns"
codesign --force --sign "$identity" "$app/Contents/Helpers/micod"
codesign --force --sign "$identity" "$app"
codesign --verify --strict "$app"

if [[ "$output" == /Applications/micod.app ]]; then
    bundle_id=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$app/Contents/Info.plist")
    osascript -l JavaScript - "$bundle_id" <<'JXA'
ObjC.import('AppKit')
function run([bundleID]) {
    const running = () => $.NSRunningApplication.runningApplicationsWithBundleIdentifier(bundleID)
    const apps = running()
    for (let i = 0; i < apps.count; i++) apps.objectAtIndex(i).terminate

    const deadline = Date.now() + 5000
    while (running().count > 0 && Date.now() < deadline) {
        $.NSRunLoop.currentRunLoop.runUntilDate($.NSDate.dateWithTimeIntervalSinceNow(0.1))
    }
    if (running().count > 0) throw new Error('请退出所有 micod 实例后再安装。')
}
JXA
fi

if [[ -e "$output" || -L "$output" ]]; then
    mv -- "$output" "$work/previous.app"
fi
if ! mv -- "$app" "$output"; then
    if [[ -e "$work/previous.app" || -L "$work/previous.app" ]]; then
        if ! mv -- "$work/previous.app" "$output"; then
            trap - EXIT
            print -u2 -- "旧应用包保留在 $work/previous.app"
        fi
    fi
    exit 1
fi
print -r -- "$output"
