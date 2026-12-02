import Foundation

enum PanelNetworkPolicy {
    private static let filterArchiveHost = "hldjbtfrlenmwfyzorpa.supabase.co"
    private static let everythingPackVerifier = "everything-pack-verify.vercel.app"
    private static let everythingPackBlob = "sivzhdwmqkhj48lz.public.blob.vercel-storage.com"
    private static let everythingPackPublicR2 = "pub-ec866cadb7a84dd99fd9db3b2006db42.r2.dev"
    private static let everythingPackSignedR2 = "everything-pack-assets.73d60ca88904f05a568d3bcfe5d0afd4.r2.cloudflarestorage.com"
    private static let retratoneHosts: Set<String> = ["app-easy-product-downloads.fr", "texturelabs.org"]

    static func assetDownloadURL(packageID: String) -> String? {
        guard packageID == "com.sesohq.everythingpack" else { return nil }
        return "https://\(everythingPackVerifier)/api/download"
    }

    static func usesAssetTransfer(_ url: URL, method: String, packageID: String) -> Bool {
        isAssetDownload(url, method: method, packageID: packageID) &&
            !(URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? [])
                .contains(where: { $0.name == "thumbnail" && $0.value == "true" })
    }

    static func isAssetDownload(_ url: URL, method: String, packageID: String) -> Bool {
        guard method == "GET", assetDownloadURL(packageID: packageID) != nil,
              let parts = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return false }
        return httpsHost(parts) == everythingPackVerifier && parts.percentEncodedPath == "/api/download"
    }

    static func isPreviewDownload(_ url: URL, permissions: [String: JSONValue]) -> Bool {
        guard let query = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems,
              let requested = requestedAsset(query, permissions: permissions) else { return false }
        if query.contains(where: { $0.name == "thumbnail" && $0.value == "true" }) { return true }
        let path = requested.path.split(separator: "/")
        guard let file = path.last, ["jpg", "jpeg", "png", "webp", "gif"]
            .contains((String(file) as NSString).pathExtension.lowercased()) else { return false }
        return path.dropLast().last == "header" || path.dropLast().contains("thumbnails")
    }

    static func previewExpiry(cacheControl: String?, age: String?, now: Date = .now) -> Date? {
        let directives = (cacheControl ?? "").lowercased().split(separator: ",").map {
            $0.trimmingCharacters(in: .whitespaces)
        }
        if directives.contains(where: { $0 == "no-store" || $0 == "no-cache" || $0.hasPrefix("no-cache=") }) {
            return nil
        }
        let maximum = directives.first(where: { $0.hasPrefix("max-age=") }).flatMap {
            Int($0.dropFirst(8).trimmingCharacters(in: CharacterSet(charactersIn: "\" ")))
        }
        let time = max(0, min(86_400, maximum ?? 3_600)) - max(0, min(86_400, Int(age ?? "") ?? 0))
        return time > 0 ? now.addingTimeInterval(Double(time)) : nil
    }

    // Only the purchase verifier can supply this handoff. The requested asset
    // and the redirected object must be the same, and the URL stays signed.
    static func assetRedirectURL(_ location: String, from origin: URL, permissions: [String: JSONValue]) -> URL? {
        guard location.utf8.count <= 8_192,
              isAssetDownload(origin, method: "GET", packageID: "com.sesohq.everythingpack"),
              let query = URLComponents(url: origin, resolvingAgainstBaseURL: false)?.queryItems,
              let requested = requestedAsset(query, permissions: permissions), let requestedHost = requested.host?.lowercased(),
              let destination = URLComponents(string: location), let destinationHost = httpsHost(destination),
              destination.fragment == nil, requested.path == destination.path else { return nil }
        if requestedHost == everythingPackBlob, destinationHost == everythingPackBlob {
            guard requested.percentEncodedQuery == destination.percentEncodedQuery else { return nil }
        } else {
            guard requestedHost == everythingPackPublicR2, destinationHost == everythingPackSignedR2,
                  let signed = destination.queryItems,
                  signed.contains(where: { $0.name == "X-Amz-Algorithm" && $0.value == "AWS4-HMAC-SHA256" }),
                  signed.contains(where: { $0.name == "X-Amz-SignedHeaders" && $0.value == "host" }),
                  signed.contains(where: { $0.name == "X-Amz-Signature" &&
                      $0.value?.range(of: #"^[0-9a-f]{64}$"#, options: .regularExpression) != nil }) else { return nil }
        }
        return destination.url
    }

    private static func requestedAsset(_ query: [URLQueryItem], permissions: [String: JSONValue]) -> URLComponents? {
        let items = query.filter { $0.name == "url" }
        guard items.count == 1, let url = items.first?.value,
              let parts = URLComponents(string: url), let host = httpsHost(parts),
              [everythingPackBlob, everythingPackPublicR2].contains(host),
              parts.fragment == nil, !parts.path.isEmpty, permitsOrigin(host, permissions: permissions) else { return nil }
        return parts
    }

    static func requestURL(_ address: String, packageID: String, permissions: [String: JSONValue]) -> URL? {
        guard address.utf8.count <= 4_096, let parts = URLComponents(string: address),
              let host = httpsHost(parts),
              host == filterArchiveHost ||
                  (packageID == "com.sesohq.everythingpack" && host == everythingPackVerifier) ||
                  (packageID == "df770c28" && retratoneHosts.contains(host)),
              permitsOrigin(host, permissions: permissions) else { return nil }
        return parts.url
    }

    private static func permitsOrigin(_ host: String, permissions: [String: JSONValue]) -> Bool {
        guard case .object(let network) = permissions["network"], case .array(let domains) = network["domains"] else { return false }
        return domains.contains(where: { declaration($0, permits: host) })
    }

    private static func httpsHost(_ parts: URLComponents) -> String? {
        guard parts.scheme?.lowercased() == "https", parts.user == nil, parts.password == nil,
              parts.port == nil || parts.port == 443 else { return nil }
        return parts.host?.lowercased()
    }

    private static func declaration(_ value: JSONValue, permits host: String) -> Bool {
        guard case .string(let domain) = value else { return false }
        // Retratone declares its HTTPS services as bare, exact hostnames.
        if retratoneHosts.contains(host), domain.lowercased() == host { return true }
        guard let parts = URLComponents(string: domain), httpsHost(parts) == host,
              parts.path.isEmpty || parts.path == "/" else { return false }
        return parts.query == nil && parts.fragment == nil
    }
}
