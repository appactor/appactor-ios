import Foundation

/// Read the host's existing ATT decision without linking or loading the framework.
enum TrackingAuthorization {
    static var status: String? {
        status(of: NSClassFromString("ATTrackingManager"))
    }

    static func status(of type: AnyClass?) -> String? {
        let selector = NSSelectorFromString("trackingAuthorizationStatus")
        guard let type, let method = class_getClassMethod(type, selector) else { return nil }
        // The class getter returns NSUInteger. perform(_:) expects an object result.
        typealias Getter = @convention(c) (AnyClass, Selector) -> UInt
        let get = unsafeBitCast(method_getImplementation(method), to: Getter.self)
        switch get(type, selector) {
        case 0: return "not_determined"
        case 1: return "restricted"
        case 2: return "denied"
        case 3: return "authorized"
        default: return "unknown"
        }
    }

    static func isIDFA(_ key: String) -> Bool {
        // The backend accepts these aliases on the string integration API.
        switch key.lowercased().replacingOccurrences(of: #"[-.:_]+"#, with: "_", options: .regularExpression) {
        case "idfa", "ifa", "ios_ifa", "iosifa": return true
        default: return false
        }
    }

    static func validIDFA(_ value: String) -> Bool {
        guard let uuid = UUID(uuidString: value) else { return false }
        return uuid.uuidString != "00000000-0000-0000-0000-000000000000"
    }
}
