import Foundation
import Network
import SystemConfiguration
import CryptoKit
import Darwin

struct NetworkIdentity {
    static func physicalComponents() -> [String] {
        var result = [String]()
        var addresses: UnsafeMutablePointer<ifaddrs>?
        if getifaddrs(&addresses) == 0, let first = addresses {
            defer { freeifaddrs(addresses) }
            var cursor: UnsafeMutablePointer<ifaddrs>? = first
            while let item = cursor {
                defer { cursor = item.pointee.ifa_next }
                let entry = item.pointee, name = String(cString: entry.ifa_name)
                guard name.hasPrefix("en"), entry.ifa_flags & UInt32(IFF_UP) != 0,
                      entry.ifa_flags & UInt32(IFF_RUNNING) != 0, let address = entry.ifa_addr else { continue }
                let family = Int32(address.pointee.sa_family)
                if family == AF_INET {
                    let value = UnsafeRawPointer(address).assumingMemoryBound(to: sockaddr_in.self).pointee.sin_addr
                    var ip = value, text = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
                    if inet_ntop(AF_INET, &ip, &text, socklen_t(text.count)) != nil {
                        let s = String(cString: text)
                        if !s.hasPrefix("169.254.") { result.append(name + ":v4:" + s) }
                    }
                } else if family == AF_INET6 {
                    var ip = UnsafeRawPointer(address).assumingMemoryBound(to: sockaddr_in6.self).pointee.sin6_addr
                    let bytes = withUnsafeBytes(of: &ip) { Array($0) }
                    // Ignore link-local and rotating host IDs; keep the global /64 prefix.
                    if bytes[0] & 0xe0 == 0x20 { result.append(name + ":v6:" + bytes.prefix(8).map { String(format: "%02x", $0) }.joined()) }
                }
            }
        }
        if let store = SCDynamicStoreCreate(nil, "TailscaleDirectHelper" as CFString, nil, nil),
           let keys = SCDynamicStoreCopyKeyList(store, "State:/Network/Interface/en[0-9]+/IPv4" as CFString) as? [String] {
            for key in keys {
                if let value = SCDynamicStoreCopyValue(store, key as CFString) as? [String: Any], let router = value["Router"] as? String {
                    result.append(key + ":router:" + router)
                }
            }
        }
        return Array(Set(result)).sorted()
    }
    static func key(components: [String], salt: String) -> String {
        SHA256.hash(data: Data((salt + "|" + components.sorted().joined(separator: "|")).utf8)).prefix(12).map { String(format: "%02x", $0) }.joined()
    }
}

final class PhysicalNetworkMonitor {
    private let monitor = NWPathMonitor()
    private let queue = DispatchQueue(label: "local.jonebin.directhelper.network")
    private var pending: DispatchWorkItem?
    private var lastValue: String?
    private let salt: String
    var changed: ((Bool, String) -> Void)?
    init(defaults: UserDefaults) {
        if let saved = defaults.string(forKey: "v13.networkSalt") { salt = saved }
        else { salt = UUID().uuidString; defaults.set(salt, forKey: "v13.networkSalt") }
    }
    func start() {
        monitor.pathUpdateHandler = { [weak self] path in
            guard let self else { return }
            self.pending?.cancel()
            let available = path.status == .satisfied
            let work = DispatchWorkItem { [weak self] in
                guard let self else { return }
                let components = NetworkIdentity.physicalComponents()
                // If physical data is unavailable, never infer a new environment from virtual interfaces.
                let key = components.isEmpty ? "physical-unknown" : NetworkIdentity.key(components: components, salt: self.salt)
                let signature = "\(available):\(key)"
                guard signature != self.lastValue else { return }
                self.lastValue = signature
                DispatchQueue.main.async { self.changed?(available, key) }
            }
            self.pending = work
            self.queue.asyncAfter(deadline: .now() + (available ? 2 : 0), execute: work)
        }
        monitor.start(queue: queue)
    }
    func refresh() {
        // A wake can occur without NWPathMonitor delivering a changed path.
        queue.async { [weak self] in
            guard let self else { return }
            let components = NetworkIdentity.physicalComponents()
            let key = components.isEmpty ? "physical-unknown" : NetworkIdentity.key(components: components, salt: self.salt)
            let available = self.monitor.currentPath.status == .satisfied
            DispatchQueue.main.async { self.changed?(available, key) }
        }
    }
    func stop() { pending?.cancel(); monitor.cancel() }
}
