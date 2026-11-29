// swift-tools-version:6.0
import PackageDescription

// MK SDI Kit (compatible with Blackmagic DeckLink and UltraStudio): one shared Swift package for SDI output (capture is partial).
// The package, product and module names keep "DeckLinkKit": they name the SDK the code talks to, and existing apps import them.
// Layers: DeckLinkKitCore (Objective-C++, the only code that touches the SDK) -> DeckLinkKit (devices, output session, watchdog)
// -> DeckLinkKitTesting (fake SDK and fake devices for each app's checks). The SDK headers are not committed:
// scripts/setup-decklink-sdk.sh copies the pinned 16.0 headers into vendor/decklink-sdk/.
let package = Package(
    name: "MKDeckLinkKit",
    platforms: [.macOS("26.0")],
    products: [
        .library(name: "DeckLinkKitCore", targets: ["DeckLinkKitCore"]),
        .library(name: "DeckLinkKit", targets: ["DeckLinkKit"]),
        .library(name: "DeckLinkKitTesting", targets: ["DeckLinkKitTesting"]),
        .executable(name: "dlk-probe-output", targets: ["dlk-probe-output"]),
        .executable(name: "dlk-probe-keyer", targets: ["dlk-probe-keyer"]),
        .executable(name: "dlk-probe-capture", targets: ["dlk-probe-capture"]),
        .executable(name: "dlk-probe-pool", targets: ["dlk-probe-pool"]),
        .executable(name: "dlk-readback", targets: ["dlk-readback"]),
        .executable(name: "dlk-health", targets: ["dlk-health"]),
        .executable(name: "DeckLinkKitCheck", targets: ["DeckLinkKitCheck"]),
    ],
    targets: [
        // The only code that touches the DeckLink SDK: COM objects, callbacks, the iterator, the held configuration, the snapshot, the
        // output and input bridges and the probe engines. Plain C API (include/*.h) that Swift imports as it is.
        .target(
            name: "DeckLinkKitCore",
            cxxSettings: [.headerSearchPath("../../vendor/decklink-sdk")],
            linkerSettings: [.linkedFramework("CoreFoundation"), .linkedFramework("CoreVideo")]
        ),
        // Devices, the output session, the held configuration, the watchdog judge and guard, the operator texts. Swift 5 language mode:
        // plain class instances cross the driver's threads on purpose (the trampolines are nonisolated top-level functions).
        .target(name: "DeckLinkKit", dependencies: ["DeckLinkKitCore"], swiftSettings: [.swiftLanguageMode(.v5)]),
        // The fake SDK with scenarios, the tick-driven fake host of MK Wall's checks, the fake clock.
        .target(name: "DeckLinkKitTesting", dependencies: ["DeckLinkKit", "DeckLinkKitCore"], swiftSettings: [.swiftLanguageMode(.v5)]),
        // The engines of the probes that run the kit's own Swift layer on a card (v0.2.0: dlk-probe-keyer). Not a product: the
        // tools and DeckLinkKitCheck use it, so a probe's logic is proven over the fake SDK before it meets a card.
        .target(name: "DeckLinkKitProbes", dependencies: ["DeckLinkKit", "DeckLinkKitCore"], swiftSettings: [.swiftLanguageMode(.v5)]),
        .executableTarget(name: "dlk-probe-pool", dependencies: ["DeckLinkKit", "DeckLinkKitProbes"], swiftSettings: [.swiftLanguageMode(.v5)]),
        .executableTarget(name: "dlk-probe-keyer", dependencies: ["DeckLinkKit", "DeckLinkKitProbes"], swiftSettings: [.swiftLanguageMode(.v5)]),
        .executableTarget(name: "dlk-probe-output", dependencies: ["DeckLinkKitCore"]),
        .executableTarget(name: "dlk-probe-capture", dependencies: ["DeckLinkKitCore"]),
        .executableTarget(name: "dlk-readback", dependencies: ["DeckLinkKit"], swiftSettings: [.swiftLanguageMode(.v5)]),
        .executableTarget(name: "dlk-health", dependencies: ["DeckLinkKit"], swiftSettings: [.swiftLanguageMode(.v5)]),
        .executableTarget(name: "DeckLinkKitCheck", dependencies: ["DeckLinkKit", "DeckLinkKitTesting", "DeckLinkKitCore", "DeckLinkKitProbes"],
                          swiftSettings: [.swiftLanguageMode(.v5)]),
    ],
    cxxLanguageStandard: .cxx20
)
