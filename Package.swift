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
    .package(url: "https://github.com/VergeGroup/swift-concurrency-task-manager.git", from: "3.3.0"),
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
