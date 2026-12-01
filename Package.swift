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
  targets: [
    .target(name: "Containerization"),
    .testTarget(
      name: "ContainerizationTests",
      dependencies: ["Containerization"]
    ),
  ]
)
