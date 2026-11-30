#!/bin/sh
set -eu
cd "$(dirname "$0")/.."

python3 - <<'PY'
from pathlib import Path
from subprocess import run
from tempfile import TemporaryDirectory

with TemporaryDirectory(prefix="plugincraft-network-") as directory:
    root = Path(directory)
    source = root / "main.swift"
    source.write_text("""
import Foundation

func manifest(_ domains: [String]) -> [String: JSONValue] {
    ["network": .object(["domains": .array(domains.map(JSONValue.string))])]
}

let retratone = "df770c28"
let activation = "app-easy-product-downloads.fr"
let vendor = "texturelabs.org"
let filterArchive = "hldjbtfrlenmwfyzorpa.supabase.co"
let retratonePermissions = manifest([activation, vendor])
let filterArchivePermissions = manifest(["https://" + filterArchive])

func admitted(_ address: String, _ package: String, _ permissions: [String: JSONValue]) -> Bool {
    PanelNetworkPolicy.requestURL(address, packageID: package, permissions: permissions) != nil
}

precondition(admitted("https://" + filterArchive + "/v1", "filter", filterArchivePermissions))
precondition(admitted("https://" + activation + "/activate", retratone, retratonePermissions))
precondition(admitted("https://" + vendor + ":443/update", retratone, retratonePermissions))
precondition(!admitted("https://" + activation + "/activate", "other-panel", retratonePermissions))
precondition(!admitted("https://" + vendor + "/update", retratone, manifest([activation])))
precondition(!admitted("https://" + vendor + "/update", retratone, manifest(["all", "*.org"])))
precondition(!admitted("https://" + vendor + "/update", retratone, manifest(["https://" + vendor + "/only-this-path"])))
precondition(!admitted("http://" + activation + "/activate", retratone, retratonePermissions))
precondition(!admitted("https://" + activation + ":8443/activate", retratone, retratonePermissions))
precondition(!admitted("https://user@" + activation + "/activate", retratone, retratonePermissions))
precondition(!admitted("https://" + activation + ".example.org/activate", retratone, retratonePermissions))
precondition(!admitted("https://localhost/activate", retratone, manifest(["localhost"])))
print("Panel network permissions passed without making a network request.")
""")
    binary = root / "check-network"
    run(["xcrun", "swiftc", "-swift-version", "6", "-warnings-as-errors",
         "Sources/CCXPackage.swift", "Sources/PanelNetworkPolicy.swift", source, "-o", binary], check=True)
    run([binary], check=True)
PY
