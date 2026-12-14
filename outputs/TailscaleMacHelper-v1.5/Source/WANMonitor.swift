import Foundation
import SystemConfiguration
import Darwin

// Read only the current physical gateway. No router credentials, port-map changes,
// external-IP web service, or endpoint-port churn is used as a network-change signal.
struct RouterLink: Equatable {
    let interface: String
    let local: String
    let gateway: String
    static func current() -> RouterLink? {
        guard let store = SCDynamicStoreCreate(nil, "DirectHelperWAN" as CFString, nil, nil) else { return nil }
        let global = SCDynamicStoreCopyValue(store, "State:/Network/Global/IPv4" as CFString) as? [String: Any]
        let primary = global?["PrimaryInterface"] as? String
        let keys = SCDynamicStoreCopyKeyList(store, "State:/Network/Service/.*/IPv4" as CFString) as? [String] ?? []
        let rows = keys.compactMap { SCDynamicStoreCopyValue(store, $0 as CFString) as? [String: Any] }
        return from(services: rows, primary: primary)
    }
    static func from(services: [[String: Any]], primary: String?) -> RouterLink? {
        // Router is stored on the SERVICE, not the per-interface IPv4 dictionary.
        let rows = services.sorted { ($0["InterfaceName"] as? String) == primary && ($1["InterfaceName"] as? String) != primary }
        for value in rows {
            guard let name = value["InterfaceName"] as? String, name.hasPrefix("en"),
                  let gateway = value["Router"] as? String,
                  let local = (value["Addresses"] as? [String])?.first,
                  RouterXML.validIP(gateway), RouterXML.validIP(local) else { continue }
            return RouterLink(interface: name, local: local, gateway: gateway)
        }
        return nil
    }
}

final class RouterXML: NSObject, XMLParserDelegate {
    private var stack = [String](), text = ""
    private var serviceType = "", control = ""
    private(set) var services = [(String, String)]()
    private(set) var externalIP: String?
    static func validIP(_ text: String) -> Bool {
        var address = in_addr()
        return inet_pton(AF_INET, text, &address) == 1 && text != "0.0.0.0" && text != "255.255.255.255" && !text.hasPrefix("127.") && !text.hasPrefix("169.254.") && (1...223).contains(Int(text.split(separator: ".").first ?? "") ?? 0)
    }
    static func localURL(_ raw: String, gateway: String, base: URL? = nil) -> URL? {
        guard let url = URL(string: raw, relativeTo: base)?.absoluteURL,
              url.scheme == "http", url.host == gateway, url.user == nil, url.password == nil,
              url.fragment == nil, (1...65535).contains(url.port ?? 80) else { return nil }
        return url
    }
    static func parse(_ data: Data) -> RouterXML? {
        guard data.count <= 131072, let source = String(data: data, encoding: .utf8),
              !source.uppercased().contains("<!DOCTYPE"), !source.uppercased().contains("<!ENTITY") else { return nil }
        let delegate = RouterXML(), parser = XMLParser(data: data)
        parser.shouldProcessNamespaces = true; parser.shouldResolveExternalEntities = false; parser.delegate = delegate
        return parser.parse() ? delegate : nil
    }
    func parser(_ parser: XMLParser, didStartElement name: String, namespaceURI: String?, qualifiedName: String?, attributes: [String: String]) {
        stack.append(name); text = ""
        if name == "service" { serviceType = ""; control = "" }
        if stack.count > 32 { parser.abortParsing() }
    }
    func parser(_ parser: XMLParser, foundCharacters string: String) { text += string; if text.count > 8192 { parser.abortParsing() } }
    func parser(_ parser: XMLParser, didEndElement name: String, namespaceURI: String?, qualifiedName: String?) {
        let value = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if name == "serviceType" { serviceType = value }
        if name == "controlURL" { control = value }
        if name == "service", !control.isEmpty,
           serviceType.range(of: #"^urn:schemas-upnp-org:service:WAN(?:IP|PPP)Connection:[12]$"#, options: .regularExpression) != nil { services.append((serviceType, control)) }
        if name == "NewExternalIPAddress", Self.validIP(value) { externalIP = value }
        _ = stack.popLast(); text = ""
    }
}

// Bound response size, duration and redirects, even for a misbehaving LAN device.
private final class RouterHTTP: NSObject, URLSessionDataDelegate, URLSessionTaskDelegate {
    private let done = DispatchSemaphore(value: 0), lock = NSLock()
    private var bytes = Data(), ok = false
    static func fetch(_ request: URLRequest) -> Data? {
        let reader = RouterHTTP(), config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 2; config.timeoutIntervalForResource = 3
        config.connectionProxyDictionary = ["HTTPEnable": 0, "HTTPSEnable": 0, "SOCKSEnable": 0]
        config.urlCache = nil; config.httpCookieStorage = nil; config.urlCredentialStorage = nil
        let session = URLSession(configuration: config, delegate: reader, delegateQueue: nil)
        let task = session.dataTask(with: request); task.resume()
        let finished = reader.done.wait(timeout: .now() + 3.5) == .success
        session.invalidateAndCancel()
        reader.lock.lock(); defer { reader.lock.unlock() }
        return finished && reader.ok ? reader.bytes : nil
    }
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) { completionHandler(nil) }
    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse, completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        let valid = (response as? HTTPURLResponse)?.statusCode == 200 && response.expectedContentLength <= 131072
        lock.lock(); ok = valid; lock.unlock(); completionHandler(valid ? .allow : .cancel)
    }
    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        lock.lock(); let tooBig = bytes.count + data.count > 131072
        if tooBig { ok = false } else { bytes.append(data) }; lock.unlock()
        if tooBig { dataTask.cancel() }
    }
    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        lock.lock(); if error != nil { ok = false }; lock.unlock(); done.signal()
    }
}

final class RouterWANReader {
    private var cached: (RouterLink, String, URL)?
    private(set) var lastFailure = ""
    func reset() { cached = nil }
    private func discover(_ link: RouterLink) -> URL? {
        let fd = socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
        guard fd >= 0 else { lastFailure = "无法创建网关发现套接字"; return nil }; defer { Darwin.close(fd) }
        var local = sockaddr_in(); local.sin_len = UInt8(MemoryLayout<sockaddr_in>.size); local.sin_family = sa_family_t(AF_INET)
        guard inet_pton(AF_INET, link.local, &local.sin_addr) == 1 else { return nil }
        let bound = withUnsafePointer(to: &local) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) } }
        guard bound == 0 else { lastFailure = "无法绑定物理网卡地址"; return nil }
        var index = if_nametoindex(link.interface)
        guard index > 0, setsockopt(fd, IPPROTO_IP, IP_BOUND_IF, &index, socklen_t(MemoryLayout.size(ofValue: index))) == 0 else { return nil }
        var timeout = timeval(tv_sec: 0, tv_usec: 200000)
        _ = setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout.size(ofValue: timeout)))
        var remote = sockaddr_in(); remote.sin_len = UInt8(MemoryLayout<sockaddr_in>.size); remote.sin_family = sa_family_t(AF_INET); remote.sin_port = UInt16(1900).bigEndian
        // Directed SSDP reaches only the selected gateway; multicast replies can be
        // unavailable on this Mac even when directed discovery succeeds.
        inet_pton(AF_INET, link.gateway, &remote.sin_addr)
        let packet = Data("M-SEARCH * HTTP/1.1\r\nHOST: 239.255.255.250:1900\r\nMAN: \"ssdp:discover\"\r\nMX: 1\r\nST: urn:schemas-upnp-org:device:InternetGatewayDevice:1\r\n\r\n".utf8)
        _ = packet.withUnsafeBytes { buffer in withUnsafePointer(to: &remote) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { sendto(fd, buffer.baseAddress, buffer.count, 0, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) } } }
        let deadline = ProcessInfo.processInfo.systemUptime + 1.8
        var buffer = [UInt8](repeating: 0, count: 8192)
        while ProcessInfo.processInfo.systemUptime < deadline {
            let count = recv(fd, &buffer, buffer.count, 0)
            guard count > 0 else { continue }
            for line in String(decoding: buffer.prefix(count), as: UTF8.self).components(separatedBy: "\r\n") {
                let parts = line.split(separator: ":", maxSplits: 1)
                if parts.count == 2, parts[0].lowercased() == "location",
                   let url = RouterXML.localURL(parts[1].trimmingCharacters(in: .whitespaces), gateway: link.gateway) { return url }
            }
        }
        lastFailure = "未收到当前网关的UPnP设备描述地址"
        return nil
    }
    func read(_ link: RouterLink) -> String? {
        if cached?.0 != link { cached = nil }
        if cached == nil {
            guard let location = discover(link) else { return nil }
            guard let data = RouterHTTP.fetch(URLRequest(url: location)) else { lastFailure = "网关描述HTTP读取失败"; return nil }
            guard let xml = RouterXML.parse(data) else { lastFailure = "网关描述XML无效"; return nil }
            for (service, control) in xml.services {
                if let url = RouterXML.localURL(control, gateway: link.gateway, base: location) { cached = (link, service, url); break }
            }
        }
        guard let (_, service, url) = cached else { lastFailure = "未发现可用的UPnP WAN服务"; return nil }
        var request = URLRequest(url: url); request.httpMethod = "POST"
        request.setValue("text/xml; charset=utf-8", forHTTPHeaderField: "Content-Type")
        request.setValue("\"\(service)#GetExternalIPAddress\"", forHTTPHeaderField: "SOAPAction")
        request.httpBody = Data("<?xml version=\"1.0\"?><s:Envelope xmlns:s=\"http://schemas.xmlsoap.org/soap/envelope/\" s:encodingStyle=\"http://schemas.xmlsoap.org/soap/encoding/\"><s:Body><u:GetExternalIPAddress xmlns:u=\"\(service)\"/></s:Body></s:Envelope>".utf8)
        guard let data = RouterHTTP.fetch(request) else { cached = nil; lastFailure = "网关WAN查询HTTP读取失败"; return nil }
        guard let ip = RouterXML.parse(data)?.externalIP else { cached = nil; lastFailure = "网关未返回有效WAN地址"; return nil }
        lastFailure = ""; return ip
    }
}

struct WANChangeTracker {
    var baseline: String?
    private var candidate: String?
    private var candidateAt: TimeInterval?
    // Two successful observations separated by >=8s; a failure interrupts confirmation.
    mutating func observe(_ value: String?, now: TimeInterval) -> Bool {
        guard let value, RouterXML.validIP(value) else { candidate = nil; candidateAt = nil; return false }
        guard let previous = baseline else { baseline = value; return false }
        if value == previous { candidate = nil; candidateAt = nil; return false }
        if value != candidate { candidate = value; candidateAt = now; return false }
        guard now - (candidateAt ?? now) >= 8 else { return false }
        baseline = value; candidate = nil; candidateAt = nil; return true
    }
    var confirming: Bool { candidate != nil }
}

// Main-thread lifecycle; independent worker never blocks connection discovery.
final class RouterWANMonitor {
    private let queue = DispatchQueue(label: "local.jonebin.directhelper.wan", qos: .utility)
    private let reader = RouterWANReader()
    private var timer: Timer?, token = 0, enabled = false, busy = false, failures = 0
    private var environment = "", tracker = WANChangeTracker()
    var changed: (() -> Void)?
    var line: ((String) -> Void)?
    var summary: ((String) -> Void)?
    init() {}
    func configure(enabled: Bool, environment: String) {
        if self.enabled == enabled && self.environment == environment { return }
        token += 1; timer?.invalidate(); timer = nil
        self.enabled = enabled; self.environment = environment
        tracker = WANChangeTracker(); failures = 0
        // Restart establishes a fresh baseline; it never creates a recovery opportunity.
        if enabled { poll() }
    }
    func stop() { configure(enabled: false, environment: environment) }
    private func later(_ delay: TimeInterval) {
        timer?.invalidate()
        guard enabled else { return }
        timer = Timer.scheduledTimer(withTimeInterval: delay, repeats: false) { [weak self] _ in self?.poll() }
    }
    private func poll() {
        guard enabled else { return }
        if busy { later(2); return }
        busy = true
        let generation = token
        queue.async {
            let link = RouterLink.current()
            let ip = link.flatMap { self.reader.read($0) }
            let failure = link == nil ? "未找到物理网关" : self.reader.lastFailure
            DispatchQueue.main.async {
                self.busy = false
                guard self.enabled, generation == self.token else { if self.enabled { self.later(1) }; return }
                let old = self.tracker.baseline
                let changed = self.tracker.observe(ip, now: ProcessInfo.processInfo.systemUptime)
                if let ip {
                    self.failures = 0
                    self.summary?(self.tracker.confirming ? "路由器出口地址疑似变化，10秒后复核" : "路由器出口已监测，每60秒复查")
                    if old == nil { self.line?("已建立路由器WAN地址基线；不代表已验证公网可达。") }
                    if changed { self.line?("连续两次确认路由器WAN地址变化：\(old ?? "未知") → \(ip)。"); self.changed?() }
                } else {
                    self.failures += 1
                    self.summary?("暂时无法读取路由器出口；物理网络监测继续工作")
                    if self.failures == 1 { self.line?("路由器WAN只读监测暂不可用：\(failure)；不会据此触发修复。") }
                }
                self.later(self.tracker.confirming ? 10 : min(300, 60 * pow(2, Double(min(3, self.failures)))))
            }
        }
    }
}
