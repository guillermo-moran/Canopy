import Foundation
#if canImport(Darwin)
import Darwin
#endif
#if canImport(Network)
import Network
#endif

public protocol VirtIONetworkBackend: AnyObject {
    var onFramesAvailable: (() -> Void)? { get set }
    func transmit(frame: [UInt8])
    func receive() -> [UInt8]?
}

public protocol VirtIOOutboundTCPConnection: AnyObject {
    var onReady: (() -> Void)? { get set }
    var onReceive: (([UInt8]) -> Void)? { get set }
    var onClose: (() -> Void)? { get set }
    var onError: ((String) -> Void)? { get set }

    func start()
    func send(_ bytes: [UInt8])
    func cancel()
}

public protocol VirtIOOutboundNetworkFactory: AnyObject {
    func resolveIPv4Address(for hostname: String) -> [UInt8]?
    func makeTCPConnection(to hostIPv4: [UInt8], port: UInt16) -> VirtIOOutboundTCPConnection?
    func sendUDP(payload: [UInt8], to hostIPv4: [UInt8], port: UInt16, completion: @escaping ([[UInt8]]) -> Void)
    func sendICMPEcho(
        payload: [UInt8],
        identifier: UInt16,
        sequenceNumber: UInt16,
        to hostIPv4: [UInt8],
        completion: @escaping ([UInt8]?) -> Void
    )
}

#if canImport(Network)
private final class NetworkFrameworkTCPConnection: VirtIOOutboundTCPConnection {
    var onReady: (() -> Void)?
    var onReceive: (([UInt8]) -> Void)?
    var onClose: (() -> Void)?
    var onError: ((String) -> Void)?

    private let connection: NWConnection
    private let queue: DispatchQueue
    private var started = false

    init(connection: NWConnection, queue: DispatchQueue) {
        self.connection = connection
        self.queue = queue
    }

    func start() {
        guard !started else {
            return
        }
        started = true
        connection.stateUpdateHandler = { [weak self] state in
            guard let self else {
                return
            }
            switch state {
            case .ready:
                self.onReady?()
                self.receiveLoop()
            case .failed(let error):
                self.onError?(error.localizedDescription)
                self.connection.cancel()
            case .cancelled:
                self.onClose?()
            default:
                break
            }
        }
        connection.start(queue: queue)
    }

    func send(_ bytes: [UInt8]) {
        guard !bytes.isEmpty else {
            return
        }
        connection.send(content: Data(bytes), completion: .contentProcessed { [weak self] error in
            guard let error else {
                return
            }
            self?.onError?(error.localizedDescription)
        })
    }

    func cancel() {
        connection.cancel()
    }

    private func receiveLoop() {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 64 * 1024) { [weak self] data, _, isComplete, error in
            guard let self else {
                return
            }
            if let data, !data.isEmpty {
                self.onReceive?([UInt8](data))
            }
            if let error {
                self.onError?(error.localizedDescription)
                self.connection.cancel()
                return
            }
            if isComplete {
                self.onClose?()
                self.connection.cancel()
                return
            }
            self.receiveLoop()
        }
    }
}

private final class DefaultVirtIOOutboundNetworkFactory: VirtIOOutboundNetworkFactory {
    private let queue = DispatchQueue(label: "me.gmoran.pinecone.network-backend", qos: .utility)
    private let lock = NSLock()
    private var closed = false
    private var datagrams: [ObjectIdentifier: NWConnection] = [:]
    private var translatedHosts: [[UInt8]: (host: NWEndpoint.Host, expiry: DispatchTime)] = [:]

    func disconnect() {
        let pending = lock.withLock {
            closed = true
            translatedHosts.removeAll()
            defer { datagrams.removeAll() }
            return Array(datagrams.values)
        }
        for connection in pending { connection.cancel() }
    }

    func resolveIPv4Address(for hostname: String) -> [UInt8]? {
        // The guest needs an actual A record even on a phone without an
        // IPv4 interface. Darwin's default AI_ADDRCONFIG can hide it.
        var hints = addrinfo(
            ai_flags: AI_UNUSABLE,
            ai_family: AF_INET,
            ai_socktype: SOCK_STREAM,
            ai_protocol: IPPROTO_TCP,
            ai_addrlen: 0,
            ai_canonname: nil,
            ai_addr: nil,
            ai_next: nil
        )
        var resultPointer: UnsafeMutablePointer<addrinfo>?
        guard getaddrinfo(hostname, nil, &hints, &resultPointer) == 0 else {
            return nil
        }
        defer {
            if let resultPointer {
                freeaddrinfo(resultPointer)
            }
        }
        guard let resultPointer,
              let sockaddr = resultPointer.pointee.ai_addr?.withMemoryRebound(to: sockaddr_in.self, capacity: 1, { $0.pointee }) else {
            return nil
        }
        let address = sockaddr.sin_addr.s_addr.bigEndian
        let bytes = [
            UInt8((address >> 24) & 0xff),
            UInt8((address >> 16) & 0xff),
            UInt8((address >> 8) & 0xff),
            UInt8(address & 0xff)
        ]
        // Ask the system for DNS64/NAT64 synthesis on this network, never
        // assume a translation prefix. Keep the guest's real IPv4 address
        // and use the translated endpoint only for the lifetime of its RR.
        let translated = Self.translatedHost(for: bytes)
        lock.withLock {
            guard !closed else { return }
            if let translated {
                if translatedHosts.count >= 256 { translatedHosts.removeAll() }
                translatedHosts[bytes] = (translated, .now() + .seconds(60))
            } else {
                translatedHosts.removeValue(forKey: bytes)
            }
        }
        return bytes
    }

    private static func translatedHost(for bytes: [UInt8]) -> NWEndpoint.Host? {
        let literal = bytes.map(String.init).joined(separator: ".")
        var hints = addrinfo()
        hints.ai_family = AF_UNSPEC
        hints.ai_socktype = SOCK_STREAM
        var result: UnsafeMutablePointer<addrinfo>?
        guard getaddrinfo(literal, nil, &hints, &result) == 0, let result else { return nil }
        defer { freeaddrinfo(result) }
        guard result.pointee.ai_family == AF_INET6,
              var address = result.pointee.ai_addr?.withMemoryRebound(to: sockaddr_in6.self, capacity: 1, {
                  $0.pointee.sin6_addr
              }), let host = IPv6Address(withUnsafeBytes(of: &address) { Data($0) }) else { return nil }
        return .ipv6(host)
    }

    private func endpointHost(for bytes: [UInt8]) -> NWEndpoint.Host {
        if let translated = lock.withLock({ translatedHosts[bytes] }), translated.expiry > .now() {
            return translated.host
        }
        return NWEndpoint.Host(bytes.map(String.init).joined(separator: "."))
    }

    func makeTCPConnection(to hostIPv4: [UInt8], port: UInt16) -> VirtIOOutboundTCPConnection? {
        guard hostIPv4.count == 4 else {
            return nil
        }
        let endpointHost = endpointHost(for: hostIPv4)
        guard let endpointPort = NWEndpoint.Port(rawValue: port) else {
            return nil
        }
        let connection = NWConnection(host: endpointHost, port: endpointPort, using: .tcp)
        return NetworkFrameworkTCPConnection(connection: connection, queue: queue)
    }

    func sendUDP(payload: [UInt8], to hostIPv4: [UInt8], port: UInt16, completion: @escaping ([[UInt8]]) -> Void) {
        guard hostIPv4.count == 4 else {
            completion([])
            return
        }
        guard let endpointPort = NWEndpoint.Port(rawValue: port) else {
            completion([])
            return
        }
        let connection = NWConnection(host: endpointHost(for: hostIPv4), port: endpointPort, using: .udp)
        let id = ObjectIdentifier(connection)
        lock.withLock { datagrams[id] = connection }
        var didComplete = false
        func finish(_ packets: [[UInt8]]) {
            guard !didComplete else {
                return
            }
            didComplete = true
            _ = self.lock.withLock { self.datagrams.removeValue(forKey: id) }
            connection.stateUpdateHandler = nil
            completion(packets)
        }
        let timeoutWorkItem = DispatchWorkItem {
            finish([])
            connection.cancel()
        }

        connection.stateUpdateHandler = { state in
            switch state {
            case .ready:
                guard self.lock.withLock({ !self.closed }) else { connection.cancel(); return }
                connection.send(content: Data(payload), completion: .contentProcessed { error in
                    guard error == nil else {
                        timeoutWorkItem.cancel()
                        finish([])
                        connection.cancel()
                        return
                    }
                    connection.receiveMessage { data, _, _, _ in
                        timeoutWorkItem.cancel()
                        let packets = data.map { [[UInt8]($0)] } ?? []
                        finish(packets)
                        connection.cancel()
                    }
                })
            case .failed, .cancelled:
                timeoutWorkItem.cancel()
                finish([])
                connection.cancel()
            default:
                break
            }
        }
        connection.start(queue: queue)
        queue.asyncAfter(deadline: .now() + 2, execute: timeoutWorkItem)
    }

    func sendICMPEcho(
        payload: [UInt8],
        identifier: UInt16,
        sequenceNumber: UInt16,
        to hostIPv4: [UInt8],
        completion: @escaping ([UInt8]?) -> Void
    ) {
        guard hostIPv4.count == 4 else {
            completion(nil)
            return
        }
        queue.async {
#if canImport(Darwin)
            guard self.lock.withLock({ !self.closed }) else { completion(nil); return }
            let socketFD = socket(AF_INET, SOCK_DGRAM, IPPROTO_ICMP)
            guard socketFD >= 0 else {
                completion(nil)
                return
            }
            defer {
                close(socketFD)
            }

            var timeout = timeval(tv_sec: 2, tv_usec: 0)
            withUnsafePointer(to: &timeout) { pointer in
                _ = setsockopt(
                    socketFD,
                    SOL_SOCKET,
                    SO_RCVTIMEO,
                    pointer,
                    socklen_t(MemoryLayout<timeval>.size)
                )
            }

            let packet = Self.makeICMPEchoPacket(
                payload: payload,
                identifier: identifier,
                sequenceNumber: sequenceNumber
            )
            var address = sockaddr_in()
            address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            address.sin_family = sa_family_t(AF_INET)
            let addressWord =
                UInt32(hostIPv4[0]) << 24 |
                UInt32(hostIPv4[1]) << 16 |
                UInt32(hostIPv4[2]) << 8 |
                UInt32(hostIPv4[3])
            address.sin_addr = in_addr(s_addr: addressWord.bigEndian)

            let sent = packet.withUnsafeBytes { packetBytes in
                withUnsafePointer(to: &address) { addressPointer in
                    addressPointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockaddrPointer in
                        sendto(
                            socketFD,
                            packetBytes.baseAddress,
                            packet.count,
                            0,
                            sockaddrPointer,
                            socklen_t(MemoryLayout<sockaddr_in>.size)
                        )
                    }
                }
            }
            guard sent == packet.count else {
                completion(nil)
                return
            }

            var buffer = [UInt8](repeating: 0, count: 2048)
            let received = buffer.withUnsafeMutableBytes { bufferBytes in
                recvfrom(socketFD, bufferBytes.baseAddress, bufferBytes.count, 0, nil, nil)
            }
            guard received > 0 else {
                completion(nil)
                return
            }
            completion(Array(buffer.prefix(received)))
#else
            completion(nil)
#endif
        }
    }

    private static func makeICMPEchoPacket(
        payload: [UInt8],
        identifier: UInt16,
        sequenceNumber: UInt16
    ) -> [UInt8] {
        var packet: [UInt8] = [8, 0, 0, 0]
        packet.append(UInt8(identifier >> 8))
        packet.append(UInt8(identifier & 0xff))
        packet.append(UInt8(sequenceNumber >> 8))
        packet.append(UInt8(sequenceNumber & 0xff))
        packet += payload
        let checksum = icmpChecksum(packet)
        packet[2] = UInt8(checksum >> 8)
        packet[3] = UInt8(checksum & 0xff)
        return packet
    }

    private static func icmpChecksum(_ bytes: [UInt8]) -> UInt16 {
        var sum: UInt32 = 0
        var index = 0
        while index + 1 < bytes.count {
            sum += UInt32(bytes[index]) << 8 | UInt32(bytes[index + 1])
            index += 2
        }
        if index < bytes.count {
            sum += UInt32(bytes[index]) << 8
        }
        while (sum >> 16) != 0 {
            sum = (sum & 0xffff) + (sum >> 16)
        }
        return UInt16(~sum & 0xffff)
    }
}
#else
private final class DefaultVirtIOOutboundNetworkFactory: VirtIOOutboundNetworkFactory {
    func resolveIPv4Address(for hostname: String) -> [UInt8]? { nil }
    func makeTCPConnection(to hostIPv4: [UInt8], port: UInt16) -> VirtIOOutboundTCPConnection? { nil }
    func sendUDP(payload: [UInt8], to hostIPv4: [UInt8], port: UInt16, completion: @escaping ([[UInt8]]) -> Void) {
        completion([])
    }
    func sendICMPEcho(
        payload: [UInt8],
        identifier: UInt16,
        sequenceNumber: UInt16,
        to hostIPv4: [UInt8],
        completion: @escaping ([UInt8]?) -> Void
    ) {
        completion(nil)
    }
}
#endif

public struct LinkLocalHTTPResponse: Equatable {
    public let statusCode: Int
    public let reasonPhrase: String
    public let headers: [String: String]
    public let body: [UInt8]

    public init(
        statusCode: Int,
        reasonPhrase: String,
        headers: [String: String] = [:],
        body: [UInt8] = []
    ) {
        self.statusCode = statusCode
        self.reasonPhrase = reasonPhrase
        self.headers = headers
        self.body = body
    }
}

public final class BufferedVirtIONetworkBackend: VirtIONetworkBackend {
    public var onFramesAvailable: (() -> Void)?
    private var receiveFrames: [[UInt8]] = []
    public private(set) var transmittedFrames: [[UInt8]] = []

    public init() {}

    public func transmit(frame: [UInt8]) {
        transmittedFrames.append(frame)
    }

    public func receive() -> [UInt8]? {
        guard !receiveFrames.isEmpty else {
            return nil
        }
        return receiveFrames.removeFirst()
    }

    public func enqueueReceiveFrame(_ frame: [UInt8]) {
        receiveFrames.append(frame)
        onFramesAvailable?()
    }
}

public final class LinkLocalVirtIONetworkBackend: VirtIONetworkBackend {
    public static let guestMAC: [UInt8] = [0x02, 0x61, 0x72, 0x6d, 0x36, 0x34]
    public static let hostMAC: [UInt8] = [0x02, 0x70, 0x69, 0x6e, 0x65, 0x31]
    public static let guestIPv4: [UInt8] = [10, 0, 2, 15]
    public static let hostIPv4: [UInt8] = [10, 0, 2, 2]
    public static let dnsIPv4: [UInt8] = [10, 0, 2, 3]
    public static let alpineProxyBaseURL = "https://dl-cdn.alpinelinux.org"
    private static let maxTCPPayloadPerFrame = 1460
    private static let maxTCPBurstBytes = 64 * 1024

    private enum HTTPTransport {
        case synchronous((String) -> LinkLocalHTTPResponse)
        case asynchronous((String, @escaping (LinkLocalHTTPResponse) -> Void) -> Void)
    }

    private let outboundNetworkFactory: VirtIOOutboundNetworkFactory
    // Explicit, per-backend services on the emulated gateway only.
    // No socket is opened on the host for these ports.
    private let gatewayServices: [UInt16: () -> VirtIOOutboundTCPConnection]
    private let offerDHCP: Bool
    private let dnsQueue: OperationQueue?
    private let dnsTimeout: DispatchTimeInterval
    private let tcpConnectTimeout: DispatchTimeInterval
    private var dnsRequests: [UUID: DispatchSourceTimer] = [:]
    private var disconnected = false
    // Producers hold stateLock before frameLock. The vCPU can poll and
    // drain completed packets without waiting for TCP processing or DNS.
    private let frameLock = NSLock()
    private var receiveFrames: [[UInt8]] = []
    private var frameHead = 0
    private var generatedFrames = 0
    private var tcpConnections: [TCPFlowKey: TCPConnection] = [:]
    private let httpTransport: HTTPTransport
    private let callbackQueue = DispatchQueue(label: "me.gmoran.pinecone.linklocal-network-callbacks", qos: .utility)
    private let stateLock = NSLock()
    public var onFramesAvailable: (() -> Void)?

    public private(set) var transmittedFrameCount = 0
    public var generatedFrameCount: Int { frameLock.withLock { generatedFrames } }
    public private(set) var recentFrameSummaries: [String] = []

    public var pendingReceiveFrameCount: Int {
        frameLock.withLock { receiveFrames.count - frameHead }
    }

    public var activeTCPConnectionCount: Int {
        stateLock.lock()
        defer { stateLock.unlock() }
        return tcpConnections.count
    }

    public var hasPendingAsynchronousTraffic: Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return !tcpConnections.isEmpty || !dnsRequests.isEmpty || pendingReceiveFrameCount > 0
    }

    public init(
        httpFetch: ((String) -> LinkLocalHTTPResponse)? = nil,
        outboundNetworkFactory: VirtIOOutboundNetworkFactory? = nil,
        offerDHCP: Bool = false,
        asynchronousDNS: Bool = false,
        gatewayServices: [UInt16: () -> VirtIOOutboundTCPConnection] = [:],
        dnsTimeout: DispatchTimeInterval = .seconds(4),
        tcpConnectTimeout: DispatchTimeInterval = .seconds(15)
    ) {
        self.gatewayServices = gatewayServices
        self.offerDHCP = offerDHCP
        self.dnsTimeout = dnsTimeout
        self.tcpConnectTimeout = tcpConnectTimeout
        let resolver = asynchronousDNS ? OperationQueue() : nil
        resolver?.name = "pinecone.ethernet.dns"
        resolver?.qualityOfService = .utility
        resolver?.maxConcurrentOperationCount = 4
        self.dnsQueue = resolver
        if let httpFetch {
            self.httpTransport = .synchronous(httpFetch)
        } else {
            self.httpTransport = .asynchronous(Self.defaultHTTPFetchAsync)
        }
        self.outboundNetworkFactory = outboundNetworkFactory ?? DefaultVirtIOOutboundNetworkFactory()
    }

    /// End a cable session permanently. Reconnection uses a fresh backend.
    public func disconnect() {
        stateLock.lock()
        disconnected = true
        dnsRequests.values.forEach { $0.cancel() }
        dnsRequests.removeAll()
        let transports = tcpConnections.values.compactMap(\.transport)
        tcpConnections.removeAll()
        frameLock.withLock {
            receiveFrames.removeAll()
            frameHead = 0
        }
        stateLock.unlock()
        dnsQueue?.cancelAllOperations()
        for transport in transports { transport.cancel() }
        #if canImport(Network)
        (outboundNetworkFactory as? DefaultVirtIOOutboundNetworkFactory)?.disconnect()
        #endif
    }

    public func transmit(frame: [UInt8]) {
        stateLock.lock()
        guard !disconnected else { stateLock.unlock(); return }
        transmittedFrameCount += 1
        var generatedFrameDelta = 0
        if let normalizedFrame = Self.normalizedEthernetFrame(frame) {
            let responses = responseFrames(to: normalizedFrame)
            generatedFrameDelta = responses.count
            enqueueFrames(responses)
        }
        recordFrameSummary(frame, generatedResponse: generatedFrameDelta > 0)
        stateLock.unlock()
        signalFramesAvailableIfNeeded(generatedFrameDelta)
    }

    // Called with stateLock held. Publish a whole burst before notifying
    // the guest. No callbacks or packet construction run under frameLock.
    private func enqueueFrames(_ frames: [[UInt8]]) {
        guard !frames.isEmpty else { return }
        frameLock.withLock {
            receiveFrames.append(contentsOf: frames)
            generatedFrames += frames.count
        }
    }

    public func receive() -> [UInt8]? {
        frameLock.withLock {
            guard frameHead < receiveFrames.count else { return nil }
            let frame = receiveFrames[frameHead]
            receiveFrames[frameHead] = []
            frameHead += 1
            if frameHead == receiveFrames.count || (frameHead >= 64 && frameHead >= receiveFrames.count / 2) {
                receiveFrames.removeFirst(frameHead)
                frameHead = 0
            }
            return frame
        }
    }

    private static let hexDigits = Array("0123456789abcdef".utf8)

    private func recordFrameSummary(_ frame: [UInt8], generatedResponse: Bool) {
        // Every guest ACK comes through here while stateLock is held.
        var hex: [UInt8] = []
        hex.reserveCapacity(64)
        for byte in frame.prefix(32) {
            hex.append(Self.hexDigits[Int(byte >> 4)])
            hex.append(Self.hexDigits[Int(byte & 15)])
        }
        let prefix = String(decoding: hex, as: UTF8.self)
        let etherType = Self.etherTypeSummary(frame, at: 12)
        let shiftedEtherType = Self.etherTypeSummary(frame, at: 14)
        recentFrameSummaries.append("len=\(frame.count) ether=\(etherType) shifted=\(shiftedEtherType) generated=\(generatedResponse) prefix=\(prefix)")
        if recentFrameSummaries.count > 12 {
            recentFrameSummaries.removeFirst(recentFrameSummaries.count - 12)
        }
    }

    private static func etherTypeSummary(_ frame: [UInt8], at offset: Int) -> String {
        guard frame.count > offset + 1 else {
            return "none"
        }
        return String(format: "0x%02x%02x", frame[offset], frame[offset + 1])
    }

    public static func response(to frame: [UInt8]) -> [UInt8]? {
        guard let frame = normalizedEthernetFrame(frame) else {
            return nil
        }
        return statelessResponse(to: frame)
    }

    private func responseFrames(to frame: [UInt8]) -> [[UInt8]] {
        let etherType = UInt16(frame[12]) << 8 | UInt16(frame[13])
        switch etherType {
        case 0x0806:
            return Self.arpResponse(to: frame).map { [$0] } ?? []
        case 0x0800:
            return ipv4ResponseFrames(to: frame)
        default:
            return []
        }
    }

    private static func statelessResponse(to frame: [UInt8]) -> [UInt8]? {
        let etherType = UInt16(frame[12]) << 8 | UInt16(frame[13])
        switch etherType {
        case 0x0806:
            return arpResponse(to: frame)
        case 0x0800:
            return ipv4Response(to: frame)
        default:
            return nil
        }
    }

    private static func normalizedEthernetFrame(_ frame: [UInt8]) -> [UInt8]? {
        guard frame.count >= 14 else {
            return nil
        }
        if isSupportedEtherType(frame, at: 12) {
            return frame
        }
        if frame.count >= 16 {
            let shifted = Array(frame.dropFirst(2))
            if isSupportedEtherType(shifted, at: 12) {
                return shifted
            }
        }
        return frame
    }

    private static func isSupportedEtherType(_ frame: [UInt8], at offset: Int) -> Bool {
        guard frame.count > offset + 1 else {
            return false
        }
        let etherType = UInt16(frame[offset]) << 8 | UInt16(frame[offset + 1])
        return etherType == 0x0800 || etherType == 0x0806 || etherType == 0x86dd
    }

    private static func arpResponse(to frame: [UInt8]) -> [UInt8]? {
        guard frame.count >= 42 else {
            return nil
        }
        let operation = UInt16(frame[20]) << 8 | UInt16(frame[21])
        let targetIP = Array(frame[38..<42])
        guard operation == 1, isLocalServiceIPv4(targetIP) else {
            return nil
        }

        var reply: [UInt8] = []
        reply += Array(frame[6..<12])
        reply += hostMAC
        reply += [0x08, 0x06]
        reply += [0x00, 0x01, 0x08, 0x00, 0x06, 0x04, 0x00, 0x02]
        reply += hostMAC
        reply += targetIP
        reply += Array(frame[22..<28])
        reply += Array(frame[28..<32])
        return reply
    }

    // Called under stateLock. The guest gets exactly one answer even if a
    // blocking host resolver returns long after the guest's deadline.
    private func resolveDNS(_ frame: [UInt8], on queue: OperationQueue) -> [[UInt8]] {
        var needsAddress = false
        guard let fallback = Self.ipv4Response(to: frame, dnsResolver: { _ in
            needsAddress = true
            return nil
        }) else { return [] }
        // AAAA-only questions return NODATA immediately. Saturated workers
        // return SERVFAIL for A queries instead of growing an unlimited queue.
        guard needsAddress, queue.operationCount < 24 else { return [fallback] }
        let id = UUID()
        let deadline = DispatchTime.now() + dnsTimeout
        let timer = DispatchSource.makeTimerSource(queue: callbackQueue)
        dnsRequests[id] = timer
        timer.setEventHandler { [weak self] in self?.finishDNS(id, reply: fallback) }
        timer.schedule(deadline: deadline)
        timer.activate()
        queue.addOperation { [weak self, outboundNetworkFactory] in
            guard self?.dnsIsPending(id) == true else { return }
            let reply = Self.ipv4Response(to: frame, dnsResolver: {
                guard DispatchTime.now() < deadline else { return nil }
                return outboundNetworkFactory.resolveIPv4Address(for: $0)
            })
            self?.finishDNS(id, reply: DispatchTime.now() < deadline ? (reply ?? fallback) : fallback)
        }
        return []
    }

    private func dnsIsPending(_ id: UUID) -> Bool {
        stateLock.withLock { dnsRequests[id] != nil }
    }

    private func finishDNS(_ id: UUID, reply: [UInt8]) {
        stateLock.lock()
        guard let timer = dnsRequests.removeValue(forKey: id) else {
            stateLock.unlock()
            return
        }
        timer.cancel()
        enqueueFrames([reply])
        stateLock.unlock()
        signalFramesAvailableIfNeeded(1)
    }

    private func ipv4ResponseFrames(to frame: [UInt8]) -> [[UInt8]] {
        guard frame.count >= 34 else {
            return []
        }
        let ipStart = 14
        let versionAndIHL = frame[ipStart]
        guard versionAndIHL >> 4 == 4 else {
            return []
        }
        let ihl = Int(versionAndIHL & 0x0f) * 4
        guard ihl >= 20, frame.count >= ipStart + ihl else {
            return []
        }
        let proto = frame[ipStart + 9]
        let destinationIP = Array(frame[(ipStart + 16)..<(ipStart + 20)])

        switch proto {
        case 6:
            return tcpResponseFrames(to: frame)
        case 17:
            if Self.isLocalServiceIPv4(destinationIP) || destinationIP == [255, 255, 255, 255] {
                let udpStart = ipStart + ihl
                guard frame.count >= udpStart + 8 else { return [] }
                let port = Self.read16(frame, at: udpStart + 2)
                if offerDHCP && port == 67 {
                    return Self.dhcpResponse(to: frame, udpStart: udpStart).map { [$0] } ?? []
                }
                if let dnsQueue, port == 53 {
                    return resolveDNS(frame, on: dnsQueue)
                }
                return Self.ipv4Response(to: frame, dnsResolver: { [outboundNetworkFactory] hostname in
                    outboundNetworkFactory.resolveIPv4Address(for: hostname)
                }).map { [$0] } ?? []
            }
            return udpNATResponseFrames(to: frame)
        case 1:
            if Self.isLocalServiceIPv4(destinationIP) || destinationIP == [255, 255, 255, 255] {
                return Self.ipv4Response(to: frame, dnsResolver: { [outboundNetworkFactory] hostname in
                    outboundNetworkFactory.resolveIPv4Address(for: hostname)
                }).map { [$0] } ?? []
            }
            return icmpNATResponseFrames(to: frame, ipHeaderLength: ihl)
        default:
            return []
        }
    }

    private static func ipv4Response(
        to frame: [UInt8],
        dnsResolver: ((String) -> [UInt8]?)? = nil
    ) -> [UInt8]? {
        guard frame.count >= 34 else {
            return nil
        }
        let ipStart = 14
        let versionAndIHL = frame[ipStart]
        guard versionAndIHL >> 4 == 4 else {
            return nil
        }
        let ihl = Int(versionAndIHL & 0x0f) * 4
        guard ihl >= 20, frame.count >= ipStart + ihl else {
            return nil
        }
        let proto = frame[ipStart + 9]
        let sourceIP = Array(frame[(ipStart + 12)..<(ipStart + 16)])
        let destinationIP = Array(frame[(ipStart + 16)..<(ipStart + 20)])
        guard isLocalServiceIPv4(destinationIP) || destinationIP == [255, 255, 255, 255] else {
            if proto == 1 {
                return icmpDestinationUnreachableResponse(
                    to: frame,
                    ipHeaderLength: ihl,
                    sourceIP: sourceIP
                )
            }
            return nil
        }
        switch proto {
        case 1:
            return icmpEchoResponse(to: frame, ipHeaderLength: ihl, sourceIP: sourceIP, destinationIP: destinationIP)
        case 17:
            return udpResponse(
                to: frame,
                ipHeaderLength: ihl,
                sourceIP: sourceIP,
                destinationIP: destinationIP,
                dnsResolver: dnsResolver
            )
        default:
            return nil
        }
    }

    private static func icmpDestinationUnreachableResponse(
        to frame: [UInt8],
        ipHeaderLength: Int,
        sourceIP: [UInt8]
    ) -> [UInt8]? {
        let ipStart = 14
        let originalIPHeaderEnd = ipStart + ipHeaderLength
        guard frame.count >= originalIPHeaderEnd else {
            return nil
        }

        let quotedPayloadEnd = min(frame.count, originalIPHeaderEnd + 8)
        let quotedPacket = Array(frame[ipStart..<quotedPayloadEnd])

        var icmp: [UInt8] = [3, 1, 0, 0]
        icmp += [0, 0, 0, 0]
        icmp += quotedPacket
        writeChecksum(checksum(icmp), into: &icmp, at: 2)

        var ipHeader: [UInt8] = [0x45, 0x00]
        append16(UInt16(20 + icmp.count), to: &ipHeader)
        append16(0, to: &ipHeader)
        append16(0x4000, to: &ipHeader)
        ipHeader += [64, 1]
        append16(0, to: &ipHeader)
        ipHeader += hostIPv4
        ipHeader += sourceIP
        writeChecksum(checksum(ipHeader), into: &ipHeader, at: 10)

        return Array(frame[6..<12]) + hostMAC + [0x08, 0x00] + ipHeader + icmp
    }

    private static func icmpEchoResponse(
        to frame: [UInt8],
        ipHeaderLength: Int,
        sourceIP: [UInt8],
        destinationIP: [UInt8]
    ) -> [UInt8]? {
        let ipStart = 14
        let icmpStart = ipStart + ipHeaderLength
        guard frame.count >= icmpStart + 8, frame[icmpStart] == 8 else {
            return nil
        }
        var icmp = Array(frame[icmpStart..<frame.count])
        icmp[0] = 0
        icmp[2] = 0
        icmp[3] = 0
        writeChecksum(checksum(icmp), into: &icmp, at: 2)

        var ipHeader = Array(frame[ipStart..<(ipStart + ipHeaderLength)])
        ipHeader[8] = 64
        ipHeader[10] = 0
        ipHeader[11] = 0
        ipHeader.replaceSubrange(12..<16, with: destinationIP)
        ipHeader.replaceSubrange(16..<20, with: sourceIP)
        writeChecksum(checksum(ipHeader), into: &ipHeader, at: 10)

        return Array(frame[6..<12]) + hostMAC + [0x08, 0x00] + ipHeader + icmp
    }

    private static func udpResponse(
        to frame: [UInt8],
        ipHeaderLength: Int,
        sourceIP: [UInt8],
        destinationIP: [UInt8],
        dnsResolver: ((String) -> [UInt8]?)?
    ) -> [UInt8]? {
        let ipStart = 14
        let udpStart = ipStart + ipHeaderLength
        guard frame.count >= udpStart + 8 else {
            return nil
        }
        let sourcePort = read16(frame, at: udpStart)
        let destinationPort = read16(frame, at: udpStart + 2)
        let udpLength = Int(read16(frame, at: udpStart + 4))
        guard destinationPort == 53,
              udpLength >= 8,
              frame.count >= udpStart + udpLength else {
            return nil
        }
        let payload = Array(frame[(udpStart + 8)..<(udpStart + udpLength)])
        guard let dnsPayload = dnsResponsePayload(to: payload, resolver: dnsResolver) else {
            return nil
        }

        var udp: [UInt8] = []
        append16(destinationPort, to: &udp)
        append16(sourcePort, to: &udp)
        append16(UInt16(8 + dnsPayload.count), to: &udp)
        append16(0, to: &udp)
        udp += dnsPayload

        return ipv4EthernetResponse(
            clientMAC: Array(frame[6..<12]),
            protocolNumber: 17,
            sourceIP: destinationIP,
            destinationIP: sourceIP,
            payload: udp
        )
    }

    // A single machine owns this isolated subnet. Offer the same address on
    // every boot, including renewals from a previously configured guest.
    private static func dhcpResponse(to frame: [UInt8], udpStart: Int) -> [UInt8]? {
        let length = Int(read16(frame, at: udpStart + 4))
        guard read16(frame, at: udpStart) == 68, length >= 248,
              udpStart + length <= frame.count else { return nil }
        let request = Array(frame[(udpStart + 8)..<(udpStart + length)])
        guard request.prefix(3).elementsEqual([1, 1, 6]),
              request[236..<240].elementsEqual([99, 130, 83, 99]) else { return nil }
        var message: UInt8 = 0
        var requestedAddress: [UInt8]?
        var cursor = 240
        while cursor < request.count {
            let code = request[cursor]
            cursor += 1
            if code == 255 { break }
            if code == 0 { continue }
            guard cursor < request.count else { return nil }
            let count = Int(request[cursor])
            cursor += 1
            guard cursor + count <= request.count else { return nil }
            let value = request[cursor..<(cursor + count)]
            if code == 53 && count == 1 { message = request[cursor] }
            if code == 54 && !value.elementsEqual(hostIPv4) { return nil }
            if code == 50 { requestedAddress = Array(value) }
            cursor += count
        }
        guard message == 1 || message == 3 else { return nil }
        if message == 3, let requestedAddress, requestedAddress != guestIPv4 { return nil }
        var reply = [UInt8](repeating: 0, count: 240)
        reply[0] = 2
        reply[1..<12] = request[1..<12]
        reply.replaceSubrange(16..<20, with: guestIPv4)
        reply.replaceSubrange(20..<24, with: hostIPv4)
        reply[28..<44] = request[28..<44]
        reply[236..<240] = request[236..<240]
        reply += [53, 1, message == 1 ? 2 : 5, 54, 4] + hostIPv4
        reply += [51, 4, 0, 1, 81, 128, 1, 4, 255, 255, 255, 0]
        reply += [3, 4] + hostIPv4
        reply += [6, 4] + dnsIPv4 + [255]
        reply += Array(repeating: 0, count: 300 - reply.count)
        var udp: [UInt8] = [0, 67, 0, 68]
        append16(UInt16(8 + reply.count), to: &udp)
        udp += [0, 0]
        udp += reply
        return ipv4EthernetResponse(clientMAC: Array(repeating: 255, count: 6),
                                    protocolNumber: 17, sourceIP: hostIPv4,
                                    destinationIP: [255, 255, 255, 255], payload: udp)
    }

    private static func dnsResponsePayload(to query: [UInt8], resolver: ((String) -> [UInt8]?)?) -> [UInt8]? {
        guard query.count >= 12 else {
            return nil
        }

        let questionCount = Int(read16(query, at: 4))
        guard questionCount > 0, questionCount <= 8 else {
            return nil
        }

        var questions: [DNSQuestion] = []
        var offset = 12
        for _ in 0..<questionCount {
            let questionStart = offset
            while true {
                guard offset < query.count else {
                    return nil
                }
                let length = query[offset]
                offset += 1
                if length == 0 {
                    break
                }
                guard (length & 0xc0) == 0 else {
                    return nil
                }
                offset += Int(length)
                guard offset <= query.count else {
                    return nil
                }
            }
            guard offset + 4 <= query.count else {
                return nil
            }
            let queryType = read16(query, at: offset)
            let queryClass = read16(query, at: offset + 2)
            offset += 4
            questions.append(
                DNSQuestion(
                    nameOffset: questionStart,
                    bytes: Array(query[questionStart..<offset]),
                    queryType: queryType,
                    queryClass: queryClass
                )
            )
        }

        let answeredQuestions = questions.filter { $0.queryClass == 1 && ($0.queryType == 1 || $0.queryType == 28) }
        guard questions.count <= Int(UInt16.max),
              answeredQuestions.filter({ $0.queryType == 1 }).count <= Int(UInt16.max) else {
            return nil
        }

        var answers: [(DNSQuestion, [UInt8])] = []
        var resolutionFailed = false
        for question in answeredQuestions where question.queryType == 1 {
            let name = dnsQuestionName(from: query, offset: question.nameOffset)
            if let address = resolver?(name), address.count == 4 {
                answers.append((question, address))
            } else {
                resolutionFailed = true
            }
        }
        // getaddrinfo cannot distinguish authoritative NXDOMAIN from a temporary
        // resolver failure here. Return SERVFAIL, never a fabricated gateway A RR.
        if resolutionFailed { answers.removeAll() }
        var response: [UInt8] = []
        response += query[0..<2]
        let requestFlags = read16(query, at: 2)
        let responseFlags = UInt16(0x8080) | (requestFlags & 0x0100) | (resolutionFailed ? 2 : 0)
        append16(responseFlags, to: &response)
        append16(UInt16(questions.count), to: &response)
        append16(UInt16(answers.count), to: &response)
        append16(0, to: &response)
        append16(0, to: &response)
        for question in questions {
            response += question.bytes
        }

        for (question, resolvedIPv4) in answers {
            guard question.nameOffset <= 0x3fff else {
                return nil
            }
            append16(UInt16(0xc000 | question.nameOffset), to: &response)
            append16(1, to: &response)
            append16(1, to: &response)
            append32(60, to: &response)
            append16(4, to: &response)
            response += resolvedIPv4
        }
        return response
    }

    private static func dnsQuestionName(from query: [UInt8], offset: Int) -> String {
        var labels: [String] = []
        var cursor = offset
        while cursor < query.count {
            let length = Int(query[cursor])
            cursor += 1
            if length == 0 || cursor + length > query.count {
                break
            }
            labels.append(String(decoding: query[cursor..<(cursor + length)], as: UTF8.self))
            cursor += length
        }
        return labels.joined(separator: ".")
    }

    private func tcpResponseFrames(to frame: [UInt8]) -> [[UInt8]] {
        guard frame.count >= 34 else {
            return []
        }
        let ipStart = 14
        let versionAndIHL = frame[ipStart]
        guard versionAndIHL >> 4 == 4 else {
            return []
        }
        let ipHeaderLength = Int(versionAndIHL & 0x0f) * 4
        guard ipHeaderLength >= 20,
              frame.count >= ipStart + ipHeaderLength,
              frame[ipStart + 9] == 6 else {
            return []
        }
        let sourceIP = Array(frame[(ipStart + 12)..<(ipStart + 16)])
        let destinationIP = Array(frame[(ipStart + 16)..<(ipStart + 20)])
        let tcpStart = ipStart + ipHeaderLength
        guard frame.count >= tcpStart + 20 else {
            return []
        }
        let clientMAC = Array(frame[6..<12])
        let sourcePort = Self.read16(frame, at: tcpStart)
        let destinationPort = Self.read16(frame, at: tcpStart + 2)
        let sequence = Self.read32(frame, at: tcpStart + 4)
        let acknowledgment = Self.read32(frame, at: tcpStart + 8)
        let headerLength = Int(frame[tcpStart + 12] >> 4) * 4
        guard headerLength >= 20, frame.count >= tcpStart + headerLength else {
            return []
        }
        let flags = frame[tcpStart + 13]
        let advertisedWindow = Int(Self.read16(frame, at: tcpStart + 14))
        let payload = Array(frame[(tcpStart + headerLength)..<frame.count])
        let key = TCPFlowKey(
            sourceIP: Self.ipv4Word(sourceIP),
            destinationIP: Self.ipv4Word(destinationIP),
            sourcePort: sourcePort,
            destinationPort: destinationPort
        )
        let isLocalHTTPProxy = destinationIP == Self.hostIPv4 && destinationPort == 80

        if (flags & 0x04) != 0 {
            // A canceled browser request must not retain its host socket or
            // keep the vCPU network-polling path active indefinitely.
            let transport = tcpConnections.removeValue(forKey: key)?.transport
            transport?.cancel()
            return []
        }

        if (flags & 0x02) != 0 {
            let serverSequence = Self.serverInitialSequence(for: key)
            func synAck() -> [UInt8] {
                tcpIPv4EthernetResponse(
                    clientMAC: clientMAC, sourceIP: destinationIP, destinationIP: sourceIP,
                    sourcePort: destinationPort, destinationPort: sourcePort,
                    sequence: serverSequence, acknowledgment: sequence &+ 1,
                    flags: 0x12, payload: []
                )
            }
            if let previous = tcpConnections[key] {
                if previous.initialSequence == sequence { return [synAck()] }
                tcpConnections.removeValue(forKey: key)
                previous.transport?.cancel()
            }
            let attempt = UUID()
            let transport: VirtIOOutboundTCPConnection?
            if isLocalHTTPProxy {
                transport = nil
            } else {
                transport = makeAndStartTCPTransport(flowKey: key, attempt: attempt,
                                                     destinationIP: destinationIP, destinationPort: destinationPort)
                guard transport != nil else {
                    return [
                        tcpIPv4EthernetResponse(
                            clientMAC: clientMAC,
                            sourceIP: destinationIP,
                            destinationIP: sourceIP,
                            sourcePort: destinationPort,
                            destinationPort: sourcePort,
                            sequence: serverSequence,
                            acknowledgment: sequence &+ 1,
                            flags: 0x14,
                            payload: []
                        )
                    ]
                }
            }
            let connection = TCPConnection(
                attempt: attempt,
                initialSequence: sequence,
                clientMAC: clientMAC,
                clientIP: sourceIP,
                serverIP: destinationIP,
                clientPort: sourcePort,
                serverPort: destinationPort,
                serverNextSequence: serverSequence &+ 1,
                clientNextSequence: sequence &+ 1,
                advertisedWindow: advertisedWindow,
                requestBytes: [],
                finSent: false,
                fetchInFlight: false,
                hostClosed: false,
                pendingClientPayloads: [],
                transport: transport,
                hostReady: isLocalHTTPProxy
            )
            tcpConnections[key] = connection
            return [synAck()]
        }

        guard var connection = tcpConnections[key] else {
            return []
        }
        connection.advertisedWindow = advertisedWindow
        if (flags & 0x10) != 0 {
            updateResponseAcknowledgment(acknowledgment, connection: &connection)
        }

        var frames: [[UInt8]] = []
        var payloadToSend: [UInt8] = []
        if !payload.isEmpty {
            let payloadEnd = sequence &+ UInt32(payload.count)
            let acceptedPayload: ArraySlice<UInt8>
            if sequence == connection.clientNextSequence {
                acceptedPayload = payload[...]
                connection.clientNextSequence = payloadEnd
            } else if sequence < connection.clientNextSequence, payloadEnd > connection.clientNextSequence {
                let alreadyReceived = Int(connection.clientNextSequence - sequence)
                acceptedPayload = payload.dropFirst(alreadyReceived)
                connection.clientNextSequence = payloadEnd
            } else {
                acceptedPayload = []
            }
            frames.append(
                tcpIPv4EthernetResponse(
                    clientMAC: clientMAC,
                    sourceIP: destinationIP,
                    destinationIP: sourceIP,
                    sourcePort: destinationPort,
                    destinationPort: sourcePort,
                    sequence: connection.serverNextSequence,
                    acknowledgment: connection.clientNextSequence,
                    flags: 0x10,
                    payload: []
                )
            )

            if !acceptedPayload.isEmpty {
                if isLocalHTTPProxy {
                    connection.requestBytes.append(contentsOf: acceptedPayload)
                    if !connection.hostClosed,
                       !connection.fetchInFlight,
                       Self.httpRequestIsComplete(connection.requestBytes) {
                        switch prepareHTTPResponse(for: connection.requestBytes, flowKey: key, attempt: connection.attempt) {
                        case let .ready(bytes):
                            connection.response.append(bytes)
                            connection.hostClosed = true
                        case let .pending(fetch):
                            connection.fetchInFlight = true
                            startHTTPFetch(fetch)
                        }
                    }
                } else {
                    payloadToSend = Array(acceptedPayload)
                    if !connection.hostReady {
                        connection.pendingClientPayloads.append(payloadToSend)
                        payloadToSend.removeAll(keepingCapacity: false)
                    }
                }
            }
        }

        frames += appendPendingTCPResponseFrames(connection: &connection)

        if (flags & 0x01) != 0 {
            connection.transport?.cancel()
            tcpConnections.removeValue(forKey: key)
            frames.append(
                tcpIPv4EthernetResponse(
                    clientMAC: clientMAC,
                    sourceIP: destinationIP,
                    destinationIP: sourceIP,
                    sourcePort: destinationPort,
                    destinationPort: sourcePort,
                    sequence: connection.serverNextSequence,
                    acknowledgment: sequence &+ UInt32(payload.count) &+ 1,
                    flags: 0x10,
                    payload: []
                )
            )
            return frames
        }

        tcpConnections[key] = connection
        if !payloadToSend.isEmpty {
            connection.transport?.send(payloadToSend)
        }
        return frames
    }

    private func appendPendingTCPResponseFrames(connection: inout TCPConnection) -> [[UInt8]] {
        let response = connection.response
        guard !connection.finSent, response.count > 0 || connection.hostClosed else { return [] }
        var frames: [[UInt8]] = []
        var availableWindow = min(Self.maxTCPBurstBytes, connection.advertisedWindow - connection.bytesInFlight)
        guard availableWindow > 0 else { return [] }
        while response.count > 0, availableWindow > 0 {
            let count = min(Self.maxTCPPayloadPerFrame, response.count, availableWindow)
            let segment = response.take(count)
            frames.append(
                tcpIPv4EthernetResponse(
                    clientMAC: connection.clientMAC,
                    sourceIP: connection.serverIP,
                    destinationIP: connection.clientIP,
                    sourcePort: connection.serverPort,
                    destinationPort: connection.clientPort,
                    sequence: connection.serverNextSequence,
                    acknowledgment: connection.clientNextSequence,
                    flags: 0x18,
                    payload: segment
                )
            )
            connection.serverNextSequence &+= UInt32(count)
            connection.bytesInFlight += count
            availableWindow -= count
        }

        if connection.hostClosed, response.count == 0, availableWindow > 0 {
            frames.append(
                tcpIPv4EthernetResponse(
                    clientMAC: connection.clientMAC,
                    sourceIP: connection.serverIP,
                    destinationIP: connection.clientIP,
                    sourcePort: connection.serverPort,
                    destinationPort: connection.clientPort,
                    sequence: connection.serverNextSequence,
                    acknowledgment: connection.clientNextSequence,
                    flags: 0x11,
                    payload: []
                )
            )
            connection.finSent = true
            connection.serverNextSequence &+= 1
        }

        return frames
    }

    private func updateResponseAcknowledgment(_ acknowledgment: UInt32, connection: inout TCPConnection) {
        // The outstanding window is at most 65535 bytes. Modular subtraction
        // handles sequence wrap and rejects stale ACKs and ACKs past sent data.
        let outstanding = Int(connection.serverNextSequence &- acknowledgment)
        if outstanding <= connection.bytesInFlight {
            connection.bytesInFlight = outstanding
        }
    }

    private func makeAndStartTCPTransport(
        flowKey: TCPFlowKey,
        attempt: UUID,
        destinationIP: [UInt8],
        destinationPort: UInt16
    ) -> VirtIOOutboundTCPConnection? {
        let local = destinationIP == Self.hostIPv4 ? gatewayServices[destinationPort] : nil
        guard let transport = local?() ?? outboundNetworkFactory.makeTCPConnection(to: destinationIP, port: destinationPort) else {
            return nil
        }
        // An old socket can finish cancellation after a new connection
        // reuses the same ports. Compare the attempt under stateLock.
        transport.onReady = { [weak self] in
            self?.callbackQueue.async { [weak self] in
                self?.markTCPTransportReady(flowKey: flowKey, attempt: attempt)
            }
        }
        transport.onReceive = { [weak self] bytes in
            self?.callbackQueue.async { [weak self] in
                self?.receiveTCPTransport(bytes: bytes, flowKey: flowKey, attempt: attempt)
            }
        }
        transport.onClose = { [weak self] in
            self?.callbackQueue.async { [weak self] in
                self?.closeTCPTransport(flowKey: flowKey, attempt: attempt)
            }
        }
        transport.onError = { [weak self] message in
            self?.callbackQueue.async { [weak self] in
                self?.failTCPTransport(flowKey: flowKey, attempt: attempt, reason: message)
            }
        }
        // NWConnection can stay in .waiting without ever reporting .failed.
        // The guest already received a SYN-ACK, so resolve this with a reset.
        callbackQueue.asyncAfter(deadline: .now() + tcpConnectTimeout) { [weak self] in
            self?.failTCPTransport(flowKey: flowKey, attempt: attempt, reason: "connect timeout", connectingOnly: true)
        }
        transport.start()
        return transport
    }

    private func markTCPTransportReady(flowKey: TCPFlowKey, attempt: UUID) {
        stateLock.lock()
        guard var connection = tcpConnections[flowKey], connection.attempt == attempt, !connection.hostClosed else {
            stateLock.unlock()
            return
        }
        connection.hostReady = true
        let pendingPayloads = connection.pendingClientPayloads
        connection.pendingClientPayloads.removeAll(keepingCapacity: true)
        let transport = connection.transport
        tcpConnections[flowKey] = connection
        stateLock.unlock()

        for payload in pendingPayloads {
            transport?.send(payload)
        }
    }

    private func receiveTCPTransport(bytes: [UInt8], flowKey: TCPFlowKey, attempt: UUID) {
        guard !bytes.isEmpty else {
            return
        }
        stateLock.lock()
        guard var connection = tcpConnections[flowKey], connection.attempt == attempt, !connection.hostClosed else {
            stateLock.unlock()
            return
        }
        connection.response.append(bytes)
        let frames = appendPendingTCPResponseFrames(connection: &connection)
        tcpConnections[flowKey] = connection
        enqueueFrames(frames)
        stateLock.unlock()
        signalFramesAvailableIfNeeded(frames.count)
    }

    private func closeTCPTransport(flowKey: TCPFlowKey, attempt: UUID) {
        stateLock.lock()
        guard var connection = tcpConnections[flowKey], connection.attempt == attempt else {
            stateLock.unlock()
            return
        }
        connection.hostClosed = true
        let frames = appendPendingTCPResponseFrames(connection: &connection)
        tcpConnections[flowKey] = connection
        enqueueFrames(frames)
        stateLock.unlock()
        signalFramesAvailableIfNeeded(frames.count)
    }

    private func failTCPTransport(flowKey: TCPFlowKey, attempt: UUID, reason: String, connectingOnly: Bool = false) {
        stateLock.lock()
        guard let connection = tcpConnections[flowKey], connection.attempt == attempt,
              !connection.hostClosed, !connectingOnly || !connection.hostReady else {
            stateLock.unlock()
            return
        }
        let rst = tcpIPv4EthernetResponse(
            clientMAC: connection.clientMAC,
            sourceIP: connection.serverIP,
            destinationIP: connection.clientIP,
            sourcePort: connection.serverPort,
            destinationPort: connection.clientPort,
            sequence: connection.serverNextSequence,
            acknowledgment: connection.clientNextSequence,
            flags: 0x14,
            payload: []
        )
        tcpConnections.removeValue(forKey: flowKey)
        enqueueFrames([rst])
        recentFrameSummaries.append("tcp-rst \(connection.serverIP.map(String.init).joined(separator: ".")):\(connection.serverPort) reason=\(reason)")
        if recentFrameSummaries.count > 12 {
            recentFrameSummaries.removeFirst(recentFrameSummaries.count - 12)
        }
        stateLock.unlock()
        connection.transport?.cancel()
        signalFramesAvailableIfNeeded(1)
    }

    private func udpNATResponseFrames(to frame: [UInt8]) -> [[UInt8]] {
        let ipStart = 14
        let versionAndIHL = frame[ipStart]
        let ipHeaderLength = Int(versionAndIHL & 0x0f) * 4
        let udpStart = ipStart + ipHeaderLength
        guard frame.count >= udpStart + 8 else {
            return []
        }
        let sourceIP = Array(frame[(ipStart + 12)..<(ipStart + 16)])
        let destinationIP = Array(frame[(ipStart + 16)..<(ipStart + 20)])
        let sourcePort = Self.read16(frame, at: udpStart)
        let destinationPort = Self.read16(frame, at: udpStart + 2)
        let udpLength = Int(Self.read16(frame, at: udpStart + 4))
        guard udpLength >= 8, frame.count >= udpStart + udpLength else {
            return []
        }
        let payload = Array(frame[(udpStart + 8)..<(udpStart + udpLength)])
        let clientMAC = Array(frame[6..<12])

        outboundNetworkFactory.sendUDP(payload: payload, to: destinationIP, port: destinationPort) { [weak self] packets in
            self?.callbackQueue.async {
                self?.finishUDPNATSend(
                    packets: packets,
                    clientMAC: clientMAC,
                    sourceIP: sourceIP,
                    destinationIP: destinationIP,
                    sourcePort: sourcePort,
                    destinationPort: destinationPort
                )
            }
        }
        return []
    }

    private func finishUDPNATSend(
        packets: [[UInt8]],
        clientMAC: [UInt8],
        sourceIP: [UInt8],
        destinationIP: [UInt8],
        sourcePort: UInt16,
        destinationPort: UInt16
    ) {
        guard !packets.isEmpty else {
            return
        }
        let frames = packets.map { payload in
            var udp: [UInt8] = []
            Self.append16(destinationPort, to: &udp)
            Self.append16(sourcePort, to: &udp)
            Self.append16(UInt16(8 + payload.count), to: &udp)
            Self.append16(0, to: &udp)
            udp += payload
            return Self.ipv4EthernetResponse(
                clientMAC: clientMAC,
                protocolNumber: 17,
                sourceIP: destinationIP,
                destinationIP: sourceIP,
                payload: udp
            )
        }
        stateLock.lock()
        guard !disconnected else { stateLock.unlock(); return }
        enqueueFrames(frames)
        stateLock.unlock()
        signalFramesAvailableIfNeeded(frames.count)
    }

    private func icmpNATResponseFrames(to frame: [UInt8], ipHeaderLength: Int) -> [[UInt8]] {
        let ipStart = 14
        let icmpStart = ipStart + ipHeaderLength
        guard frame.count >= icmpStart + 8 else {
            return []
        }
        let type = frame[icmpStart]
        let code = frame[icmpStart + 1]
        guard type == 8, code == 0 else {
            return Self.icmpDestinationUnreachableResponse(
                to: frame,
                ipHeaderLength: ipHeaderLength,
                sourceIP: Array(frame[(ipStart + 12)..<(ipStart + 16)])
            ).map { [$0] } ?? []
        }

        let sourceIP = Array(frame[(ipStart + 12)..<(ipStart + 16)])
        let destinationIP = Array(frame[(ipStart + 16)..<(ipStart + 20)])
        let clientMAC = Array(frame[6..<12])
        let identifier = Self.read16(frame, at: icmpStart + 4)
        let sequenceNumber = Self.read16(frame, at: icmpStart + 6)
        let payload = Array(frame[(icmpStart + 8)..<frame.count])

        outboundNetworkFactory.sendICMPEcho(
            payload: payload,
            identifier: identifier,
            sequenceNumber: sequenceNumber,
            to: destinationIP
        ) { [weak self] responsePayload in
            self?.callbackQueue.async {
                self?.finishICMPNATSend(
                    responsePayload: responsePayload,
                    clientMAC: clientMAC,
                    sourceIP: sourceIP,
                    destinationIP: destinationIP,
                    identifier: identifier,
                    sequenceNumber: sequenceNumber
                )
            }
        }
        return []
    }

    private func finishICMPNATSend(
        responsePayload: [UInt8]?,
        clientMAC: [UInt8],
        sourceIP: [UInt8],
        destinationIP: [UInt8],
        identifier: UInt16,
        sequenceNumber: UInt16
    ) {
        guard let responsePayload,
              var normalizedPayload = Self.normalizedICMPPayload(responsePayload),
              normalizedPayload.count >= 8,
              normalizedPayload[0] == 0,
              normalizedPayload[1] == 0 else {
            return
        }
        normalizedPayload[2] = 0
        normalizedPayload[3] = 0
        normalizedPayload[4] = UInt8(identifier >> 8)
        normalizedPayload[5] = UInt8(identifier & 0xff)
        normalizedPayload[6] = UInt8(sequenceNumber >> 8)
        normalizedPayload[7] = UInt8(sequenceNumber & 0xff)
        Self.writeChecksum(Self.checksum(normalizedPayload), into: &normalizedPayload, at: 2)
        let frame = Self.ipv4EthernetResponse(
            clientMAC: clientMAC,
            protocolNumber: 1,
            sourceIP: destinationIP,
            destinationIP: sourceIP,
            payload: normalizedPayload
        )
        stateLock.lock()
        guard !disconnected else { stateLock.unlock(); return }
        enqueueFrames([frame])
        stateLock.unlock()
        signalFramesAvailableIfNeeded(1)
    }

    private enum HTTPResponsePreparation {
        case ready([UInt8])
        case pending(PendingHTTPFetch)
    }

    private func prepareHTTPResponse(for requestBytes: [UInt8], flowKey: TCPFlowKey, attempt: UUID) -> HTTPResponsePreparation {
        guard let request = String(bytes: requestBytes, encoding: .utf8),
              let requestLine = request.components(separatedBy: "\r\n").first else {
            return .ready(Self.encodedHTTPResponse(
                LinkLocalHTTPResponse(statusCode: 400, reasonPhrase: "Bad Request", body: Array("bad request\n".utf8))
            ))
        }

        let parts = requestLine.split(separator: " ", maxSplits: 2).map(String.init)
        guard parts.count >= 2 else {
            return .ready(Self.encodedHTTPResponse(
                LinkLocalHTTPResponse(statusCode: 400, reasonPhrase: "Bad Request", body: Array("bad request\n".utf8))
            ))
        }
        let method = parts[0].uppercased()
        let path = parts[1]
        guard method == "GET" || method == "HEAD" else {
            return .ready(Self.encodedHTTPResponse(
                LinkLocalHTTPResponse(statusCode: 405, reasonPhrase: "Method Not Allowed", body: Array("method not allowed\n".utf8))
            ))
        }
        guard path.hasPrefix("/alpine/") else {
            return .ready(Self.encodedHTTPResponse(
                LinkLocalHTTPResponse(statusCode: 404, reasonPhrase: "Not Found", body: Array("not found\n".utf8))
            ))
        }

        switch httpTransport {
        case let .synchronous(httpFetch):
            let response = httpFetch(path)
            return .ready(Self.encodedProxyHTTPResponse(response, method: method))
        case .asynchronous:
            return .pending(PendingHTTPFetch(flowKey: flowKey, attempt: attempt, method: method, path: path))
        }
    }

    private static func httpRequestIsComplete(_ bytes: [UInt8]) -> Bool {
        guard bytes.count >= 4 else {
            return false
        }
        for index in 0...(bytes.count - 4) {
            if bytes[index] == 13,
               bytes[index + 1] == 10,
               bytes[index + 2] == 13,
               bytes[index + 3] == 10 {
                return true
            }
        }
        return false
    }

    private static func encodedHTTPResponse(_ response: LinkLocalHTTPResponse) -> [UInt8] {
        var headers = response.headers
        headers["Content-Length"] = "\(response.body.count)"
        headers["Connection"] = "close"
        if headers["Content-Type"] == nil {
            headers["Content-Type"] = "application/octet-stream"
        }

        var text = "HTTP/1.1 \(response.statusCode) \(response.reasonPhrase)\r\n"
        for key in headers.keys.sorted() {
            text += "\(key): \(headers[key] ?? "")\r\n"
        }
        text += "\r\n"
        return Array(text.utf8) + response.body
    }

    private static func encodedProxyHTTPResponse(_ response: LinkLocalHTTPResponse, method: String) -> [UInt8] {
        if method == "HEAD" {
            return encodedHTTPResponse(
                LinkLocalHTTPResponse(
                    statusCode: response.statusCode,
                    reasonPhrase: response.reasonPhrase,
                    headers: response.headers,
                    body: []
                )
            )
        }
        return encodedHTTPResponse(response)
    }

    private func startHTTPFetch(_ fetch: PendingHTTPFetch) {
        switch httpTransport {
        case .synchronous:
            return
        case let .asynchronous(httpFetch):
            httpFetch(fetch.path) { [weak self] response in
                self?.finishHTTPFetch(fetch, response: response)
            }
        }
    }

    private func finishHTTPFetch(_ fetch: PendingHTTPFetch, response: LinkLocalHTTPResponse) {
        let encodedResponse = Self.encodedProxyHTTPResponse(response, method: fetch.method)
        stateLock.lock()
        guard var connection = tcpConnections[fetch.flowKey], connection.attempt == fetch.attempt else {
            stateLock.unlock()
            return
        }
        connection.fetchInFlight = false
        if !connection.hostClosed { connection.response.append(encodedResponse) }
        connection.hostClosed = true
        let frames = appendPendingTCPResponseFrames(connection: &connection)
        tcpConnections[fetch.flowKey] = connection
        enqueueFrames(frames)
        stateLock.unlock()
        signalFramesAvailableIfNeeded(frames.count)
    }

    private func signalFramesAvailableIfNeeded(_ frameCount: Int) {
        guard frameCount > 0 else {
            return
        }
        onFramesAvailable?()
    }

    private static func defaultHTTPFetchAsync(
        path: String,
        completion: @escaping (LinkLocalHTTPResponse) -> Void
    ) {
        guard path.hasPrefix("/alpine/"),
              let url = URL(string: alpineProxyBaseURL + path) else {
            completion(LinkLocalHTTPResponse(statusCode: 404, reasonPhrase: "Not Found", body: Array("not found\n".utf8)))
            return
        }

        let request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 30)
        let task = URLSession.shared.dataTask(with: request) { data, response, error in
            if let error {
                completion(LinkLocalHTTPResponse(
                    statusCode: 502,
                    reasonPhrase: "Bad Gateway",
                    body: Array("package proxy fetch failed: \(error.localizedDescription)\n".utf8)
                ))
                return
            }
            let statusCode = (response as? HTTPURLResponse)?.statusCode ?? 200
            let reason = statusCode == 200 ? "OK" : "Upstream Status"
            completion(LinkLocalHTTPResponse(
                statusCode: statusCode,
                reasonPhrase: reason,
                headers: ["X-Arm64Viz-Proxy": "dl-cdn.alpinelinux.org"],
                body: [UInt8](data ?? Data())
            ))
        }
        task.resume()
    }

    /// Build a TCP segment on the virtual Ethernet link, including both checksums.
    public func tcpIPv4EthernetResponse(
        clientMAC: [UInt8],
        sourceIP: [UInt8],
        destinationIP: [UInt8],
        sourcePort: UInt16,
        destinationPort: UInt16,
        sequence: UInt32,
        acknowledgment: UInt32,
        flags: UInt8,
        payload: [UInt8],
        window: UInt16 = .max
    ) -> [UInt8] {
        var tcp: [UInt8] = []
        Self.append16(sourcePort, to: &tcp)
        Self.append16(destinationPort, to: &tcp)
        Self.append32(sequence, to: &tcp)
        Self.append32(acknowledgment, to: &tcp)
        tcp += [0x50, flags]
        Self.append16(window, to: &tcp)
        Self.append16(0, to: &tcp)
        Self.append16(0, to: &tcp)
        tcp += payload

        var pseudoHeader: [UInt8] = []
        pseudoHeader += sourceIP
        pseudoHeader += destinationIP
        pseudoHeader += [0, 6]
        Self.append16(UInt16(tcp.count), to: &pseudoHeader)
        let tcpChecksum = Self.checksum(pseudoHeader + tcp)
        Self.writeChecksum(tcpChecksum, into: &tcp, at: 16)

        return Self.ipv4EthernetResponse(
            clientMAC: clientMAC,
            protocolNumber: 6,
            sourceIP: sourceIP,
            destinationIP: destinationIP,
            payload: tcp
        )
    }

    private static func ipv4EthernetResponse(
        clientMAC: [UInt8],
        protocolNumber: UInt8,
        sourceIP: [UInt8],
        destinationIP: [UInt8],
        payload: [UInt8]
    ) -> [UInt8] {
        var ipHeader: [UInt8] = [0x45, 0x00]
        append16(UInt16(20 + payload.count), to: &ipHeader)
        append16(0, to: &ipHeader)
        append16(0x4000, to: &ipHeader)
        ipHeader += [64, protocolNumber]
        append16(0, to: &ipHeader)
        ipHeader += sourceIP
        ipHeader += destinationIP
        writeChecksum(checksum(ipHeader), into: &ipHeader, at: 10)

        return clientMAC + hostMAC + [0x08, 0x00] + ipHeader + payload
    }

    private static func isLocalServiceIPv4(_ ip: [UInt8]) -> Bool {
        ip == hostIPv4 || ip == dnsIPv4
    }

    private static func serverInitialSequence(for key: TCPFlowKey) -> UInt32 {
        0x4156_0000 &+ UInt32(key.sourcePort)
    }

    private static func ipv4Word(_ bytes: [UInt8]) -> UInt32 {
        guard bytes.count == 4 else {
            return 0
        }
        return UInt32(bytes[0]) << 24 |
            UInt32(bytes[1]) << 16 |
            UInt32(bytes[2]) << 8 |
            UInt32(bytes[3])
    }

    private static func read16(_ bytes: [UInt8], at offset: Int) -> UInt16 {
        UInt16(bytes[offset]) << 8 | UInt16(bytes[offset + 1])
    }

    private static func read32(_ bytes: [UInt8], at offset: Int) -> UInt32 {
        UInt32(bytes[offset]) << 24 |
            UInt32(bytes[offset + 1]) << 16 |
            UInt32(bytes[offset + 2]) << 8 |
            UInt32(bytes[offset + 3])
    }

    private static func append16(_ value: UInt16, to bytes: inout [UInt8]) {
        bytes.append(UInt8(value >> 8))
        bytes.append(UInt8(value & 0xff))
    }

    private static func append32(_ value: UInt32, to bytes: inout [UInt8]) {
        bytes.append(UInt8((value >> 24) & 0xff))
        bytes.append(UInt8((value >> 16) & 0xff))
        bytes.append(UInt8((value >> 8) & 0xff))
        bytes.append(UInt8(value & 0xff))
    }

    private struct TCPFlowKey: Hashable {
        let sourceIP: UInt32
        let destinationIP: UInt32
        let sourcePort: UInt16
        let destinationPort: UInt16
    }

    // Owned by one flow under stateLock. Copying the dictionary value must
    // never copy the accumulated response on the next transport callback.
    private final class TCPResponse {
        private var chunks: [ArraySlice<UInt8>] = []
        private var head = 0
        private(set) var count = 0

        func append(_ bytes: [UInt8]) {
            guard !bytes.isEmpty else { return }
            chunks.append(bytes[...])
            count += bytes.count
        }

        // Queued Ethernet frames own their payload. Only unsent bytes need
        // to stay here, even if the guest has not yet acknowledged a frame.
        func take(_ length: Int) -> [UInt8] {
            var payload: [UInt8] = []
            payload.reserveCapacity(length)
            while payload.count < length {
                let n = min(length - payload.count, chunks[head].count)
                payload.append(contentsOf: chunks[head].prefix(n))
                chunks[head].removeFirst(n)
                if chunks[head].isEmpty {
                    chunks[head] = []
                    head += 1
                }
            }
            count -= length
            if head == chunks.count || (head >= 64 && head >= chunks.count / 2) {
                chunks.removeFirst(head)
                head = 0
            }
            return payload
        }
    }

    private struct TCPConnection {
        let attempt: UUID
        let initialSequence: UInt32
        let clientMAC: [UInt8]
        let clientIP: [UInt8]
        let serverIP: [UInt8]
        let clientPort: UInt16
        let serverPort: UInt16
        var serverNextSequence: UInt32
        var clientNextSequence: UInt32
        var advertisedWindow: Int
        var requestBytes: [UInt8]
        let response = TCPResponse()
        var bytesInFlight = 0
        var finSent: Bool
        var fetchInFlight: Bool
        var hostClosed: Bool
        var pendingClientPayloads: [[UInt8]]
        var transport: VirtIOOutboundTCPConnection?
        var hostReady: Bool
    }

    private struct PendingHTTPFetch {
        let flowKey: TCPFlowKey
        let attempt: UUID
        let method: String
        let path: String
    }

    private struct DNSQuestion {
        let nameOffset: Int
        let bytes: [UInt8]
        let queryType: UInt16
        let queryClass: UInt16
    }

    private static func checksum(_ bytes: [UInt8]) -> UInt16 {
        var sum: UInt32 = 0
        var index = 0
        while index + 1 < bytes.count {
            sum += UInt32(bytes[index]) << 8 | UInt32(bytes[index + 1])
            index += 2
        }
        if index < bytes.count {
            sum += UInt32(bytes[index]) << 8
        }
        while (sum >> 16) != 0 {
            sum = (sum & 0xffff) + (sum >> 16)
        }
        return UInt16(~sum & 0xffff)
    }

    private static func normalizedICMPPayload(_ bytes: [UInt8]) -> [UInt8]? {
        guard !bytes.isEmpty else {
            return nil
        }
        if bytes[0] >> 4 == 4, bytes.count >= 20 {
            let ihl = Int(bytes[0] & 0x0f) * 4
            guard ihl >= 20, bytes.count >= ihl else {
                return nil
            }
            return Array(bytes[ihl..<bytes.count])
        }
        return bytes
    }

    private static func writeChecksum(_ value: UInt16, into bytes: inout [UInt8], at offset: Int) {
        bytes[offset] = UInt8(value >> 8)
        bytes[offset + 1] = UInt8(value & 0xff)
    }
}
