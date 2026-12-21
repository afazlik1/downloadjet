// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "DownloadJet",
    platforms: [.macOS(.v14)],
    products: [
        .executable(name: "DownloadJet", targets: ["DownloadJet"])
    ],
    targets: [
        .target(name: "DownloadCore", exclude: ["download_engine.py"]),
        .executableTarget(
            name: "DownloadJet",
            dependencies: ["DownloadCore"]
        ),
        .executableTarget(
            name: "DownloadCoreChecks",
            dependencies: ["DownloadCore"],
            path: "Tests/DownloadCoreChecks",
            exclude: ["server.py", "proxy.py", "tlsproxy.py"]
        )
    ],
    swiftLanguageModes: [.v6]
)
