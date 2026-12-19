import Darwin
import dnssd
import Foundation

enum RouterPortMappingState: Equatable, Sendable {
    case idle
    case mapping
    case mappedPublic(endpoint: String, protocolName: String)
    case doubleNAT(endpoint: String, protocolName: String)
    case unavailable

    var publicEndpoint: String? {
        if case .mappedPublic(let endpoint, _) = self { return endpoint }
        return nil
    }
}

struct UPnPIGDService: Equatable, Sendable {
    let serviceType: String
    let controlURL: URL
}

enum UPnPIGDParser {
    static func isGloballyRoutableIPv4(_ ip: String) -> Bool {
        var addr = in_addr()
        guard inet_pton(AF_INET, ip, &addr) == 1 else { return false }
        let bytes = withUnsafeBytes(of: addr) { Array($0) }
        guard bytes.count == 4 else { return false }
        let b0 = bytes[0], b1 = bytes[1]
        if b0 == 0 || b0 == 10 || b0 == 127 || b0 >= 224 { return false }
        if b0 == 100 && (64...127).contains(b1) { return false }
        if b0 == 169 && b1 == 254 { return false }
        if b0 == 172 && (16...31).contains(b1) { return false }
        if b0 == 192 && b1 == 168 { return false }
        if b0 == 198 && (18...19).contains(b1) { return false }
        return true
    }

    static func isPrivateLANIPv4(_ ip: String) -> Bool {
        var addr = in_addr()
        guard inet_pton(AF_INET, ip, &addr) == 1 else { return false }
        let bytes = withUnsafeBytes(of: addr) { Array($0) }
        guard bytes.count == 4 else { return false }
        let b0 = bytes[0], b1 = bytes[1]
        return b0 == 10
            || (b0 == 172 && (16...31).contains(b1))
            || (b0 == 192 && b1 == 168)
    }

    static func parseSSDPLocation(_ response: String) -> URL? {
        for rawLine in response.split(whereSeparator: \.isNewline) {
            let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            guard let colon = line.firstIndex(of: ":") else { continue }
            let header = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
            guard header == "location" else { continue }
            let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespacesAndNewlines)
            guard let url = URL(string: value),
                  url.scheme?.lowercased() == "http",
                  let host = url.host,
                  isPrivateLANIPv4(host) else { return nil }
            return url
        }
        return nil
    }

    static func parseIGDControlServices(xml: Data, locationURL: URL) -> [UPnPIGDService] {
        guard xml.count <= 262_144, let host = locationURL.host, isPrivateLANIPv4(host) else { return [] }
        let delegate = IGDXMLDelegate()
        let parser = XMLParser(data: xml)
        parser.shouldResolveExternalEntities = false
        parser.delegate = delegate
        guard parser.parse() || !delegate.rawServices.isEmpty else { return [] }

        let effectiveBase: URL
        if let urlBase = delegate.urlBase,
           let parsedBase = URL(string: urlBase),
           parsedBase.scheme?.lowercased() == "http",
           parsedBase.host == host {
            effectiveBase = parsedBase
        } else {
            effectiveBase = locationURL
        }

        var results: [UPnPIGDService] = []
        var seen: Set<String> = []
        for entry in delegate.rawServices {
            let lower = entry.serviceType.lowercased()
            guard lower.contains("wanipconnection:") || lower.contains("wanpppconnection:") else { continue }
            guard let resolved = URL(string: entry.controlURL, relativeTo: effectiveBase)?.absoluteURL,
                  resolved.scheme?.lowercased() == "http",
                  resolved.host == host else { continue }
            let key = "\(entry.serviceType)|\(resolved.absoluteString)"
            if seen.insert(key).inserted {
                results.append(UPnPIGDService(serviceType: entry.serviceType, controlURL: resolved))
            }
        }
        // Prefer WANPPPConnection on PPPoE routers only after trying order or keep XML order,
        // while deduplicating identical endpoints.
        return results
    }

    static func parseSOAPExternalIP(xml: Data) -> String? {
        guard xml.count <= 65_536 else { return nil }
        let delegate = SOAPTagDelegate(targetLocalName: "newexternalipaddress")
        let parser = XMLParser(data: xml)
        parser.shouldResolveExternalEntities = false
        parser.delegate = delegate
        _ = parser.parse()
        guard let value = delegate.foundValue?.trimmingCharacters(in: .whitespacesAndNewlines),
              !value.isEmpty, value != "0.0.0.0" else { return nil }
        var addr = in_addr()
        guard inet_pton(AF_INET, value, &addr) == 1 else { return nil }
        return value
    }

    private final class IGDXMLDelegate: NSObject, XMLParserDelegate {
        var urlBase: String?
        var rawServices: [(serviceType: String, controlURL: String)] = []

        private var inService = false
        private var currentElement = ""
        private var currentText = ""
        private var currentServiceType: String?
        private var currentControlURL: String?

        func parser(_ parser: XMLParser, didStartElement elementName: String,
                    namespaceURI: String?, qualifiedName qName: String?,
                    attributes attributeDict: [String: String] = [:]) {
            let local = elementName.split(separator: ":").last.map(String.init)?.lowercased() ?? elementName.lowercased()
            currentElement = local
            currentText = ""
            if local == "service" {
                inService = true
                currentServiceType = nil
                currentControlURL = nil
            }
        }

        func parser(_ parser: XMLParser, foundCharacters string: String) {
            if currentText.utf8.count < 2048 {
                currentText += string
            }
        }

        func parser(_ parser: XMLParser, didEndElement elementName: String,
                    namespaceURI: String?, qualifiedName qName: String?) {
            let local = elementName.split(separator: ":").last.map(String.init)?.lowercased() ?? elementName.lowercased()
            let trimmed = currentText.trimmingCharacters(in: .whitespacesAndNewlines)
            if !inService && local == "urlbase", !trimmed.isEmpty, urlBase == nil {
                urlBase = trimmed
            } else if inService {
                if local == "servicetype", !trimmed.isEmpty {
                    currentServiceType = trimmed
                } else if local == "controlurl", !trimmed.isEmpty {
                    currentControlURL = trimmed
                } else if local == "service" {
                    if let st = currentServiceType, let cu = currentControlURL {
                        rawServices.append((st, cu))
                    }
                    inService = false
                }
            }
            currentElement = ""
            currentText = ""
        }
    }

    private final class SOAPTagDelegate: NSObject, XMLParserDelegate {
        let targetLocalName: String
        var foundValue: String?
        private var capturing = false
        private var buffer = ""

        init(targetLocalName: String) {
            self.targetLocalName = targetLocalName.lowercased()
        }

        func parser(_ parser: XMLParser, didStartElement elementName: String,
                    namespaceURI: String?, qualifiedName qName: String?,
                    attributes attributeDict: [String: String] = [:]) {
            let local = elementName.split(separator: ":").last.map(String.init)?.lowercased() ?? elementName.lowercased()
            if local == targetLocalName && foundValue == nil {
                capturing = true
                buffer = ""
            }
        }

        func parser(_ parser: XMLParser, foundCharacters string: String) {
            if capturing && buffer.utf8.count < 256 {
                buffer += string
            }
        }

        func parser(_ parser: XMLParser, didEndElement elementName: String,
                    namespaceURI: String?, qualifiedName qName: String?) {
            let local = elementName.split(separator: ":").last.map(String.init)?.lowercased() ?? elementName.lowercased()
            if capturing && local == targetLocalName {
                foundValue = buffer
                capturing = false
            }
        }
    }
}

private final class DNSSDMappingContext: @unchecked Sendable {
    let internalPort: UInt16
    let onUpdate: @Sendable (RouterPortMappingState?) -> Void

    init(internalPort: UInt16, onUpdate: @escaping @Sendable (RouterPortMappingState?) -> Void) {
        self.internalPort = internalPort
        self.onUpdate = onUpdate
    }
}

private let dnssdPortMappingCallback: DNSServiceNATPortMappingReply = { _, _, _, errorCode, externalAddress, _, _, externalPort, _, rawContext in
    guard let rawContext else { return }
    let ctx = Unmanaged<DNSSDMappingContext>.fromOpaque(rawContext).takeUnretainedValue()
    let mappedPort = UInt16(bigEndian: externalPort)
    guard (errorCode == kDNSServiceErr_NoError || errorCode == kDNSServiceErr_DoubleNAT),
          externalAddress != 0, mappedPort != 0 else {
        ctx.onUpdate(nil)
        return
    }
    var addr = in_addr(s_addr: externalAddress)
    var buf = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
    guard inet_ntop(AF_INET, &addr, &buf, socklen_t(buf.count)) != nil else {
        ctx.onUpdate(nil)
        return
    }
    let ip = String(cString: buf)
    let endpoint = "\(ip):\(mappedPort)"
    if errorCode == kDNSServiceErr_NoError && UPnPIGDParser.isGloballyRoutableIPv4(ip) {
        ctx.onUpdate(.mappedPublic(endpoint: endpoint, protocolName: "NAT-PMP"))
    } else {
        ctx.onUpdate(.doubleNAT(endpoint: endpoint, protocolName: "NAT-PMP"))
    }
}

final class RouterPortMapper: @unchecked Sendable {
    private let internalPort: UInt16
    private let onStateChange: @Sendable (RouterPortMappingState) -> Void
    private let dnssdQueue = DispatchQueue(label: "io.github.nako-arkrin.sra.natpmp", qos: .utility)
    private let lock = NSLock()
    private var stopped = false
    private var sdRef: DNSServiceRef?
    private var sdContext: UnsafeMutableRawPointer?
    private var dnssdState: RouterPortMappingState?
    private var upnpState: RouterPortMappingState?
    private var activeUPnPLease: (service: UPnPIGDService, externalPort: UInt16)?
    private var upnpTask: Task<Void, Never>?

    init(internalPort: UInt16, onStateChange: @escaping @Sendable (RouterPortMappingState) -> Void) {
        self.internalPort = internalPort
        self.onStateChange = onStateChange
        onStateChange(.mapping)
        startDNSSD()
        startUPnPFallbackLoop()
    }

    func stop() {
        let (task, lease): (Task<Void, Never>?, (service: UPnPIGDService, externalPort: UInt16)?) = lock.withLock {
            if stopped { return (nil, nil) }
            stopped = true
            let currentTask = upnpTask
            let currentLease = activeUPnPLease
            upnpTask = nil
            activeUPnPLease = nil
            return (currentTask, currentLease)
        }
        task?.cancel()

        dnssdQueue.async { [weak self] in
            guard let self else { return }
            let (ref, ctxPtr): (DNSServiceRef?, UnsafeMutableRawPointer?) = self.lock.withLock {
                let current = (self.sdRef, self.sdContext)
                self.sdRef = nil
                self.sdContext = nil
                return current
            }
            if let ref {
                DNSServiceRefDeallocate(ref)
            }
            if let ctxPtr {
                Unmanaged<DNSSDMappingContext>.fromOpaque(ctxPtr).release()
            }
        }

        if let lease {
            Task.detached(priority: .utility) {
                await Self.deleteUPnPMapping(service: lease.service, externalPort: lease.externalPort)
            }
        }
    }

    private var isStopped: Bool { lock.withLock { stopped } }

    private func publishCombinedState(finishedAttempt: Bool) {
        let chosen: RouterPortMappingState? = lock.withLock {
            if stopped { return nil }
            if case .mappedPublic = dnssdState { return dnssdState }
            if case .mappedPublic = upnpState { return upnpState }
            if case .doubleNAT = upnpState { return upnpState }
            if case .doubleNAT = dnssdState { return dnssdState }
            return finishedAttempt ? .unavailable : .mapping
        }
        if let chosen {
            onStateChange(chosen)
        }
    }

    private func startDNSSD() {
        let port = internalPort
        dnssdQueue.async { [weak self] in
            guard let self, !self.isStopped else { return }
            let ctx = DNSSDMappingContext(internalPort: port) { [weak self] state in
                guard let self else { return }
                self.lock.withLock { self.dnssdState = state }
                self.publishCombinedState(finishedAttempt: state == nil)
            }
            let ctxPtr = Unmanaged.passRetained(ctx).toOpaque()
            var ref: DNSServiceRef?
            let err = DNSServiceNATPortMappingCreate(
                &ref,
                0,
                0,
                DNSServiceProtocol(kDNSServiceProtocol_UDP),
                port.bigEndian,
                port.bigEndian,
                3600,
                dnssdPortMappingCallback,
                ctxPtr
            )
            guard err == kDNSServiceErr_NoError, let validRef = ref,
                  DNSServiceSetDispatchQueue(validRef, self.dnssdQueue) == kDNSServiceErr_NoError else {
                if let validRef = ref { DNSServiceRefDeallocate(validRef) }
                Unmanaged<DNSSDMappingContext>.fromOpaque(ctxPtr).release()
                return
            }
            let shouldCleanup: Bool = self.lock.withLock {
                if self.stopped { return true }
                self.sdRef = validRef
                self.sdContext = ctxPtr
                return false
            }
            if shouldCleanup {
                DNSServiceRefDeallocate(validRef)
                Unmanaged<DNSSDMappingContext>.fromOpaque(ctxPtr).release()
            }
        }
    }

    private func startUPnPFallbackLoop() {
        let port = internalPort
        upnpTask = Task.detached(priority: .utility) { [weak self] in
            // Give native macOS NAT-PMP / PCP 900ms head start before running UPnP SSDP.
            try? await Task.sleep(for: .milliseconds(900))
            while let self, !self.isStopped, !Task.isCancelled {
                let natPmpHasPublic: Bool = self.lock.withLock {
                    if case .mappedPublic = self.dnssdState { return true }
                    return false
                }
                if !natPmpHasPublic {
                    let result = await Self.attemptUPnPMapping(internalPort: port)
                    if self.isStopped || Task.isCancelled { break }
                    self.lock.withLock {
                        self.upnpState = result.state
                        if let lease = result.lease {
                            self.activeUPnPLease = lease
                        }
                    }
                    self.publishCombinedState(finishedAttempt: true)
                }
                // Renew UPnP lease every 20 minutes (or retry every 90s if unavailable).
                let hasLease: Bool = self.lock.withLock { self.activeUPnPLease != nil }
                try? await Task.sleep(for: .seconds(hasLease ? 1200 : 90))
            }
        }
    }

    // MARK: - Pure-Swift UPnP IGD SSDP + SOAP

    private static func attemptUPnPMapping(
        internalPort: UInt16
    ) async -> (state: RouterPortMappingState?, lease: (service: UPnPIGDService, externalPort: UInt16)?) {
        let locations = discoverSSDPLocations(timeoutMs: 1_100)
        guard !locations.isEmpty else { return (nil, nil) }

        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 2.5
        config.timeoutIntervalForResource = 3.5
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }

        var bestDoubleNAT: (RouterPortMappingState, (UPnPIGDService, UInt16))?

        for location in locations {
            guard let gatewayIP = location.host,
                  let localIP = localIPv4Routing(to: gatewayIP),
                  let (xmlData, resp) = try? await session.data(from: location),
                  (resp as? HTTPURLResponse)?.statusCode == 200 else { continue }

            let services = UPnPIGDParser.parseIGDControlServices(xml: xmlData, locationURL: location)
            for service in services {
                guard let externalIP = await queryExternalIP(service: service, session: session) else {
                    continue
                }
                let candidatePorts: [UInt16] = [
                    internalPort,
                    internalPort &+ 1 == 0 ? 42421 : internalPort &+ 1,
                    UInt16.random(in: 41000...59000),
                ]
                var mappedPort: UInt16?
                for extPort in candidatePorts where extPort >= 1024 {
                    var ok = await addUPnPMapping(service: service, localIP: localIP,
                                                  internalPort: internalPort, externalPort: extPort,
                                                  leaseDuration: 3600, session: session)
                    if !ok {
                        ok = await addUPnPMapping(service: service, localIP: localIP,
                                                  internalPort: internalPort, externalPort: extPort,
                                                  leaseDuration: 0, session: session)
                    }
                    if ok {
                        mappedPort = extPort
                        break
                    }
                }
                guard let extPort = mappedPort else { continue }
                let endpoint = "\(externalIP):\(extPort)"
                if UPnPIGDParser.isGloballyRoutableIPv4(externalIP) {
                    return (.mappedPublic(endpoint: endpoint, protocolName: "UPnP"), (service, extPort))
                } else if bestDoubleNAT == nil {
                    bestDoubleNAT = (.doubleNAT(endpoint: endpoint, protocolName: "UPnP"), (service, extPort))
                }
            }
        }

        if let bestDoubleNAT {
            return (bestDoubleNAT.0, bestDoubleNAT.1)
        }
        return (nil, nil)
    }

    private static func discoverSSDPLocations(timeoutMs: Int) -> [URL] {
        guard let (fd, _) = SignalingUDPPunch.bindUDPSocketIPv4(loopbackOnly: false),
              var multicast = SignalingUDPPunch.parseIPv4SockAddr("239.255.255.250:1900") else {
            return []
        }
        defer { Darwin.close(fd) }

        let targets = [
            "urn:schemas-upnp-org:service:WANIPConnection:1",
            "urn:schemas-upnp-org:service:WANPPPConnection:1",
            "urn:schemas-upnp-org:service:WANIPConnection:2",
            "urn:schemas-upnp-org:device:InternetGatewayDevice:1",
        ]

        for st in targets {
            let payload = Data((
                "M-SEARCH * HTTP/1.1\r\n" +
                "HOST: 239.255.255.250:1900\r\n" +
                "MAN: \"ssdp:discover\"\r\n" +
                "MX: 1\r\n" +
                "ST: \(st)\r\n\r\n"
            ).utf8)
            _ = payload.withUnsafeBytes { raw in
                withUnsafePointer(to: &multicast) { ptr in
                    ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                        sendto(fd, raw.baseAddress, raw.count, 0, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                    }
                }
            }
        }

        var locations: [URL] = []
        var seen: Set<String> = []
        let startNs = DispatchTime.now().uptimeNanoseconds
        var deadlineNs = startNs + UInt64(max(100, timeoutMs)) * 1_000_000
        var pfd = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
        var buf = [UInt8](repeating: 0, count: 2048)

        while true {
            let now = DispatchTime.now().uptimeNanoseconds
            if now >= deadlineNs { break }
            let remainMs = Int32(min(Int64(Int32.max), Int64((deadlineNs - now) / 1_000_000) + 1))
            if Darwin.poll(&pfd, 1, remainMs) <= 0 { break }
            while true {
                let n = buf.withUnsafeMutableBytes {
                    recvfrom(fd, $0.baseAddress, $0.count, 0, nil, nil)
                }
                if n <= 0 { break }
                let text = String(decoding: buf.prefix(n), as: UTF8.self)
                if let url = UPnPIGDParser.parseSSDPLocation(text),
                   seen.insert(url.absoluteString).inserted {
                    locations.append(url)
                    let settle = DispatchTime.now().uptimeNanoseconds + 120_000_000
                    if settle < deadlineNs { deadlineNs = settle }
                }
            }
        }
        return locations
    }

    private static func localIPv4Routing(to gatewayIP: String) -> String? {
        guard UPnPIGDParser.isPrivateLANIPv4(gatewayIP),
              var sin = SignalingUDPPunch.parseIPv4SockAddr("\(gatewayIP):1900") else { return nil }
        let fd = Darwin.socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
        guard fd >= 0 else { return nil }
        defer { Darwin.close(fd) }
        let rc = withUnsafePointer(to: &sin) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard rc == 0 else { return nil }
        var local = sockaddr_in()
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        let got = withUnsafeMutablePointer(to: &local) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                getsockname(fd, $0, &len)
            }
        }
        guard got == 0 else { return nil }
        var buf = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
        guard inet_ntop(AF_INET, &local.sin_addr, &buf, socklen_t(buf.count)) != nil else { return nil }
        let ip = String(cString: buf)
        return UPnPIGDParser.isPrivateLANIPv4(ip) ? ip : nil
    }

    private static func sendSOAP(service: UPnPIGDService, action: String, bodyXML: String,
                                 session: URLSession) async -> (Int, Data)? {
        guard let host = service.controlURL.host, UPnPIGDParser.isPrivateLANIPv4(host) else { return nil }
        let envelope = """
        <?xml version="1.0"?>
        <s:Envelope xmlns:s="http://schemas.xmlsoap.org/soap/envelope/" s:encodingStyle="http://schemas.xmlsoap.org/soap/encoding/">
        <s:Body>
        \(bodyXML)
        </s:Body>
        </s:Envelope>
        """
        var req = URLRequest(url: service.controlURL)
        req.httpMethod = "POST"
        req.setValue("text/xml; charset=\"utf-8\"", forHTTPHeaderField: "Content-Type")
        req.setValue("\"\(service.serviceType)#\(action)\"", forHTTPHeaderField: "SOAPAction")
        req.httpBody = Data(envelope.utf8)
        guard let (data, resp) = try? await session.data(for: req),
              let status = (resp as? HTTPURLResponse)?.statusCode else { return nil }
        return (status, data)
    }

    private static func queryExternalIP(service: UPnPIGDService, session: URLSession) async -> String? {
        let body = "<u:GetExternalIPAddress xmlns:u=\"\(service.serviceType)\"></u:GetExternalIPAddress>"
        guard let (status, data) = await sendSOAP(service: service, action: "GetExternalIPAddress",
                                                  bodyXML: body, session: session),
              status == 200 else { return nil }
        return UPnPIGDParser.parseSOAPExternalIP(xml: data)
    }

    private static func addUPnPMapping(service: UPnPIGDService, localIP: String,
                                       internalPort: UInt16, externalPort: UInt16,
                                       leaseDuration: Int, session: URLSession) async -> Bool {
        let body = """
        <u:AddPortMapping xmlns:u="\(service.serviceType)">
        <NewRemoteHost></NewRemoteHost>
        <NewExternalPort>\(externalPort)</NewExternalPort>
        <NewProtocol>UDP</NewProtocol>
        <NewInternalPort>\(internalPort)</NewInternalPort>
        <NewInternalClient>\(localIP)</NewInternalClient>
        <NewEnabled>1</NewEnabled>
        <NewPortMappingDescription>SRA QUIC</NewPortMappingDescription>
        <NewLeaseDuration>\(leaseDuration)</NewLeaseDuration>
        </u:AddPortMapping>
        """
        guard let (status, _) = await sendSOAP(service: service, action: "AddPortMapping",
                                               bodyXML: body, session: session) else { return false }
        return (200..<300).contains(status)
    }

    private static func deleteUPnPMapping(service: UPnPIGDService, externalPort: UInt16) async {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 1.5
        config.timeoutIntervalForResource = 2.0
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        let body = """
        <u:DeletePortMapping xmlns:u="\(service.serviceType)">
        <NewRemoteHost></NewRemoteHost>
        <NewExternalPort>\(externalPort)</NewExternalPort>
        <NewProtocol>UDP</NewProtocol>
        </u:DeletePortMapping>
        """
        _ = await sendSOAP(service: service, action: "DeletePortMapping", bodyXML: body, session: session)
    }
}
