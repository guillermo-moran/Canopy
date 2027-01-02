# Canopy

Canopy is a Swift package for running full-system ARM64 and ARM32 virtual machines on macOS 13+ and iOS 17+. It models the processor, memory, interrupts, timers and devices for each guest. Your app supplies guest images, schedules execution and connects the devices to its UI and host services.

## Supported machines

| Feature | [ARM64 research machine](docs/virtual-machines.md) | [Original iPhone (M68)](docs/m68-board.md) |
| --- | --- | --- |
| CPU | AArch64, 1–8 virtual CPUs | ARM1176 (ARMv6), ARM and Thumb instructions |
| Interpreter | [Pinecone64](https://github.com/guillermo-moran/Pinecone64) | [Pinecone32](https://github.com/guillermo-moran/Pinecone32) |
| Guests | Raw ARM64 programs, UART demo, Linux direct boot | Bare-board programs, iPhone OS 1.0 and 1.1.4 |
| Devices | GIC, UART, VirtIO block, network, input and GPU | S5L8900 peripherals, LCD, MBX graphics, touch, buttons and audio |
| Storage | Primary and secondary VirtIO disks | RAM disk or an 8 GiB sparse disk for 1.1.4 |
| Networking | VirtIO network device | UART4 with a host-provided serial peer |

## Build and test

Use Swift 5.9 or newer and the Apple SDKs. Clone recursively to pick up both pinned interpreters.

```sh
git clone --recurse-submodules https://github.com/guillermo-moran/Canopy.git
cd Canopy
swift build -c release
swift test -c release
```

## Add to an app

```sh
git submodule add https://github.com/guillermo-moran/Canopy.git Dependencies/Canopy
git submodule update --init --recursive
```

In Xcode, add `Dependencies/Canopy` as a local package. Choose the product for your host.

| SwiftPM product | When to use it |
| --- | --- |
| `Canopy` | Run ARM64 guests or support both machines. This product re-exports `CanopyM68` and `CanopyNetwork`. |
| `CanopyM68` | Run the M68 board without building the ARM64 VM or VirtIO GPU. Includes the Swift API and the `PineconeM68` C module. |
| `CanopyNetwork` | Add the shared Ethernet packet backend to an M68 host or use it independently. The host connects its serial peer to the backend. |

For SwiftPM, add `.package(path: "Dependencies/Canopy")` to the package dependencies. For example, an M68 app with networking uses these target dependencies.

```swift
// Inside the app target's dependencies array
.product(name: "CanopyM68", package: "Canopy"),
.product(name: "CanopyNetwork", package: "Canopy")
```

For the full package, use `.product(name: "Canopy", package: "Canopy")`. SwiftPM resolves both interpreters from the local checkout, so run `git submodule update --init --recursive` from the app repository after pulling changes. To upgrade an interpreter, publish the new submodule revision in Canopy first, then update each app's Canopy revision.

## UART example

Both examples run without firmware. Use each snippet in a separate Swift executable.

### ARM64

The built-in guest writes a message to the serial port and halts.

```swift
import Canopy

let machine = try MachineFactory.makeResearchMachine()
var serial: [UInt8] = []
machine.uart.onByte = { serial.append($0) }
_ = try ToyUARTGuestAdapter().load(into: machine.vm)
let result = try machine.vm.run(maxSteps: 10_000)
print(String(decoding: serial, as: UTF8.self), terminator: "")
print(result.stopReason)
```

See the [ARM64 VM guide](docs/virtual-machines.md) for Linux boot and device integration. Existing ARM64Viz guest identifiers and public VM types remain compatible. Change the Swift import to `Canopy`.

### ARM32 on M68

This program loads two ARM instructions into RAM and writes the ASCII character `*` to UART0.

```swift
import CanopyM68
import Foundation

let machine = try M68Machine()
var serial: [UInt8] = []
machine.onSerialByte = { _, byte in serial.append(byte) }

let program = Data([
    0x2a, 0x10, 0xa0, 0xe3,  // MOV r1, #42
    0x00, 0x10, 0x80, 0xe5   // STR r1, [r0]
])
try machine.loadRAM(program, at: 0x0800_0000)
try machine.setEntry(0x0800_0000, r0: 0x3cc0_0020)  // UART0 transmit register
let result = machine.run(maxBoundaries: 2)
precondition(result.stop == m68_limit && serial == [42])
print(String(decoding: serial, as: UTF8.self))
```

## M68 support

Select a profile when you create the machine. For example, use `try M68Machine(profile: .os114)` with `CanopyM68` or `try MachineFactory.makeM68Machine(profile: .os114)` with `Canopy`.

| Profile | Boot configuration |
| --- | --- |
| `.board` | Default bare board for loading code directly into RAM. |
| `.ramdisk` | iPhone OS 1.0 (1A543a) with a RAM disk. |
| `.networkRamdisk` | iPhone OS 1.0 with extra RAM for the network and camera configuration. |
| `.os114` | iPhone OS 1.1.4 (4A102) with a RAM disk or persistent file-backed storage. |

For iPhone OS, the host supplies a prepared kernel, device tree and disk image to `load`. Canopy includes no firmware. Keep each machine and its callbacks on one serial queue.

### Boot and storage on 1.1.4

For a **custom boot screen**, pass a tightly packed 320 × 480 BGRA image (614,400 bytes) as `bootScreenBGRA` to seed the guest framebuffer. Omit it for verbose boot. UART0 output remains available in both modes.

For **persistent storage**, initialize an empty private file once with `m68_make_storage_114`. Pass its writable handle as `storage` along with the seed image on each boot. The Pinecone32 backend uses an 8 GiB sparse disk. Call `syncStorage()` before suspending the guest.

### Devices and host integration

- Read **LCD updates** with `updateBGRA(_:since:)` and track display events, including MBX completions.
- Send **multitouch and motion** input with up to five simultaneous contacts and accelerometer samples.
- Forward **hardware controls** for Home, lock, volume up, volume down and the silent switch.
- Read interleaved **stereo audio** and supply host callbacks for camera capture and video decoding.
- Capture **UART0** console output and exchange frames over **UART4** with the host's serial peer.

See the [M68 integration guide](docs/m68-board.md) for execution budgets, clock synchronization, input pacing and disk errors. The [C device API](Sources/PineconeM68/include/M68.h) defines the peripheral callbacks. Run `swift test -c release --filter M68MachineTests` for the firmware-free board tests.

## Optional graphics

The following setup applies to ARM64 guests using the VirtIO GPU. The M68 board uses its own MBX renderer.

Software rendering works without additional frameworks. To stage the optional VirGL renderer run `sh scripts/graphics/build-renderer-dependencies.sh iphoneos` from Canopy. Other destinations are `iphonesimulator` and `macosx`. Use `scripts/graphics/embed-renderer-frameworks.sh` from an Xcode build phase when your guest supports VirGL. Both scripts use `.build/graphics` by default and accept an absolute `CANOPY_GRAPHICS_DIR` override for host-managed staging. The embed phase copies the frameworks and upstream notices into the app.

For an iOS archive, rebuild older graphics caches once with the command above, using the same `CANOPY_GRAPHICS_DIR` as the app. ANGLE must link directly with app-local framework install names. Renaming the libraries after linking can leave a system-library layout that App Store Connect rejects with “Mismatched Encryption Extents”. Create a fresh archive after rebuilding.

## License

Canopy is licensed under the [GNU General Public License](LICENSE), version 2
or (at your option) any later version. This covers Canopy’s source code,
tests, build scripts and documentation.

Canopy is distributed without any warranty, including the implied warranties
of merchantability or fitness for a particular purpose.

- [Pinecone64](https://github.com/guillermo-moran/Pinecone64#license) uses GPL-2.0-or-later.
- Pinecone32 retains the [GPL version 2 license text](https://github.com/guillermo-moran/Pinecone32/blob/main/LICENSE) for material adapted from Pinecone64. See its [origins and notices](https://github.com/guillermo-moran/Pinecone32#origins-and-notices).
- The M68 board includes code from [iphone-1-emulator](https://github.com/kelindi/iphone-1-emulator/tree/9384297e51906dad12594eb7b4b92be5a439d1b5/core) under [GPL-2.0-or-later](ThirdParty/iphone-1-emulator/LICENSE). See the [S5LBox MIT notice](ThirdParty/iphone-1-emulator/S5LBox-LICENSE) and [board source notes](docs/m68-board.md#board-sources-and-notices).
- Optional third-party graphics dependencies retain their own licenses and notices.

`SPDX-License-Identifier: GPL-2.0-or-later`
