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
    .package(url: "https://github.com/VergeGroup/swift-task-board.git", from: "2.0.0"),
  ],
  targets: [
    .target(
      name: "Containerization",
      dependencies: [
        .product(name: "TaskBoard", package: "swift-task-board"),
      ]
    ),
    .testTarget(
      name: "ContainerizationTests",
      dependencies: ["Containerization"]
    ),
  ]
)
