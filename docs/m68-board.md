# M68 virtual machines

Use the **CanopyM68** SwiftPM product for an ARM1176 host. It builds the board and the C interpreter from the pinned Pinecone32 submodule. The **CanopyNetwork** product provides the shared Ethernet packet backend if your host also implements a serial network peer. An M68-only app can link those products without building the ARM64 virtual machine or GPU.

For clients that already import **Canopy**, the same board is available through `MachineFactory.makeM68Machine()`. The existing ARM64 factory, boot adapters and memory layout are unchanged.

## Run a small program

This program runs two A32 instructions on a bare board. It writes a byte through UART0 and needs no firmware.

```swift
import CanopyM68
import Foundation

let vm = try M68Machine()
var output: [UInt8] = []
vm.onSerialByte = { _, byte in output.append(byte) }
let program = Data([42, 16, 160, 227, 0, 16, 128, 229])
try vm.loadRAM(program, at: 0x0800_0000)
try vm.setEntry(0x0800_0000, r0: 0x3cc0_0020)
let result = vm.run(maxBoundaries: 2)
assert(result.stop == m68_limit && output == [42])
```

## Integrate a host

- Allocate one machine per serialized owner. Use `.board` for code in RAM, `.ramdisk` or `.networkRamdisk` for the original OS profiles and `.os114` for the larger M68 configuration. The default CPU is Pinecone32. Select `m68_reference` for comparison runs.
- Pass prepared buffers to `load(kernel:deviceTree:ramdisk:storage:)` on a fresh machine. The host owns file selection, validation, persistence, app lifecycle and guest configuration. Canopy never searches the host filesystem for firmware. Keep guest images, saved disks, captured profiles and generated instruction tables outside the package.
- For a persistent 1.1.4 guest, initialize a private empty file with `m68_make_storage_114` once. Supply its writable handle with the seed to `load`. Canopy copies the staging region into RAM and retains a separate descriptor for the 8 GiB sparse disk. Call `syncStorage()` before suspending. The reference backend uses RAM disks only.
- For interactive execution, use bounded `slice(maxBoundaries:waited:)` calls. An exception may consume a boundary. Synchronize the clock with monotonic nanoseconds and reset its host anchor when resuming. Only update input and consume audio, UART and display data between slices. Each BGRA slot needs its own retained bytes and generation.
- The **PineconeM68** C module exposes the device API in [M68.h](../Sources/PineconeM68/include/M68.h). The Swift wrapper owns its handle. Borrow it on the same queue for synchronous camera, video or raster callbacks. Keep callback contexts alive, avoid reentry and never destroy the borrowed handle. Reset clears RAM and detaches the disk, UART4, camera and video. It preserves the serial and raster hooks.

Run `swift test --filter M68MachineTests` for firmware-free CPU, memory, serial, reset, storage validation and input checks.

## Board sources and notices

[Sources/PineconeM68/Board](../Sources/PineconeM68/Board) contains the portable board files used by the M68 adapter from [iphone-1-emulator at 9384297](https://github.com/kelindi/iphone-1-emulator/tree/9384297e51906dad12594eb7b4b92be5a439d1b5/core). They are distributed under GPL version 2 or later with the [GPL text](../ThirdParty/iphone-1-emulator/LICENSE) and [S5LBox MIT notice](../ThirdParty/iphone-1-emulator/S5LBox-LICENSE). The reference interpreter is used by comparison tests. The shared board registry also refers to the N82 descriptor.

This snapshot includes the existing Acorn MBX staging and landscape rendering changes in `soc/mbx.c`, UART4 DMA pacing in `soc/pl080.c`, and explicit Clang floating-point contraction settings in the renderer and `arm/vfp.c`. These are compiled directly so app builds need no source rewriting or upstream downloads. When refreshing the board, review those changes against the new upstream revision and rerun both package and host comparison tests.
