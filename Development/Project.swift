import ProjectDescription

let project = Project(
  name: "ContainerRuntimeDemo",
  packages: [
    .package(path: ".."),
  ],
  settings: .settings(base: [
    "SWIFT_VERSION": "6.0",
    "ENABLE_APP_SANDBOX": "YES",
  ]),
  targets: [
    .target(
      name: "ContainerRuntimeDemo",
      destinations: [.iPhone, .iPad, .mac],
      product: .app,
      bundleId: "app.fluidgroup.ContainerRuntimeDemo",
      deploymentTargets: .multiplatform(iOS: "17.0", macOS: "14.0"),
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
