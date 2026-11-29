# LocalMCP

Lets a macOS app serve its own tools to AI assistants on the same Mac (Claude Code, Claude Desktop,
or any [Model Context Protocol](https://modelcontextprotocol.io) client), with no dependencies.

The app hosts the server, so the tools see what the user has open: "look at what I have selected".
Assistants reach it through a small **helper** embedded in the app, which clients run as their
stdio server:

```
Claude Code ── stdio ──▶ <app>-mcp helper ── Unix socket ──▶ app (MCPSession, the app's tools)
other tools ───────────────────────────── localhost HTTP ──▶ app
```

- **Unix socket, localhost HTTP, both, or neither**: two independent transports, each with its own
  switch in the app's Settings, both off by default. Settings says what each is for (the helper
  for Claude Code and Claude Desktop; HTTP for other clients that take a web address). The
  socket is the user's alone (mode 0600). HTTP listens on 127.0.0.1 only and requires a bearer token
  plus a Host (and Origin) naming the server, against DNS rebinding.
- **The helper prefers the socket**, falls back to HTTP (reading the token itself), and when it
  can't connect it answers each request with why ("the app isn't running", "its server is off: turn
  it on in Settings"). `nc -U` would only fail.
- **The helper starts the app** when it isn't running but a switch is on: `open -g -a` on the app it's
  inside (its own copy; in the background), then it waits up to 10 seconds for the server. Both
  switches off: it doesn't. (From a sandboxed helper, NSWorkspace's launches are ignored; `open` works.)
- **One copy at a time on the socket:** a second copy of the app leaves a socket another copy is
  serving and says so in Settings; a socket file nothing answers on (left by a crash) is replaced.
- **Claude Desktop**: a button in Settings builds an `.mcpb` bundle naming the helper, which
  Claude Desktop installs on a double-click.
- **Just enough MCP**: JSON-RPC 2.0 lines, `initialize`, `tools/list`, `tools/call`, `ping`;
  Streamable HTTP as request and reply. Each client gets its own thread, so an idle one (Claude
  Desktop keeps its chat's connection open) doesn't hold up the rest.

Requires macOS 15 and Swift 6.

## Adopting it

**1. Add the package** to the app's Xcode project (File ▸ Add Package Dependencies…,
`https://github.com/mgkc/LocalMCP`): `LocalMCP` to the app, `LocalMCPUI` too if you'll use its
Settings section.

**2. Describe the app once**, the same values in the app and its helper:

```swift
import LocalMCP

extension LocalMCPConfiguration {
    static let app = LocalMCPConfiguration(
        name: "my-app",                                   // the server's id; the helper is "my-app-mcp"
        title: "My App",
        settingsDomain: "com.example.MyApp",              // the app's bundle id (or an app group, sandboxed)
        socketFolder: LocalMCPConfiguration.applicationSupport("My App"),
        // sandboxed: LocalMCPConfiguration.appGroupContainer("TEAMID.com.example.myapp")
        defaultPort: 47_700,
        settingsLocation: "Settings ▸ General")
}
```

**3. Serve the tools** from the app:

```swift
let server = LocalMCPServer(configuration: .app) {
    MCPSession(name: "my-app", title: "My App", tools: [
        MCPTool(name: "list_documents", description: "The open documents.") { _ in
            try .json(openDocuments.map(\.name))
        },
    ], instructions: "My App edits widgets. list_documents first.")
}
server.update()   // at launch, and after Settings change (LocalMCPSettings does it)
```

Tools run on the main actor. Return `.json(...)`, `.text(...)`, or throw: a thrown error reaches the
assistant as a tool error it can read.

**4. Settings**, in the app's `Settings` scene's `Form`:

```swift
import LocalMCPUI

LocalMCPSettings(server: server, heading: "Let AI assistants see open documents",
                 note: "Assistants propose; nothing changes until you accept.",
                 bundle: ClaudeDesktopBundle(configuration: .app, description: "…", longDescription: "…",
                                             author: "…", tools: ClaudeDesktopBundle.listing(tools)))
```

**5. The helper**: add a target to the project, a macOS app named `my-app-mcp` (the
configuration's `helperName`), with `LSBackgroundOnly` set, hardened runtime, the `LocalMCPHelper`
library, and this `main.swift`:

```swift
import LocalMCP
import LocalMCPHelper

await LocalMCPHelper.run(.app)   // with the same configuration, in a file both targets share or repeated
```

Then make the app depend on it and copy its product into the app's `Contents/Helpers` (a Copy Files
build phase to the Contents directory, subpath `Helpers`). Xcode signs it with the app. A sandboxed
app puts both in an app group and uses `LocalMCPConfiguration.appGroupContainer(…)` and the group as
`settingsDomain`.
`localmcp-example-helper` in this package is a complete helper.

## Settings it keeps

In the app's defaults: `assistantServerSocket`, `assistantServerHTTP`, `assistantServerPort`,
`assistantServerToken`. An app that had one switch and a transport (`assistantServerEnabled`,
`assistantServerTransport`) gets them carried over once. For one run without saving anything, pass
them as launch arguments: `-assistantServerSocket YES`.

## Tests

`swift test`. The helper's tests run `localmcp-example-helper` against servers of their own:
`LOCALMCP_SOCKET`, or `LOCALMCP_PORT` with `LOCALMCP_TOKEN`, point a helper at another server.

## History

Written for [Model Primer](https://github.com/Team-4536) (FRC Team 4536's robot model tool), then
taken by Mech Lab, which found the idle-client stall and added the helper, the Claude Desktop bundle,
and HTTP; gathered here so both, and other apps, share one copy.

## License

MIT. See [LICENSE](LICENSE).
