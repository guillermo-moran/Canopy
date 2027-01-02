import Canopy
import XCTest

final class M68MachineTests: XCTestCase {
    private let base: UInt32 = 0x0800_0000

    func testARMAndRAMOnBothBackends() throws {
        for backend in [m68_pinecone32, m68_reference] {
            let machine = try MachineFactory.makeM68Machine(backend: backend)
            // MOV r1, #42 / STR r1, [r0] / B .
            try machine.loadRAM(Data([42, 16, 160, 227, 0, 16, 128, 229, 254, 255, 255, 234]), at: base)
            try machine.setEntry(base, r0: base + 4096)
            XCTAssertEqual(machine.run(maxBoundaries: 0).boundaries, 0)
            XCTAssertEqual(machine.state.r.15, base)
            var waited = false
            let result = machine.slice(maxBoundaries: 2, waited: &waited)
            XCTAssertEqual(result.stop, m68_limit)
            XCTAssertEqual(result.boundaries, 2)
            XCTAssertEqual(result.pc, base + 8)
            var value: UInt32 = 0
            try withUnsafeMutableBytes(of: &value) { try machine.readRAM(at: base + 4096, into: $0) }
            XCTAssertEqual(value, 42)
            XCTAssertThrowsError(try machine.setEntry(base))
            try machine.reset()
            XCTAssertEqual(machine.state.boundaries, 0)
            try withUnsafeMutableBytes(of: &value) { try machine.readRAM(at: base + 4096, into: $0) }
            XCTAssertEqual(value, 0)
        }
    }

    func testSerialCallbackSurvivesResetAndIsIsolated() throws {
        let first = try M68Machine()
        let second = try M68Machine()
        var bytes: [UInt8] = []
        first.onSerialByte = { _, byte in bytes.append(byte) }
        func send(_ value: UInt8, via board: M68Machine) throws {
            try board.loadRAM(Data([value, 16, 160, 227, 0, 16, 128, 229]), at: base)
            try board.setEntry(base, r0: 0x3cc0_0020)
            XCTAssertEqual(board.run(maxBoundaries: 2).stop, m68_limit)
        }
        try send(65, via: first)
        try send(66, via: second)
        try first.reset()
        try send(67, via: first)
        try first.reset()
        first.onSerialByte = nil
        try send(68, via: first)
        XCTAssertEqual(bytes, [65, 67])
    }

    func testOS114ProfileAndPeripheralBounds() throws {
        let board = try M68Machine(profile: .os114)
        XCTAssertEqual(board.backend, m68_pinecone32)
        XCTAssertFalse(board.aotStatistics.enabled)
        XCTAssertThrowsError(try board.load(kernel: Data([1]), deviceTree: Data([2]),
                                            ramdisk: Data([3]), storage: .nullDevice))
        XCTAssertTrue(board.connectUART4(true))
        let available = board.uart4Space
        XCTAssertGreaterThan(available, 0)
        XCTAssertFalse(board.sendUART4([UInt8](repeating: 1, count: available + 1)))
        XCTAssertEqual(board.uart4Space, available)
        XCTAssertTrue(board.connectUART4(false))
        XCTAssertEqual(board.touch([m68_point(x: 320, y: 0, id: 1)]), m68_invalid)
        var sample: [Int16] = [12]
        XCTAssertEqual(board.readAudio(into: &sample), 0)
        XCTAssertEqual(sample, [12])
    }

    func testInvalidInputsDoNotExecute() throws {
        let board = try M68Machine()
        XCTAssertThrowsError(try board.loadRAM(Data([1]), at: .max))
        XCTAssertThrowsError(try board.setEntry(base + 1))
        XCTAssertThrowsError(try board.load(kernel: Data(), deviceTree: Data([0])))
        XCTAssertThrowsError(try board.load(kernel: Data([1]), deviceTree: Data([0])))
        XCTAssertEqual(board.touch(Array(repeating: m68_point(), count: 6)), m68_invalid)
        XCTAssertEqual(board.state.boundaries, 0)
    }
}
