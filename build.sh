#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
export CLANG_MODULE_CACHE_PATH="$PWD/work/clang"
export SWIFT_MODULECACHE_PATH="$PWD/work/swift"
target="$(uname -m)-apple-macos13.0"
flags=(-swift-version 5 -target "$target" -parse-as-library)
models=(Sources/Models.swift Sources/Fingerprint.swift Sources/ProfileSettings.swift Sources/EngineModels.swift Sources/Proxy.swift)
core=("${models[@]}" Sources/Nodes.swift Sources/Isolation.swift Sources/GeoIP.swift Sources/Health.swift Sources/LocalProbe.swift Sources/ChromeSettings.swift Sources/Resources.swift Sources/Backup.swift Sources/Transfer.swift Sources/Engines.swift Sources/EngineInstaller.swift Sources/EngineProbe.swift Sources/Browser.swift)
core+=(Sources/WindowLayout.swift Sources/WindowManager.swift Sources/WindowSync.swift)
desktop=(Sources/WindowPanel.swift Sources/App.swift)
mkdir -p work
case "${1:-app}" in
app|stage|release)
    app=outputs/MultiBrowser.app
    if [[ "${1:-app}" = stage ]]; then app=work/staged/MultiBrowser.app; fi
    if [[ "${1:-app}" = release ]]; then
        release_dir="$(mktemp -d "$PWD/work/release.XXXXXXXX")"
        app="$release_dir/MultiBrowser.app"
    fi
    mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources/Web" work/AppIcon.iconset
    if [[ "${1:-app}" = release ]]; then
        for arch in arm64 x86_64; do
            swiftc -swift-version 5 -target "$arch-apple-macos13.0" -parse-as-library -O \
                -file-prefix-map "$PWD=." "${core[@]}" "${desktop[@]}" -o "$release_dir/$arch"
        done
        lipo -create "$release_dir/arm64" "$release_dir/x86_64" -output "$release_dir/MultiBrowser"
        binary="$release_dir/MultiBrowser"
    else
        swiftc "${flags[@]}" -O "${core[@]}" "${desktop[@]}" -o work/MultiBrowser
        binary=work/MultiBrowser
    fi
    swiftc "${flags[@]}" Sources/IconTool.swift -o work/icon-tool
    work/icon-tool
    cp work/AppIcon.icns "$app/Contents/Resources/AppIcon.icns"
    cp Info.plist "$app/Contents/Info.plist"
    cp Web/index.html Web/style.css Web/app.js Web/tools.js Web/engines.js Web/windows.js Web/sync-page.js "$app/Contents/Resources/Web/"
    install -m 755 "$binary" "$app/Contents/MacOS/MultiBrowser"
    plutil -lint "$app/Contents/Info.plist"
    codesign --force --sign - --identifier local.multibrowser.manager "$app"
    codesign --verify --strict "$app"
    echo 'PASS app.build signature'
    if [[ "${1:-app}" = release ]]; then
        version="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' Info.plist)"
        [[ "$version" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]
        archive="MultiBrowser-$version-macOS-universal.zip"
        mkdir -p outputs/release
        ditto -c -k --norsrc --noextattr --noqtn --keepParent "$app" "$release_dir/$archive"
        ditto -x -k "$release_dir/$archive" "$release_dir/check"
        unpacked="$release_dir/check/MultiBrowser.app"
        codesign --verify --deep --strict "$unpacked"
        lipo "$unpacked/Contents/MacOS/MultiBrowser" -verify_arch arm64 x86_64
        mv "$release_dir/$archive" "outputs/release/$archive"
        (cd outputs/release && shasum -a 256 "$archive" > "$archive.sha256")
        echo "PASS release.universal outputs/release/$archive"
    fi
    ;;
tests)
    swiftc "${flags[@]}" "${core[@]}" Tests/WindowTests.swift Tests/CoreTests.swift -o work/core-tests
    swiftc "${flags[@]}" "${models[@]}" Sources/GeoIP.swift Tests/NetworkTests.swift -o work/network-tests
    swiftc "${flags[@]}" -D UITEST "${core[@]}" "${desktop[@]}" Tests/UITests.swift -o work/ui-tests
    swiftc "${flags[@]}" "${models[@]}" Tests/LocalTests.swift -o work/local-tests
    ;;
chrome-test)
    swiftc "${flags[@]}" -D CHROME_TEST "${core[@]}" Sources/WindowPanel.swift Tests/NetworkTests.swift Tests/ChromeTests.swift -o work/chrome-tests
    ;;
bridge)
    swiftc "${flags[@]}" "${models[@]}" Sources/Nodes.swift Integration/Install.swift -o work/bridge
    ;;
*) echo 'Usage: bash build.sh [app|stage|release|tests|chrome-test|bridge]'; exit 2 ;;
esac
