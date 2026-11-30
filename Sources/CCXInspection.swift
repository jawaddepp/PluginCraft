import Foundation

struct CCXInspection: Encodable {
    enum Route: String, Encodable {
        case directPanel
        case directCommand
        case requiresPhotoshopUXP
        case requiresNativeUXP
        case differentAdobeHost

        var explanation: String {
            switch self {
            case .directPanel:
                "PluginCraft can open this HTML panel from the CCX directly. Features depend on the supported UXP and Photoshop APIs."
            case .directCommand:
                "This package declares JavaScript commands. Commands using the supported Photoshop imaging APIs can run directly in PluginCraft."
            case .requiresPhotoshopUXP:
                "This package needs Photoshop’s UXP runtime. PluginCraft can inspect its manifest."
            case .requiresNativeUXP:
                "This package includes or declares native add-ons. It requires a host that supports UXP hybrid plugins."
            case .differentAdobeHost:
                "This package targets an Adobe host other than Photoshop."
            }
        }
    }

    let package: CCXPackage
    let route: Route

    init(file: URL) throws {
        let package = try CCXPackage.inspect(file)
        self.package = package
        if !package.targetsPhotoshop {
            route = .differentAdobeHost
        } else if package.isHybrid {
            route = .requiresNativeUXP
        } else if package.main.lowercased().hasSuffix(".js"), package.entrypoints.contains(where: { $0.type == "command" }) {
            route = .directCommand
        } else if ["html", "htm"].contains((package.main as NSString).pathExtension.lowercased()),
                  package.entrypoints.filter({ $0.type == "panel" }).count == 1 {
            route = .directPanel
        } else {
            route = .requiresPhotoshopUXP
        }
    }

    var summary: String {
        let hosts = package.hosts.prefix(4).map { host in
            let versions = host.maxVersion.map { "\(host.minVersion)–\($0)" } ?? "\(host.minVersion)+"
            return "\(host.app) \(versions)"
        }.joined(separator: ", ")
        let kinds = Set(package.entrypoints.map(\.type)).sorted().prefix(6).joined(separator: ", ")
        let permissions = package.requiredPermissions.keys.sorted().prefix(6).joined(separator: ", ")
        return [route.explanation,
                "Version \(package.version) · Manifest v\(package.manifestVersion)\nHost: \(hosts)",
                "Entry points: \(kinds.isEmpty ? "None" : kinds)\nPermissions: \(permissions.isEmpty ? "None declared" : permissions)"]
            .joined(separator: "\n\n")
    }
}
