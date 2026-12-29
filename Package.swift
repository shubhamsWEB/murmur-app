// swift-tools-version: 6.2
import PackageDescription

// Murmur builds on macOS (the app, the CLI and its helpers) and, since the port, the engine and the CLI on
// Linux and Windows too. The manifest picks each platform's pieces: how llama.cpp is linked, the C libraries the engine
// needs where Apple's frameworks aren't there (SQLite, stb, miniz, PDFium: scripts/fetch-vendor.sh puts them in
// Vendor/), and the app, which is macOS only.
let vendor = "\(Context.packageDirectory)/Vendor"

#if os(macOS)
let llamaModule = "Sources/CLlama"                        // static llama.cpp with Metal (scripts/build-llama.sh)
let llamaLink: [LinkerSetting] = [.unsafeFlags(["-L\(vendor)/llama/lib"])]
let engineDependencies: [Target.Dependency] = []
let testDependencies: [Target.Dependency] = []
let engineLink: [LinkerSetting] = []
let portableTargets: [Target] = []
#else
// llama.cpp as shared libraries: ggml's backends (CPU, and CUDA or Vulkan when the machine has them) load at run time
// from beside the helper (`LlamaEmbedder`), so one build runs anywhere. Dev builds find them in Vendor/.
#if os(Windows)
// No rpath on Windows: the DLLs go beside murmur-engine.exe, or on PATH in dev runs. MSVC's C++ runtime needs no
// link line of its own, so the module map differs from Linux's by that.
let runpath: [String] = []
let llamaModule = "Sources/CLlamaWindows"
#else
let runpath = ["-Xlinker", "-rpath", "-Xlinker", "$ORIGIN",
               "-Xlinker", "-rpath", "-Xlinker", "\(vendor)/llama/lib",
               "-Xlinker", "-rpath", "-Xlinker", "\(vendor)/pdfium/lib"]
let llamaModule = "Sources/CLlamaShared"
#endif
let llamaLink: [LinkerSetting] = [.unsafeFlags(["-L\(vendor)/llama/lib"] + runpath)]
let engineDependencies: [Target.Dependency] = ["CSQLite", "CStb", "CMiniz", "CPDFium"]
let testDependencies: [Target.Dependency] = ["CMiniz"]   // the portable readers' tests write zips with it
let engineLink: [LinkerSetting] = [.unsafeFlags(["-L\(vendor)/pdfium/lib"] + runpath)]
let portableTargets: [Target] = [
    // SQLite with FTS5 (Windows has no system SQLite, Linux's may lack FTS5 or its headers).
    .target(name: "CSQLite", path: "Vendor/sqlite", cSettings: [
        .define("SQLITE_ENABLE_FTS5"), .define("SQLITE_THREADSAFE", to: "1"), .define("SQLITE_DQS", to: "0"),
        .define("SQLITE_OMIT_LOAD_EXTENSION"), .unsafeFlags(["-w"]),
    ]),
    // Image decoding, resizing and PNG/JPEG writing (stb_image, stb_image_resize2, stb_image_write). On Windows its file
    // names are UTF-8, opened through the wide-character calls (else a Bengali or Arabic name won't open).
    .target(name: "CStb", path: "Vendor/stb", cSettings: [
        .define("STBI_WINDOWS_UTF8", .when(platforms: [.windows])),
        .define("STBIW_WINDOWS_UTF8", .when(platforms: [.windows])), .unsafeFlags(["-w"]),
    ]),
    // Zip reading, for docx and odt.
    .target(name: "CMiniz", path: "Vendor/miniz", cSettings: [.unsafeFlags(["-w"])]),
    // PDF text and page rendering (Chromium's PDFium, prebuilt).
    .systemLibrary(name: "CPDFium", path: "Sources/CPDFium"),
]
#endif

#if os(macOS)
let appProducts: [Product] = [.executable(name: "MurmurApp", targets: ["MurmurApp"]),
                              .executable(name: "murmur-memory", targets: ["MurmurMemory"]),
                              // A real-time test of split tasks on Murmur Cloud (scripts/split-test.sh).
                              .executable(name: "murmur-split", targets: ["MurmurSplit"])]
let appDependencies: [Package.Dependency] = [
    // In-app updates (the app only). build.sh embeds the framework in Contents/Frameworks and signs it.
    .package(url: "https://github.com/sparkle-project/Sparkle", exact: "2.10.0"),
    // Murmur: on-device speech to text (Parakeet on the Neural Engine). Its text-normalization trait is off: unused.
    .package(url: "https://github.com/FluidInference/FluidAudio.git", exact: "0.17.7", traits: []),
    // Murmur: Whisper models on the Neural Engine (the Hinglish speech models).
    .package(url: "https://github.com/argmaxinc/WhisperKit.git", exact: "1.1.1"),
]
let appTargets: [Target] = [
    // Murmur's commands: the quick patterns, the Ollama router, Mac actions, Claude Code / Codex as helpers.
    .target(name: "AgentKit", swiftSettings: [.swiftLanguageMode(.v5)]),
    // Murmur's own browser for background tasks (docs/background-tasks.md): a Chromium with its own profile and no
    // window, driven over the DevTools pipe; the worker that does a task in it; getting and updating the browser.
    // Foundation only, so it also builds and is tested off the Mac.
    .target(name: "MurmurBrowser", swiftSettings: [.swiftLanguageMode(.v5)]),
    // Catches Objective-C exceptions (AVAudioEngine raises them for a microphone it can't use) so they can't quit Murmur.
    .target(name: "MurmurObjC"),
    // Murmur's dictation: microphone, Parakeet and Whisper, the dictation key, pasting into the focused app, the HUD.
    .target(
        name: "VoiceKit",
        dependencies: ["AgentKit", "MurmurBrowser", "MurmurObjC", "MurmurScreenAgent", "MurmurVoice", "StarlingBrain", .product(name: "FluidAudio", package: "FluidAudio"),
                       .product(name: "WhisperKit", package: "WhisperKit")],
        swiftSettings: [.swiftLanguageMode(.v5)]
    ),
    // The menubar + hotkey app. build.sh wraps it into build.noindex/Murmur.app. (The product can't be called
    // "Murmur": on a case-insensitive disk it would collide with the `murmur-engine` CLI binary.)
    .executableTarget(
        name: "MurmurApp",
        dependencies: ["MurmurIndex", "VoiceKit", "MurmurBrowser", "MurmurScreenAgent", .product(name: "Sparkle", package: "Sparkle")],
        swiftSettings: [.defaultIsolation(MainActor.self)],
        linkerSettings: [.unsafeFlags(["-Xlinker", "-rpath", "-Xlinker", "@executable_path/../Frameworks"])]
    ),
    // Screen memory's helper (Contents/Helpers/murmur-memory): reads the windows you work in, in the background.
    .executableTarget(name: "MurmurMemory", dependencies: ["AgentKit"], swiftSettings: [.swiftLanguageMode(.v5)]),
    .executableTarget(name: "MurmurSplit", dependencies: ["AgentKit"], swiftSettings: [.swiftLanguageMode(.v5)]),
    // Starling (MIT, scripts/licenses/screen-agent-LICENSE.txt): its Swift client as it is (StarlingCore: the line grammar,
    // keys, draw geometry, protocol; StarlingClient: capture, executor, accessibility, the companion overlay), and its
    // brain ported from Python (StarlingBrain: planner loop, decision model, safety gate, session). docs/starling-port.
    .target(name: "StarlingCore", swiftSettings: [.swiftLanguageMode(.v5)]),
    .target(
        name: "StarlingClient",
        dependencies: ["StarlingCore", "MurmurObjC"],
        swiftSettings: [.swiftLanguageMode(.v5)],
        linkerSettings: [
            .linkedFramework("ScreenCaptureKit"), .linkedFramework("AVFoundation"),
            .linkedFramework("ApplicationServices"), .linkedFramework("AppKit"), .linkedFramework("Carbon"),
            .linkedFramework("CoreAudio"), .linkedFramework("AudioToolbox"), .linkedFramework("ServiceManagement"),
        ]
    ),
    .target(name: "StarlingBrain", dependencies: ["StarlingCore"], swiftSettings: [.swiftLanguageMode(.v5)]),
    // Murmur's commands on that brain ("Use the new agent brain", off by default): the screen and the Mac's input
    // through StarlingClient, the provider Murmur uses for commands.
    .target(name: "MurmurScreenAgent", dependencies: ["StarlingBrain", "StarlingClient", "StarlingCore"],
            swiftSettings: [.swiftLanguageMode(.v5)]),
    .testTarget(name: "StarlingCoreTests", dependencies: ["StarlingCore"], swiftSettings: [.swiftLanguageMode(.v5)]),
    .testTarget(name: "StarlingBrainTests", dependencies: ["StarlingBrain"], swiftSettings: [.swiftLanguageMode(.v5)]),
    // Opening a file by what was said: real requests from the log, so a fix can't quietly come undone.
    .testTarget(name: "AgentKitTests", dependencies: ["AgentKit"], swiftSettings: [.swiftLanguageMode(.v5)]),
    // Against a real Chromium (Murmur's own once installed, else Google Chrome) with throwaway profiles and pages
    // served from this Mac; skipped where there's no browser.
    .testTarget(name: "MurmurBrowserTests", dependencies: ["MurmurBrowser"], swiftSettings: [.swiftLanguageMode(.v5)]),
    .testTarget(name: "VoiceKitTests", dependencies: ["VoiceKit", "StarlingBrain"], swiftSettings: [.swiftLanguageMode(.v5)]),
    // Live mode's portable half and the brain side of a Live session, with a fake realtime socket.
    .testTarget(name: "MurmurScreenAgentTests", dependencies: ["MurmurScreenAgent", "StarlingBrain"],
                swiftSettings: [.swiftLanguageMode(.v5)]),
]
#else
let appProducts: [Product] = []
let appDependencies: [Package.Dependency] = []
let appTargets: [Target] = []
#endif

let package = Package(
    name: "Murmur",
    platforms: [.macOS(.v14)],
    products: [
        .executable(name: "murmur-engine", targets: ["MurmurEngine"]),
        .library(name: "MurmurIndex", targets: ["MurmurIndex"]),
    ] + appProducts,
    dependencies: appDependencies,
    targets: portableTargets + [
        // The engine: crawler, extractors, index store, the embedder interface and worker client, search. No UI.
        // Platform/ holds what differs by OS (Apple's frameworks on macOS, the C libraries above elsewhere).
        .target(name: "MurmurIndex", dependencies: engineDependencies, linkerSettings: engineLink),
        // Murmur's English voice: text to sound on the processor, for the Mac app and, in the helper, the Windows one.
        .target(name: "MurmurVoice", swiftSettings: [.swiftLanguageMode(.v5)]),
        // llama.cpp (scripts/build-llama.sh builds it into Vendor/llama) and EmbeddingGemma 2 on it.
        .systemLibrary(name: "CLlama", path: llamaModule),
        .target(name: "LlamaRuntime", dependencies: ["CLlama", "MurmurIndex"], linkerSettings: llamaLink),
        // Developer CLI: estimate / index / search / status / eval. Doubles as the eval harness, and the app runs it as
        // its indexing helper and its query encoder.
        .executableTarget(name: "MurmurEngine", dependencies: ["MurmurIndex", "LlamaRuntime", "MurmurVoice"]),
        // With the voice's own files (Resources/Voice), read by path.
        .testTarget(name: "MurmurVoiceTests", dependencies: ["MurmurVoice"], swiftSettings: [.swiftLanguageMode(.v5)]),
        // Pictures/ holds ImageTests' pictures (scripts/testbed/make_test_pictures.swift), read by path.
        .testTarget(name: "MurmurIndexTests", dependencies: ["MurmurIndex"] + testDependencies,
                    exclude: ["Pictures", "Videos"]),
        // Reference/ holds the fixed inputs and vectors of ReferenceVectorTests, read by path.
        .testTarget(name: "LlamaRuntimeTests", dependencies: ["LlamaRuntime"], exclude: ["Reference"]),
    ] + appTargets
)
