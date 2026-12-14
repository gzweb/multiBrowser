#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
export CLANG_MODULE_CACHE_PATH="$PWD/work/clang"
export SWIFT_MODULECACHE_PATH="$PWD/work/swift"
target="$(uname -m)-apple-macos13.0"
flags=(-swift-version 5 -target "$target" -parse-as-library)
models=(Sources/Models.swift Sources/Fingerprint.swift Sources/ProfileSettings.swift Sources/Proxy.swift)
core=("${models[@]}" Sources/Nodes.swift Sources/Isolation.swift Sources/GeoIP.swift Sources/Health.swift Sources/LocalProbe.swift Sources/ChromeSettings.swift Sources/Resources.swift Sources/Backup.swift Sources/Transfer.swift Sources/Browser.swift)
mkdir -p work
case "${1:-app}" in
app|stage)
    app=outputs/MultiBrowser.app
    if [[ "${1:-app}" = stage ]]; then app=work/staged/MultiBrowser.app; fi
    mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources/Web" work/AppIcon.iconset
    swiftc "${flags[@]}" -O "${core[@]}" Sources/App.swift -o work/MultiBrowser
    swiftc "${flags[@]}" Sources/IconTool.swift -o work/icon-tool
    work/icon-tool
    cp work/AppIcon.icns "$app/Contents/Resources/AppIcon.icns"
    cp Info.plist "$app/Contents/Info.plist"
    cp Web/index.html Web/style.css Web/app.js Web/tools.js "$app/Contents/Resources/Web/"
    install -m 755 work/MultiBrowser "$app/Contents/MacOS/MultiBrowser"
    plutil -lint "$app/Contents/Info.plist"
    codesign --force --sign - --identifier local.multibrowser.manager "$app"
    codesign --verify --strict "$app"
    echo 'PASS app.build signature'
    ;;
tests)
    swiftc "${flags[@]}" "${core[@]}" Tests/CoreTests.swift -o work/core-tests
    swiftc "${flags[@]}" "${models[@]}" Sources/GeoIP.swift Tests/NetworkTests.swift -o work/network-tests
    swiftc "${flags[@]}" -D UITEST "${core[@]}" Sources/App.swift Tests/UITests.swift -o work/ui-tests
    swiftc "${flags[@]}" "${models[@]}" Tests/LocalTests.swift -o work/local-tests
    ;;
chrome-test)
    swiftc "${flags[@]}" -D CHROME_TEST "${core[@]}" Tests/NetworkTests.swift Tests/ChromeTests.swift -o work/chrome-tests
    ;;
bridge)
    swiftc "${flags[@]}" "${models[@]}" Sources/Nodes.swift Integration/Install.swift -o work/bridge
    ;;
*) echo 'Usage: bash build.sh [app|stage|tests|chrome-test|bridge]'; exit 2 ;;
esac
