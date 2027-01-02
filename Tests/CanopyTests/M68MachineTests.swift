import Canopy
import XCTest

final class M68MachineTests: XCTestCase {
    private let base: UInt32 = 0x0800_0000

    private func bootProgram(_ words: [UInt32], r0: UInt32) throws -> M68Machine {
        let vm = try M68Machine(profile: .os114)
        try vm.loadRAM(words.map(\.littleEndian).withUnsafeBytes { Data($0) }, at: base)
        try vm.setEntry(base, r0: r0)
        return vm
    }

    func testBootTimerReadIncludesPendingCPUTime() throws {
        // 401 RAM instructions, a read of TIMER_TICKSLOW, then a self-loop.
        let vm = try bootProgram([
            0xe3a0_10c8, 0xe251_1001, 0x1aff_fffd, 0xe590_3084, 0xeaff_fffe
        ], r0: 0x3e20_0000)
        XCTAssertEqual(vm.run(maxBoundaries: 2049).boundaries, 2049)
        XCTAssertEqual(vm.state.r.3, 401 * 6 / 412)
        XCTAssertEqual(vm.state.timebase, 2049 * 6 / 412)
        XCTAssertEqual(vm.state.remainder, (2049 * 6 % 412) * 1_000_000)
    }

    func testBootTimerDeadlineAndWaitMatchSingleSteps() throws {
        // Route timer 4 to FIQ, arm it for nine ticks and spin for 240
        // instructions. Start with FIQ masked so we can inspect the raw line.
        let setup: [UInt32] = [
            0xe3a0_1080, 0xe580_1010, 0xe580_100c, 0xe59f_2020,
            0xe3a0_3009, 0xe582_30a8, 0xe3a0_3003, 0xe582_30a4,
            0xe3a0_1078, 0xe251_1001, 0x1aff_fffd
        ]
        for wait in [false, true] {
            let program = setup + [wait ? 0xee07_0f90 : 0xe1a0_0000, 0xeaff_fffe, 0x3e20_0000]
            let vm = try bootProgram(program, r0: 0x38e0_0000)
            let reference = try bootProgram(program, r0: 0x38e0_0000)
            var waited = false
            let result = vm.slice(maxBoundaries: 617, waited: &waited)
            XCTAssertEqual(result.stop, m68_limit)
            XCTAssertEqual(result.boundaries, wait ? 250 : 617)
            XCTAssertEqual(waited, wait)
            for _ in 0..<result.boundaries { _ = reference.run(maxBoundaries: 1) }
            XCTAssertEqual(vm.state.r.15, reference.state.r.15)
            XCTAssertEqual(vm.state.timebase, reference.state.timebase)
            XCTAssertEqual(vm.state.remainder, reference.state.remainder)
            XCTAssertEqual(vm.state.fiq, wait)
            if !wait {
                XCTAssertEqual(vm.run(maxBoundaries: 1).boundaries, 1)
                XCTAssertTrue(vm.state.fiq)
            }
            XCTAssertEqual(vm.state.timebase, 9)
        }
        // CPSIE f before the deadline. A single long slice must enter
        // the FIQ vector on boundary 619, immediately after tick nine.
        let unmasked = setup + [0xf108_0040, 0xeaff_fffe, 0x3e20_0000]
        let vm = try bootProgram(unmasked, r0: 0x38e0_0000)
        let result = vm.run(maxBoundaries: 619)
        XCTAssertEqual(result.stop, m68_limit)
        XCTAssertEqual(result.pc, 0x1c)
        XCTAssertEqual(vm.state.cpsr & 31, 0x11)
    }

    func testBootStoresInvalidateFetchedCodeAcrossCacheChanges() throws {
        // Replace MOV r3,#1 with MOV r3,#2 and branch back to the same PC.
        let program: [UInt32] = [
            0xe3a0_3001, 0xe59f_1004, 0xe580_1000, 0xeaff_fffb, 0xe3a0_3002
        ]
        let vm = try bootProgram(program, r0: base)
        for cached in [true, false, true] {
            XCTAssertTrue(m68_set_ram_cache(vm.unsafeHandle, cached))
            _ = vm.syncClock(hostNS: 1, maxRatio: 24)
            vm.resetClock()
            try vm.loadRAM(program.map(\.littleEndian).withUnsafeBytes { Data($0) }, at: base)
            XCTAssertEqual(vm.run(maxBoundaries: 5).boundaries, 5)
            XCTAssertEqual(vm.state.r.3, 2)
            XCTAssertEqual(vm.run(maxBoundaries: 3).pc, base)
        }
    }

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

    func testBootScreenRequiresFull4A102Frame() throws {
        func reject(_ board: M68Machine, count: Int, ramdisk: Data? = Data([1])) {
            let image = Data(repeating: 0, count: count)
            XCTAssertThrowsError(try board.load(kernel: Data([1]), deviceTree: Data([1]),
                                                ramdisk: ramdisk, bootScreenBGRA: image)) { error in
                guard case M68Machine.Failure.invalidImage(let message) = error else {
                    return XCTFail("Unexpected boot error")
                }
                XCTAssertTrue(message.contains("BGRA"))
            }
            XCTAssertEqual(board.state.boundaries, 0)
        }
        let bytes = 320 * 480 * 4
        let os = try M68Machine(profile: .os114)
        reject(os, count: 0)
        reject(os, count: bytes - 1)
        reject(os, count: bytes + 1)
        reject(os, count: bytes, ramdisk: nil)
        reject(try M68Machine(), count: bytes)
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
