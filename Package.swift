// swift-tools-version: 6.0

import PackageDescription

let package = Package(
    name: "LocalMCP",
    platforms: [.macOS(.v15)],
    products: [
        // The server an app hosts: the protocol, its Unix socket and localhost HTTP transports,
        // the controller Settings drives, and the Claude Desktop bundle.
        .library(name: "LocalMCP", targets: ["LocalMCP"]),
        // What an app's small helper target runs: stdio to the app's server.
        .library(name: "LocalMCPHelper", targets: ["LocalMCPHelper"]),
        // A Settings section for the server, for apps that want it as it is.
        .library(name: "LocalMCPUI", targets: ["LocalMCPUI"]),
    ],
    targets: [
        .target(name: "LocalMCP"),
        .target(name: "LocalMCPHelper", dependencies: ["LocalMCP"]),
        .target(name: "LocalMCPUI", dependencies: ["LocalMCP"]),
        // A helper as an app's would be; the tests run it.
        .executableTarget(name: "localmcp-example-helper", dependencies: ["LocalMCPHelper"]),
        .testTarget(name: "LocalMCPTests", dependencies: ["LocalMCP", "LocalMCPHelper", "localmcp-example-helper"]),
    ]
)
