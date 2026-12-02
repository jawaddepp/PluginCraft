#!/bin/sh
set -eu
cd "$(dirname "$0")/.."

python3 - "$@" <<'PY'
import sys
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
let everythingPack = "com.sesohq.everythingpack"
let verifier = "everything-pack-verify.vercel.app"
let verifierURL = "https://" + verifier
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
precondition(admitted(verifierURL + "/api/verify", everythingPack, manifest([verifierURL])))
precondition(!admitted(verifierURL + "/api/verify", "other-panel", manifest([verifierURL])))
precondition(!admitted(verifierURL + "/api/verify", everythingPack, [:]))
precondition(!admitted(verifierURL + "/api/verify", everythingPack, manifest(["https://*.vercel.app"])))
precondition(!admitted("http://" + verifier + "/api/verify", everythingPack, manifest([verifierURL])))
precondition(!admitted("https://" + verifier + ":8443/api/verify", everythingPack, manifest([verifierURL])))
let download = URL(string: verifierURL + "/api/download?url=test")!
precondition(PanelNetworkPolicy.usesAssetTransfer(download, method: "GET", packageID: everythingPack))
let thumbnail = URL(string: download.absoluteString + "&thumbnail=true")!
precondition(!PanelNetworkPolicy.usesAssetTransfer(thumbnail, method: "GET", packageID: everythingPack))
precondition(admitted(thumbnail.absoluteString, everythingPack, manifest([verifierURL])))
precondition(!PanelNetworkPolicy.usesAssetTransfer(download, method: "POST", packageID: everythingPack))
precondition(!PanelNetworkPolicy.usesAssetTransfer(download, method: "GET", packageID: retratone))
precondition(!PanelNetworkPolicy.usesAssetTransfer(URL(string: verifierURL + "/api/packs")!, method: "GET", packageID: everythingPack))
let publicR2 = "pub-ec866cadb7a84dd99fd9db3b2006db42.r2.dev"
let signedR2 = "everything-pack-assets.73d60ca88904f05a568d3bcfe5d0afd4.r2.cloudflarestorage.com"
let blob = "sivzhdwmqkhj48lz.public.blob.vercel-storage.com"
let mediaPermissions = manifest([verifierURL, "https://" + publicR2, "https://" + blob])
func downloadFor(_ assetURL: String, route: String = "/api/download", thumbnail: Bool = true) -> URL {
    var address = URLComponents(string: verifierURL + route)!
    address.queryItems = [URLQueryItem(name: "url", value: assetURL)]
    if thumbnail { address.queryItems?.append(URLQueryItem(name: "thumbnail", value: "true")) }
    return address.url!
}
let key = "/packs/preview%20image.webp"
let signature = String(repeating: "a", count: 64)
let signing = "?X-Amz-Algorithm=AWS4-HMAC-SHA256&X-Amz-SignedHeaders=host&X-Amz-Signature=" + signature
let source = downloadFor("https://" + publicR2 + key)
let signed = "https://" + signedR2 + key + signing
precondition(PanelNetworkPolicy.isPreviewDownload(source, permissions: mediaPermissions))
for relative in ["/packs/Test/header/header.jpg", "/psd/Templates/thumbnails/01.webp"] {
    precondition(PanelNetworkPolicy.isPreviewDownload(downloadFor("https://" + publicR2 + relative, thumbnail: false),
                                                     permissions: mediaPermissions))
}
precondition(!PanelNetworkPolicy.isPreviewDownload(downloadFor("https://" + publicR2 + "/packs/Test/original.jpg", thumbnail: false),
                                                  permissions: mediaPermissions))
precondition(!PanelNetworkPolicy.isPreviewDownload(downloadFor("https://unapproved.example/clip.png"), permissions: mediaPermissions))
let now = Date(timeIntervalSince1970: 1_000_000)
precondition(PanelNetworkPolicy.previewExpiry(cacheControl: nil, age: nil, now: now) == now.addingTimeInterval(3_600))
precondition(PanelNetworkPolicy.previewExpiry(cacheControl: "private, max-age=300", age: "25", now: now) == now.addingTimeInterval(275))
precondition(PanelNetworkPolicy.previewExpiry(cacheControl: "max-age=2592000", age: nil, now: now) == now.addingTimeInterval(86_400))
for uncached in ["no-store", "no-cache", "max-age=0", "max-age=-9223372036854775808"] {
    precondition(PanelNetworkPolicy.previewExpiry(cacheControl: uncached, age: "10", now: now) == nil)
}
precondition(PanelNetworkPolicy.assetRedirectURL(signed, from: source, permissions: mediaPermissions)?.absoluteString == signed)
let blobURL = "https://" + blob + key
precondition(PanelNetworkPolicy.assetRedirectURL(blobURL, from: downloadFor(blobURL), permissions: mediaPermissions)?.absoluteString == blobURL)
for rejected in [
    "http://" + signedR2 + key + signing,
    "https://user@" + signedR2 + key + signing,
    "https://" + signedR2 + ":8443" + key + signing,
    "https://" + signedR2 + ".example.invalid" + key + signing,
    "https://other-bucket.73d60ca88904f05a568d3bcfe5d0afd4.r2.cloudflarestorage.com" + key + signing,
    "https://" + signedR2 + key,
    "https://" + signedR2 + "/another-object.webp" + signing,
    signed + "#fragment",
    blobURL,
] {
    precondition(PanelNetworkPolicy.assetRedirectURL(rejected, from: source, permissions: mediaPermissions) == nil)
}
precondition(PanelNetworkPolicy.assetRedirectURL(signed, from: source, permissions: manifest([verifierURL])) == nil)
precondition(PanelNetworkPolicy.assetRedirectURL(signed, from: downloadFor("https://" + publicR2 + key, route: "/api/packs"),
                                               permissions: mediaPermissions) == nil)
precondition(!admitted(signed, everythingPack, mediaPermissions))
precondition(!admitted(blobURL, everythingPack, mediaPermissions))
if let path = CommandLine.arguments.dropFirst().first {
    let bundle = try CCXPackage.loadPanel(URL(fileURLWithPath: path))
    precondition(bundle.id == everythingPack)
    precondition(admitted(verifierURL + "/api/verify", bundle.id, bundle.permissions))
    print("Everything Pack's original CCX declares the allowed purchase verification origin.")
}
print("Panel network permissions passed without making a network request.")
""")
    binary = root / "check-network"
    run(["xcrun", "swiftc", "-swift-version", "6", "-warnings-as-errors",
         "Sources/CCXPackage.swift", "Sources/PanelNetworkPolicy.swift", source, "-o", binary], check=True)
    run([binary, *sys.argv[1:]], check=True)
PY
