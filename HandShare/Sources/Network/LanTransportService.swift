import Darwin
import Foundation
import Network
import UIKit

@MainActor
final class LanTransportService: ObservableObject {
    static let shared = LanTransportService()

    @Published private(set) var peers: [HandSharePeer] = []
    @Published private(set) var connectedEndpointId: String?
    @Published private(set) var localIPAddress: String?
    @Published private(set) var isWifiAvailable: Bool = false
    @Published private(set) var activeTcpPort: Int = LanProtocol.tcpPort
    @Published private(set) var lastNetworkError: String?

    var onControlMessage: ((String, String) -> Void)?
    var onIncomingProgress: ((String, Int64, Int64, Int64) -> Void)?
    var onIncomingFileReady: ((String, StagedIncomingItem) -> Void)?
    var onPeerConnected: ((HandSharePeer) -> Void)?

    private nonisolated let nwQueue = DispatchQueue(label: "com.handshare.lan.nw", qos: .userInitiated)
    private nonisolated let txQueue = DispatchQueue(label: "com.handshare.lan.tx", qos: .userInitiated, attributes: .concurrent)
    private nonisolated let udpRxQueue = DispatchQueue(label: "com.handshare.lan.udprx", qos: .utility)

    private var pathMonitor: NWPathMonitor?
    private var tcpListener: NWListener?
    private var bonjourBrowser: NWBrowser?
    private var beaconTimer: DispatchSourceTimer?

    private nonisolated(unsafe) var isStarted = false
    private nonisolated let udpLock = NSLock()
    private nonisolated(unsafe) var udpSocketFd: Int32 = -1
    private nonisolated(unsafe) var udpStopFlag = false

    private nonisolated let stateLock = NSLock()
    private nonisolated(unsafe) var peerRecords: [String: PeerRecord] = [:]
    private nonisolated(unsafe) var sessions: [String: TcpPeerSession] = [:]
    private nonisolated(unsafe) var pendingOutbound: [TcpPeerSession] = []
    private nonisolated(unsafe) var recentBonjourDials: [String: Date] = [:]
    private nonisolated(unsafe) var tcpFallbackAttempted = false

    nonisolated let localPeerId: String

    nonisolated static func bonjourServiceName(forPeerId peerId: String) -> String {
        "HandShare-\(peerId)"
    }

    nonisolated static func shouldIgnoreBonjourService(name: String, localPeerId: String) -> Bool {
        name == bonjourServiceName(forPeerId: localPeerId)
    }

    private final class PeerRecord {
        let endpointId: String
        let peerId: String
        var name: String
        var ip: String
        var tcpPort: Int
        var isDesktop: Bool
        var osName: String
        var rttMs: Int?
        var lastSeen: Date

        init(
            endpointId: String,
            peerId: String,
            name: String,
            ip: String,
            tcpPort: Int,
            isDesktop: Bool,
            osName: String,
            lastSeen: Date
        ) {
            self.endpointId = endpointId
            self.peerId = peerId
            self.name = name
            self.ip = ip
            self.tcpPort = tcpPort
            self.isDesktop = isDesktop
            self.osName = osName
            self.lastSeen = lastSeen
        }
    }

    private final class IncomingFileState {
        let tempURL: URL
        let metadata: HandShareFileMetadata
        let handle: FileHandle
        var receivedBytes: Int64 = 0
        var lastProgressEmitTime: TimeInterval = 0

        init(tempURL: URL, metadata: HandShareFileMetadata, handle: FileHandle) {
            self.tempURL = tempURL
            self.metadata = metadata
            self.handle = handle
        }
    }

    private final class TcpPeerSession {
        let id = UUID()
        let connection: NWConnection
        let isInbound: Bool
        weak var owner: LanTransportService?

        private let lock = NSLock()
        private var _endpointId: String?
        private var _remoteHost: String?
        private var rxBuffer = Data()
        private var incoming: [Int64: IncomingFileState] = [:]
        private var ackWaiters: [Int64: DispatchSemaphore] = [:]
        private var helloWaiters: [DispatchSemaphore] = []
        private var _isClosed = false
        private var activeTxCount = 0

        var endpointId: String? {
            get { lock.lock(); defer { lock.unlock() }; return _endpointId }
            set { lock.lock(); _endpointId = newValue; lock.unlock() }
        }

        var remoteHost: String? {
            get { lock.lock(); defer { lock.unlock() }; return _remoteHost }
            set { lock.lock(); _remoteHost = newValue; lock.unlock() }
        }

        var isClosed: Bool {
            lock.lock(); defer { lock.unlock() }; return _isClosed
        }

        var isTransferring: Bool {
            lock.lock(); defer { lock.unlock() }
            return activeTxCount > 0 || !incoming.isEmpty
        }

        init(connection: NWConnection, owner: LanTransportService, isInbound: Bool) {
            self.connection = connection
            self.owner = owner
            self.isInbound = isInbound
        }

        func beginTx() {
            lock.lock()
            activeTxCount += 1
            lock.unlock()
        }

        func endTx() {
            lock.lock()
            activeTxCount = max(0, activeTxCount - 1)
            lock.unlock()
        }

        func waitUntilHello(timeout: TimeInterval) -> String? {
            let sem = DispatchSemaphore(value: 0)
            lock.lock()
            if let ep = _endpointId {
                lock.unlock()
                return ep
            }
            if _isClosed {
                lock.unlock()
                return nil
            }
            helloWaiters.append(sem)
            lock.unlock()

            _ = sem.wait(timeout: .now() + timeout)
            lock.lock()
            let ep = _endpointId
            lock.unlock()
            return ep
        }

        private func notifyHelloWaiters() {
            lock.lock()
            let waiters = helloWaiters
            helloWaiters.removeAll()
            lock.unlock()
            for sem in waiters { sem.signal() }
        }

        func start() {
            guard let owner else { return }
            connection.stateUpdateHandler = { [weak self, weak owner] state in
                guard let self, let owner else { return }
                switch state {
                case .ready:
                    if case let .hostPort(host, _) = self.connection.endpoint {
                        self.remoteHost = "\(host)"
                    } else if let remote = self.connection.currentPath?.remoteEndpoint,
                              case let .hostPort(host, _) = remote {
                        self.remoteHost = "\(host)"
                    }
                    self.sendHello(owner: owner)
                    self.receiveLoop()
                case .failed, .cancelled:
                    self.close(notify: true)
                default:
                    break
                }
            }
            connection.start(queue: owner.nwQueue)
        }

        func sendFrame(type: UInt8, payloadId: Int64, body: Data = Data()) -> Bool {
            guard let packet = LanProtocol.encodeFrame(type: type, payloadId: payloadId, body: body) else {
                return false
            }
            lock.lock()
            let closed = _isClosed
            lock.unlock()
            if closed { return false }

            let sem = DispatchSemaphore(value: 0)
            let stateBox = NSLock()
            var completedOk = false
            connection.send(content: packet, completion: .contentProcessed { err in
                stateBox.lock()
                completedOk = (err == nil)
                stateBox.unlock()
                sem.signal()
            })
            let waited = sem.wait(timeout: .now() + 20)
            stateBox.lock()
            let result = (waited == .success) && completedOk
            stateBox.unlock()
            return result
        }

        func sendFrameAsync(type: UInt8, payloadId: Int64, body: Data = Data()) {
            guard let packet = LanProtocol.encodeFrame(type: type, payloadId: payloadId, body: body) else {
                return
            }
            lock.lock()
            let closed = _isClosed
            lock.unlock()
            if closed { return }
            connection.send(content: packet, completion: .contentProcessed { _ in })
        }

        func prepareAck(payloadId: Int64) -> DispatchSemaphore {
            let sem = DispatchSemaphore(value: 0)
            lock.lock()
            ackWaiters[payloadId] = sem
            lock.unlock()
            return sem
        }

        func popAck(payloadId: Int64) {
            lock.lock()
            ackWaiters.removeValue(forKey: payloadId)
            lock.unlock()
        }

        func close(notify: Bool) {
            lock.lock()
            if _isClosed {
                lock.unlock()
                return
            }
            _isClosed = true
            let ackList = Array(ackWaiters.values)
            ackWaiters.removeAll()
            let helloList = helloWaiters
            helloWaiters.removeAll()
            let openFiles = Array(incoming.values)
            incoming.removeAll()
            lock.unlock()

            for sem in ackList { sem.signal() }
            for sem in helloList { sem.signal() }
            for item in openFiles {
                try? item.handle.close()
                try? FileManager.default.removeItem(at: item.tempURL)
            }
            connection.cancel()

            if let owner {
                owner.handleSessionClosed(self, notify: notify)
            }
        }

        func sendHello(owner: LanTransportService) {
            let beacon = owner.buildLocalBeaconSync()
            let data = LanProtocol.encodeHelloJson(beacon)
            sendFrameAsync(type: LanFrameType.hello.rawValue, payloadId: 0, body: data)
        }

        private func receiveLoop() {
            connection.receive(minimumIncompleteLength: 1, maximumLength: 262_144) { [weak self] data, _, isComplete, error in
                guard let self else { return }
                if let data, !data.isEmpty {
                    let ok = self.appendAndDrainFrames(data)
                    if !ok {
                        self.close(notify: true)
                        return
                    }
                }
                if isComplete || error != nil {
                    self.close(notify: true)
                    return
                }
                self.receiveLoop()
            }
        }

        private func appendAndDrainFrames(_ data: Data) -> Bool {
            var framesToHandle: [LanFrame] = []
            lock.lock()
            rxBuffer.append(data)
            var invalid = false
            while true {
                switch LanProtocol.consumeNextFrame(from: &rxBuffer) {
                case .incomplete:
                    break
                case .invalidMagic, .invalidLength:
                    invalid = true
                case let .decoded(frame):
                    framesToHandle.append(frame)
                    continue
                }
                break
            }
            lock.unlock()
            if invalid { return false }
            for frame in framesToHandle {
                handleFrame(frame)
            }
            return true
        }

        private func handleFrame(_ frame: LanFrame) {
            guard let owner else { return }
            guard let fType = LanFrameType(rawValue: frame.type) else { return }
            switch fType {
            case .hello:
                guard let beacon = LanProtocol.parseBeaconJson(frame.body),
                      beacon.id != owner.localPeerId else {
                    return
                }
                let hostIp = cleanHostIp(remoteHost) ?? owner.lookupPeerIp(peerId: beacon.id) ?? "local"
                let accepted = owner.registerConnectedSession(self, beacon: beacon, ip: hostIp)
                notifyHelloWaiters()
                if !accepted {
                    close(notify: false)
                }

            case .ctrl:
                guard let ep = endpointId,
                      let raw = String(data: frame.body, encoding: .utf8) else { return }
                let cmd = LanProtocol.extractControlCommand(raw)
                owner.handleIncomingControl(endpointId: ep, command: cmd, session: self)

            case .fileMeta:
                guard let meta = HandShareFileMetadata.fromBytes(frame.body),
                      meta.sizeBytes >= 0,
                      meta.sizeBytes <= LanProtocol.maxFileBytes else { return }
                let incomingDir = LanTransportService.incomingCacheDirectory()
                try? FileManager.default.createDirectory(at: incomingDir, withIntermediateDirectories: true)
                let safeName = LanProtocol.sanitizeFilename(meta.fileName)
                let cleanMeta = HandShareFileMetadata(
                    fileName: safeName,
                    mimeType: meta.mimeType,
                    sizeBytes: meta.sizeBytes,
                    payloadId: meta.payloadId
                )
                let tempURL = incomingDir.appendingPathComponent("lan_\(meta.payloadId)_\(safeName)")
                FileManager.default.createFile(atPath: tempURL.path, contents: nil)
                guard let handle = try? FileHandle(forWritingTo: tempURL) else { return }

                lock.lock()
                let previous = incoming.removeValue(forKey: frame.payloadId)
                incoming[frame.payloadId] = IncomingFileState(tempURL: tempURL, metadata: cleanMeta, handle: handle)
                lock.unlock()

                if let previous {
                    try? previous.handle.close()
                    try? FileManager.default.removeItem(at: previous.tempURL)
                }

            case .fileChunk:
                lock.lock()
                guard let state = incoming[frame.payloadId] else {
                    lock.unlock()
                    return
                }
                let nextSize = state.receivedBytes + Int64(frame.body.count)
                if nextSize > LanProtocol.maxFileBytes {
                    incoming.removeValue(forKey: frame.payloadId)
                    lock.unlock()
                    try? state.handle.close()
                    try? FileManager.default.removeItem(at: state.tempURL)
                    sendFrameAsync(type: LanFrameType.fileAck.rawValue, payloadId: frame.payloadId, body: Data([0]))
                    return
                }
                var writeFailed = false
                var emitTuple: (String, Int64, Int64)?
                do {
                    try state.handle.write(contentsOf: frame.body)
                    state.receivedBytes = nextSize
                    let now = ProcessInfo.processInfo.systemUptime
                    if now - state.lastProgressEmitTime >= 0.08 || state.receivedBytes >= state.metadata.sizeBytes {
                        state.lastProgressEmitTime = now
                        let ep = _endpointId ?? ""
                        let total = max(state.metadata.sizeBytes, state.receivedBytes)
                        emitTuple = (ep, state.receivedBytes, total)
                    }
                } catch {
                    incoming.removeValue(forKey: frame.payloadId)
                    writeFailed = true
                }
                lock.unlock()

                if writeFailed {
                    try? state.handle.close()
                    try? FileManager.default.removeItem(at: state.tempURL)
                    sendFrameAsync(type: LanFrameType.fileAck.rawValue, payloadId: frame.payloadId, body: Data([0]))
                } else if let emitTuple {
                    Task { @MainActor [weak owner] in
                        owner?.onIncomingProgress?(emitTuple.0, frame.payloadId, emitTuple.1, emitTuple.2)
                    }
                }

            case .fileEnd:
                lock.lock()
                let stateOpt = incoming.removeValue(forKey: frame.payloadId)
                let ep = _endpointId
                lock.unlock()
                guard let state = stateOpt else { return }

                try? state.handle.synchronize()
                try? state.handle.close()
                guard let ep else {
                    try? FileManager.default.removeItem(at: state.tempURL)
                    return
                }
                let corrected = HandShareFileMetadata.corrected(forFileAt: state.tempURL, metadata: state.metadata)
                let finalURL = renameWithCorrectedExt(tempURL: state.tempURL, metadata: corrected, payloadId: frame.payloadId)
                sendFrameAsync(type: LanFrameType.fileAck.rawValue, payloadId: frame.payloadId, body: Data([1]))
                let peerName = owner.peerName(for: ep)
                let receivedBytes = state.receivedBytes
                let item = StagedIncomingItem(fileURL: finalURL, metadata: corrected, senderName: peerName)
                let total = max(corrected.sizeBytes, receivedBytes)
                Task { @MainActor [weak owner] in
                    owner?.onIncomingProgress?(ep, frame.payloadId, receivedBytes, total)
                    owner?.onIncomingFileReady?(ep, item)
                }

            case .fileAck:
                lock.lock()
                let sem = ackWaiters.removeValue(forKey: frame.payloadId)
                lock.unlock()
                sem?.signal()
            }
        }

        private func renameWithCorrectedExt(tempURL: URL, metadata: HandShareFileMetadata, payloadId: Int64) -> URL {
            let ext = (metadata.fileName as NSString).pathExtension.lowercased()
            guard !ext.isEmpty else { return tempURL }
            let dst = tempURL.deletingLastPathComponent().appendingPathComponent("hs_recv_\(payloadId).\(ext)")
            if dst == tempURL { return tempURL }
            try? FileManager.default.removeItem(at: dst)
            if (try? FileManager.default.moveItem(at: tempURL, to: dst)) != nil {
                return dst
            }
            return tempURL
        }

        private func cleanHostIp(_ raw: String?) -> String? {
            guard var raw, !raw.isEmpty else { return nil }
            if raw.hasPrefix("::ffff:") {
                raw = String(raw.dropFirst("::ffff:".count))
            }
            if !raw.lowercased().hasPrefix("fe80:"), let pct = raw.firstIndex(of: "%") {
                raw = String(raw[..<pct])
            }
            return raw
        }
    }

    private nonisolated(unsafe) var cachedDeviceName: String = "iPhone"
    private nonisolated(unsafe) var cachedTcpPort: Int = LanProtocol.tcpPort
    private nonisolated(unsafe) var payloadCounter: Int64 = 0

    nonisolated static func incomingCacheDirectory() -> URL {
        let cacheDir = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return cacheDir.appendingPathComponent("lan_incoming", isDirectory: true)
    }

    private nonisolated func nextPayloadId() -> Int64 {
        stateLock.lock()
        payloadCounter += 1
        let seq = payloadCounter
        stateLock.unlock()
        let base = Int64(Date().timeIntervalSince1970 * 1_000_000) & 0x00FF_FFFF_FFFF
        return (base << 16) ^ seq
    }

    private init() {
        let key = "hs_lan_peer_id"
        if let saved = UserDefaults.standard.string(forKey: key), !saved.isEmpty {
            self.localPeerId = saved
        } else {
            let rawModel = UIDevice.current.model.filter { $0.isLetter || $0.isNumber }.prefix(6).lowercased()
            let suffix = UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(8).lowercased()
            let created = "ios_\(rawModel.isEmpty ? "iphone" : rawModel)_\(suffix)"
            UserDefaults.standard.set(created, forKey: key)
            self.localPeerId = created
        }
        self.cachedDeviceName = AppPreferences.shared.deviceName
        updateLocalIPAddress()
    }

    func updateDeviceName(_ name: String) {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let effective = trimmed.isEmpty ? "iPhone" : trimmed
        stateLock.lock()
        cachedDeviceName = effective
        let activeSessions = Array(sessions.values)
        stateLock.unlock()

        tcpListener?.service = NWListener.Service(
            name: Self.bonjourServiceName(forPeerId: localPeerId),
            type: LanProtocol.nsdServiceType
        )
        for sess in activeSessions {
            sess.sendHello(owner: self)
        }
        triggerBeaconNow()
    }

    func start() {
        if isStarted { return }
        isStarted = true
        tcpFallbackAttempted = false
        cleanupIncomingCache()
        stateLock.lock()
        cachedDeviceName = AppPreferences.shared.deviceName
        stateLock.unlock()
        updateLocalIPAddress()
        startPathMonitor()
        startTcpServer(useFixedPort: true)
        startBonjourBrowser()
        startUdpDiscovery()
        startBeaconTimer()
    }

    func stop() {
        guard isStarted else { return }
        isStarted = false
        udpLock.lock()
        udpStopFlag = true
        udpSocketFd = -1
        udpLock.unlock()

        beaconTimer?.cancel()
        beaconTimer = nil
        bonjourBrowser?.cancel()
        bonjourBrowser = nil
        tcpListener?.cancel()
        tcpListener = nil
        pathMonitor?.cancel()
        pathMonitor = nil

        stateLock.lock()
        let activeSessions = Array(sessions.values) + pendingOutbound
        sessions.removeAll()
        pendingOutbound.removeAll()
        recentBonjourDials.removeAll()
        stateLock.unlock()

        for s in activeSessions { s.close(notify: false) }
        connectedEndpointId = nil
        emitPeers()
    }

    func refreshDiscovery() {
        updateLocalIPAddress()
        if !isStarted {
            start()
            return
        }
        triggerBeaconNow()
        restartBonjourBrowser()
    }

    func triggerBeaconNow() {
        txQueue.async { [weak self] in
            self?.sendUdpBeaconPacket()
        }
    }

    func connectToPeer(_ peer: HandSharePeer) {
        txQueue.async { [weak self] in
            _ = self?.ensureSessionSync(endpointId: peer.endpointId)
        }
    }

    func connectManual(ip: String, port: Int = LanProtocol.tcpPort, completion: @MainActor @escaping (HandSharePeer?) -> Void) {
        guard let parsed = LanProtocol.parseHostAndPort(ip, defaultPort: port),
              (1...65535).contains(parsed.port),
              let nwPort = NWEndpoint.Port(rawValue: UInt16(parsed.port)) else {
            Task { @MainActor in completion(nil) }
            return
        }
        if !isStarted { start() }
        let cleanIp = parsed.host
        txQueue.async { [weak self] in
            guard let self else { return }
            let params = NWParameters.tcp
            if let tcpOpts = params.defaultProtocolStack.transportProtocol as? NWProtocolTCP.Options {
                tcpOpts.noDelay = true
            }
            let conn = NWConnection(host: NWEndpoint.Host(cleanIp), port: nwPort, using: params)
            let session = TcpPeerSession(connection: conn, owner: self, isInbound: false)
            session.remoteHost = cleanIp
            self.stateLock.lock()
            self.pendingOutbound.append(session)
            self.stateLock.unlock()
            session.start()

            if let ep = session.waitUntilHello(timeout: 3.5) {
                let matched = self.buildPeerSnapshotList().first(where: { $0.endpointId == ep })
                Task { @MainActor in completion(matched) }
                return
            }
            session.close(notify: false)
            Task { @MainActor in completion(nil) }
        }
    }

    func disconnectPeer(endpointId: String) {
        stateLock.lock()
        let sess = sessions.removeValue(forKey: endpointId)
        stateLock.unlock()
        sess?.close(notify: true)
        emitPeers()
    }

    func sendControlMessage(endpointId: String, command: String) {
        let normalized = LanProtocol.normalizeControlCommand(command)
        let data = Data(normalized.utf8)
        txQueue.async { [weak self] in
            guard let self, let sess = self.ensureSessionSync(endpointId: endpointId) else { return }
            sess.sendFrameAsync(type: LanFrameType.ctrl.rawValue, payloadId: 0, body: data)
        }
    }

    func sendFileBlocking(
        endpointId: String,
        fileURL: URL,
        metadata: HandShareFileMetadata,
        onProgress: @escaping @Sendable (Int64, Int64) -> Void
    ) async -> Bool {
        await withCheckedContinuation { cont in
            txQueue.async { [weak self] in
                guard let self else {
                    cont.resume(returning: false)
                    return
                }
                guard let sess = self.ensureSessionSync(endpointId: endpointId),
                      let handle = try? FileHandle(forReadingFrom: fileURL) else {
                    cont.resume(returning: false)
                    return
                }
                sess.beginTx()
                defer {
                    sess.endTx()
                    try? handle.close()
                }

                let payloadId = self.nextPayloadId()
                let finalMeta = HandShareFileMetadata(
                    fileName: LanProtocol.sanitizeFilename(metadata.fileName),
                    mimeType: metadata.mimeType,
                    sizeBytes: metadata.sizeBytes,
                    payloadId: payloadId
                )
                let ackSem = sess.prepareAck(payloadId: payloadId)
                guard sess.sendFrame(type: LanFrameType.fileMeta.rawValue, payloadId: payloadId, body: finalMeta.toBytes()) else {
                    sess.popAck(payloadId: payloadId)
                    cont.resume(returning: false)
                    return
                }

                var sent: Int64 = 0
                let total = max(1, finalMeta.sizeBytes)
                onProgress(0, total)

                while true {
                    let chunk = autoreleasepool {
                        handle.readData(ofLength: LanProtocol.fileChunkSize)
                    }
                    if chunk.isEmpty { break }
                    if !sess.sendFrame(type: LanFrameType.fileChunk.rawValue, payloadId: payloadId, body: chunk) {
                        sess.popAck(payloadId: payloadId)
                        sess.close(notify: true)
                        cont.resume(returning: false)
                        return
                    }
                    sent += Int64(chunk.count)
                    onProgress(sent, max(total, sent))
                }

                guard sess.sendFrame(type: LanFrameType.fileEnd.rawValue, payloadId: payloadId, body: Data()) else {
                    sess.popAck(payloadId: payloadId)
                    sess.close(notify: true)
                    cont.resume(returning: false)
                    return
                }
                let ackWait = ackSem.wait(timeout: .now() + 3.5)
                sess.popAck(payloadId: payloadId)
                if ackWait != .success && sess.isClosed {
                    cont.resume(returning: false)
                    return
                }
                onProgress(sent, max(total, sent))
                cont.resume(returning: true)
            }
        }
    }

    // MARK: - Internals

    private nonisolated func buildLocalBeaconSync() -> LanPeerBeacon {
        stateLock.lock()
        let name = cachedDeviceName
        let port = cachedTcpPort
        stateLock.unlock()
        return LanPeerBeacon(id: localPeerId, name: name, isDesktop: false, os: "ios", tcpPort: port)
    }

    private func startPathMonitor() {
        let monitor = NWPathMonitor()
        monitor.pathUpdateHandler = { [weak self] path in
            let isWifiOrEth = path.status == .satisfied &&
                (path.usesInterfaceType(.wifi) || path.usesInterfaceType(.wiredEthernet) || !path.usesInterfaceType(.cellular))
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.updateLocalIPAddress()
                self.isWifiAvailable = isWifiOrEth || (path.status == .satisfied && self.localIPAddress != nil)
            }
        }
        monitor.start(queue: nwQueue)
        pathMonitor = monitor
    }

    private func startTcpServer(useFixedPort: Bool) {
        let params = NWParameters.tcp
        if let tcpOpts = params.defaultProtocolStack.transportProtocol as? NWProtocolTCP.Options {
            tcpOpts.noDelay = true
        }
        let listener: NWListener?
        if useFixedPort,
           let port = NWEndpoint.Port(rawValue: UInt16(LanProtocol.tcpPort)),
           let l = try? NWListener(using: params, on: port) {
            listener = l
        } else {
            listener = try? NWListener(using: params)
        }
        guard let listener else {
            lastNetworkError = "No se pudo abrir el servidor TCP"
            return
        }
        listener.service = NWListener.Service(
            name: Self.bonjourServiceName(forPeerId: localPeerId),
            type: LanProtocol.nsdServiceType
        )
        listener.stateUpdateHandler = { [weak self] state in
            guard let self else { return }
            switch state {
            case .ready:
                let p = Int(listener.port?.rawValue ?? UInt16(LanProtocol.tcpPort))
                self.stateLock.lock()
                self.cachedTcpPort = p
                self.stateLock.unlock()
                Task { @MainActor in
                    self.activeTcpPort = p
                    self.lastNetworkError = nil
                }
            case let .waiting(err):
                if useFixedPort && !self.tcpFallbackAttempted {
                    self.tcpFallbackAttempted = true
                    listener.cancel()
                    Task { @MainActor [weak self] in
                        self?.startTcpServer(useFixedPort: false)
                    }
                } else {
                    Task { @MainActor in self.lastNetworkError = err.localizedDescription }
                }
            case let .failed(err):
                if useFixedPort && !self.tcpFallbackAttempted {
                    self.tcpFallbackAttempted = true
                    listener.cancel()
                    Task { @MainActor [weak self] in
                        self?.startTcpServer(useFixedPort: false)
                    }
                } else {
                    Task { @MainActor in self.lastNetworkError = err.localizedDescription }
                }
            default:
                break
            }
        }
        listener.newConnectionHandler = { [weak self] conn in
            guard let self else { return }
            let session = TcpPeerSession(connection: conn, owner: self, isInbound: true)
            self.stateLock.lock()
            self.pendingOutbound.append(session)
            self.stateLock.unlock()
            session.start()
        }
        listener.start(queue: nwQueue)
        tcpListener = listener
    }

    private func startBonjourBrowser() {
        let params = NWParameters.tcp
        let browser = NWBrowser(for: .bonjour(type: LanProtocol.nsdServiceType, domain: nil), using: params)
        browser.browseResultsChangedHandler = { [weak self] results, _ in
            guard let self else { return }
            let now = Date()
            for res in results {
                guard case let .service(name, _, _, _) = res.endpoint else { continue }
                if Self.shouldIgnoreBonjourService(name: name, localPeerId: self.localPeerId) {
                    continue
                }
                self.stateLock.lock()
                let lastDial = self.recentBonjourDials[name]
                let alreadyConnectedByName = self.peerRecords.values.contains { rec in
                    (rec.name == name || name.hasSuffix(rec.peerId)) &&
                    (self.sessions[rec.endpointId]?.isClosed == false)
                }
                let shouldSkip = alreadyConnectedByName || (lastDial != nil && now.timeIntervalSince(lastDial!) < 4.0)
                if !shouldSkip {
                    self.recentBonjourDials[name] = now
                }
                self.stateLock.unlock()

                if !shouldSkip {
                    self.resolveBonjourEndpoint(res.endpoint)
                }
            }
        }
        browser.start(queue: nwQueue)
        bonjourBrowser = browser
    }

    private func restartBonjourBrowser() {
        stateLock.lock()
        recentBonjourDials.removeAll()
        stateLock.unlock()
        bonjourBrowser?.cancel()
        bonjourBrowser = nil
        startBonjourBrowser()
    }

    private nonisolated func resolveBonjourEndpoint(_ endpoint: NWEndpoint) {
        let params = NWParameters.tcp
        if let tcpOpts = params.defaultProtocolStack.transportProtocol as? NWProtocolTCP.Options {
            tcpOpts.noDelay = true
        }
        let conn = NWConnection(to: endpoint, using: params)
        let session = TcpPeerSession(connection: conn, owner: self, isInbound: false)
        stateLock.lock()
        pendingOutbound.append(session)
        stateLock.unlock()
        session.start()
    }

    private func startUdpDiscovery() {
        udpStopFlag = false
        udpRxQueue.async { [weak self] in
            guard let self else { return }
            let fd = Darwin.socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
            guard fd >= 0 else { return }
            var yes: Int32 = 1
            Darwin.setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout<Int32>.size))
            Darwin.setsockopt(fd, SOL_SOCKET, SO_REUSEPORT, &yes, socklen_t(MemoryLayout<Int32>.size))
            Darwin.setsockopt(fd, SOL_SOCKET, SO_BROADCAST, &yes, socklen_t(MemoryLayout<Int32>.size))

            var addr = sockaddr_in()
            addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            addr.sin_family = sa_family_t(AF_INET)
            addr.sin_port = UInt16(LanProtocol.udpDiscoveryPort).bigEndian
            addr.sin_addr = in_addr(s_addr: UInt32(0).bigEndian)

            let bound = withUnsafePointer(to: &addr) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
            if bound != 0 {
                var ephem = sockaddr_in()
                ephem.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
                ephem.sin_family = sa_family_t(AF_INET)
                ephem.sin_port = 0
                ephem.sin_addr = in_addr(s_addr: UInt32(0).bigEndian)
                _ = withUnsafePointer(to: &ephem) {
                    $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                        Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                    }
                }
            }

            self.udpLock.lock()
            self.udpSocketFd = fd
            self.udpLock.unlock()

            defer {
                self.udpLock.lock()
                if self.udpSocketFd == fd {
                    self.udpSocketFd = -1
                }
                Darwin.close(fd)
                self.udpLock.unlock()
            }

            var buf = [UInt8](repeating: 0, count: 4096)

            while self.isStarted && !self.udpStopFlag {
                var pfd = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
                let ready = Darwin.poll(&pfd, 1, 250)
                if ready <= 0 { continue }

                var senderAddr = sockaddr_in()
                var addrLen = socklen_t(MemoryLayout<sockaddr_in>.size)
                let n = withUnsafeMutablePointer(to: &senderAddr) { ptr in
                    ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { saPtr in
                        Darwin.recvfrom(fd, &buf, buf.count, 0, saPtr, &addrLen)
                    }
                }
                guard n > 0 else { continue }
                let packetData = Data(buf[0..<n])
                guard let beacon = LanProtocol.parseBeaconJson(packetData),
                      beacon.id != self.localPeerId else {
                    continue
                }
                var ipChars = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
                var sinAddr = senderAddr.sin_addr
                if Darwin.inet_ntop(AF_INET, &sinAddr, &ipChars, socklen_t(INET_ADDRSTRLEN)) != nil {
                    let ip = String(cString: ipChars)
                    self.registerDiscoveredPeer(beacon: beacon, ip: ip)
                }
            }
        }
    }

    private func startBeaconTimer() {
        let timer = DispatchSource.makeTimerSource(queue: txQueue)
        timer.schedule(deadline: .now() + 0.2, repeating: 1.5)
        var tick = 0
        timer.setEventHandler { [weak self] in
            guard let self, self.isStarted else { return }
            self.sendUdpBeaconPacket()
            self.pruneStalePeers()
            tick += 1
            if tick % 3 == 0 {
                self.sendPings()
            }
        }
        timer.resume()
        beaconTimer = timer
    }

    private nonisolated func sendUdpBeaconPacket() {
        let payload = LanProtocol.encodeHelloJson(buildLocalBeaconSync())
        var targets = broadcastAddresses()
        if !targets.contains("255.255.255.255") {
            targets.append("255.255.255.255")
        }

        udpLock.lock()
        let fd = udpSocketFd
        guard fd >= 0 && !udpStopFlag else {
            udpLock.unlock()
            return
        }
        payload.withUnsafeBytes { rawBuf in
            guard let ptr = rawBuf.baseAddress else { return }
            for ip in targets {
                var dst = sockaddr_in()
                dst.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
                dst.sin_family = sa_family_t(AF_INET)
                dst.sin_port = UInt16(LanProtocol.udpDiscoveryPort).bigEndian
                guard Darwin.inet_pton(AF_INET, ip, &dst.sin_addr) == 1 else { continue }
                _ = withUnsafePointer(to: &dst) {
                    $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                        Darwin.sendto(fd, ptr, payload.count, 0, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                    }
                }
            }
        }
        udpLock.unlock()
    }

    private nonisolated func sendPings() {
        let ms = Int64(Date().timeIntervalSince1970 * 1000)
        let body = Data(LanProtocol.normalizeControlCommand("PING:\(ms)").utf8)
        stateLock.lock()
        let active = Array(sessions.values)
        stateLock.unlock()
        for sess in active {
            sess.sendFrameAsync(type: LanFrameType.ctrl.rawValue, payloadId: 0, body: body)
        }
    }

    private nonisolated func ensureSessionSync(endpointId: String) -> TcpPeerSession? {
        stateLock.lock()
        if let existing = sessions[endpointId], !existing.isClosed {
            stateLock.unlock()
            return existing
        }
        guard let record = peerRecords[endpointId], !record.ip.isEmpty, record.ip != "local",
              (1...65535).contains(record.tcpPort),
              let nwPort = NWEndpoint.Port(rawValue: UInt16(record.tcpPort)) else {
            stateLock.unlock()
            return nil
        }
        let ip = record.ip
        stateLock.unlock()

        let params = NWParameters.tcp
        if let tcpOpts = params.defaultProtocolStack.transportProtocol as? NWProtocolTCP.Options {
            tcpOpts.noDelay = true
        }
        let conn = NWConnection(host: NWEndpoint.Host(ip), port: nwPort, using: params)
        let session = TcpPeerSession(connection: conn, owner: self, isInbound: false)
        session.remoteHost = ip
        stateLock.lock()
        pendingOutbound.append(session)
        stateLock.unlock()
        session.start()

        if session.waitUntilHello(timeout: 3.0) == endpointId {
            return session
        }
        stateLock.lock()
        let active = sessions[endpointId]
        stateLock.unlock()
        if active !== session {
            session.close(notify: false)
        }
        return active
    }

    private nonisolated func registerDiscoveredPeer(beacon: LanPeerBeacon, ip: String) {
        let ep = LanProtocol.endpointId(forPeerId: beacon.id)
        let now = Date()
        stateLock.lock()
        let changed: Bool
        if let existing = peerRecords[ep] {
            changed = existing.name != beacon.name ||
                existing.ip != ip ||
                existing.tcpPort != beacon.tcpPort ||
                existing.isDesktop != beacon.isDesktop
            existing.name = beacon.name
            existing.ip = ip
            existing.tcpPort = beacon.tcpPort
            existing.isDesktop = beacon.isDesktop
            existing.osName = beacon.os
            existing.lastSeen = now
        } else {
            changed = true
            peerRecords[ep] = PeerRecord(
                endpointId: ep,
                peerId: beacon.id,
                name: beacon.name,
                ip: ip,
                tcpPort: beacon.tcpPort,
                isDesktop: beacon.isDesktop,
                osName: beacon.os,
                lastSeen: now
            )
        }
        stateLock.unlock()
        if changed { emitPeers() }
    }

    @discardableResult
    private nonisolated func registerConnectedSession(_ session: TcpPeerSession, beacon: LanPeerBeacon, ip: String) -> Bool {
        let ep = LanProtocol.endpointId(forPeerId: beacon.id)
        let now = Date()
        stateLock.lock()
        pendingOutbound.removeAll { $0 === session }
        session.endpointId = ep

        let prev = sessions[ep]
        var sessionToClose: TcpPeerSession?
        var accepted = true

        if let prev, prev !== session, !prev.isClosed {
            if prev.isTransferring {
                accepted = false
            } else if prev.isInbound != session.isInbound {
                let keepOutbound = (localPeerId < beacon.id)
                let keepPrev = (prev.isInbound == !keepOutbound)
                if keepPrev {
                    accepted = false
                } else {
                    sessionToClose = prev
                    sessions[ep] = session
                }
            } else {
                sessionToClose = prev
                sessions[ep] = session
            }
        } else {
            sessions[ep] = session
        }

        if let existing = peerRecords[ep] {
            existing.name = beacon.name
            existing.ip = ip
            existing.tcpPort = beacon.tcpPort
            existing.isDesktop = beacon.isDesktop
            existing.osName = beacon.os
            existing.lastSeen = now
        } else {
            peerRecords[ep] = PeerRecord(
                endpointId: ep,
                peerId: beacon.id,
                name: beacon.name,
                ip: ip,
                tcpPort: beacon.tcpPort,
                isDesktop: beacon.isDesktop,
                osName: beacon.os,
                lastSeen: now
            )
        }
        stateLock.unlock()

        if let sessionToClose, sessionToClose !== session {
            sessionToClose.close(notify: false)
        }
        emitPeers()
        if accepted {
            let snapshot = buildPeerSnapshotList().first(where: { $0.endpointId == ep })
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.connectedEndpointId = ep
                if let snapshot {
                    self.onPeerConnected?(snapshot)
                }
            }
        }
        return accepted
    }

    private nonisolated func handleSessionClosed(_ session: TcpPeerSession, notify: Bool) {
        stateLock.lock()
        pendingOutbound.removeAll { $0 === session }
        var removedEp: String?
        if let ep = session.endpointId, sessions[ep] === session {
            sessions.removeValue(forKey: ep)
            removedEp = ep
        }
        let nextEp = sessions.keys.first
        stateLock.unlock()
        emitPeers()
        if notify, let removedEp {
            Task { @MainActor [weak self] in
                if self?.connectedEndpointId == removedEp {
                    self?.connectedEndpointId = nextEp
                }
            }
        }
    }

    private nonisolated func cleanupIncomingCache() {
        let dir = Self.incomingCacheDirectory()
        guard let urls = try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil) else { return }
        for url in urls {
            try? FileManager.default.removeItem(at: url)
        }
    }

    private nonisolated func handleIncomingControl(endpointId: String, command: String, session: TcpPeerSession) {
        if command.hasPrefix("PING:") {
            let ts = String(command.dropFirst("PING:".count))
            let body = Data(LanProtocol.normalizeControlCommand("PONG:\(ts)").utf8)
            session.sendFrameAsync(type: LanFrameType.ctrl.rawValue, payloadId: 0, body: body)
            return
        }
        if command.hasPrefix("PONG:") {
            if let sent = Int64(command.dropFirst("PONG:".count)) {
                let now = Int64(Date().timeIntervalSince1970 * 1000)
                let rtt = max(1, Int(now - sent))
                stateLock.lock()
                peerRecords[endpointId]?.rttMs = rtt
                peerRecords[endpointId]?.lastSeen = Date()
                stateLock.unlock()
                emitPeers()
            }
            return
        }
        Task { @MainActor [weak self] in
            self?.onControlMessage?(endpointId, command)
        }
    }

    private nonisolated func lookupPeerIp(peerId: String) -> String? {
        let ep = LanProtocol.endpointId(forPeerId: peerId)
        stateLock.lock()
        let ip = peerRecords[ep]?.ip
        stateLock.unlock()
        return ip
    }

    private nonisolated func peerName(for endpointId: String) -> String {
        stateLock.lock()
        let name = peerRecords[endpointId]?.name ?? "Dispositivo"
        stateLock.unlock()
        return name
    }

    private nonisolated func pruneStalePeers() {
        let now = Date()
        stateLock.lock()
        var removed = false
        for (ep, rec) in peerRecords {
            let connected = sessions[ep]?.isClosed == false
            if !connected && now.timeIntervalSince(rec.lastSeen) > 12.0 {
                peerRecords.removeValue(forKey: ep)
                removed = true
            }
        }
        stateLock.unlock()
        if removed { emitPeers() }
    }

    private nonisolated func buildPeerSnapshotList() -> [HandSharePeer] {
        stateLock.lock()
        let list = peerRecords.values.map { rec -> HandSharePeer in
            let connected = sessions[rec.endpointId]?.isClosed == false
            return HandSharePeer(
                endpointId: rec.endpointId,
                peerId: rec.peerId,
                name: rec.name,
                ip: rec.ip,
                tcpPort: rec.tcpPort,
                isDesktop: rec.isDesktop,
                osName: rec.osName,
                isConnected: connected,
                rttMs: rec.rttMs,
                lastSeen: rec.lastSeen
            )
        }.sorted { lhs, rhs in
            if lhs.isConnected != rhs.isConnected { return lhs.isConnected && !rhs.isConnected }
            return lhs.name.localizedCaseInsensitiveCompare(rhs.name) == .orderedAscending
        }
        stateLock.unlock()
        return list
    }

    private nonisolated func emitPeers() {
        let snapshot = buildPeerSnapshotList()
        Task { @MainActor [weak self] in
            self?.peers = snapshot
        }
    }

    private func updateLocalIPAddress() {
        let ip = Self.firstLocalIPv4()
        localIPAddress = ip
        if ip != nil {
            isWifiAvailable = true
        }
    }

    private nonisolated func broadcastAddresses() -> [String] {
        var result: [String] = []
        var ifaddr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddr) == 0, let first = ifaddr else { return result }
        defer { freeifaddrs(ifaddr) }

        var ptr: UnsafeMutablePointer<ifaddrs>? = first
        while let cur = ptr {
            let flags = Int32(cur.pointee.ifa_flags)
            let isUp = (flags & (IFF_UP | IFF_RUNNING)) == (IFF_UP | IFF_RUNNING)
            let isLoop = (flags & IFF_LOOPBACK) != 0
            if isUp && !isLoop,
               let sa = cur.pointee.ifa_addr, sa.pointee.sa_family == UInt8(AF_INET),
               let dst = cur.pointee.ifa_dstaddr, dst.pointee.sa_family == UInt8(AF_INET) {
                var sin = dst.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee }
                var buf = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
                if Darwin.inet_ntop(AF_INET, &sin.sin_addr, &buf, socklen_t(INET_ADDRSTRLEN)) != nil {
                    let bcast = String(cString: buf)
                    if !bcast.isEmpty && !result.contains(bcast) {
                        result.append(bcast)
                    }
                }
            }
            ptr = cur.pointee.ifa_next
        }
        return result
    }

    private nonisolated static func firstLocalIPv4() -> String? {
        var ifaddr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddr) == 0, let first = ifaddr else { return nil }
        defer { freeifaddrs(ifaddr) }

        var fallback: String?
        var ptr: UnsafeMutablePointer<ifaddrs>? = first
        while let cur = ptr {
            let flags = Int32(cur.pointee.ifa_flags)
            let isUp = (flags & (IFF_UP | IFF_RUNNING)) == (IFF_UP | IFF_RUNNING)
            let isLoop = (flags & IFF_LOOPBACK) != 0
            if isUp && !isLoop,
               let sa = cur.pointee.ifa_addr, sa.pointee.sa_family == UInt8(AF_INET) {
                let name = String(cString: cur.pointee.ifa_name)
                var sin = sa.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee }
                var buf = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
                if Darwin.inet_ntop(AF_INET, &sin.sin_addr, &buf, socklen_t(INET_ADDRSTRLEN)) != nil {
                    let ip = String(cString: buf)
                    if !ip.hasPrefix("169.254.") && !ip.hasPrefix("127.") {
                        if name == "en0" { return ip }
                        if fallback == nil { fallback = ip }
                    }
                }
            }
            ptr = cur.pointee.ifa_next
        }
        return fallback
    }
}
