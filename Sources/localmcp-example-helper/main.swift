// A helper as an app's would be: an app's helper target's main.swift is this, with its own
// configuration (the same one it gives its `LocalMCPServer`). The package's tests run it, pointed
// at their own servers by `LOCALMCP_SOCKET`, or `LOCALMCP_PORT` and `LOCALMCP_TOKEN`.

import LocalMCP
import LocalMCPHelper

let configuration = LocalMCPConfiguration(
    name: "localmcp-example", title: "LocalMCP Example", settingsDomain: "org.example.LocalMCPExample",
    socketFolder: LocalMCPConfiguration.applicationSupport("LocalMCP Example"), defaultPort: 47699,
    settingsLocation: "Settings ▸ Assistants")
await LocalMCPHelper.run(configuration)
