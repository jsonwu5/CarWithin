import Foundation
#if canImport(OpenCfMotoCore)
import OpenCfMotoCore

/// Runs the OpenCfMoto session engine found in the 1.0.86 source lineage.
/// Match the synchronous encoder to the async media sockets, one reply per live 114.
final class EasyConnLegacyBridge: VideoFrameSource, @unchecked Sendable {
    private let condition = NSCondition()
    private let bitrate: Int
    private let localIP: String
    private let targetIP: String
    private let port: UInt16
    private let phone: TailingPhoneInfo
    private let captureSize: (width: Int, height: Int)?
    private let log: (String) -> Void
    private var link: EasyConnLink?
    private var eventTask: Task<Void, Never>?
    private var subscription: UUID?
    private var closed = false
    private var failure: Error?
    private let profile: BikeProfileID
    private var canvas: VideoCanvas?
    private var started = false
    // The dashboard can repeat 112 on 10921 while 10920 is awaiting a frame.
    // Keep each 114 and its waiter together so a reset cannot lose a pull, or
    // leave a spare encoder credit behind after a timeout.
    private typealias Reply = CheckedContinuation<EncodedFrame?, Never>
    private var pulls: [(id: UInt64, reply: Reply)] = []
    private var nextID: UInt64 = 0
    private var requireIDR = true
    private var submitted = 0
    private var sent = 0
    private var stateText = "未启动"

    init(localIP: String, targetIP: String, port: UInt16, phone: TailingPhoneInfo, profile: BikeProfileID = .legacy,
         bitrate: Int = 6_000_000, captureSize: (width: Int, height: Int)? = nil,
         log: @escaping (String) -> Void) {
        self.localIP = localIP; self.targetIP = targetIP; self.port = port
        self.phone = phone; self.profile = profile; self.log = log
        self.bitrate = bitrate; self.captureSize = captureSize
    }

    var mediaSize: PxcConnection.MediaSize {
        condition.lock(); defer { condition.unlock() }
        let size = canvas ?? .defaultLandscape
        return .init(width: size.width, height: size.height, fps: 30)
    }

    var needsKeyframe: Bool {
        condition.lock(); defer { condition.unlock() }
        return requireIDR
    }

    var hasWrittenVideo: Bool {
        condition.lock(); defer { condition.unlock() }
        return sent > 0
    }

    var diagnosticState: String {
        condition.lock(); defer { condition.unlock() }
        return "EasyConn legacy：状态=\(stateText)，画布=\(canvas.map { "\($0.width)×\($0.height)" } ?? "未收到")，开流=\(started)，待处理拉帧=\(pulls.count)，已交付帧=\(submitted)，已写入TCP=\(sent)，关键帧门=\(requireIDR)，关闭=\(closed)"
    }

    func start() throws {
        guard !targetIP.isEmpty, targetIP != localIP else {
            throw TailingError.protocolFailure("未找到有效的仪表地址")
        }
        let signer = try SecKeyHuidSigner()
        let interfaces = InterfaceAddresses.current().filter { $0.ipv4 == localIP }
        var options = LinkOptions()
        let address = localIP
        options.interfaceProvider = { InterfaceAddresses.current().filter { $0.ipv4 == address } }
        options.wifiInterfaceName = interfaces.first?.name
        options.timings.errorRearmInterval = nil
        options.timings.portScanRange = port...port
        options.encoderParameters = { [bitrate] _, _ in
            EncoderParameters(bitrate: bitrate, frameRate: 30, keyframeIntervalSeconds: 1,
                              forceBaseline: true, repeatLastFrameAfter: 0.35)
        }
        let initialCanvas = captureSize.map { size in
            VideoCanvas(width: size.width, height: size.height)
        }
        if let captureSize {
            options.captureCanvas = { requested in
                var canvas = requested
                canvas.width = captureSize.width
                canvas.height = captureSize.height
                return canvas
            }
        }
        let config = LinkConfiguration(profileOverride: profile, learnedCanvas: initialCanvas,
            phone: PhoneIdentity(phoneUUID: UUID().uuidString.lowercased(), phoneBrand: "Apple", phoneModel: phone.model,
                                 phoneOsVersion: "35", bluetoothName: "CarWithin"),
            localHost: localIP, dashHost: targetIP, maxReconnectAttempts: 0, framePullTimeout: 3)
        let network = SelectedNetwork(localIP: localIP, targetIP: targetIP, port: port)
        let engine = EasyConnLink(configuration: config, network: network, frameSource: self,
                                  signer: signer, gateway: targetIP, options: options)
        let sub = OpenCfMotoCore.Log.shared.subscribe { [weak self] line in
            self?.log("[EasyConn legacy] " + LogRedactor.redact(line.formatted()))
        }
        condition.lock()
        guard !closed else { condition.unlock(); OpenCfMotoCore.Log.shared.unsubscribe(sub); throw TailingError.closed }
        subscription = sub; link = engine
        eventTask = Task { [weak self] in
            for await event in engine.events {
                guard !Task.isCancelled else { break }
                self?.handle(event)
            }
        }
        log("[EasyConn legacy] 启动：本机=\(localIP)，仪表=\(targetIP):\(port)，控制/媒体=OpenCfMoto，profile=\(profile.rawValue)，\(bitrate)bps/30FPS/Baseline3.1")
        engine.start()
        let deadline = Date().addingTimeInterval(30)
        while !closed && failure == nil && (canvas == nil || !started) {
            if !condition.wait(until: deadline) {
                let detail = stateText
                condition.unlock()
                close()
                throw TailingError.timeout("EasyConn legacy 等待画布/开流，最后阶段：\(detail)")
            }
        }
        defer { condition.unlock() }
        try checkLocked()
    }

    private func handle(_ event: LinkEvent) {
        condition.lock()
        guard !closed else { condition.unlock(); return }
        var message: String?
        switch event {
        case .state(let state):
            stateText = state.description
            // The engine enters streaming on its first successful socket write.
            if case .streaming = state { sent = max(1, sent) }
            message = "[EasyConn 阶段] \(state.description)"
            if case .failed(let error) = state { failure = TailingError.protocolFailure(error.description) }
        case .canvas(let value): canvas = value
        case .mediaStarted: started = true
        case .stats(let stats):
            sent = stats.framesSent
            message = "[EasyConn 发送统计] 已写入TCP=\(stats.framesSent)帧 / \(stats.bytesSent)字节，关键帧=\(stats.keyframesSent)，空拉帧=\(stats.missedPulls)；TCP写入不等于仪表已显示"
        case .dashIdentified(let info):
            message = "[EasyConn 仪表] \(info.huName)，channel=\(info.channel)，profile=\(info.profile.rawValue)"
        default: break
        }
        condition.broadcast(); condition.unlock()
        if let message { log(message) }
    }

    func prepare(canvas next: VideoCanvas, parameters: EncoderParameters) {
        condition.lock()
        if let previous = canvas, previous.width != next.width || previous.height != next.height {
            failure = TailingError.protocolFailure("仪表会话内修改画布，请重新开启输出")
        }
        canvas = next
        condition.broadcast(); condition.unlock()
    }
    func resynchronize() {
        condition.lock()
        requireIDR = true
        condition.broadcast()
        condition.unlock()
    }

    func nextFrame(timeout: TimeInterval) async -> EncodedFrame? {
        await withCheckedContinuation { reply in
            condition.lock()
            guard !closed, failure == nil else {
                condition.unlock()
                reply.resume(returning: nil)
                return
            }
            nextID &+= 1
            let id = nextID
            pulls.append((id, reply))
            condition.broadcast()
            condition.unlock()
            DispatchQueue.global().asyncAfter(deadline: .now() + timeout) { [weak self] in
                self?.expirePull(id)
            }
        }
    }

    private func expirePull(_ id: UInt64) {
        condition.lock()
        guard let index = pulls.firstIndex(where: { $0.id == id }) else { condition.unlock(); return }
        let reply = pulls.remove(at: index).reply
        requireIDR = true
        condition.unlock()
        reply.resume(returning: nil)
    }

    func mediaStopped() {
        condition.lock()
        started = false
        requireIDR = true
        let pending = pulls
        pulls.removeAll()
        condition.broadcast()
        condition.unlock()
        for pull in pending { pull.reply.resume(returning: nil) }
    }

    // The single encoder consumes the pull only when a usable frame is ready.
    func waitForH264Request() throws {
        condition.lock(); defer { condition.unlock() }
        let deadline = Date().addingTimeInterval(10)
        while pulls.isEmpty && !closed && failure == nil {
            if !condition.wait(until: deadline) { throw TailingError.timeout("EasyConn legacy 未收到仪表114拉帧请求，阶段：\(stateText)") }
        }
        try checkLocked()
    }

    @discardableResult
    func sendH264(_ data: Data, keyframe: Bool) throws -> Bool {
        guard data.count > 4, data.count <= 8 * 1024 * 1024, data.prefix(4) == Data([0,0,0,1]) else {
            throw TailingError.protocolFailure("EasyConn H.264 Annex B 无效")
        }
        let idr = keyframe && OpenCfMotoCore.AnnexB.containsIDR(annexB: data)
        let delivery: (reply: Reply, refreshed: Bool)? = try condition.withLock {
            try checkLocked()
            // A 112 may race with VideoToolbox. Keep this pull for an IDR retry,
            // even when CarPlay is displaying a static page.
            guard !pulls.isEmpty, !requireIDR || idr else { return nil }
            let refreshed = requireIDR && submitted > 0
            requireIDR = false
            submitted += 1
            return (pulls.removeFirst().reply, refreshed)
        }
        guard let delivery else { return false }
        delivery.reply.resume(returning: EncodedFrame(accessUnit: data, isKeyframe: idr))
        if delivery.refreshed && profile == .motoplayLandscape {
            log("[EasyConn] 已向仪表拉帧请求交付新的关键帧")
        }
        return true
    }

    func checkHealth() throws {
        condition.lock(); defer { condition.unlock() }; try checkLocked()
    }
    private func checkLocked() throws {
        if let failure { throw failure }
        if closed { throw TailingError.closed }
    }
    func close() {
        condition.lock()
        guard !closed else { condition.unlock(); return }
        closed = true
        let engine = link; link = nil
        let task = eventTask; eventTask = nil
        let sub = subscription; subscription = nil
        condition.broadcast(); condition.unlock()
        mediaStopped()
        engine?.stop(); task?.cancel()
        if let sub { OpenCfMotoCore.Log.shared.unsubscribe(sub) }
        log("[EasyConn 恢复] 本轮连接已关闭，10920/10921/10922 监听已释放")
    }

    /// Preserve the user's exact destination/port; the engine's discovery retries cannot probe other hosts.
    private final class SelectedNetwork: NetworkProvider, @unchecked Sendable {
        let provider: POSIXNetworkProvider
        let targetIP: String
        let port: UInt16
        init(localIP: String, targetIP: String, port: UInt16) {
            self.targetIP = targetIP; self.port = port
            // Hotspot restarts can replace the interface while keeping the same IPv4.
            // Resolve the current interface for each socket, never retain its old index.
            provider = POSIXNetworkProvider(options: .init(bindHost: localIP,
                interfaceProvider: { InterfaceAddresses.current().filter { $0.ipv4 == localIP } }))
        }
        func listen(port: UInt16) async throws -> any StreamListener { try await provider.listen(port: port) }
        func connect(host: String, port: UInt16, timeout: TimeInterval) async throws -> any ByteStream {
            guard host == targetIP else { throw TransportError.failed("已固定用户指定仪表地址") }
            return try await provider.connect(host: host, port: self.port, timeout: timeout)
        }
    }
}
#endif
