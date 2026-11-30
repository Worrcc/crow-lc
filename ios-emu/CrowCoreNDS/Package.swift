// swift-tools-version:5.9
// melonDS 0.9.3 libretro port (GPL-3.0; software renderer, no JIT/threads/OpenGL) behind CrowRetroAPI.
import PackageDescription

let defs: [CSetting] = [
    .headerSearchPath("."),
    .headerSearchPath("libretro"),
    .headerSearchPath("libretro/libretro-common/include"),
    .headerSearchPath("melon"),
    .headerSearchPath("melon/teakra/include"),
    .headerSearchPath("melon/teakra/src"),
    .headerSearchPath("melon/xxhash"),
    .headerSearchPath("melon/fatfs"),
    .define("__LIBRETRO__"),
    .define("HAVE_STRINGS_H"),
    .define("IOS"),
    .define("NDEBUG"),
]
let cxxDefs: [CXXSetting] = [
    .headerSearchPath("."),
    .headerSearchPath("libretro"),
    .headerSearchPath("libretro/libretro-common/include"),
    .headerSearchPath("melon"),
    .headerSearchPath("melon/teakra/include"),
    .headerSearchPath("melon/teakra/src"),
    .headerSearchPath("melon/xxhash"),
    .headerSearchPath("melon/fatfs"),
    .define("__LIBRETRO__"),
    .define("HAVE_STRINGS_H"),
    .define("IOS"),
    .define("NDEBUG"),
    .define("MELONDS_VERSION", to: "\"0.9.3\""),
]

let package = Package(
    name: "CrowCoreNDS",
    platforms: [.iOS(.v15), .macOS(.v12)],
    products: [
        .library(name: "CrowCoreDS", targets: ["CrowCoreDS"]),
    ],
    dependencies: [
        .package(path: "../CrowRetroAPI"),
    ],
    targets: [
        .target(
            name: "CrowCoreDS",
            dependencies: [.product(name: "CrowRetroAPI", package: "CrowRetroAPI")],
            exclude: [
                "LICENSE-melonds-gpl3.txt",
                "LICENSE-teakra.txt",
                "LICENSE-fatfs.txt",
                "LICENSE-tiny-aes.txt",
                "LICENSE-libretro-common.txt",
            ],
            cSettings: defs,
            cxxSettings: cxxDefs
        ),
    ],
    cLanguageStandard: .c11,
    cxxLanguageStandard: .cxx17
)
