import Metal
import Foundation
@_exported import CanopyNetwork

public enum VirtIODeviceKind: UInt32, Codable, Equatable {
    case network = 1
    case block = 2
    case gpu = 16
    case input = 18

    public var displayName: String {
        switch self {
        case .network:
            return "network"
        case .block:
            return "block"
        case .gpu:
            return "gpu"
        case .input:
            return "input"
        }
    }

    var lowFeatureBits: UInt32 {
        switch self {
        case .network:
            return (UInt32(1) << 5) | (UInt32(1) << 16)
        case .block:
            return (UInt32(1) << 6) | (UInt32(1) << 9) | (UInt32(1) << 13) | (UInt32(1) << 14)
        case .gpu, .input:
            return 0
        }
    }
}

public struct VirtIOBlockRequestTypeCount: Codable, Equatable {
    public let requestType: UInt32
    public let name: String
    public let count: Int
}

private struct VirtIOQueueState: Equatable {
    var size: UInt32 = 0
    var ready: Bool = false
    var descriptorAddress: UInt64 = 0
    var driverAddress: UInt64 = 0
    var deviceAddress: UInt64 = 0
    var lastAvailableIndex: UInt16 = 0
}

private struct VirtIODescriptor: Equatable {
    static let nextFlag: UInt16 = 1
    static let writeFlag: UInt16 = 2
    static let indirectFlag: UInt16 = 4

    let address: GuestAddress
    let length: UInt32
    let flags: UInt16
    let next: UInt16

    var hasNext: Bool {
        (flags & Self.nextFlag) != 0
    }

    var isDeviceWritable: Bool {
        (flags & Self.writeFlag) != 0
    }

    var isIndirect: Bool {
        (flags & Self.indirectFlag) != 0
    }
}

public struct VirtIOInputEvent: Sendable, Equatable {
    public let type: UInt16
    public let code: UInt16
    public let value: Int32

    public init(type: UInt16, code: UInt16, value: Int32) {
        self.type = type
        self.code = code
        self.value = value
    }
}

public enum VirtIOInputRole: Sendable, Equatable {
    case touchscreen
    case keyboard
}

public final class VirtualVirtIODevice: MMIODevice {
    public static let magicValue: UInt32 = 0x7472_6976
    public static let version: UInt32 = 2
    public static let vendorID: UInt32 = 0x4156_3634
    public static let usedBufferInterrupt: UInt32 = 1
    public static let configChangeInterrupt: UInt32 = 2
    public static let version1FeatureSelectorValue: UInt32 = 1

    public let name: String
    public let range: AddressRange
    public let kind: VirtIODeviceKind
    public let inputRole: VirtIOInputRole
    public let interruptLine: UInt32?
    public let blockSize: Int

    private let interruptController: InterruptController?
    private let deviceLock = NSRecursiveLock()
    private let gpuCompletionDispatchQueue = DispatchQueue(
        label: "arm64viz.virtio-gpu.completions"
    )
    private let memory: PhysicalMemory?
    private var selectedDeviceFeatures: UInt32 = 0
    private var selectedDriverFeatures: UInt32 = 0
    private var driverFeatures: [UInt32: UInt32] = [:]
    private var selectedQueue: UInt32 = 0
    private var selectedSharedMemoryRegion: UInt32 = 0
    private var queues: [UInt32: VirtIOQueueState] = [:]
    private var interruptStatus: UInt32 = 0
    private var status: UInt32 = 0
    private var configGeneration: UInt32 = 0
    private var configSpace: [UInt8]
    private let blockStorage: VirtIOBlockStorage?
    private var networkBackend: VirtIONetworkBackend?
    private var pendingReceiveFrames: [[UInt8]] = []
    private var networkHeaderLength = VirtualVirtIODevice.virtioNetHeaderLength
    private var inputConfigSelect: UInt8 = 0
    private var inputConfigSubselect: UInt8 = 0
    private let inputMaximumX: UInt32
    private let inputMaximumY: UInt32
    private var pendingInputEvents: [VirtIOInputEvent] = []
    private var pendingInputReadIndex = 0
    private var pendingTouchSamples = TouchMotionQueue()
    private var inputClockSnapshotNanoseconds: UInt64 = 0
    private var touchContactActive = false
    private var nextTouchTrackingID: Int32 = 0
    private let gpu: VirtIOGPUDevice?
    private final class GPUQueuedCommand {
        let token: UInt64
        let queue: UInt32
        let descriptorIndex: UInt16
        let responseDescriptors: [VirtIODescriptor]
        let queueState: VirtIOQueueState
        let request: [UInt8]
        let access: GPUResourceAccess
        var started = false
        var response: [UInt8]?

        init(token: UInt64, queue: UInt32, descriptorIndex: UInt16,
             responseDescriptors: [VirtIODescriptor], queueState: VirtIOQueueState,
             request: [UInt8]) {
            self.token = token
            self.queue = queue
            self.descriptorIndex = descriptorIndex
            self.responseDescriptors = responseDescriptors
            self.queueState = queueState
            self.request = request
            self.access = GPUResourceAccess.parse(request)
        }
    }

    private var gpuCommands: [GPUQueuedCommand] = []
    private var processingGPUCommands = false
    private var nextGPUCommandToken: UInt64 = 0

    private static let maximumInFlightGPUCommands = 3
    // Includes pending, executing, and completed-but-not-retired commands.
    static let maximumPendingGPUCommands = 32
    static let maximumPendingGPURequestBytes = 1_048_576

    public private(set) var lastNotifiedQueue: UInt32?
    public private(set) var completedBlockRequests: Int = 0
    public private(set) var completedBlockRequestTypes: [UInt32: Int] = [:]
    public private(set) var recentBlockRequestSummaries: [String] = []
    public private(set) var completedNetworkTransmits: Int = 0
    public private(set) var completedNetworkReceives: Int = 0
    public private(set) var inputSamplesReceived: Int = 0
    public private(set) var inputFramesGenerated: Int = 0
    public private(set) var inputEventsDelivered: Int = 0
    public private(set) var inputFramesDelivered: Int = 0
    private var inputDeliveryTimes = [(frame: Int, timestamp: UInt64)?](repeating: nil, count: 128)
    public private(set) var inputQueueStarvations: Int = 0
    public var onDisplayFrameCommitted: (@Sendable (UInt64) -> Void)?

    public var pendingInputEventCount: Int {
        withDeviceLock { max(0, pendingInputEvents.count - pendingInputReadIndex) }
    }

    public var deliveredInputFrameCount: Int {
        withDeviceLock { inputFramesDelivered }
    }

    // Runtime drains no more than this many samples, so an admitted gesture
    // cannot be rejected at the second queue. Two slots remain for termination.
    public var availableTouchSampleCapacity: Int {
        withDeviceLock { max(0, pendingTouchSamples.capacity - pendingTouchSamples.count - 2) }
    }

    public func inputFrameDeliveryTimestamp(for frame: Int) -> UInt64? {
        withDeviceLock {
            guard frame > 0,
                  let sample = inputDeliveryTimes[frame % inputDeliveryTimes.count],
                  sample.frame == frame else { return nil }
            return sample.timestamp
        }
    }

    public var generatedInputFrameCount: Int {
        withDeviceLock { inputFramesGenerated }
    }

    public var inputFrameDeliveryProgress: (delivered: Int, target: Int) {
        withDeviceLock {
            let pendingFrames = pendingInputEvents[pendingInputReadIndex...]
                .reduce(into: 0) { count, event in
                    if event.type == 0, event.code == 0 {
                        count += 1
                    }
                }
            return (
                delivered: inputFramesDelivered,
                target: inputFramesDelivered + pendingFrames + pendingTouchSamples.count
            )
        }
    }

    public var inputDiagnostics: String {
        withDeviceLock {
            guard kind == .input else {
                return ""
            }
            let role = inputRole == .touchscreen ? "touch" : "key"
            let ready = queues[0]?.ready == true ? 1 : 0
            return "\(role)=s\(inputSamplesReceived)/f\(inputFramesGenerated)" +
                "/d\(inputFramesDelivered):e\(inputEventsDelivered)" +
                "/p\(pendingInputEventCount):q\(ready):x\(inputQueueStarvations)"
        }
    }

    public init(
        name: String,
        kind: VirtIODeviceKind,
        base: GuestAddress,
        length: UInt64 = 0x1000,
        interruptLine: UInt32? = nil,
        interruptController: InterruptController? = nil,
        memory: PhysicalMemory? = nil,
        storageSize: Int = 0,
        blockStorage: VirtIOBlockStorage? = nil,
        blockSize: Int = 512,
        macAddress: [UInt8] = [0x02, 0x61, 0x72, 0x6d, 0x36, 0x34],
        inputRole: VirtIOInputRole = .touchscreen,
        inputMaximumX: UInt32 = 639,
        inputMaximumY: UInt32 = 479,
        displayWidth: Int = 480,
        displayHeight: Int = 800,
        virglFrameworkDirectory: String? = Bundle.main.privateFrameworksPath
    ) {
        precondition(length >= 0x200, "virtio-mmio device range must include config space")
        precondition(blockSize > 0)
        self.name = name
        self.kind = kind
        self.inputRole = inputRole
        self.inputMaximumX = inputMaximumX
        self.inputMaximumY = inputMaximumY
        self.range = AddressRange(start: base, length: length)
        self.interruptLine = interruptLine
        self.interruptController = interruptController
        self.memory = memory
        self.blockSize = blockSize
        self.gpu = kind == .gpu ? VirtIOGPUDevice(width: displayWidth, height: displayHeight,
            virglRenderer: NativeVirGLRenderer.discover(in: virglFrameworkDirectory)) : nil

        if kind == .block {
            let size = blockStorage?.count ?? max(storageSize, blockSize)
            precondition(size >= blockSize, "virtio block storage must contain at least one block")
            self.blockStorage = blockStorage ?? InMemoryVirtIOBlockStorage(count: size)
            self.configSpace = Self.blockConfig(storageSize: size, blockSize: blockSize)
        } else {
            self.blockStorage = nil
            self.configSpace = Self.configSpace(for: kind, macAddress: macAddress)
            if let gpu { Self.writeLE32(gpu.virglCapsetCount, into: &self.configSpace, at: 12) }
        }
    }

    public func attachNetworkBackend(_ backend: VirtIONetworkBackend?) {
        withDeviceLock {
            guard kind == .network else { return }
            if networkBackend !== backend { pendingReceiveFrames.removeAll() }
            networkBackend = backend
            let link: UInt8 = backend == nil ? 0 : 1
            if configSpace[6] != link {
                configSpace[6] = link
                configGeneration &+= 1
                if status & 4 != 0 { // DRIVER_OK
                    interruptStatus |= Self.configChangeInterrupt
                    updateInterruptLine()
                }
            }
            networkBackend?.onFramesAvailable = { [weak self] in
                self?.pumpNetworkReceiveQueue()
            }
        }
    }

    public func attachGraphicsAccelerator(
        _ accelerator: PineconeGraphicsAccelerator?
    ) {
        withDeviceLock {
            guard kind == .gpu else { return }
            gpu?.setGraphicsAccelerator(accelerator)
        }
    }

    public func injectNetworkReceiveFrame(_ frame: [UInt8]) {
        withDeviceLock {
            pendingReceiveFrames.append(frame)
            pumpNetworkReceiveQueue()
        }
    }

    public func pumpNetworkReceiveQueue() {
        withDeviceLock {
            guard kind == .network else {
                return
            }
            try? processNetworkReceiveQueue()
            updateInterruptLine()
        }
    }

    public func enqueueTouch(x: UInt32, y: UInt32, isDown: Bool) {
        enqueueTouches([TouchEvent(x: x, y: y, isDown: isDown)])
    }

    public func enqueueTouches(_ touches: [TouchEvent]) {
        guard !touches.isEmpty else { return }
        withDeviceLock {
        guard kind == .input, inputRole == .touchscreen else {
            return
        }
        for touch in touches {
            inputSamplesReceived += 1
            pendingTouchSamples.enqueue(touch)
        }
        if ((try? processInputEventQueue()) ?? 0) > 0 {
            interruptStatus |= Self.usedBufferInterrupt
            updateInterruptLine()
        }
        }
    }

    private func appendTouchFrameLocked(_ touch: TouchEvent) {
        let clampedX = Int32(clamping: min(touch.x, inputMaximumX))
        let clampedY = Int32(clamping: min(touch.y, inputMaximumY))
        let time = TouchTimestampWire.words(touch.timestampNanoseconds ?? DispatchTime.now().uptimeNanoseconds)
        pendingInputEvents.append(contentsOf: [
            VirtIOInputEvent(type: 4, code: TouchTimestampWire.lowCode, value: time.low),
            VirtIOInputEvent(type: 4, code: TouchTimestampWire.highCode, value: time.high)
        ])
        if touch.isDown {
            if !touchContactActive {
                let trackingID = nextTouchTrackingID
                nextTouchTrackingID = nextTouchTrackingID == Int32.max ? 0 : nextTouchTrackingID + 1
                pendingInputEvents.append(contentsOf: [
                    VirtIOInputEvent(type: 1, code: 330, value: 1),
                    VirtIOInputEvent(type: 3, code: 0, value: clampedX),
                    VirtIOInputEvent(type: 3, code: 1, value: clampedY),
                    VirtIOInputEvent(type: 3, code: 47, value: 0),
                    VirtIOInputEvent(type: 3, code: 57, value: trackingID),
                    VirtIOInputEvent(type: 3, code: 53, value: clampedX),
                    VirtIOInputEvent(type: 3, code: 54, value: clampedY),
                    VirtIOInputEvent(type: 0, code: 0, value: 0)
                ])
                inputFramesGenerated += 1
                touchContactActive = true
            } else {
                pendingInputEvents.append(contentsOf: [
                    VirtIOInputEvent(type: 3, code: 0, value: clampedX),
                    VirtIOInputEvent(type: 3, code: 1, value: clampedY),
                    VirtIOInputEvent(type: 3, code: 47, value: 0),
                    VirtIOInputEvent(type: 3, code: 53, value: clampedX),
                    VirtIOInputEvent(type: 3, code: 54, value: clampedY),
                    VirtIOInputEvent(type: 0, code: 0, value: 0)
                ])
                inputFramesGenerated += 1
            }
        } else if touchContactActive {
            pendingInputEvents.append(contentsOf: [
                VirtIOInputEvent(type: 1, code: 330, value: 0),
                VirtIOInputEvent(type: 3, code: 47, value: 0),
                VirtIOInputEvent(type: 3, code: 57, value: -1),
                VirtIOInputEvent(type: 0, code: 0, value: 0)
            ])
            inputFramesGenerated += 1
            touchContactActive = false
        }
    }

    public func enqueueKey(code: UInt16, value: Int32) {
        withDeviceLock {
        guard kind == .input, inputRole == .keyboard else {
            return
        }
        pendingInputEvents.append(contentsOf: [
            VirtIOInputEvent(type: 1, code: code, value: value),
            VirtIOInputEvent(type: 0, code: 0, value: 0)
        ])
        if ((try? processInputEventQueue()) ?? 0) > 0 {
            interruptStatus |= Self.usedBufferInterrupt
            updateInterruptLine()
        }
        }
    }

    public var storageBytes: [UInt8] {
        withDeviceLock {
            guard let blockStorage else {
                return []
            }
            return (try? blockStorage.snapshot()) ?? []
        }
    }

    public var storageByteCount: Int {
        withDeviceLock { blockStorage?.count ?? 0 }
    }

    public func flushStorage() throws {
        try withDeviceLock {
            guard kind == .block, let blockStorage else {
                throw VMError.deviceError("\(name) is not a block-capable virtio device")
            }
            try blockStorage.flush()
        }
    }

    public func displaySnapshot(afterGeneration previousGeneration: UInt64? = nil) -> VirtualFramebufferSnapshot? {
        guard kind == .gpu else { return nil }
        return gpu?.snapshot(afterGeneration: previousGeneration)
    }

    public func displayFrameMetadata(
        afterGeneration previousGeneration: UInt64? = nil
    ) -> VirtualFramebufferFrameMetadata? {
        guard kind == .gpu else { return nil }
        return gpu?.metadata(afterGeneration: previousGeneration)
    }

    public func withDisplayFrameBytes(
        afterGeneration previousGeneration: UInt64? = nil,
        _ body: (VirtualFramebufferFrameMetadata, UnsafeRawBufferPointer) -> Void
    ) -> VirtualFramebufferFrameMetadata? {
        guard kind == .gpu else { return nil }
        return gpu?.withFrameBytes(afterGeneration: previousGeneration, body)
    }

    /// Opt in before boot. Without a compatible renderer the CPU path remains available.
    public func enableMetalScanout(device: MTLDevice) {
        gpu?.enableMetalScanout(device: device)
    }

    public func displayMetalFrame(afterGeneration generation: UInt64? = nil) -> VirtualMetalFrame? {
        gpu?.metalFrame(afterGeneration: generation)
    }

    public func displayFrameLease(
        afterGeneration previousGeneration: UInt64? = nil
    ) -> VirtualFramebufferFrameLease? {
        guard kind == .gpu else { return nil }
        return gpu?.frameLease(afterGeneration: previousGeneration)
    }

    public var displayGeneration: UInt64? {
        guard kind == .gpu else { return nil }
        return gpu?.generation
    }

    public func displayBackingSnapshot(memory: PhysicalMemory) -> VirtualFramebufferSnapshot? {
        guard kind == .gpu else { return nil }
        return gpu?.backingSnapshot(memory: memory)
    }

    public func displayResourceDiagnostics(
        memory: PhysicalMemory
    ) -> VirtualGPUResourceDiagnosticsSnapshot? {
        guard kind == .gpu else { return nil }
        return gpu?.resourceDiagnostics(memory: memory)
    }

    public var displayDiagnostics: String {
        guard kind == .gpu else { return "" }
        return gpu?.diagnosticsSummary() ?? ""
    }

    public var displayPerformanceCounters: [String: Double] {
        guard kind == .gpu else { return [:] }
        return gpu?.performanceCounters() ?? [:]
    }

    public var blockRequestTypeCounts: [VirtIOBlockRequestTypeCount] {
        withDeviceLock {
            completedBlockRequestTypes
                .map {
                    VirtIOBlockRequestTypeCount(
                        requestType: $0.key,
                        name: Self.blockRequestTypeName($0.key),
                        count: $0.value
                    )
                }
                .sorted {
                    if $0.requestType == $1.requestType {
                        return $0.name < $1.name
                    }
                    return $0.requestType < $1.requestType
                }
        }
    }

    public static func blockRequestTypeName(_ requestType: UInt32) -> String {
        switch requestType {
        case 0:
            return "read"
        case 1:
            return "write"
        case 4:
            return "flush"
        case 11:
            return "discard"
        case 13:
            return "write_zeroes"
        default:
            return "unknown"
        }
    }

    public func replaceStorage(_ bytes: [UInt8], notifyConfigChange: Bool = true) throws {
        try withDeviceLock {
        guard kind == .block else {
            throw VMError.deviceError("\(name) is not a block-capable virtio device")
        }
        guard let blockStorage else {
            throw VMError.deviceError("\(name) has no block storage backend")
        }
        guard bytes.count <= blockStorage.count else {
            throw VMError.deviceError("\(name) storage image \(bytes.count) exceeds capacity \(blockStorage.count)")
        }

        try blockStorage.write(bytes, at: 0)
        try blockStorage.zero(at: bytes.count, count: blockStorage.count - bytes.count)
        configSpace = Self.blockConfig(storageSize: blockStorage.count, blockSize: blockSize)
        if notifyConfigChange {
            configGeneration &+= 1
            interruptStatus |= Self.configChangeInterrupt
            updateInterruptLine()
        }
        }
    }

    public func read(offset: UInt64, width: MMIOWidth) throws -> UInt64 {
        withDeviceLock {
        switch offset {
        case 0x000:
            return UInt64(Self.magicValue)
        case 0x004:
            return UInt64(Self.version)
        case 0x008:
            return UInt64(kind.rawValue)
        case 0x00c:
            return UInt64(Self.vendorID)
        case 0x010:
            return UInt64(deviceFeatures(for: selectedDeviceFeatures))
        case 0x034:
            return 256
        case 0x038:
            return UInt64(queueState().size)
        case 0x044:
            return queueState().ready ? 1 : 0
        case 0x060:
            return UInt64(interruptStatus)
        case 0x070:
            return UInt64(status)
        case 0x080:
            return UInt64(UInt32(queueState().descriptorAddress & 0xffff_ffff))
        case 0x084:
            return UInt64(UInt32(queueState().descriptorAddress >> 32))
        case 0x090:
            return UInt64(UInt32(queueState().driverAddress & 0xffff_ffff))
        case 0x094:
            return UInt64(UInt32(queueState().driverAddress >> 32))
        case 0x0a0:
            return UInt64(UInt32(queueState().deviceAddress & 0xffff_ffff))
        case 0x0a4:
            return UInt64(UInt32(queueState().deviceAddress >> 32))
        case 0x0ac:
            return UInt64(selectedSharedMemoryRegion)
        case 0x0b0, 0x0b4:
            // A 64-bit length of all ones means the selected region is absent.
            return UInt64(UInt32.max)
        case 0x0b8, 0x0bc:
            return 0
        case 0x0fc:
            return UInt64(configGeneration)
        case 0x100..<range.length:
            return readConfig(offset: offset - 0x100, width: width)
        default:
            return 0
        }
        }
    }

    public func write(offset: UInt64, width: MMIOWidth, value: UInt64) throws {
        try withDeviceLock {
        switch offset {
        case 0x014:
            selectedDeviceFeatures = UInt32(value & 0xffff_ffff)
        case 0x020:
            driverFeatures[selectedDriverFeatures] = UInt32(value & 0xffff_ffff)
            if kind == .network && selectedDriverFeatures == 1 {
                // Modern VirtIO always uses the 12-byte header, even for
                // IPv6 multicast and other packets the NAT ignores.
                networkHeaderLength = value & 1 != 0 ? 12 : Self.virtioNetHeaderLength
            }
        case 0x024:
            selectedDriverFeatures = UInt32(value & 0xffff_ffff)
        case 0x030:
            selectedQueue = UInt32(value & 0xffff)
        case 0x038:
            updateSelectedQueue { $0.size = UInt32(value & 0xffff) }
        case 0x044:
            let ready = (value & 1) != 0
            if ready {
                try registerSelectedQueueMemory()
            }
            updateSelectedQueue { $0.ready = ready }
        case 0x050:
            notify(queue: UInt32(value & 0xffff))
        case 0x064:
            interruptStatus &= ~UInt32(value & 0x3)
            updateInterruptLine()
        case 0x070:
            if value == 0 {
                resetNegotiationState()
            } else {
                status = UInt32(value & 0xff)
            }
        case 0x080:
            updateSelectedQueue { $0.descriptorAddress = ($0.descriptorAddress & 0xffff_ffff_0000_0000) | (value & 0xffff_ffff) }
        case 0x084:
            updateSelectedQueue { $0.descriptorAddress = ($0.descriptorAddress & 0x0000_0000_ffff_ffff) | ((value & 0xffff_ffff) << 32) }
        case 0x090:
            updateSelectedQueue { $0.driverAddress = ($0.driverAddress & 0xffff_ffff_0000_0000) | (value & 0xffff_ffff) }
        case 0x094:
            updateSelectedQueue { $0.driverAddress = ($0.driverAddress & 0x0000_0000_ffff_ffff) | ((value & 0xffff_ffff) << 32) }
        case 0x0a0:
            updateSelectedQueue { $0.deviceAddress = ($0.deviceAddress & 0xffff_ffff_0000_0000) | (value & 0xffff_ffff) }
        case 0x0a4:
            updateSelectedQueue { $0.deviceAddress = ($0.deviceAddress & 0x0000_0000_ffff_ffff) | ((value & 0xffff_ffff) << 32) }
        case 0x0ac:
            selectedSharedMemoryRegion = UInt32(value & 0xffff_ffff)
        case 0x100..<range.length where kind == .input:
            writeInputConfig(offset: offset - 0x100, width: width, value: value)
        case 0x100..<range.length where kind == .gpu:
            writeGPUConfig(offset: offset - 0x100, width: width, value: value)
        default:
            return
        }
        }
    }

    /// Implements the modern VirtIO PCI ISR capability's read-and-clear
    /// semantics as one device-locked operation.  Performing the status read
    /// and acknowledgement as separate MMIO operations leaves a window where
    /// another vCPU can publish a used buffer and have its interrupt erased by
    /// the stale acknowledgement.  A lost virtio-gpu completion leaves the
    /// kernel's display fence unsignaled and eventually wedges atomic commits.
    func consumePCIInterruptStatus() -> UInt32 {
        withDeviceLock {
            let consumed = interruptStatus
            interruptStatus = 0
            updateInterruptLine()
            return consumed
        }
    }

    public func reset() {
        withDeviceLock { resetNegotiationState() }
    }

    @inline(__always)
    private func withDeviceLock<T>(_ body: () throws -> T) rethrows -> T {
        deviceLock.lock()
        defer { deviceLock.unlock() }
        return try body()
    }

    private func resetNegotiationState() {
        selectedDeviceFeatures = 0
        selectedDriverFeatures = 0
        driverFeatures.removeAll()
        selectedQueue = 0
        selectedSharedMemoryRegion = 0
        queues.removeAll()
        interruptStatus = 0
        status = 0
        lastNotifiedQueue = nil
        completedBlockRequests = 0
        completedBlockRequestTypes.removeAll()
        recentBlockRequestSummaries.removeAll(keepingCapacity: true)
        completedNetworkTransmits = 0
        completedNetworkReceives = 0
        pendingReceiveFrames.removeAll()
        networkHeaderLength = Self.virtioNetHeaderLength
        inputConfigSelect = 0
        inputConfigSubselect = 0
        pendingInputEvents.removeAll(keepingCapacity: true)
        inputDeliveryTimes = .init(repeating: nil, count: inputDeliveryTimes.count)
        pendingInputReadIndex = 0
        pendingTouchSamples.removeAll()
        inputClockSnapshotNanoseconds = 0
        touchContactActive = false
        nextTouchTrackingID = 0
        gpuCommands.removeAll(keepingCapacity: true)
        gpu?.reset()
        updateInterruptLine()
    }

    private func notify(queue: UInt32) {
        lastNotifiedQueue = queue
        guard queues[queue]?.ready == true else {
            return
        }
        var shouldInterrupt = false
        if kind == .block {
            try? processBlockQueue(queue)
            shouldInterrupt = true
        } else if kind == .network {
            if queue == 1 {
                try? processNetworkTransmitQueue(queue)
                try? processNetworkReceiveQueue()
            } else if queue == 0 {
                try? processNetworkReceiveQueue()
            }
            shouldInterrupt = true
        } else if kind == .input, queue == 0 {
            shouldInterrupt = ((try? processInputEventQueue()) ?? 0) > 0
        } else if kind == .gpu,
                  queue == VirtIOGPUDevice.controlQueue || queue == VirtIOGPUDevice.cursorQueue {
            shouldInterrupt = ((try? processGPUQueue(queue)) ?? 0) > 0
        }
        if shouldInterrupt {
            interruptStatus |= Self.usedBufferInterrupt
            updateInterruptLine()
        }
    }

    private func processGPUQueue(_ queue: UInt32) throws -> Int {
        guard !processingGPUCommands,
              let state = queues[queue], state.ready, state.size > 0,
              let memory, let gpu else {
            return 0
        }
        processingGPUCommands = true
        defer { processingGPUCommands = false }
        let availableIndex = try readMemory16Acquire(memory, at: state.driverAddress + 2)
        let initialDisplayGeneration = gpu.generation
        defer {
            let finalDisplayGeneration = gpu.generation
            if finalDisplayGeneration != initialDisplayGeneration {
                onDisplayFrameCommitted?(finalDisplayGeneration)
            }
        }
        var completed = 0
        while true {
            var stagingError: Error?
            do {
                try stageGPUCommands(queue: queue, availableIndex: availableIndex, memory: memory)
            } catch {
                stagingError = error
            }
            var dispatched = false
            while let command = nextRunnableGPUCommand() {
                dispatched = true
                command.started = true
                var dispatch: VirtIOGPUDevice.DispatchResult = .unhandled
                if command.queue == VirtIOGPUDevice.controlQueue {
                    let token = command.token
                    dispatch = gpu.processDeferred(
                        request: command.request,
                        memory: memory,
                        completion: { [weak self] response in
                            self?.completeDeferredGPUCommand(commandToken: token, response: response)
                        }
                    )
                }
                switch dispatch {
                case .deferred:
                    continue
                case let .completed(response):
                    command.response = response
                case .unhandled:
                    command.response = gpu.process(request: command.request, memory: memory,
                                                   negotiatedFeatures: driverFeatures[0] ?? 0)
                }
            }
            completed += try retireGPUCommands(memory: memory)
            if let stagingError { throw stagingError }
            guard dispatched,
                  gpuCommands.count < Self.maximumPendingGPUCommands,
                  queues[queue]?.lastAvailableIndex != availableIndex else { break }
        }
        return completed
    }

    private func stageGPUCommands(
        queue: UInt32, availableIndex: UInt16, memory: PhysicalMemory
    ) throws {
        guard var state = queues[queue] else { return }
        while state.lastAvailableIndex != availableIndex,
              gpuCommands.count < Self.maximumPendingGPUCommands {
            let ringOffset = UInt64(4 + (UInt32(state.lastAvailableIndex) % state.size) * 2)
            let descriptorIndex = try readMemory16(memory, at: state.driverAddress + ringOffset)
            let descriptors = try descriptorChain(startingAt: descriptorIndex, queueState: state, memory: memory)
            let requestDescriptors = descriptors.filter { !$0.isDeviceWritable }
            let responseDescriptors = descriptors.filter(\.isDeviceWritable)
            guard !requestDescriptors.isEmpty else {
                throw VMError.deviceError("\(name) GPU command requires a readable request descriptor")
            }
            if queue == VirtIOGPUDevice.controlQueue, responseDescriptors.isEmpty {
                throw VMError.deviceError("\(name) GPU control command requires a writable response descriptor")
            }
            let requestLength = try requestDescriptors.reduce(0) { total, descriptor in
                let length = Int(descriptor.length)
                guard total <= Self.maximumPendingGPURequestBytes - length else {
                    throw VMError.deviceError("\(name) GPU control request is too large")
                }
                return total + length
            }
            // Count retained requests too: out-of-order completions must not
            // allow an unbounded backlog behind a slow fence.
            let retainedBytes = gpuCommands.reduce(0) { $0 + $1.request.count }
            guard requestLength <= Self.maximumPendingGPURequestBytes - retainedBytes else { break }
            var request = Array(repeating: UInt8(0), count: requestLength)
            try memory.copyOwnedDeviceBytes(
                from: requestDescriptors.map {
                    (address: $0.address, count: Int($0.length))
                },
                to: &request
            )
            nextGPUCommandToken &+= 1
            gpuCommands.append(GPUQueuedCommand(
                token: nextGPUCommandToken, queue: queue, descriptorIndex: descriptorIndex,
                responseDescriptors: responseDescriptors, queueState: state, request: request
            ))
            state.lastAvailableIndex &+= 1
            queues[queue] = state
        }
    }

    private func nextRunnableGPUCommand() -> GPUQueuedCommand? {
        let active = gpuCommands.filter { $0.started && $0.response == nil }
        guard active.count < Self.maximumInFlightGPUCommands else { return nil }
        for (index, command) in gpuCommands.enumerated() where !command.started {
            guard !active.contains(where: { command.access.conflicts(with: $0.access) }) else {
                continue
            }
            // Earlier blocked readers/writers still own their position in the
            // dependency graph. A later command must not overtake their hazards.
            guard !gpuCommands[..<index].contains(where: {
                !$0.started && command.access.conflicts(with: $0.access)
            }) else { continue }
            return command
        }
        return nil
    }

    private func retireGPUCommands(memory: PhysicalMemory) throws -> Int {
        var completed = 0
        var blockedQueues = Set<UInt32>()
        var index = 0
        while index < gpuCommands.count {
            let command = gpuCommands[index]
            guard !blockedQueues.contains(command.queue), let response = command.response else {
                blockedQueues.insert(command.queue)
                index += 1
                continue
            }
            // Linux signals earlier fences on a timeline when a later fence is
            // returned. Retire in queue order, even when execution finishes out
            // of order, and keep response bytes private until that retirement.
            var usedLength: UInt32 = 0
            if command.queue == VirtIOGPUDevice.controlQueue {
                let responseCapacity = command.responseDescriptors.reduce(0) { $0 + Int($1.length) }
                guard response.count <= responseCapacity else {
                    throw VMError.deviceError("\(name) GPU response descriptor is too small")
                }
                var responseOffset = 0
                for descriptor in command.responseDescriptors where responseOffset < response.count {
                    let count = min(Int(descriptor.length), response.count - responseOffset)
                    try memory.copyOwnedDeviceBytes(
                        from: response,
                        sourceOffset: responseOffset,
                        count: count,
                        to: descriptor.address
                    )
                    responseOffset += count
                }
                usedLength = UInt32(response.count)
            }
            try publishUsedElement(
                descriptorIndex: command.descriptorIndex,
                usedLength: usedLength,
                queueState: command.queueState,
                memory: memory
            )
            gpuCommands.remove(at: index)
            completed += 1
            interruptStatus |= Self.usedBufferInterrupt
            updateInterruptLine()
        }
        return completed
    }

    private func completeDeferredGPUCommand(
        commandToken: UInt64,
        response: [UInt8]
    ) {
        // Reset holds deviceLock while draining every GPU reservation. Metal
        // may deliver callbacks serially, so this callback must not wait for
        // that lock and prevent the next callback from releasing its reservation.
        // Recursive try-lock preserves synchronous inline/uncontended retirement.
        guard deviceLock.try() else {
            gpuCompletionDispatchQueue.async { [self] in
                withDeviceLock {
                    completeDeferredGPUCommandLocked(commandToken: commandToken, response: response)
                }
            }
            return
        }
        defer { deviceLock.unlock() }
        completeDeferredGPUCommandLocked(commandToken: commandToken, response: response)
    }

    private func completeDeferredGPUCommandLocked(
        commandToken: UInt64,
        response: [UInt8]
    ) {
        // Tokens are not reused on reset; stale accelerator callbacks cannot
        // publish into the new queue or release its resource reservations.
        guard let command = gpuCommands.first(where: { $0.token == commandToken }),
              command.started, command.response == nil, let memory else {
            return
        }
        command.response = response
        do {
            _ = try retireGPUCommands(memory: memory)
            _ = try processGPUQueue(VirtIOGPUDevice.controlQueue)
            _ = try processGPUQueue(VirtIOGPUDevice.cursorQueue)
        } catch {
            interruptStatus |= Self.usedBufferInterrupt
            updateInterruptLine()
        }
    }

    private func processInputEventQueue() throws -> Int {
        stageNextTouchFrame()
        guard pendingInputReadIndex < pendingInputEvents.count else {
            return 0
        }
        guard var state = queues[0], state.ready, state.size > 0 else {
            inputQueueStarvations += 1
            return 0
        }
        guard let memory else {
            return 0
        }
        let availableIndex = try readMemory16Acquire(memory, at: state.driverAddress + 2)
        if state.lastAvailableIndex == availableIndex {
            inputQueueStarvations += 1
        }
        var delivered = 0
        while state.lastAvailableIndex != availableIndex,
              pendingInputReadIndex < pendingInputEvents.count {
            let ringOffset = UInt64(4 + (UInt32(state.lastAvailableIndex) % state.size) * 2)
            let descriptorIndex = try readMemory16(memory, at: state.driverAddress + ringOffset)
            let descriptors = try descriptorChain(startingAt: descriptorIndex, queueState: state, memory: memory)
            guard let target = descriptors.first(where: { $0.isDeviceWritable && $0.length >= 8 }) else {
                throw VMError.deviceError("\(name) input event queue requires an 8-byte writable descriptor")
            }
            let event = pendingInputEvents[pendingInputReadIndex]
            pendingInputReadIndex += 1
            var eventBytes = [UInt8](repeating: 0, count: 8)
            eventBytes[0] = UInt8(truncatingIfNeeded: event.type)
            eventBytes[1] = UInt8(truncatingIfNeeded: event.type >> 8)
            eventBytes[2] = UInt8(truncatingIfNeeded: event.code)
            eventBytes[3] = UInt8(truncatingIfNeeded: event.code >> 8)
            let eventValue = UInt32(bitPattern: event.value)
            eventBytes[4] = UInt8(truncatingIfNeeded: eventValue)
            eventBytes[5] = UInt8(truncatingIfNeeded: eventValue >> 8)
            eventBytes[6] = UInt8(truncatingIfNeeded: eventValue >> 16)
            eventBytes[7] = UInt8(truncatingIfNeeded: eventValue >> 24)
            try memory.copyOwnedDeviceBytes(
                from: eventBytes,
                sourceOffset: 0,
                count: eventBytes.count,
                to: target.address
            )
            try publishUsedElement(
                descriptorIndex: descriptorIndex,
                usedLength: 8,
                queueState: state,
                memory: memory
            )
            state.lastAvailableIndex &+= 1
            delivered += 1
            inputEventsDelivered += 1
            if event.type == 0, event.code == 0 {
                inputFramesDelivered += 1
                inputDeliveryTimes[inputFramesDelivered % inputDeliveryTimes.count] = (
                    inputFramesDelivered, DispatchTime.now().uptimeNanoseconds
                )
            }
            stageNextTouchFrame()
        }
        queues[0] = state
        compactPendingInputEvents()
        return delivered
    }

    private func stageNextTouchFrame() {
        guard kind == .input, inputRole == .touchscreen,
              pendingInputReadIndex == pendingInputEvents.count else { return }
        compactPendingInputEvents()
        if let touch = pendingTouchSamples.popFirst() {
            appendTouchFrameLocked(touch)
        }
    }

    private func compactPendingInputEvents() {
        guard pendingInputReadIndex > 0 else {
            return
        }
        if pendingInputReadIndex == pendingInputEvents.count {
            pendingInputEvents.removeAll(keepingCapacity: true)
            pendingInputReadIndex = 0
            return
        }
        guard pendingInputReadIndex >= 256,
              pendingInputReadIndex * 2 >= pendingInputEvents.count else {
            return
        }
        pendingInputEvents.removeFirst(pendingInputReadIndex)
        pendingInputReadIndex = 0
    }

    private func processNetworkTransmitQueue(_ queue: UInt32) throws {
        guard var state = queues[queue], state.ready, state.size > 0 else {
            return
        }
        guard let memory else {
            return
        }

        let availableIndex = try readMemory16Acquire(memory, at: state.driverAddress + 2)
        while state.lastAvailableIndex != availableIndex {
            let ringOffset = UInt64(4 + (UInt32(state.lastAvailableIndex) % state.size) * 2)
            let descriptorIndex = try readMemory16(memory, at: state.driverAddress + ringOffset)
            let frame = try readNetworkTransmitFrame(
                descriptorIndex: descriptorIndex,
                queueState: state,
                memory: memory
            )
            networkBackend?.transmit(frame: frame)
            try publishUsedElement(
                descriptorIndex: descriptorIndex,
                usedLength: UInt32(frame.count + networkHeaderLength),
                queueState: state,
                memory: memory
            )
            state.lastAvailableIndex &+= 1
            completedNetworkTransmits += 1
        }

        queues[queue] = state
    }

    private func processNetworkReceiveQueue() throws {
        guard var state = queues[0], state.ready, state.size > 0 else {
            return
        }
        guard let memory else {
            return
        }

        var frames = pendingReceiveFrames
        pendingReceiveFrames.removeAll(keepingCapacity: true)
        while let backendFrame = networkBackend?.receive() {
            frames.append(backendFrame)
        }
        guard !frames.isEmpty else {
            queues[0] = state
            return
        }

        var availableIndex = try readMemory16Acquire(memory, at: state.driverAddress + 2)
        while state.lastAvailableIndex != availableIndex, !frames.isEmpty {
            let frame = frames.removeFirst()
            let ringOffset = UInt64(4 + (UInt32(state.lastAvailableIndex) % state.size) * 2)
            let descriptorIndex = try readMemory16(memory, at: state.driverAddress + ringOffset)
            let usedLength = try writeNetworkReceiveFrame(
                frame,
                descriptorIndex: descriptorIndex,
                queueState: state,
                memory: memory
            )
            try publishUsedElement(
                descriptorIndex: descriptorIndex,
                usedLength: usedLength,
                queueState: state,
                memory: memory
            )
            state.lastAvailableIndex &+= 1
            completedNetworkReceives += 1
            interruptStatus |= Self.usedBufferInterrupt
            availableIndex = try readMemory16Acquire(memory, at: state.driverAddress + 2)
        }

        pendingReceiveFrames.insert(contentsOf: frames, at: 0)
        queues[0] = state
    }

    private static let virtioNetHeaderLength = 10

    private func readNetworkTransmitFrame(
        descriptorIndex: UInt16,
        queueState: VirtIOQueueState,
        memory: PhysicalMemory
    ) throws -> [UInt8] {
        let descriptors = try descriptorChain(startingAt: descriptorIndex, queueState: queueState, memory: memory)
        let byteCount = descriptors.reduce(0) { partialResult, descriptor in
            partialResult + (descriptor.isDeviceWritable ? 0 : Int(descriptor.length))
        }
        var bytes = Array(repeating: UInt8(0), count: byteCount)
        var copied = 0
        for descriptor in descriptors {
            guard !descriptor.isDeviceWritable else {
                continue
            }
            let count = Int(descriptor.length)
            try memory.copyOwnedDeviceBytes(
                from: descriptor.address,
                count: count,
                to: &bytes,
                destinationOffset: copied
            )
            copied += count
        }
        guard bytes.count >= Self.virtioNetHeaderLength else {
            return []
        }
        if (driverFeatures[1] ?? 0) & 1 != 0 {
            return Array(bytes.dropFirst(12))
        }
        let frame = Array(bytes.dropFirst(Self.virtioNetHeaderLength))
        if frame.count >= 16,
           !Self.isSupportedEtherType(frame, at: 12),
           Self.isSupportedEtherType(frame, at: 14) {
            networkHeaderLength = 12
            return Array(bytes.dropFirst(networkHeaderLength))
        }
        networkHeaderLength = Self.virtioNetHeaderLength
        return frame
    }

    private func writeNetworkReceiveFrame(
        _ frame: [UInt8],
        descriptorIndex: UInt16,
        queueState: VirtIOQueueState,
        memory: PhysicalMemory
    ) throws -> UInt32 {
        let descriptors = try descriptorChain(startingAt: descriptorIndex, queueState: queueState, memory: memory)
        var packet = Array(repeating: UInt8(0), count: networkHeaderLength)
        if networkHeaderLength == 12 {
            packet[10] = 1
        }
        packet.append(contentsOf: frame)
        var copied = 0
        for descriptor in descriptors {
            guard descriptor.isDeviceWritable else {
                continue
            }
            let remaining = packet.count - copied
            guard remaining > 0 else {
                break
            }
            let count = min(Int(descriptor.length), remaining)
            try memory.copyOwnedDeviceBytes(
                from: packet,
                sourceOffset: copied,
                count: count,
                to: descriptor.address
            )
            copied += count
        }
        return UInt32(copied)
    }

    private static func isSupportedEtherType(_ bytes: [UInt8], at offset: Int) -> Bool {
        guard bytes.count > offset + 1 else {
            return false
        }
        let etherType = UInt16(bytes[offset]) << 8 | UInt16(bytes[offset + 1])
        return etherType == 0x0800 || etherType == 0x0806 || etherType == 0x86dd
    }

    private func processBlockQueue(_ queue: UInt32) throws {
        guard var state = queues[queue], state.ready, state.size > 0 else {
            return
        }
        guard kind == .block, let memory else {
            return
        }

        let availableIndex = try readMemory16Acquire(memory, at: state.driverAddress + 2)
        while state.lastAvailableIndex != availableIndex {
            let ringOffset = UInt64(4 + (UInt32(state.lastAvailableIndex) % state.size) * 2)
            let descriptorIndex = try readMemory16(memory, at: state.driverAddress + ringOffset)
            let usedLength = try processBlockRequest(
                descriptorIndex: descriptorIndex,
                queueState: state,
                memory: memory
            )
            try publishUsedElement(
                descriptorIndex: descriptorIndex,
                usedLength: usedLength,
                queueState: state,
                memory: memory
            )
            state.lastAvailableIndex &+= 1
            completedBlockRequests += 1
        }

        queues[queue] = state
    }

    private func processBlockRequest(
        descriptorIndex: UInt16,
        queueState: VirtIOQueueState,
        memory: PhysicalMemory
    ) throws -> UInt32 {
        guard let blockStorage else {
            throw VMError.deviceError("\(name) has no block storage backend")
        }
        let descriptors = try descriptorChain(startingAt: descriptorIndex, queueState: queueState, memory: memory)
        guard descriptors.count >= 2 else {
            try writeStatus(1, descriptors: descriptors, memory: memory)
            return 1
        }

        guard descriptors[0].length >= 16 else {
            try writeStatus(1, descriptors: descriptors, memory: memory)
            return 1
        }

        var requestHeader = [UInt8](repeating: 0, count: 16)
        try memory.copyOwnedDeviceBytes(
            from: descriptors[0].address,
            count: requestHeader.count,
            to: &requestHeader,
            destinationOffset: 0
        )
        let requestType = UInt32(littleEndianBytes: requestHeader[0..<4])
        let sector = UInt64(littleEndianBytes: requestHeader[8..<16])
        let dataDescriptors = descriptors.dropFirst().dropLast()
        let dataLength = dataDescriptors.reduce(0) { $0 + Int($1.length) }

        switch requestType {
        case 0:
            guard let diskOffset = blockOffset(
                forSector: sector,
                byteCount: dataLength,
                storageByteCount: blockStorage.count
            ) else {
                try writeStatus(1, descriptors: descriptors, memory: memory)
                recordBlockRequest(type: requestType, sector: sector, payloadLength: dataLength, status: 1)
                return 1
            }
            var guestBuffers: [UnsafeMutableRawBufferPointer] = []
            guestBuffers.reserveCapacity(dataDescriptors.count)
            for descriptor in dataDescriptors {
                guard descriptor.isDeviceWritable else {
                    try writeStatus(1, descriptors: descriptors, memory: memory)
                    recordBlockRequest(type: requestType, sector: sector, payloadLength: dataLength, status: 1)
                    return 1
                }
                let count = Int(descriptor.length)
                guard count > 0 else { continue }
                guestBuffers.append(
                    try memory.ownedDeviceBuffer(
                        at: descriptor.address,
                        count: count
                    )
                )
            }
            try blockStorage.read(into: guestBuffers, at: diskOffset)
            for descriptor in dataDescriptors where descriptor.length > 0 {
                try memory.publishOwnedDeviceWrite(
                    at: descriptor.address,
                    count: Int(descriptor.length)
                )
            }
            try writeStatus(0, descriptors: descriptors, memory: memory)
            recordBlockRequest(type: requestType, sector: sector, payloadLength: dataLength, status: 0)
            return UInt32(dataLength + 1)
        case 1:
            guard let diskOffset = blockOffset(
                forSector: sector,
                byteCount: dataLength,
                storageByteCount: blockStorage.count
            ) else {
                try writeStatus(1, descriptors: descriptors, memory: memory)
                recordBlockRequest(type: requestType, sector: sector, payloadLength: dataLength, status: 1)
                return 1
            }
            var guestBuffers: [UnsafeRawBufferPointer] = []
            guestBuffers.reserveCapacity(dataDescriptors.count)
            for descriptor in dataDescriptors {
                guard !descriptor.isDeviceWritable else {
                    try writeStatus(1, descriptors: descriptors, memory: memory)
                    recordBlockRequest(type: requestType, sector: sector, payloadLength: dataLength, status: 1)
                    return 1
                }
                let count = Int(descriptor.length)
                guard count > 0 else { continue }
                guestBuffers.append(
                    UnsafeRawBufferPointer(
                        try memory.ownedDeviceBuffer(
                            at: descriptor.address,
                            count: count
                        )
                    )
                )
            }
            try blockStorage.write(from: guestBuffers, at: diskOffset)
            try writeStatus(0, descriptors: descriptors, memory: memory)
            recordBlockRequest(type: requestType, sector: sector, payloadLength: dataLength, status: 0)
            return 1
        case 4:
            try blockStorage.flush()
            try writeStatus(0, descriptors: descriptors, memory: memory)
            recordBlockRequest(type: requestType, sector: sector, payloadLength: dataLength, status: 0)
            return 1
        case 11, 13:
            let ranges = try readDiscardOrWriteZeroRanges(dataDescriptors, memory: memory)
            guard !ranges.isEmpty else {
                try writeStatus(1, descriptors: descriptors, memory: memory)
                recordBlockRequest(type: requestType, sector: sector, payloadLength: dataLength, status: 1)
                return 1
            }

            for range in ranges {
                guard let offset = blockOffset(
                    forSector: range.sector,
                    sectorCount: UInt64(range.sectorCount),
                    storageByteCount: blockStorage.count
                ) else {
                    try writeStatus(1, descriptors: descriptors, memory: memory)
                    recordBlockRequest(type: requestType, sector: sector, payloadLength: dataLength, status: 1)
                    return 1
                }
                try blockStorage.zero(at: offset.byteOffset, count: offset.byteCount)
            }

            try writeStatus(0, descriptors: descriptors, memory: memory)
            let detail = ranges.map { "\($0.sector)+\($0.sectorCount)" }.joined(separator: ",")
            recordBlockRequest(type: requestType, sector: sector, payloadLength: dataLength, status: 0, detail: detail)
            return 1
        default:
            try writeStatus(2, descriptors: descriptors, memory: memory)
            recordBlockRequest(type: requestType, sector: sector, payloadLength: dataLength, status: 2)
            return 1
        }
    }

    private struct BlockRange {
        let sector: UInt64
        let sectorCount: UInt32
        let flags: UInt32
    }

    private func readDiscardOrWriteZeroRanges(
        _ descriptors: ArraySlice<VirtIODescriptor>,
        memory: PhysicalMemory
    ) throws -> [BlockRange] {
        let payloadLength = descriptors.reduce(0) { partialResult, descriptor in
            partialResult + Int(descriptor.length)
        }
        var payload = Array(repeating: UInt8(0), count: payloadLength)
        var copied = 0
        for descriptor in descriptors {
            guard !descriptor.isDeviceWritable else {
                return []
            }
            let count = Int(descriptor.length)
            try memory.copyOwnedDeviceBytes(
                from: descriptor.address,
                count: count,
                to: &payload,
                destinationOffset: copied
            )
            copied += count
        }
        guard !payload.isEmpty, payload.count % 16 == 0 else {
            return []
        }

        var ranges: [BlockRange] = []
        ranges.reserveCapacity(payload.count / 16)
        var offset = 0
        while offset < payload.count {
            let sector = UInt64(littleEndianBytes: payload[offset..<(offset + 8)])
            let sectorCount = UInt32(littleEndianBytes: payload[(offset + 8)..<(offset + 12)])
            let flags = UInt32(littleEndianBytes: payload[(offset + 12)..<(offset + 16)])
            ranges.append(BlockRange(sector: sector, sectorCount: sectorCount, flags: flags))
            offset += 16
        }
        return ranges
    }

    private func blockOffset(
        forSector sector: UInt64,
        byteCount: Int,
        storageByteCount: Int
    ) -> Int? {
        guard byteCount >= 0 else {
            return nil
        }
        guard sector <= UInt64(Int.max / blockSize) else {
            return nil
        }
        let offset = Int(sector) * blockSize
        guard offset <= storageByteCount, byteCount <= storageByteCount - offset else {
            return nil
        }
        return offset
    }

    private func blockOffset(
        forSector sector: UInt64,
        sectorCount: UInt64,
        storageByteCount: Int
    ) -> (byteOffset: Int, byteCount: Int)? {
        guard sector <= UInt64(Int.max / blockSize),
              sectorCount <= UInt64(Int.max / blockSize) else {
            return nil
        }
        let offset = Int(sector) * blockSize
        let byteCount = Int(sectorCount) * blockSize
        guard offset <= storageByteCount, byteCount <= storageByteCount - offset else {
            return nil
        }
        return (offset, byteCount)
    }

    private func recordBlockRequest(
        type requestType: UInt32,
        sector: UInt64,
        payloadLength: Int,
        status: UInt8,
        detail: String? = nil
    ) {
        completedBlockRequestTypes[requestType, default: 0] += 1
#if DEBUG
        var summary = "type=\(Self.blockRequestTypeName(requestType))(\(requestType)) sector=\(sector) payload=\(payloadLength) status=\(status)"
        if let detail, !detail.isEmpty {
            summary += " ranges=\(detail)"
        }
        recentBlockRequestSummaries.append(summary)
        if recentBlockRequestSummaries.count > 24 {
            recentBlockRequestSummaries.removeFirst(recentBlockRequestSummaries.count - 24)
        }
#endif
    }

    private func descriptorChain(
        startingAt descriptorIndex: UInt16,
        queueState: VirtIOQueueState,
        memory: PhysicalMemory
    ) throws -> [VirtIODescriptor] {
        var descriptors: [VirtIODescriptor] = []
        var current = descriptorIndex
        var visited: Set<UInt16> = []

        while true {
            guard current < queueState.size, visited.insert(current).inserted else {
                throw VMError.deviceError("\(name) invalid virtqueue descriptor chain")
            }

            let descriptor = try readDescriptor(at: queueState.descriptorAddress + UInt64(current) * 16, memory: memory)
            if descriptor.isIndirect {
                return try indirectDescriptorChain(descriptor, memory: memory)
            }

            descriptors.append(descriptor)
            if !descriptor.hasNext {
                return descriptors
            }
            current = descriptor.next
        }
    }

    private func indirectDescriptorChain(_ descriptor: VirtIODescriptor, memory: PhysicalMemory) throws -> [VirtIODescriptor] {
        guard descriptor.length >= 16 else {
            throw VMError.deviceError("\(name) invalid indirect descriptor table")
        }
        try memory.registerDeviceSharedRange(
            at: descriptor.address,
            count: Int(descriptor.length)
        )
        let tableCount = Int(descriptor.length / 16)
        var descriptors: [VirtIODescriptor] = []
        var current: UInt16 = 0
        var visited: Set<UInt16> = []

        while true {
            guard Int(current) < tableCount, visited.insert(current).inserted else {
                throw VMError.deviceError("\(name) invalid indirect descriptor chain")
            }
            let entry = try readDescriptor(at: descriptor.address + UInt64(current) * 16, memory: memory)
            guard !entry.isIndirect else {
                throw VMError.deviceError("\(name) nested indirect descriptors are unsupported")
            }
            descriptors.append(entry)
            if !entry.hasNext {
                return descriptors
            }
            current = entry.next
        }
    }

    private func readDescriptor(at address: GuestAddress, memory: PhysicalMemory) throws -> VirtIODescriptor {
        VirtIODescriptor(
            address: try readMemory64(memory, at: address),
            length: try readMemory32(memory, at: address + 8),
            flags: try readMemory16(memory, at: address + 12),
            next: try readMemory16(memory, at: address + 14)
        )
    }

    private func writeStatus(_ status: UInt8, descriptors: [VirtIODescriptor], memory: PhysicalMemory) throws {
        guard let statusDescriptor = descriptors.last, statusDescriptor.isDeviceWritable, statusDescriptor.length > 0 else {
            return
        }
        let statusBytes = [status]
        try memory.copyOwnedDeviceBytes(
            from: statusBytes,
            sourceOffset: 0,
            count: statusBytes.count,
            to: statusDescriptor.address
        )
    }

    private func publishUsedElement(
        descriptorIndex: UInt16,
        usedLength: UInt32,
        queueState: VirtIOQueueState,
        memory: PhysicalMemory
    ) throws {
        let usedIndex = try readMemory16(memory, at: queueState.deviceAddress + 2)
        let ringSlot = UInt64(4 + (UInt32(usedIndex) % queueState.size) * 8)
        try writeMemory32(UInt32(descriptorIndex), at: queueState.deviceAddress + ringSlot, memory: memory)
        try writeMemory32(usedLength, at: queueState.deviceAddress + ringSlot + 4, memory: memory)
        try writeMemory16Release(
            usedIndex &+ 1,
            at: queueState.deviceAddress + 2,
            memory: memory
        )
    }

    private func updateInterruptLine() {
        guard let interruptLine, let interruptController else {
            return
        }
        if interruptStatus != 0 {
            interruptController.raise(line: interruptLine)
        } else {
            interruptController.clear(line: interruptLine)
        }
    }

    private func queueState() -> VirtIOQueueState {
        queues[selectedQueue] ?? VirtIOQueueState()
    }

    private func updateSelectedQueue(_ update: (inout VirtIOQueueState) -> Void) {
        var state = queueState()
        update(&state)
        queues[selectedQueue] = state
    }

    private func registerSelectedQueueMemory() throws {
        guard let memory else {
            throw VMError.deviceError("\(name) has no guest memory")
        }
        let state = queueState()
        guard state.size > 0,
              state.descriptorAddress != 0,
              state.driverAddress != 0,
              state.deviceAddress != 0 else {
            throw VMError.deviceError("\(name) queue \(selectedQueue) is incomplete")
        }

        let queueSize = UInt64(state.size)
        let descriptorBytes = queueSize.multipliedReportingOverflow(by: 16)
        let availableBytes = queueSize.multipliedReportingOverflow(by: 2)
        let usedBytes = queueSize.multipliedReportingOverflow(by: 8)
        guard !descriptorBytes.overflow,
              !availableBytes.overflow,
              !usedBytes.overflow,
              availableBytes.partialValue <= UInt64(Int.max - 6),
              usedBytes.partialValue <= UInt64(Int.max - 6),
              descriptorBytes.partialValue <= UInt64(Int.max) else {
            throw VMError.deviceError("\(name) queue \(selectedQueue) size overflows")
        }

        try memory.registerDeviceSharedRange(
            at: state.descriptorAddress,
            count: Int(descriptorBytes.partialValue)
        )
        try memory.registerDeviceSharedRange(
            at: state.driverAddress,
            count: Int(availableBytes.partialValue) + 6
        )
        try memory.registerDeviceSharedRange(
            at: state.deviceAddress,
            count: Int(usedBytes.partialValue) + 6
        )
    }

    private func deviceFeatures(for selector: UInt32) -> UInt32 {
        switch selector {
        case 0:
            return kind.lowFeatureBits | (gpu?.supportsVirGL == true ? 1 : 0)
        case 1:
            return Self.version1FeatureSelectorValue
        default:
            return 0
        }
    }

    private func readConfig(offset: UInt64, width: MMIOWidth) -> UInt64 {
        if kind == .input {
            return readInputConfig(offset: offset, width: width)
        }
        guard offset <= UInt64(Int.max) else {
            return 0
        }
        let start = Int(offset)
        var value: UInt64 = 0
        for byteIndex in 0..<width.rawValue {
            let index = start + byteIndex
            guard index < configSpace.count else {
                break
            }
            value |= UInt64(configSpace[index]) << UInt64(byteIndex * 8)
        }
        return value
    }

    private func writeInputConfig(offset: UInt64, width: MMIOWidth, value: UInt64) {
        for byteIndex in 0..<width.rawValue {
            let byteOffset = offset + UInt64(byteIndex)
            let byte = UInt8((value >> UInt64(byteIndex * 8)) & 0xff)
            if byteOffset == 0 {
                inputConfigSelect = byte
            } else if byteOffset == 1 {
                inputConfigSubselect = byte
                if inputConfigSelect == TouchTimestampWire.configSelect {
                    inputClockSnapshotNanoseconds = DispatchTime.now().uptimeNanoseconds
                }
            }
        }
    }

    private func writeGPUConfig(offset: UInt64, width: MMIOWidth, value: UInt64) {
        // events_clear is the only writable field in virtio_gpu_config.
        guard offset < 8, offset + UInt64(width.rawValue) > 4 else { return }
        var clearMask: UInt32 = 0
        for byteIndex in 0..<width.rawValue {
            let fieldOffset = Int(offset) + byteIndex
            guard (4..<8).contains(fieldOffset) else { continue }
            clearMask |= UInt32((value >> UInt64(byteIndex * 8)) & 0xff) << UInt32((fieldOffset - 4) * 8)
        }
        let events = Self.readLE32(configSpace, at: 0) & ~clearMask
        Self.writeLE32(events, into: &configSpace, at: 0)
    }

    private func readInputConfig(offset: UInt64, width: MMIOWidth) -> UInt64 {
        let bytes = inputConfigBytes()
        guard offset <= UInt64(Int.max) else {
            return 0
        }
        var value: UInt64 = 0
        for byteIndex in 0..<width.rawValue {
            let index = Int(offset) + byteIndex
            guard index < bytes.count else {
                break
            }
            value |= UInt64(bytes[index]) << UInt64(byteIndex * 8)
        }
        return value
    }

    private func inputConfigBytes() -> [UInt8] {
        var bytes = Array(repeating: UInt8(0), count: 136)
        bytes[0] = inputConfigSelect
        bytes[1] = inputConfigSubselect
        var payload: [UInt8] = []
        switch inputConfigSelect {
        case 0x01:
            payload = Array((inputRole == .keyboard ? "Pinecone Keyboard" : "Pinecone Touchscreen").utf8)
        case 0x02:
            payload = Array((inputRole == .keyboard ? "arm64viz-keyboard0" : "arm64viz-touch0").utf8)
        case 0x03:
            payload = Array(repeating: 0, count: 8)
            Self.writeLE16(0x06, into: &payload, at: 0)
            Self.writeLE16(0x4156, into: &payload, at: 2)
            Self.writeLE16(0x0001, into: &payload, at: 4)
            Self.writeLE16(inputRole == .touchscreen ? 0x0002 : 0x0001, into: &payload, at: 6)
        case TouchTimestampWire.configSelect where inputRole == .touchscreen && inputConfigSubselect == 0:
            payload = Array(repeating: 0, count: 8)
            Self.writeLE64(inputClockSnapshotNanoseconds, into: &payload, at: 0)
        case 0x10 where inputConfigSubselect == 0 && inputRole == .touchscreen:
            payload = [0x02]
        case 0x11:
            payload = inputEventBitmap(for: inputConfigSubselect)
        case 0x12 where inputRole == .touchscreen:
            let maximum: UInt32
            switch inputConfigSubselect {
            case 0, 53:
                maximum = inputMaximumX
            case 1, 54:
                maximum = inputMaximumY
            case 47:
                maximum = 0
            case 57:
                maximum = UInt32(UInt16.max)
            default:
                return bytes
            }
            payload = Array(repeating: 0, count: 20)
            Self.writeLE32(maximum, into: &payload, at: 4)
        default:
            payload = []
        }
        let count = min(payload.count, 128)
        bytes[2] = UInt8(count)
        if count > 0 {
            bytes.replaceSubrange(8..<(8 + count), with: payload.prefix(count))
        }
        return bytes
    }

    private func inputEventBitmap(for eventType: UInt8) -> [UInt8] {
        if inputRole == .keyboard {
            switch eventType {
            case 0:
                return [0x03, 0x00, 0x10]
            case 1:
                var bitmap = Array(repeating: UInt8(0xff), count: 32)
                bitmap[0] &= 0xfe
                return bitmap
            default:
                return []
            }
        }
        switch eventType {
        case 0:
            return [0x0b]
        case 1:
            var bitmap = Array(repeating: UInt8(0), count: 42)
            bitmap[330 / 8] |= UInt8(1 << (330 % 8))
            return bitmap
        case 3:
            var bitmap = Array(repeating: UInt8(0), count: 8)
            for code in [0, 1, 47, 53, 54, 57] {
                bitmap[code / 8] |= UInt8(1 << (code % 8))
            }
            return bitmap
        default:
            return []
        }
    }

    private static func configSpace(for kind: VirtIODeviceKind, macAddress: [UInt8]) -> [UInt8] {
        switch kind {
        case .network:
            var bytes = Array(repeating: UInt8(0), count: 8)
            for index in 0..<min(6, macAddress.count) {
                bytes[index] = macAddress[index]
            }
            writeLE16(1, into: &bytes, at: 6)
            return bytes
        case .input:
            return Array(repeating: 0, count: 136)
        case .gpu:
            var bytes = Array(repeating: UInt8(0), count: 16)
            writeLE32(1, into: &bytes, at: 8)
            return bytes
        case .block:
            return blockConfig(storageSize: 512, blockSize: 512)
        }
    }

    private static func blockConfig(storageSize: Int, blockSize: Int) -> [UInt8] {
        var bytes = Array(repeating: UInt8(0), count: 64)
        let sectorCount = UInt32(min(storageSize / blockSize, Int(UInt32.max)))
        writeLE64(UInt64(storageSize / blockSize), into: &bytes, at: 0)
        writeLE32(UInt32(blockSize), into: &bytes, at: 20)
        writeLE32(sectorCount, into: &bytes, at: 36)
        writeLE32(1, into: &bytes, at: 40)
        writeLE32(1, into: &bytes, at: 44)
        writeLE32(sectorCount, into: &bytes, at: 48)
        writeLE32(1, into: &bytes, at: 52)
        return bytes
    }

    private static func writeLE16(_ value: UInt16, into bytes: inout [UInt8], at offset: Int) {
        bytes[offset] = UInt8(value & 0xff)
        bytes[offset + 1] = UInt8((value >> 8) & 0xff)
    }

    private static func readLE32(_ bytes: [UInt8], at offset: Int) -> UInt32 {
        guard offset >= 0, offset <= bytes.count - 4 else { return 0 }
        return UInt32(bytes[offset]) |
            (UInt32(bytes[offset + 1]) << 8) |
            (UInt32(bytes[offset + 2]) << 16) |
            (UInt32(bytes[offset + 3]) << 24)
    }

    private static func writeLE32(_ value: UInt32, into bytes: inout [UInt8], at offset: Int) {
        for byteIndex in 0..<4 {
            bytes[offset + byteIndex] = UInt8((value >> UInt32(byteIndex * 8)) & 0xff)
        }
    }

    private static func writeLE64(_ value: UInt64, into bytes: inout [UInt8], at offset: Int) {
        for byteIndex in 0..<8 {
            bytes[offset + byteIndex] = UInt8((value >> UInt64(byteIndex * 8)) & 0xff)
        }
    }
}

private func readMemory16(_ memory: PhysicalMemory, at address: GuestAddress) throws -> UInt16 {
    try memory.read16(at: address)
}

private func readMemory16Acquire(_ memory: PhysicalMemory, at address: GuestAddress) throws -> UInt16 {
    try memory.read16Acquire(at: address)
}

private func readMemory32(_ memory: PhysicalMemory, at address: GuestAddress) throws -> UInt32 {
    try memory.read32(at: address)
}

private func readMemory64(_ memory: PhysicalMemory, at address: GuestAddress) throws -> UInt64 {
    try memory.read64(at: address)
}

private func writeMemory16(_ value: UInt16, at address: GuestAddress, memory: PhysicalMemory) throws {
    try memory.write16(value, at: address)
}

private func writeMemory16Release(
    _ value: UInt16,
    at address: GuestAddress,
    memory: PhysicalMemory
) throws {
    try memory.write16Release(value, at: address)
}

private func writeMemory32(_ value: UInt32, at address: GuestAddress, memory: PhysicalMemory) throws {
    try memory.write32(value, at: address)
}

private extension UInt32 {
    init<T: Collection>(littleEndianBytes bytes: T) where T.Element == UInt8 {
        var value: UInt32 = 0
        for (offset, byte) in bytes.prefix(4).enumerated() {
            value |= UInt32(byte) << UInt32(offset * 8)
        }
        self = value
    }
}

private extension UInt64 {
    init<T: Collection>(littleEndianBytes bytes: T) where T.Element == UInt8 {
        var value: UInt64 = 0
        for (offset, byte) in bytes.prefix(8).enumerated() {
            value |= UInt64(byte) << UInt64(offset * 8)
        }
        self = value
    }
}
