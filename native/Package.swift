// swift-tools-version: 5.10
import PackageDescription

let package = Package(
  name: "AppSnip",
  platforms: [.macOS(.v14)],
  products: [
    .executable(name: "AppSnip", targets: ["AppSnip"]),
    .executable(name: "AppSnipAgent", targets: ["AppSnipAgent"]),
  ],
  targets: [
    .executableTarget(name: "AppSnip"),
    .executableTarget(name: "AppSnipAgent"),
    .testTarget(name: "AppSnipTests", dependencies: ["AppSnip"]),
  ]
)
