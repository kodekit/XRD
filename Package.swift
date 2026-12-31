// swift-tools-version:6.0
import PackageDescription

#if os(macOS)
let deps = Context.packageDirectory + "/deps/darwin-x86_64"
let system: [LinkerSetting] = [
    .unsafeFlags([deps + "/lib/libssl.a", deps + "/lib/libcrypto.a"]),
    .linkedLibrary("z"), .linkedLibrary("iconv"),
    .linkedFramework("AudioToolbox"), .linkedFramework("AVFoundation"), .linkedFramework("CoreAudio"),
    .linkedFramework("CoreFoundation"), .linkedFramework("CoreGraphics"), .linkedFramework("CoreMedia"),
    .linkedFramework("CoreVideo"), .linkedFramework("Foundation"), .linkedFramework("ImageIO"),
    .linkedFramework("IOKit"), .linkedFramework("Security"), .linkedFramework("VideoToolbox"),
    .linkedFramework("Carbon"), .linkedFramework("AppKit"),
]
#else
let deps = Context.packageDirectory + "/deps/linux-x86_64"
let system: [LinkerSetting] = ["ssl", "crypto", "z", "openh264", "icuuc", "icui18n", "turbojpeg"].map { .linkedLibrary($0) }
#endif

let includes: [CSetting] = [.unsafeFlags(["-I\(deps)/include", "-I\(deps)/include/freerdp3", "-I\(deps)/include/winpr3"])]
#if os(macOS)
let freerdp: [LinkerSetting] = [.unsafeFlags(["-L\(deps)/lib"])] + ["freerdp-client3", "freerdp3", "winpr3"].map { .linkedLibrary($0) }
#else
// The three need each other. Do not switch to lld instead: with Swift 6.4 it breaks Codable at run time.
let freerdp: [LinkerSetting] = [.unsafeFlags(["-L\(deps)/lib", "-Xlinker", "--start-group", "-lfreerdp-client3", "-lfreerdp3", "-lwinpr3", "-Xlinker", "--end-group"])]
#endif

#if os(macOS)
let jpeg: [Target.Dependency] = []
#else
let jpeg: [Target.Dependency] = ["CTurboJPEG"]   // Linux development only: ImageIO does this job on the Mac
#endif

var targets: [Target] = [
    .target(name: "CXRD", cSettings: includes, linkerSettings: freerdp + system),
    .target(name: "XRDKit", dependencies: ["CXRD"] + jpeg),
    .executableTarget(name: "xrd-probe", dependencies: ["XRDKit"]),
    .testTarget(name: "XRDKitTests", dependencies: ["XRDKit"], resources: [.copy("Fixtures")]),
]
#if os(macOS)
targets.append(.executableTarget(name: "XRD", dependencies: ["XRDKit"]))
#else
targets.append(.systemLibrary(name: "CTurboJPEG"))
#endif

let package = Package(name: "XRD", platforms: [.macOS("26.0")], targets: targets, swiftLanguageModes: [.v5])
