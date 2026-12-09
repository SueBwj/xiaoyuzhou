#!/bin/bash
set -euo pipefail
repo=$(cd "$(dirname "$0")/../.." && pwd -P)
clt=/Library/Developer/CommandLineTools
root=$(mktemp -d "${TASK_TEMP:?set TASK_TEMP to an isolated temporary directory}/kc-handoff.XXXXXX")
trap 'rm -rf -- "$root"' EXIT
mkdir -p "$root"/{home,cache,tmp}
profile='(version 1) (allow default) (deny network*) (deny mach-lookup (global-name "com.apple.securityd") (global-name "com.apple.trustd"))'
protected=(/usr/bin/env "DEVELOPER_DIR=$clt" "HOME=$root/home" "CFFIXED_USER_HOME=$root/home" "XDG_CACHE_HOME=$root/cache" "TMPDIR=$root/tmp" /usr/bin/sandbox-exec -p "$profile")
spm=("$clt/usr/bin/swift" build --package-path "$repo" --scratch-path "$root/build" --manifest-cache none --jobs 2 --disable-sandbox --build-system native)
"${protected[@]}" "${spm[@]}" --target XYZAXICore
bin=$("${protected[@]}" "${spm[@]}" --show-bin-path)
(
    cd "$bin"
    "${protected[@]}" "$clt/usr/bin/swiftc" -sdk "$clt/SDKs/MacOSX.sdk" \
        -target "$(uname -m)-apple-macosx14.0" -swift-version 6 -parse-as-library -I Modules \
        -Xcc "-fmodule-map-file=$PWD/PrivateTerminal.build/module.modulemap" \
        -Xcc "-I$repo/Sources/PrivateTerminal/include" \
        "$repo/Tests/ProcessFixtures/KeychainHandoffProbe.swift" XYZAXICore.build/*.swift.o XiaoyuzhouExporterCore.build/*.swift.o PrivateTerminal.build/*.c.o \
        -o "$root/keychain-handoff-probe"
)
"${protected[@]}" /usr/bin/python3 -I -B "$repo/Tests/ProcessFixtures/check-keychain-handoff.py" "$root/keychain-handoff-probe" "$root/tmp"
