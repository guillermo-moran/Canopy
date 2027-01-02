import Foundation
@_exported import PineconeM68

/// One M68 board. Keep a machine and all its callbacks on one serial owner.
/// The caller supplies prepared guest data and controls the execution budget.
public final class M68Machine {
    public enum Profile {
        case board, ramdisk, networkRamdisk, os114
    }

    public enum Failure: LocalizedError {
        case allocation, invalidStorage, invalidImage(String), invalidMemory, invalidEntry
        public var errorDescription: String? {
            switch self {
            case .allocation: return "Could not allocate the M68 board."
            case .invalidStorage: return "Could not attach the M68 working disk."
            case .invalidImage(let message): return message
            case .invalidMemory: return "The requested range is outside M68 RAM."
            case .invalidEntry: return "The M68 entry point must be aligned and in RAM on a fresh board."
            }
        }
    }

    public let profile: Profile
    public let backend: m68_backend
    /// Borrowed only for low-level peripheral bridges. Never destroy the handle
    /// or retain it beyond this instance. Callback contexts belong to the host.
    public let unsafeHandle: OpaquePointer

    public init(profile: Profile = .board, backend: m68_backend = m68_pinecone32) throws {
        self.profile = profile
        self.backend = backend
        let board: OpaquePointer?
        switch profile {
        case .board: board = m68_create(backend)
        case .ramdisk: board = m68_create_os(backend)
        case .networkRamdisk: board = m68_create_network_os(backend)
        case .os114: board = m68_create_os_114(backend)
        }
        guard let board else { throw Failure.allocation }
        unsafeHandle = board
    }

    deinit { m68_destroy(unsafeHandle) }

    public var state: m68_state { m68_inspect(unsafeHandle) }
    public var memoryStatistics: m68_memory_stats { m68_memory_status(unsafeHandle) }
    public var aotStatistics: m68_aot_stats { m68_aot_status(unsafeHandle) }

    /// Executed synchronously. Do not reenter the machine from the handler.
    public var onSerialByte: ((UInt32, UInt8) -> Void)? {
        didSet {
            if onSerialByte == nil {
                m68_on_serial(unsafeHandle, nil, nil)
            } else {
                m68_on_serial(unsafeHandle, { context, pc, byte in
                    guard let context else { return }
                    let board = Unmanaged<M68Machine>.fromOpaque(context).takeUnretainedValue()
                    board.onSerialByte?(pc, byte)
                }, Unmanaged.passUnretained(self).toOpaque())
            }
        }
    }

    /// Load a prepared RAM image into a fresh board. For an 8 GiB file-backed
    /// volume, supply the original seed and an already prepared writable file.
    /// The board duplicates the descriptor. Discard or reset after a failed load.
    public func load(kernel: Data, deviceTree: Data, ramdisk: Data? = nil,
                     storage: FileHandle? = nil) throws {
        try load(kernel: kernel, deviceTree: deviceTree, ramdisk: ramdisk, storage: storage, bootScreenBGRA: nil)
    }

    /// A 320 × 480 BGRA image selects graphics mode on 4A102. It is copied to
    /// the initial LCD framebuffer. Serial output stays available in both modes.
    public func load(kernel: Data, deviceTree: Data, ramdisk: Data?, storage: FileHandle? = nil,
                     bootScreenBGRA: Data?) throws {
        if let bootScreenBGRA {
            guard profile == .os114, ramdisk != nil, bootScreenBGRA.count == 320 * 480 * 4 else {
                throw Failure.invalidImage("Expected a 320 × 480 BGRA boot screen for 4A102.")
            }
        }
        if storage != nil {
            guard profile == .os114, backend == m68_pinecone32,
                  let ramdisk, ramdisk.count >= Int(m68_storage_staging),
                  ramdisk.count <= Int(m68_storage_seed_mib) << 20 else { throw Failure.invalidStorage }
        }
        guard !kernel.isEmpty, !deviceTree.isEmpty, ramdisk?.isEmpty != true else {
            throw Failure.invalidImage("M68 boot inputs must be nonempty.")
        }
        var error = [CChar](repeating: 0, count: 256)
        let ok = kernel.withUnsafeBytes { (image: UnsafeRawBufferPointer) in
            deviceTree.withUnsafeBytes { (tree: UnsafeRawBufferPointer) in
                let k = image.bindMemory(to: UInt8.self).baseAddress
                let dt = tree.bindMemory(to: UInt8.self).baseAddress
                guard let ramdisk else {
                    return m68_load_image(unsafeHandle, k, image.count, dt, tree.count, &error, 256)
                }
                return ramdisk.withUnsafeBytes { (disk: UnsafeRawBufferPointer) in
                    let size = storage == nil ? disk.count : Int(m68_storage_staging)
                    let bytes = disk.bindMemory(to: UInt8.self).baseAddress
                    guard let bootScreenBGRA else {
                        return m68_load_os(unsafeHandle, k, image.count, dt, tree.count, bytes, size, &error, 256)
                    }
                    return bootScreenBGRA.withUnsafeBytes { (screen: UnsafeRawBufferPointer) in
                        m68_load_os_with_screen(unsafeHandle, k, image.count, dt, tree.count, bytes, size,
                                                screen.bindMemory(to: UInt8.self).baseAddress, screen.count, &error, 256)
                    }
                }
            }
        }
        guard ok else { throw Failure.invalidImage(String(cString: error)) }
        if let storage, !m68_attach_storage_114(unsafeHandle, storage.fileDescriptor) {
            throw Failure.invalidStorage
        }
    }

    public func loadRAM(_ data: Data, at address: UInt32) throws {
        guard data.withUnsafeBytes({ m68_load_ram(unsafeHandle, address, $0.baseAddress, $0.count) })
        else { throw Failure.invalidMemory }
    }

    public func readRAM(at address: UInt32, into buffer: UnsafeMutableRawBufferPointer) throws {
        guard m68_read_ram(unsafeHandle, address, buffer.baseAddress, buffer.count)
        else { throw Failure.invalidMemory }
    }

    public func setEntry(_ address: UInt32, r0: UInt32 = 0) throws {
        guard m68_set_entry(unsafeHandle, address, r0) else { throw Failure.invalidEntry }
    }

    public func run(maxBoundaries: UInt32) -> m68_result {
        m68_run(unsafeHandle, maxBoundaries)
    }

    public func slice(maxBoundaries: UInt32, waited: inout Bool) -> m68_result {
        m68_slice(unsafeHandle, maxBoundaries, &waited)
    }

    /// Reset to an empty board. Reattach storage and peripherals before resuming.
    public func reset() throws {
        guard m68_reset(unsafeHandle) else { throw Failure.allocation }
    }

    public func syncStorage() -> Bool { m68_sync_storage_114(unsafeHandle) }

    public func button(_ key: m68_button, pressed: Bool) -> m68_input_result {
        m68_button_event(unsafeHandle, key, pressed)
    }

    public func touch(_ contacts: [m68_point]) -> m68_input_result {
        guard contacts.count <= 5 else { return m68_invalid }
        return contacts.withUnsafeBufferPointer {
            m68_touch(unsafeHandle, $0.baseAddress, UInt32($0.count))
        }
    }

    public func updateBGRA(_ buffer: UnsafeMutableRawBufferPointer, since generation: UInt64) -> m68_frame_update? {
        var update = m68_frame_update()
        guard let address = buffer.baseAddress,
              m68_update_bgra(unsafeHandle, address, buffer.count, generation, &update) else { return nil }
        return update
    }
}
