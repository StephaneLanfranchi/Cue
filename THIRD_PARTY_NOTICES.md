# Cue third-party notices

The MIT license in `LICENSE` covers Cue’s original code and documentation. The components listed below retain their own licenses, copyright notices and warranty disclaimers. Product names identify software that works with Cue. Trademarks belong to their respective owners.

## Components and notices distributed with Cue

When redistributing the sources or Cue.app, keep the applicable copyright notices and license texts. The application places them in `Cue.app/Contents/Resources/`.

| Component | Use and license | Notice file |
| --- | --- | --- |
| [Tabler Icons](https://github.com/tabler/tabler-icons) | Interface icons, including the four generic symbols that identify the agents. Copyright 2020–2024 Paweł Kuna. MIT. | `Tabler-LICENSE.txt` in the app, `Cue/Resources/Tabler-LICENSE.txt` in the source tree. |
| [Meta idb 1.7.8](https://github.com/meta/idb/releases/tag/v1.7.8) | Meta’s optional arm64 simulator video executable, `sim-video`, is available for local builds. Meta idb is licensed under MIT. The executable includes Swift Argument Parser 1.8.2 under Apache License 2.0 with the Swift Runtime Library Exception. | `FBSimulatorVideo-LICENSE.txt` in the app and under `Cue/Vendor/FBSimulatorVideo/` in the source tree. |
| [Meta idb libraries used by CueSurface](https://github.com/meta/idb/tree/eaf0f0c4f44bcc9f95d3e3f651d663f7df5e0460) | The optional CueSurface XPC service links FBSimulatorControl, FBSimulatorBridgeProtocol, FBControlCore, FBControlCoreObjC and SimulatorIPC from Meta idb under MIT. Cue’s service source and build script are in `Cue/Vendor/FBSimulatorVideo/SurfaceService/`. | `FBSimulatorVideo-LICENSE.txt` includes the upstream notice and identifies the source revision. |

### Diagrams

Cue’s own MIT-licensed Swift code reads a subset of the Mermaid, PlantUML and DOT text formats and draws diagrams using macOS system frameworks. The source archive and the application contain no third-party diagram engine.

## Separately installed software

Cue launches command-line clients installed by the user. Each provider handles authentication, accounts and billing for its service.

Cue is an independent personal project shared as source code on GitHub. Claude Code is an optional integration. To use it, install Anthropic’s official client separately and sign in through that client with your own credentials. Cue’s MIT license grants rights to Cue’s original work only. Publishing Cue’s source on GitHub does not grant a license to Claude Code or establish an exemption from Anthropic’s terms.

| Integration | Applicable terms |
| --- | --- |
| Claude Code | Unless separately agreed with Anthropic, running Claude Code in a product requires accepting Anthropic’s Commercial Terms. The product must use the official, unmodified client and preserve its authentication options. Each user signs in with their own credentials and is billed directly by their provider. [Claude Code legal and compliance information](https://code.claude.com/docs/en/legal-and-compliance) |
| Codex CLI | OpenAI publishes the client under Apache License 2.0. Requests are also subject to the terms for the account and service used. [Official repository](https://github.com/openai/codex) · [OpenAI policies](https://openai.com/policies/) |
| Gemini CLI | Google publishes the client under Apache License 2.0. Service terms depend on how the user authenticates. [Official repository](https://github.com/google-gemini/gemini-cli) · [Gemini CLI terms and privacy notices](https://geminicli.com/docs/resources/tos-privacy/) |
| Cursor Agent | Cursor’s terms govern the client and the service. [Cursor terms of service](https://cursor.com/terms-of-service) |

The relay uses Python and its `sqlite3` module. The Swift application uses the SQLite library supplied by macOS. Cue uses Git to read repositories. These tools are installed separately. [Python license](https://docs.python.org/3/license.html) · [SQLite copyright](https://sqlite.org/copyright.html) · [Git license](https://git-scm.com/about/free-and-open-source)

Xcode and its tools, including `xcodebuild`, `swiftc`, `xcrun` and `simctl`, support development, testing and Simulator integration. Rebuilding the optional XPC service also requires XcodeGen. RocketSim is an optional local integration. Its terms limit use to the customer’s agreed license scope and internal business purposes. The respective publishers supply these tools and the system frameworks. [Apple developer agreements](https://developer.apple.com/support/terms/) · [XcodeGen](https://github.com/yonaskolb/XcodeGen) · [RocketSim terms, section 7](https://www.rocketsim.app/terms/)

## Simulator features and binary distribution

The public source archive contains the CueSurface service source, a link to the source of `sim-video`, and local build instructions in `README.md`. Both optional executables are excluded from the archive. Local builds include them when present. Both executables load Apple’s private CoreSimulator and AccessibilityPlatformTranslation frameworks from the development machine.

Even when built from the public archive, Cue’s command for showing the on-screen keyboard uses CoreSimulator, and its slow-animation setting uses an internal UIKit notification. Third-party open-source licenses grant no rights to use Apple’s private interfaces. Section 3.3.1(A) of the Apple Developer Program License Agreement prohibits private API calls in applications covered by that agreement. Review these features against the terms of the intended distribution channel before shipping Cue.app. [Apple Developer Program License Agreement](https://developer.apple.com/support/terms/apple-developer-program-license-agreement/)
