# Third-Party Notices

LuluBot is released under the MIT License (see [LICENSE](./LICENSE)).
It bundles, downloads, or links against the following third-party components.
All trademarks and copyrights belong to their respective owners.

| Component | Usage | License / Source |
| --- | --- | --- |
| herdr-core | Downloaded and bundled as the resident agent runtime (`scripts/fetch-herdr-core.sh`) | Apache-2.0 · https://github.com/herdr-dev/herdr-core |
| ai-memory | Downloaded and bundled as the long-term memory backend (`scripts/fetch-ai-memory.sh`) | Apache-2.0 · https://github.com/alphaonedev/ai-memory-mcp |
| LobeHub Icons | Agent brand icons and model provider icons (SVG/PDF assets in `Sources/LuluBotDesign` and asset catalogs) | MIT · https://github.com/lobehub/lobe-icons |
| Tailscale (`tailscale.com`, `tsnet` and `Tools/tailnet`) | Embedded tailnet node and iOS static framework | BSD-3-Clause · https://github.com/tailscale/tailscale |
| Swift Package Manager dependencies | See `Package.resolved` (a2ui, DisplayLink, Litext, LRUCache, MarkdownView, swift-atomics, swift-cmark, swift-collections, swift-json-schema, swift-markdown, swift-nio, swift-nio-transport-services, swift-syntax, swift-system, SwiftMath) | Each dependency's own license in its upstream repository |
| Go module dependencies | See `server/go.mod` / `server/go.sum` and `Tools/tailnet/go.mod` (e.g. `larksuite/oapi-sdk-go`, `modelcontextprotocol/go-sdk`, `tailscale.com`, `coder/websocket`, etc.) | Each module's own license in its upstream repository |

When distributing the packaged macOS app, the bundled `herdr-core` and
`ai-memory` license files are copied into the app bundle under
`Contents/Resources/herdr-core/` and `Contents/Resources/ai-memory/` by
`scripts/build-app.sh`.
