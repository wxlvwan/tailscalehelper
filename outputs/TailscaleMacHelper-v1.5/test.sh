#!/bin/zsh
set -eu
cd "${0:A:h}"
verify_root=$(mktemp -d /tmp/tailscale-v15-tests.XXXXXX)
trap 'rm -rf "$verify_root"' EXIT
for suite in Legacy Upgrade; do
    mkdir -p "$verify_root/$suite"
    cp "Tests/$suite.swift" "$verify_root/$suite/main.swift"
    extra=()
    if [[ "$suite" == "Legacy" ]]; then extra=(Tests/LegacySupport.swift); fi
    xcrun swiftc -swift-version 5 -module-cache-path "$verify_root/ModuleCache" Source/Core.swift Source/Policy.swift Source/Session.swift Source/LogStore.swift Source/NetworkMonitor.swift Source/WANMonitor.swift Source/Coordinator.swift "${extra[@]}" "$verify_root/$suite/main.swift" -framework Network -framework SystemConfiguration -framework CryptoKit -o "$verify_root/$suite/verify"
    "$verify_root/$suite/verify"
done
