// swift-tools-version: 6.3
import Foundation
import PackageDescription

let packageRootPath = URL(fileURLWithPath: #filePath).deletingLastPathComponent().path
let webRTCAudioDeviceHeaderOverlayPath = "\(packageRootPath)/Sources/Vendor/WebRTCAudioDeviceHeader"
let macOSAppInfoPlistPath = "\(packageRootPath)/Sources/SkyBridgeCompassApp/Info.plist"

// AppKit selects the native split-view appearance from LC_BUILD_VERSION. Swift Build
// can pass the deployment floor as the SDK, even for an ordinary debug build.
#if os(macOS)
let macOSAppPlatformLink: [LinkerSetting] = {
    let query = Process()
    query.executableURL = URL(fileURLWithPath: "/usr/bin/xcrun")
    query.arguments = ["--sdk", "macosx", "--show-sdk-version"]
    let output = Pipe()
    query.standardOutput = output
    do {
        let data = try Data(contentsOf: URL(fileURLWithPath: macOSAppInfoPlistPath))
        let info = try PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any]
        try query.run()
        let sdk = String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        query.waitUntilExit()
        let version = #"^[0-9]+(?:\.[0-9]+){0,2}$"#
        guard query.terminationStatus == 0, let minimum = info?["LSMinimumSystemVersion"] as? String,
              minimum.range(of: version, options: .regularExpression) != nil,
              sdk.range(of: version, options: .regularExpression) != nil else {
            fatalError("Cannot identify the macOS deployment target and active SDK")
        }
        return [.unsafeFlags([
            "-Xlinker", "-platform_version", "-Xlinker", "macos",
            "-Xlinker", minimum, "-Xlinker", sdk
        ], .when(platforms: [.macOS]))]
    } catch {
        fatalError("Cannot configure the macOS app link: \(error)")
    }
}()
#else
let macOSAppPlatformLink: [LinkerSetting] = []
#endif
let latestCStandardFlags = ["-std=gnu23"]
let latestCXXStandardFlags = ["-std=gnu++23"]

// Build-time gate for Apple CryptoKit PQC types (iOS 26+/macOS 26+).
//
// Why: Swift does not provide a compile-time "SDK has PQC types" check for structs like MLKEM/MLDSA.
// If we define HAS_APPLE_PQC_SDK while compiling against an older SDK, the build will fail.
//
// Build scripts must run a CryptoKit symbol probe before setting this override.
// Direct SwiftPM workflows default to classic/liboqs compilation because Swift
// language or SDK major versions are not proof that PQC symbols are available.
func shouldEnableApplePQCSDK() -> Bool {
    guard let rawOverride = ProcessInfo.processInfo.environment["SKYBRIDGE_ENABLE_APPLE_PQC_SDK"]?
        .trimmingCharacters(in: .whitespacesAndNewlines)
        .lowercased(),
        !rawOverride.isEmpty
    else {
        return false
    }

    switch rawOverride {
    case "1", "true", "yes", "on":
        return true
    case "0", "false", "no", "off":
        return false
    default:
        fatalError("Invalid SKYBRIDGE_ENABLE_APPLE_PQC_SDK value: \(rawOverride)")
    }
}

let enableApplePQCSDK: Bool = shouldEnableApplePQCSDK()

// SkyBridgeSmokeSupport is a testing-only module (smoke-status file appender used
// by the real-device smoke lanes). It must never be linked into the shipping
// production app: all production call sites are guarded by #if DEBUG ||
// SKYBRIDGE_TESTING, but SwiftPM would still link the module's public symbols if
// the production targets declared it as an unconditional dependency.
//
// The production release producer (Scripts/build_dmg.sh) sets
// SKYBRIDGE_RELEASE_EXCLUDE_SMOKE_SUPPORT=1 so SkyBridgeCore and SkyBridgeCompassApp
// drop the dependency entirely; every other build (DEBUG, swift test, iOS lanes,
// smoke hosts) keeps it so the guarded code and the smoke-host executables build
// unchanged. If a release build ever forgets the flag, the readiness gate's
// test/smoke-surface scan fails closed.
func shouldExcludeSmokeSupportFromRelease() -> Bool {
    guard let rawOverride = ProcessInfo.processInfo.environment["SKYBRIDGE_RELEASE_EXCLUDE_SMOKE_SUPPORT"]?
        .trimmingCharacters(in: .whitespacesAndNewlines)
        .lowercased(),
        !rawOverride.isEmpty
    else {
        return false
    }

    switch rawOverride {
    case "1", "true", "yes", "on":
        return true
    case "0", "false", "no", "off":
        return false
    default:
        fatalError("Invalid SKYBRIDGE_RELEASE_EXCLUDE_SMOKE_SUPPORT value: \(rawOverride)")
    }
}

let excludeSmokeSupportFromRelease = shouldExcludeSmokeSupportFromRelease()

// Production library/app targets depend on the smoke-support module only when the
// release exclusion is not requested. Smoke-host executables always keep it.
let smokeSupportProductionDependencies: [Target.Dependency] =
    excludeSmokeSupportFromRelease ? [] : ["SkyBridgeSmokeSupport"]

// The same shipping policy also removes the existing-only smoke identity SPI from
// SkyBridgeCore. Keeping dependency and source-surface exclusion behind one parsed
// value prevents a release build from dropping the helper module while retaining
// its activation environment strings in the linked application.
let smokeIdentityRuntimeProductionSwiftSettings: [SwiftSetting] =
    excludeSmokeSupportFromRelease
        ? [.define("SKYBRIDGE_RELEASE_EXCLUDES_SMOKE_IDENTITY_RUNTIME")]
        : []

func metalResource(_ path: String) -> Resource {
    // Xcode 27 SwiftPM emits missing-creator warnings when processing .metal resources.
    // The app runtime validates copied shader sources through SkyBridgeMetalShaderLibrary.
    .copy(path)
}

let package = Package(
    name: "SkyBridgeCompassApp",
    defaultLocalization: "zh-Hans",
    platforms: [
        .iOS(.v17),
        .macOS(.v14) // 支持 macOS 14.x (Sonoma)、15.x (Sequoia)、26.x (Tahoe) 和 27.x beta - 后量子加密PQC
        // 版本兼容策略：
        // - macOS 14.0–15.x：经典密码 + liboqs/OQSRAII PQC（HPKE 降级为 KEM+AES-GCM）
        // - macOS 26+：首选 Apple CryptoKit 原生 PQC（HPKE X-Wing、ML-KEM、ML-DSA），liboqs 仅作 legacy 兼容
    ],
    products: [
        .executable(name: "SkyBridgeCompassApp", targets: ["SkyBridgeCompassApp"]),
        .executable(name: "MacUIBaselineCapture", targets: ["MacUIBaselineCapture"]),
        .executable(name: "LocalLanInteropHost", targets: ["LocalLanInteropHost"]),
        .executable(name: "LocalLanSmokeSourceHost", targets: ["LocalLanSmokeSourceHost"]),
        .executable(name: "LocalWebRTCSmokeHost", targets: ["LocalWebRTCSmokeHost"]),
        .executable(name: "CurrentPathProbe", targets: ["CurrentPathProbe"]),
        .executable(
            name: "MessagingRepositoryLockProbe",
            targets: ["MessagingRepositoryLockProbe"]
        ),
        .executable(name: "BaselineBenchRunner", targets: ["BaselineBenchRunner"]),
        .executable(name: "HandshakeBenchRunner", targets: ["HandshakeBenchRunner"]),
        .executable(name: "MessageSizeBenchRunner", targets: ["MessageSizeBenchRunner"]),
        .library(name: "SkyBridgeProtocolCore", targets: ["SkyBridgeProtocolCore"]),
        .library(
            name: "SkyBridgeMessagePersistence",
            targets: ["SkyBridgeMessagePersistence"]
        ),
        // Keep the shared protocol and WebRTC modules in one explicit static image on Apple
        // platforms. An automatic multi-target product may become a PackageProduct framework;
        // linking that beside Q-Periapt's static ProtocolCore closure duplicates runtime types.
        .library(
            name: "SkyBridgeWebRTCRuntime",
            type: .static,
            targets: ["SkyBridgeProtocolCore", "SkyBridgeWebRTCRuntime"]
        ),
        .library(name: "SkyBridgeAppleTransport", targets: ["SkyBridgeAppleTransport"]),
        .library(name: "SkyBridgeOpus", targets: ["SkyBridgeOpus"]),
        .library(name: "SkyBridgeAudioFile", targets: ["SkyBridgeAudioFile"]),
        .library(name: "SkyBridgeBootWitness", targets: ["CSkyBridgeBootWitness"]),
        .library(name: "SkyBridgeRealtimeMedia", targets: ["SkyBridgeRealtimeMedia"]),
        .library(name: "SkyBridgeQPeriaptRuntime", targets: ["SkyBridgeQPeriaptRuntime"]),
        .library(name: "SkyBridgeBoundSessionRuntime", type: .static, targets: ["SkyBridgeBoundSessionRuntime"]),
        .library(name: "SkyBridgeCore", targets: ["SkyBridgeCore"]),
        .library(name: "SkyBridgeUI", targets: ["SkyBridgeUI"]),
        .library(name: "SkyBridgeVisualParity", targets: ["SkyBridgeVisualParity"]),
        // 中文注释：导出 OQSRAII 作为示例静态库，便于独立链接与集成
        .library(name: "OQSRAII", targets: ["OQSRAII"]),
        // 小组件共享数据模型 - 主 App 和 Widget Extension 共用
        .library(name: "SkyBridgeWidgetShared", targets: ["SkyBridgeWidgetShared"])
    ],
    dependencies: [
        .package(url: "https://github.com/apple/swift-collections", from: "1.7.6"),
        .package(url: "https://github.com/apple/swift-nio-ssh", from: "0.15.1"),
        // SkyBridgeCore imports Crypto directly for SSH key parsing/authentication. Keep this
        // dependency explicit instead of relying on NIOSSH's private transitive dependency.
        .package(url: "https://github.com/apple/swift-crypto", from: "5.1.1"),
        // ASN.1/DER 解析库：用于 PEM/PKCS#8 私钥解析（Ed25519）
        .package(url: "https://github.com/apple/swift-asn1", from: "1.7.4"),
        // WebRTC (ICE / DataChannel) - 跨网连接基础设施（走 STUN/TURN）。
        // Binary dependencies are exact-pinned so a future upstream release cannot silently
        // replace reviewed native bytes during a clean resolve.
        .package(url: "https://github.com/stasel/WebRTC", exact: "158.0.0"),
        .package(path: "Packages/SkyBridgeCameraKit"),
        .package(path: "Packages/SkyBridgeWeatherRendering")
    ],
    targets: [
        .binaryTarget(
            name: "liboqs",
            path: "Sources/Vendor/liboqs.xcframework"
        ),
        // Q-Periapt ABI2 PolicyBound hybrid KEM (ML-KEM-768 + X25519) FFI.
        // Admission requires an authenticated signed-policy session and remains
        // beta/default-off; the binary artifact is pinned by release provenance.
        .binaryTarget(
            name: "QPeriaptFFI",
            path: "Sources/Vendor/qperiapt.xcframework"
        ),
        .binaryTarget(
            name: "BoundSessionFFI",
            path: "Sources/Vendor/boundsession.xcframework"
        ),
        .binaryTarget(
            name: "libopus",
            path: "Sources/Vendor/libopus.xcframework"
        ),
        .binaryTarget(
            name: "libflac",
            path: "Sources/Vendor/libflac.xcframework"
        ),
        // Source-locked ALAC-only framework; the codec's private symbols do not enter app scope.
        .binaryTarget(
            name: "CSkyBridgeALAC",
            path: "Sources/Vendor/alac.xcframework"
        ),
        // The binary contributes only the pinned static library and FLAC headers. This wrapper
        // owns its Swift module, avoiding shared binary include/module.modulemap collisions.
        .target(
            name: "CSkyBridgeFLAC",
            dependencies: ["libflac"],
            path: "Sources/CSkyBridgeFLAC",
            publicHeadersPath: "include",
            cSettings: [.unsafeFlags(latestCStandardFlags + ["-Wall", "-Wextra", "-Werror", "-pedantic"])]
        ),
        .target(
            name: "OQSRAII",
            dependencies: ["liboqs"],
            path: "Sources/OQSRAII",
            publicHeadersPath: "include",
            cxxSettings: [
                // 中文注释：启用 C++23 支持，统一 Apple 端原生桥接目标的语言标准。
                .unsafeFlags(latestCXXStandardFlags)
            ]
        ),
        // Q-Periapt FFI 的 C 包装目标（mirror OQSRAII）。
        //
        // 动机：qperiapt.xcframework 与 liboqs.xcframework 都会把 module.modulemap 放进共享的
        // Release/include/ 目录，导致 Xcode 报 "Multiple commands produce
        // '.../Release/include/module.modulemap'"。OQSRAII 的成熟做法是：liboqs 仅作 .binaryTarget
        // 提供静态库，由一个常规 C/C++ 目标 OQSRAII 消费（Swift `import OQSRAII`），SwiftPM 在该目标
        // 自有模块目录里自动生成模块，不与共享 include 冲突。这里对 QPeriaptFFI 完全照搬：
        //   - QPeriaptFFI（binaryTarget）只贡献 libq_periapt_ffi_abi2.a，不再携带任何 module.modulemap；
        //   - CQPeriapt 自带一份 q_periapt.h（vendored，与 OQSRAII 自带 OQSRAII.h 同构），通过伞头
        //     CQPeriapt.h 重新导出 C ABI；SwiftPM 为 CQPeriapt 自动生成模块映射；
        //   - Swift 端改为 `import CQPeriapt`（替代 `import QPeriaptFFI`）。
        // q_periapt_* 符号不变，仅模块名变化。
        .target(
            name: "CQPeriapt",
            dependencies: ["QPeriaptFFI"],
            path: "Sources/CQPeriapt",
            publicHeadersPath: "include"
        ),
        .target(
            name: "CBoundSession",
            dependencies: ["BoundSessionFFI"],
            path: "Sources/CBoundSession",
            publicHeadersPath: "include",
            cSettings: [
                .unsafeFlags(
                    latestCStandardFlags + ["-Wall", "-Wextra", "-Werror", "-pedantic"]
                )
            ]
        ),
        .target(
            name: "SkyBridgeBoundSessionRuntime",
            dependencies: ["CBoundSession"],
            path: "Sources/SkyBridgeBoundSessionRuntime",
            swiftSettings: [.enableUpcomingFeature("StrictConcurrency")]
        ),
        .target(
            name: "SkyBridgeQPeriaptRuntime",
            dependencies: ["CQPeriapt", "SkyBridgeProtocolCore"],
            path: "Sources/SkyBridgeQPeriaptRuntime",
            resources: [.copy("Resources/Q-Periapt-0.2.0-notices.zip")],
            swiftSettings: [
                .enableUpcomingFeature("StrictConcurrency")
            ]
        ),
        .target(
            name: "FreeRDPBridge",
            // FreeRDP is deliberately not a link-time dependency. The bridge compiles against
            // the pinned public headers below and loads the packaged, verified dylib closure via
            // dlopen/dlsym at runtime. Keeping static archives here would create a second ABI source.
            dependencies: [],
            path: "Sources/FreeRDPBridge",
            publicHeadersPath: "include",
            cSettings: [
                .unsafeFlags(latestCStandardFlags),
                // Apple Silicon 优化编译选项（不要手动定义 TARGET_CPU_*，由 SDK/编译器根据架构提供）
                .define("APPLE_SILICON_OPTIMIZED", to: "1"),
                // The reviewed runtime is built without WinPR's deprecated 3.x API surface.
                // Compile the bridge against the same header surface to prevent ABI drift.
                .define("WITHOUT_WINPR_3x_DEPRECATED", to: "1"),
                .define("WITHOUT_FREERDP_3x_DEPRECATED", to: "1"),
                // 真实 FreeRDP/WinPR 3.30.0 头（与 Sources/Vendor/FreeRDPDylibs 的 dylib 版本一一对应）。
                // 让结构体偏移与设置枚举值由编译器解析，取代此前的占位 opaque 类型 + 硬编码 slot/伪造常量。
                .headerSearchPath("../Vendor/FreeRDPHeaders/include")
            ],
            linkerSettings: [
                .linkedFramework("CoreGraphics"),
                .linkedFramework("Security")
            ]
        ),
        .target(
            name: "SkyBridgeSmokeSupport",
            dependencies: [],
            path: "Sources/SkyBridgeSmokeSupport",
            swiftSettings: [
                .enableUpcomingFeature("StrictConcurrency")
            ]
        ),
        .target(
            name: "SkyBridgeBenchmarkSupport",
            dependencies: ["SkyBridgeCore"],
            path: "Sources/SkyBridgeBenchmarkSupport",
            swiftSettings: [
                .enableUpcomingFeature("StrictConcurrency")
            ]
        ),
        .executableTarget(
            name: "LocalLanInteropHost",
            dependencies: [
                "SkyBridgeCore",
                "SkyBridgeSmokeSupport",
                "SkyBridgeUI"
            ],
            path: "Sources/LocalLanInteropHost",
            swiftSettings: [
                .enableUpcomingFeature("StrictConcurrency")
            ]
        ),
        .executableTarget(
            name: "LocalLanSmokeSourceHost",
            dependencies: [
                "SkyBridgeSmokeSupport"
            ],
            path: "Sources/LocalLanSmokeSourceHost",
            swiftSettings: [
                .enableUpcomingFeature("StrictConcurrency")
            ]
        ),
        .executableTarget(
            name: "CurrentPathProbe",
            dependencies: [
                "SkyBridgeCore",
                "SkyBridgeProtocolCore",
                "SkyBridgeAppleTransport"
            ],
            path: "Sources/CurrentPathProbe",
            swiftSettings: [
                .enableUpcomingFeature("StrictConcurrency")
            ]
        ),
        // Real second-OS-process probe for the messaging repository sidecar
        // lock. The persistence test target depends on it so `swift test`
        // always builds it before the cross-process lock tests run.
        .executableTarget(
            name: "MessagingRepositoryLockProbe",
            dependencies: ["SkyBridgeMessagePersistence"],
            path: "Sources/MessagingRepositoryLockProbe",
            swiftSettings: [
                .enableUpcomingFeature("StrictConcurrency")
            ]
        ),
        .target(
            name: "NoiseKit",
            dependencies: [],
            path: "Sources/NoiseKit"
        ),
        .target(
            name: "SkyBridgeProtocolCore",
            dependencies: [],
            path: "Sources/SkyBridgeProtocolCore",
            swiftSettings: [
                .enableUpcomingFeature("StrictConcurrency")
            ],
            linkerSettings: [
                .linkedFramework("CryptoKit")
            ]
        ),
        .target(
            name: "SkyBridgeMessagePersistence",
            dependencies: [.product(name: "Crypto", package: "swift-crypto")],
            path: "Sources/SkyBridgeMessagePersistence",
            swiftSettings: [
                .enableUpcomingFeature("StrictConcurrency")
            ],
            linkerSettings: [
                .linkedLibrary("sqlite3")
            ]
        ),
        .target(
            name: "CSkyBridgeUSBHost",
            path: "Sources/CSkyBridgeUSBHost",
            publicHeadersPath: "include",
            cSettings: [.unsafeFlags(latestCStandardFlags + ["-Wall", "-Wextra", "-Werror"])],
            linkerSettings: [
                .linkedFramework("IOKit", .when(platforms: [.macOS])),
                .linkedFramework("CoreFoundation", .when(platforms: [.macOS]))
            ]
        ),
        .target(
            name: "SkyBridgeAppleTransport",
            dependencies: [
                "SkyBridgeProtocolCore",
                .target(name: "CSkyBridgeUSBHost", condition: .when(platforms: [.macOS]))
            ],
            path: "Sources/SkyBridgeAppleTransport",
            swiftSettings: [
                .enableUpcomingFeature("StrictConcurrency")
            ],
            linkerSettings: [
                .linkedFramework("Network"),
                .linkedFramework("CoreBluetooth")
            ]
        ),
        .target(
            name: "WebRTCAudioDeviceBridge",
            dependencies: [
                .product(name: "WebRTC", package: "WebRTC")
            ],
            path: "Sources/WebRTCAudioDeviceBridge",
            publicHeadersPath: "include",
            cSettings: [
                .unsafeFlags(latestCStandardFlags),
                .unsafeFlags(
                    ["-I", webRTCAudioDeviceHeaderOverlayPath],
                    .when(platforms: [.macOS])
                )
            ],
            linkerSettings: [
                .linkedFramework("AudioToolbox")
            ]
        ),
        .target(
            name: "SkyBridgeWebRTCRuntime",
            dependencies: [
                "SkyBridgeProtocolCore",
                .product(name: "WebRTC", package: "WebRTC"),
                .target(
                    name: "WebRTCAudioDeviceBridge",
                    condition: .when(platforms: [.macOS])
                )
            ],
            path: "Sources/SkyBridgeWebRTCRuntime",
            swiftSettings: [
                .enableUpcomingFeature("StrictConcurrency")
            ]
        ),
        .target(
            name: "CSkyBridgeAudioOutput",
            path: "Sources/CSkyBridgeAudioOutput",
            exclude: ["tests"],
            sources: ["AudioOutput.c"],
            publicHeadersPath: "include",
            cSettings: [.unsafeFlags(latestCStandardFlags)],
            linkerSettings: [.linkedFramework("CoreAudio", .when(platforms: [.macOS]))]
        ),
        .target(
            name: "CSkyBridgeBootWitness",
            path: "Sources/CSkyBridgeBootWitness",
            publicHeadersPath: "include",
            cSettings: [.unsafeFlags(latestCStandardFlags + ["-Wall", "-Wextra", "-Werror"])]
        ),
        .target(
            name: "CSkyBridgeOpusShim",
            dependencies: ["libopus"],
            path: "Sources/CSkyBridgeOpusShim",
            publicHeadersPath: "include",
            cSettings: [
                .unsafeFlags(latestCStandardFlags)
            ]
        ),
        .target(
            name: "SkyBridgeOpus",
            dependencies: [
                "CSkyBridgeOpusShim"
            ],
            path: "Sources/SkyBridgeOpus",
            swiftSettings: [
                .enableUpcomingFeature("StrictConcurrency")
            ]
        ),
        .target(
            name: "SkyBridgeAudioFile",
            dependencies: ["SkyBridgeProtocolCore", "CSkyBridgeFLAC", "CSkyBridgeALAC"],
            path: "Sources/SkyBridgeAudioFile",
            swiftSettings: [.enableUpcomingFeature("StrictConcurrency")],
            linkerSettings: [.linkedFramework("AVFAudio")]
        ),
        .target(
            name: "SkyBridgeRealtimeMedia",
            dependencies: [
                "SkyBridgeProtocolCore",
                "SkyBridgeAppleTransport",
                "SkyBridgeOpus"
            ],
            path: "Sources/SkyBridgeRealtimeMedia",
            swiftSettings: [
                .enableUpcomingFeature("StrictConcurrency")
            ],
            linkerSettings: [
                .linkedFramework("CryptoKit"),
                .linkedFramework("Network")
            ]
        ),
        .target(
            name: "SkyBridgeCore",
            dependencies: [
                "SkyBridgeProtocolCore",
                "SkyBridgeMessagePersistence",
                .target(name: "PrivateSensorBridge", condition: .when(platforms: [.macOS])),
                "SkyBridgeAppleTransport",
                "SkyBridgeWebRTCRuntime",
                "SkyBridgeOpus",
                "SkyBridgeRealtimeMedia",
                .target(name: "CSkyBridgeAudioOutput", condition: .when(platforms: [.macOS])),
                .target(name: "SkyBridgeAudioFile", condition: .when(platforms: [.macOS])),
                .target(name: "FreeRDPBridge", condition: .when(platforms: [.macOS])),
                "WebRTCAudioDeviceBridge",
                .product(name: "OrderedCollections", package: "swift-collections"),
                .product(name: "NIOSSH", package: "swift-nio-ssh"),
                .product(name: "Crypto", package: "swift-crypto"),
                .product(name: "SwiftASN1", package: "swift-asn1"),
                .product(name: "WebRTC", package: "WebRTC"),
                .product(name: "SkyBridgeCameraKit", package: "SkyBridgeCameraKit"),
                .product(name: "SkyBridgeWeatherRendering", package: "SkyBridgeWeatherRendering"),
                "liboqs",
                "OQSRAII",
                "SkyBridgeQPeriaptRuntime",
                "CBoundSession",
                "SkyBridgeBoundSessionRuntime",
                "SkyBridgeWidgetShared"
            ] + smokeSupportProductionDependencies,
            path: "Sources/SkyBridgeCore",
            // 排除文档文件，避免未处理文件警告 - 符合 Swift 6.3 最佳实践
            exclude: [
                "RemoteDesktop/UltraStream/README.md",
                "Weather/PerformanceOptimization.md"
            ],
            resources: [
                .process("Resources"),
                metalResource("RemoteDesktop/RemoteDesktopShaders.metal"),
                metalResource("RemoteDesktop/Shaders/RemoteDesktopPassthrough.metal"),
                metalResource("RemoteDesktop/Shaders/RemoteDesktopHDR.metal"),
                metalResource("Rendering/Metal4Shaders.metal"),
                metalResource("Rendering/AuroraShaders.metal"),
                metalResource("Shaders/WeatherParticleShaders.metal"),
                metalResource("Rendering/WeatherShaders.metal"),
                metalResource("Weather/RainShaders.metal"),
                metalResource("Weather/HazeShaders.metal"),
                metalResource("Weather/HazeParticleShaders.metal")
                // 注意：PerformanceOptimization.md 已在 exclude 中，不需要在 resources 中处理
            ],
            swiftSettings: ([
                // Apple Silicon特定优化
                .define("APPLE_SILICON_OPTIMIZED"),
                .define("ARM64_NATIVE"),
                // Swift 6.3 严格并发控制
                .enableUpcomingFeature("StrictConcurrency"),
                .define("OQS_ENABLED"),
            ]
                + (enableApplePQCSDK ? [.define("HAS_APPLE_PQC_SDK")] : [])
                + smokeIdentityRuntimeProductionSwiftSettings),
            linkerSettings: [
                .linkedFramework("Metal"),
                .linkedFramework("MetalKit"),
                .linkedFramework("MetalFX"),
                .linkedFramework("VideoToolbox"),
                .linkedFramework("UserNotifications"),
                .linkedFramework("Security"),
                .linkedFramework("CryptoKit"), // macOS 26+ 后量子加密支持（HPKE X-Wing, ML-KEM）
                .linkedFramework("Network"), // 原生 WebSocket 与网络路径迁移支持
                // Apple Silicon性能框架
                .linkedFramework("Accelerate"), // 向量化计算优化
                .linkedFramework("MetalPerformanceShaders"), // GPU加速计算
                // macOS 系统框架
                .linkedFramework("AppKit", .when(platforms: [.macOS])),
                .linkedFramework("IOKit", .when(platforms: [.macOS])),
                .linkedFramework("CoreWLAN", .when(platforms: [.macOS])),
                .linkedFramework("ScreenCaptureKit", .when(platforms: [.macOS])),
                .linkedFramework("CoreGraphics"),
                .linkedFramework("CoreVideo"),
                .linkedFramework("AVFoundation"),
                .linkedFramework("CoreBluetooth"),
                .linkedFramework("LocalAuthentication"),
                .linkedFramework("SystemConfiguration"),
                .linkedFramework("CoreLocation"),
                .linkedFramework("CloudKit"),
                // 中文注释：移除静默链接器告警，严格清0依赖对象版本配置由 XCFramework 重建保障
            ]
        ),
        .target(
            name: "SkyBridgeVisualParity",
            dependencies: [],
            path: "Sources/SkyBridgeVisualParity"
        ),
        .target(
            name: "SkyBridgeUI",
            dependencies: [
                "SkyBridgeCore"
            ],
            path: "Sources/SkyBridgeUI",
            swiftSettings: [
                // Apple Silicon特定优化
                .define("APPLE_SILICON_OPTIMIZED"),
                .define("ARM64_NATIVE"),
                // Swift 6.3 严格并发控制
                .enableUpcomingFeature("StrictConcurrency"),
            ],
            linkerSettings: [
                .linkedFramework("SwiftUI")
            ]
        ),
        .testTarget(
            name: "SkyBridgeCoreTests",
            dependencies: [
                "SkyBridgeCore",
                "SkyBridgeAudioFile",
                "SkyBridgeProtocolCore",
                "SkyBridgeAppleTransport",
                "SkyBridgeWebRTCRuntime",
                "SkyBridgeQPeriaptRuntime",
                "SkyBridgeUI",
                "SkyBridgeOpus",
                "SkyBridgeRealtimeMedia",
                "CBoundSession",
                "CQPeriapt",
                "OQSRAII",
                "SkyBridgeBenchmarkSupport",
                "SkyBridgeSmokeSupport",
                "PrivateSensorBridge"
            ],
            path: "Tests/SkyBridgeCoreTests",
            exclude: [
            ],
            resources: [
                .copy("Fixtures/AudioStreaming/audio-streaming-v1-vectors.json"),
                .copy("Fixtures/AudioStreaming/audio-opus-v1-vectors.json"),
                .copy("Fixtures/AudioStreaming/audio-bluetooth-binding-v1.json"),
                .copy("Fixtures/AudioStreaming/audio-bluetooth-channel-v1.json"),
                .copy("Fixtures/AudioStreaming/flac-metadata-v1-vectors.json"),
                .copy("Fixtures/AudioStreaming/alac-m4a-metadata-v1.json"),
                .copy("Fixtures/AudioStreaming/alac-packet-index-v1.json"),
                .copy("Fixtures/AudioStreaming/alac-decoder-v1"),
                .copy("Fixtures/AudioStreaming/opus-decoder-v1.json"),
                .copy("Fixtures/AudioStreaming/opus-product-encoder-v1.json"),
                .copy("Fixtures/AudioStreaming/flac-decoder-v1"),
                .copy("Fixtures/QPeriaptABI2/signed-policy-vectors.json"),
                .copy("Fixtures/QPeriaptABI2/skr2-golden.json"),
                .copy("Fixtures/SKR3/skr3-golden.json"),
                .copy("Fixtures/RemoteSessionEnd/session-ended-v1.json"),
                .copy("Fixtures/AppleCompatibilityVectors/inputs.json"),
                .copy("Fixtures/AppleCompatibilityVectors/wire-reference.json"),
                .copy("Fixtures/BoundSession/bound-session-run-evidence-v2.txt")
            ],
            swiftSettings: ([
            ] + (enableApplePQCSDK ? [
                // 与 SkyBridgeCore 保持一致：否则测试中的 `#if HAS_APPLE_PQC_SDK` 分支会与被测模块不一致
                .define("HAS_APPLE_PQC_SDK")
            ] : [])),
        ),
        .testTarget(
            name: "SkyBridgeCompassAppTests",
            dependencies: ["SkyBridgeCompassApp", "SkyBridgeCore", "SkyBridgeProtocolCore"],
            // SwiftPM supplies the test-bundle runtime search paths. Adding
            // the product-root rpath here or in CoreTests duplicates that entry.
            path: "Tests/SkyBridgeCompassAppTests"
        ),
        .testTarget(
            name: "SkyBridgeMessagePersistenceTests",
            dependencies: [
                "SkyBridgeMessagePersistence",
                "MessagingRepositoryLockProbe"
            ],
            path: "Tests/SkyBridgeMessagePersistenceTests",
            swiftSettings: [
                .enableUpcomingFeature("StrictConcurrency")
            ]
        ),
        .testTarget(
            name: "SkyBridgeQPeriaptRuntimeTests",
            dependencies: ["SkyBridgeQPeriaptRuntime"],
            path: "Tests/SkyBridgeQPeriaptRuntimeTests"
        ),
        .testTarget(
            name: "HandshakeBenchRunnerTests",
            dependencies: ["HandshakeBenchRunner", "SkyBridgeCore"],
            path: "Tests/HandshakeBenchRunnerTests"
        ),
        .testTarget(
            name: "SkyBridgeBenchTests",
            dependencies: [
                "SkyBridgeCore",
                "OQSRAII",
                "NoiseKit",
                "SkyBridgeBenchmarkSupport"
            ],
            path: "Tests/SkyBridgeBenchTests",
            swiftSettings: (enableApplePQCSDK ? [
                .define("HAS_APPLE_PQC_SDK")
            ] : [])
        ),
        // 小组件共享模型测试
        .testTarget(
            name: "SkyBridgeWidgetSharedTests",
            dependencies: [
                "SkyBridgeWidgetShared"
            ],
            path: "Tests/SkyBridgeWidgetSharedTests",
            swiftSettings: [
                .enableUpcomingFeature("StrictConcurrency")
            ]
        ),
        .executableTarget(
            name: "SkyBridgeCompassApp",
            dependencies: [
                "SkyBridgeCore",
                "SkyBridgeUI",
                "SkyBridgeVisualParity",
                .product(name: "SkyBridgeWeatherRendering", package: "SkyBridgeWeatherRendering"),
                .product(name: "OrderedCollections", package: "swift-collections")
            ] + smokeSupportProductionDependencies,
            path: "Sources/SkyBridgeCompassApp",
            // 排除配置文件和文档 - 符合 Swift 6.3 最佳实践
            exclude: [
                "Info.plist",
                "Resources/AppIcon.icon",
                "Resources/AppIcon.icns",
                "Resources/AppIconDock.icns",
                "Resources/AppIconDock.png",
                "Resources/AppIconMaster.png",
                "Resources/AppIconMaster.svg",
                "Resources/Assets.xcassets",
                "Resources/BrandIcon.png",
                "Resources/Icons",
                "Resources/SkyBridgeCompassApp.entitlements",
                "Resources/app-icon.svg",
                "Resources/app_icon.png",
                "SkyBridgeCompassApp.entitlements",
                "SkyBridgeCompassApp.packaging.entitlements",
                "SkyBridgeCompassApp.native.packaging.entitlements"
            ],
            resources: [
                // Process the development-only Resources directory; release packaging installs precomposed icon assets separately.
                .process("Resources"),
                // 全页面雾霾效果着色器
            ],
            swiftSettings: [
                // Apple Silicon特定优化
                .enableUpcomingFeature("StrictConcurrency"),
                .define("APPLE_SILICON_OPTIMIZED"),
            ],
            linkerSettings: macOSAppPlatformLink + [
                .linkedFramework("AppIntents"),
                .linkedFramework("WidgetKit"),
                .linkedFramework("SwiftUI"),
                .linkedFramework("AuthenticationServices"),
                .linkedFramework("WebKit"),
                .unsafeFlags([
                    "-Xlinker",
                    "-sectcreate",
                    "-Xlinker",
                    "__TEXT",
                    "-Xlinker",
                    "__info_plist",
                    "-Xlinker",
                    macOSAppInfoPlistPath
                ], .when(platforms: [.macOS])),
                // 中文注释：移除静默链接器告警，依赖库目标版本已统一为 14.0
            ]
        ),
        .executableTarget(
            name: "MacUIBaselineCapture",
            dependencies: ["SkyBridgeVisualParity"],
            path: "Sources/MacUIBaselineCapture",
            linkerSettings: [
                .linkedFramework("AppKit"),
                .linkedFramework("SwiftUI")
            ]
        ),
        .executableTarget(
            name: "LocalWebRTCSmokeHost",
            dependencies: [
                "SkyBridgeCore",
                "SkyBridgeSmokeSupport"
            ],
            path: "Sources/LocalWebRTCSmokeHost",
            swiftSettings: [
                .enableUpcomingFeature("StrictConcurrency"),
                .define("APPLE_SILICON_OPTIMIZED"),
            ],
            linkerSettings: [
                .linkedFramework("AppKit")
            ]
        ),
        .executableTarget(
            name: "BaselineBenchRunner",
            dependencies: [
                "SkyBridgeCore",
                "NoiseKit",
                "SkyBridgeBenchmarkSupport"
            ],
            path: "Sources/BaselineBenchRunner",
            linkerSettings: [
                .linkedFramework("Network"),
                .linkedFramework("Security"),
                .linkedFramework("CryptoKit")
            ]
        ),
        .executableTarget(
            name: "HandshakeBenchRunner",
            dependencies: [
                "SkyBridgeCore",
                "OQSRAII",
                "SkyBridgeBenchmarkSupport",
                "SkyBridgeQPeriaptRuntime"
            ],
            path: "Sources/HandshakeBenchRunner",
            swiftSettings: (enableApplePQCSDK ? [.define("HAS_APPLE_PQC_SDK")] : []),
            linkerSettings: [
                .linkedFramework("CryptoKit")
            ]
        ),
        .executableTarget(
            name: "MessageSizeBenchRunner",
            dependencies: [
                "SkyBridgeCore"
            ],
            path: "Sources/MessageSizeBenchRunner"
        ),
        // 小组件共享数据模型 - 轻量级，无外部依赖
        .target(
            name: "SkyBridgeWidgetShared",
            dependencies: [],
            path: "Sources/SkyBridgeWidgetShared",
            swiftSettings: [
                .enableUpcomingFeature("StrictConcurrency")
            ]
        ),
        .executableTarget(
            name: "SkyBridgeCompassWidgets",
            dependencies: [
                "SkyBridgeWidgetShared"
            ],
            path: "Sources/SkyBridgeCompassWidgets",
            exclude: ["Info.plist", "SkyBridgeCompassWidgetsExtension.entitlements"],
            linkerSettings: [
                .linkedFramework("WidgetKit"),
                .linkedFramework("SwiftUI")
            ]
        ),
        .target(
            name: "PrivateSensorBridgeC",
            dependencies: [],
            path: "Sources/PrivateSensorBridgeC",
            publicHeadersPath: "include",
            cSettings: [
                .unsafeFlags(latestCStandardFlags)
            ],
            linkerSettings: [
                .linkedFramework("IOKit"),
                .linkedFramework("CoreFoundation")
            ]
        ),
        .target(
            name: "PrivateSensorBridge",
            dependencies: ["PrivateSensorBridgeC"],
            path: "Sources/PrivateSensorBridge",
            linkerSettings: [
                .linkedFramework("IOKit"),
                .linkedFramework("CoreFoundation")
            ]
        ),
        .executableTarget(
            name: "PowerMetricsHelper",
            dependencies: ["PrivateSensorBridge"],
            path: "Sources/PowerMetricsHelper",
            exclude: ["Info.plist", "com.skybridge.PowerMetricsHelper.plist"], // 排除 plist 文件，它们由系统管理
            linkerSettings: [
                .linkedFramework("Foundation")
            ]
        ),
        // XPC Helper for isolated regex matching (ReDoS protection)
        // Minimal privileges: no file system, no network, stateless
        .executableTarget(
            name: "RegexMatchingHelper",
            dependencies: [],
            path: "Sources/RegexMatchingHelper",
            exclude: ["RegexMatchingHelper.entitlements"],
            swiftSettings: [
                .enableUpcomingFeature("StrictConcurrency")
            ],
            linkerSettings: [
                .linkedFramework("Foundation")
            ]
        )
    ],
    swiftLanguageModes: [
        .v6 // 启用 Swift 6.3 完整语言模式，包括严格并发检查和新特性
    ]
)

// Runtime framework locations belong to executable consumers. XCTest builds also inject their
// loader path into executable products. An executable-relative path serves standalone launches
// without duplicating that loader entry or propagating library-level rpaths to XCTest.
// Development executables use adjacent frameworks, packaged macOS apps use Contents/Frameworks.
let audioTargetsByName = Dictionary(uniqueKeysWithValues: package.targets.map { ($0.name, $0) })
func usesALACFramework(_ name: String, targets: [String: Target]) -> Bool {
    var visited = Set<String>()
    func visit(_ name: String) -> Bool {
        if name == "CSkyBridgeALAC" { return true }
        guard visited.insert(name).inserted, let target = targets[name] else { return false }
        return target.dependencies.contains { dependency in
            switch dependency {
            case .targetItem(let name, _), .byNameItem(let name, _): return visit(name)
            case .productItem: return false
            @unknown default: fatalError("Unrecognized package target dependency kind")
            }
        }
    }
    return visit(name)
}
for target in package.targets where target.type == .executable && usesALACFramework(target.name, targets: audioTargetsByName) {
    target.linkerSettings = (target.linkerSettings ?? []) + [
        .unsafeFlags(["-Xlinker", "-rpath", "-Xlinker", "@executable_path",
                      "-Xlinker", "-rpath", "-Xlinker", "@executable_path/../Frameworks"],
                     .when(platforms: [.macOS]))
    ]
}
