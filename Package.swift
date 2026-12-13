// swift-tools-version: 6.0

import PackageDescription

let package = Package(
  name: "swift-containerization",
  platforms: [
    .iOS(.v17),
    .macOS(.v14),
  ],
  products: [
    .library(
      name: "Containerization",
      targets: ["Containerization"]
    ),
  ],
  dependencies: [
    // TaskManager.Mode is available through 3.3.x. Version 3.4 replaces it with TaskMode.
    .package(url: "https://github.com/VergeGroup/swift-concurrency-task-manager.git", .upToNextMinor(from: "3.3.0")),
  ],
  targets: [
    .target(
      name: "Containerization",
      dependencies: [
        .product(name: "ConcurrencyTaskManager", package: "swift-concurrency-task-manager"),
      ]
    ),
    .testTarget(
      name: "ContainerizationTests",
      dependencies: ["Containerization"]
    ),
  ]
)
