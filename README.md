# Canopy

Canopy is a Swift package for running full-system ARM64 virtual machines on macOS 13+ and iOS 17+. It provides guest memory, MMIO, interrupts, timers, multicore scheduling, Linux boot, storage, networking, input and graphics. [Pinecone64](https://github.com/guillermo-moran/Pinecone64) executes the instructions. The app supplies guest images, board configuration, user interfaces and host services.

## Build and test

Use Swift 5.9 or newer and the Apple SDKs. Clone recursively to pick up the pinned Pinecone64 sources.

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

In Xcode add `Dependencies/Canopy` as a local package and link its **Canopy** library. For a SwiftPM host add these entries to the manifest.

```swift
// Package dependencies
.package(path: "Dependencies/Canopy")

// App target dependencies
.product(name: "Canopy", package: "Canopy")
```

Use the local checkout so SwiftPM can resolve the nested Pinecone64 path. After pulling changes, run `git submodule update --init --recursive` from the app repository. To change interpreter versions, update the Pinecone64 gitlink in Canopy, publish that Canopy commit, then update each app's Canopy gitlink.

## UART example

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

See the [VM API guide](docs/virtual-machines.md) for Linux boot and device integration. Existing ARM64Viz guest identifiers and public VM types remain compatible. Change the Swift import to `Canopy`.

## Optional graphics

Software rendering works without additional frameworks. To stage the optional VirGL renderer run `sh scripts/graphics/build-renderer-dependencies.sh iphoneos` from Canopy. Other destinations are `iphonesimulator` and `macosx`. Use `scripts/graphics/embed-renderer-frameworks.sh` from an Xcode build phase when your guest supports VirGL. Both scripts use `.build/graphics` by default and accept an absolute `CANOPY_GRAPHICS_DIR` override for host-managed staging. The embed phase copies the frameworks and upstream notices into the app.
