// swift-tools-version: 5.9
import Foundation
import PackageDescription

let opusSourceList = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
    .appendingPathComponent("Sources/CPassportOpus/opus_sources.cmake")
let opusSources = try String(contentsOf: opusSourceList, encoding: .utf8)
    .split(separator: "\"")
    .filter { $0.hasSuffix(".c") }
    .map { "opus/" + $0 }

let package = Package(
    name: "PassportCore",
    platforms: [.iOS(.v17), .macOS(.v14)],
    products: [.library(name: "PassportCore", targets: ["PassportCore"])],
    targets: [
        .target(
            name: "CPassportOpus",
            exclude: ["opus_sources.cmake"],
            sources: opusSources,
            cSettings: [
                .headerSearchPath("opus/include"),
                .headerSearchPath("opus"),
                .headerSearchPath("opus/celt"),
                .headerSearchPath("opus/silk"),
                .headerSearchPath("opus/silk/fixed"),
                .headerSearchPath("opus/src"),
                .define("OPUS_BUILD", to: "1"),
                .define("FIXED_POINT", to: "1"),
                .define("VAR_ARRAYS", to: "1"),
                .define("DISABLE_FLOAT_API", to: "1")
            ]
        ),
        .target(name: "PassportCore", dependencies: ["CPassportOpus"]),
        .testTarget(name: "PassportCoreTests", dependencies: ["PassportCore"])
    ]
)
