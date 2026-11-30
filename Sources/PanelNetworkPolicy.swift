import Foundation

enum PanelNetworkPolicy {
    private static let filterArchiveHost = "hldjbtfrlenmwfyzorpa.supabase.co"
    private static let retratoneHosts: Set<String> = ["app-easy-product-downloads.fr", "texturelabs.org"]

    static func requestURL(_ address: String, packageID: String, permissions: [String: JSONValue]) -> URL? {
        guard address.utf8.count <= 4_096, let parts = URLComponents(string: address),
              let host = httpsHost(parts),
              host == filterArchiveHost || (packageID == "df770c28" && retratoneHosts.contains(host)),
              case .object(let network) = permissions["network"], case .array(let domains) = network["domains"],
              domains.contains(where: { declaration($0, permits: host) }) else { return nil }
        return parts.url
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
