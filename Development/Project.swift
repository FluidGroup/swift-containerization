import ProjectDescription

let project = Project(
  name: "ContainerRuntimeDemo",
  packages: [
    .package(path: ".."),
  ],
  settings: .settings(base: [
    "SWIFT_VERSION": "6.0",
  ]),
  targets: [
    .target(
      name: "ContainerRuntimeDemo",
      destinations: [.iPhone, .iPad],
      product: .app,
      bundleId: "app.fluidgroup.ContainerRuntimeDemo",
      deploymentTargets: .iOS("17.0"),
      infoPlist: .extendingDefault(with: [
        "UILaunchScreen": [:],
        "UIApplicationSceneManifest": [
          "UIApplicationSupportsMultipleScenes": true,
        ],
      ]),
      sources: ["Sources/**"],
      dependencies: [
        .package(product: "ContainerRuntime"),
      ]
    ),
  ]
)
