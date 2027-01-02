import Foundation
import PineconeM68

extension M68Machine {
    public var displayEvents: m68_display_events { m68_read_display_events(unsafeHandle) }
    public var cameraStatus: m68_camera_stats { m68_camera_status(unsafeHandle) }
    public var videoStatus: m68_video_stats { m68_video_status(unsafeHandle) }
    public var accelerometerEnabled: Bool { m68_accelerometer_enabled(unsafeHandle) }

    /// Portrait coordinates in milligravity, including gravity.
    public func setAcceleration(x: Int32, y: Int32, z: Int32) {
        m68_set_acceleration(unsafeHandle, x, y, z)
    }

    public var audioRate: UInt32 { m68_audio_rate(unsafeHandle) }
    public var audioFrames: Int { m68_audio_available(unsafeHandle) }

    /// Read interleaved stereo samples and return the number of complete frames.
    public func readAudio(into samples: inout [Int16]) -> Int {
        samples.withUnsafeMutableBufferPointer {
            m68_audio_read(unsafeHandle, $0.baseAddress, $0.count / 2)
        }
    }

    public func resetClock() { m68_reset_clock(unsafeHandle) }
    public func syncClock(hostNS: UInt64, maxRatio: UInt32) -> m68_clock_stats {
        m68_sync_clock(unsafeHandle, hostNS, maxRatio)
    }

    public func connectUART4(_ enabled: Bool) -> Bool { m68_uart4_connect(unsafeHandle, enabled) }
    public var uart4ReceiveIdle: Bool { m68_uart4_rx_idle(unsafeHandle) }
    public var uart4Space: Int { m68_uart4_space(unsafeHandle) }
    public var uart4Overruns: UInt64 { m68_uart4_overruns(unsafeHandle) }
    public func readUART4(into bytes: inout [UInt8]) -> Int {
        bytes.withUnsafeMutableBufferPointer { m68_uart4_read(unsafeHandle, $0.baseAddress, $0.count) }
    }

    /// Enqueue a complete serial frame or leave the queues unchanged.
    public func sendUART4(_ frame: [UInt8], bulk: Bool = false) -> Bool {
        frame.withUnsafeBufferPointer { m68_uart4_send_frame(unsafeHandle, $0.baseAddress, $0.count, bulk) }
    }

    public func savePlans(to url: URL) -> Bool {
        url.isFileURL && url.withUnsafeFileSystemRepresentation { m68_save_ace_plans(unsafeHandle, $0) }
    }

    public func loadPlans(from url: URL) -> Bool {
        url.isFileURL && url.withUnsafeFileSystemRepresentation { m68_load_ace_plans(unsafeHandle, $0) }
    }
}
