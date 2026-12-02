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

    // Only the purchase verifier can supply this handoff. The requested asset
    // and the redirected object must be the same, and the URL stays signed.
    static func assetRedirectURL(_ location: String, from origin: URL, permissions: [String: JSONValue]) -> URL? {
        guard location.utf8.count <= 8_192,
              isAssetDownload(origin, method: "GET", packageID: "com.sesohq.everythingpack"),
              let query = URLComponents(url: origin, resolvingAgainstBaseURL: false)?.queryItems,
              case let requestedItems = query.filter({ $0.name == "url" }), requestedItems.count == 1,
              let requestedURL = requestedItems.first?.value,
              let requested = URLComponents(string: requestedURL), let requestedHost = httpsHost(requested),
              let destination = URLComponents(string: location), let destinationHost = httpsHost(destination),
              requested.fragment == nil, destination.fragment == nil,
              !requested.path.isEmpty, requested.path == destination.path,
              permitsOrigin(requestedHost, permissions: permissions) else { return nil }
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
