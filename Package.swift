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
    .library(
      name: "ContainerRuntime",
      targets: ["ContainerRuntime"]
    ),
  ],
  targets: [
    .target(name: "Containerization"),
    .target(
      name: "ContainerRuntime",
      dependencies: ["Containerization"]
    ),
    .testTarget(
      name: "ContainerizationTests",
      dependencies: ["Containerization"]
    ),
    .testTarget(
      name: "ContainerRuntimeTests",
      dependencies: ["ContainerRuntime"]
    ),
  ]
)
