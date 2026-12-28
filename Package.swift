// swift-tools-version: 6.4
import PackageDescription

let package = Package(
    name: "Post",
    platforms: [
        // SwiftMail's pinned swift-nio-imap declares macOS 15 (see below).
        .macOS("15.0")
    ],
    products: [
        .library(
            name: "PostServer",
            targets: ["PostServer"]
        ),
        // One binary is both the CLI and the daemon (`post daemon …`). Started
        // as `postd` — a symlink the Homebrew formula installs — it behaves like
        // the former `postd` executable.
        .executable(
            name: "post",
            targets: ["post"]
        )
    ],
    dependencies: [
        // 1.10.1 fixes the TCP transport leaking one file descriptor per inbound
        // connection (which wedged postd once its descriptor table filled, #30)
        // and makes run() throw on unrecoverable listener failure instead of
        // parking forever. The floor excludes 1.10.0 so no resolution can pick
        // the leaking release again.
        // 1.13.0 requires JSONFoundation 3.1, whose JSONValue.jsonObject
        // IdleEventLogger uses; 1.10.1 still allowed JSONFoundation 2.4,
        // which predates it.
        // 1.14.0 reads a long reply line in linear time: before it, the CLI took
        // quadratic time to read a large message (`post fetch --eml` of a 77 MB
        // mail ran for minutes instead of 2 s).
        // 1.16.0 adds UnixSocketTransport and the client's `.unix` config, over which
        // the CLI reaches the daemon on macOS and Linux (#77), and peer credentials on
        // the socket's sessions.
        // 1.18.0 shows a tool the peer address and forwarded headers of its HTTP request,
        // by which remote admin (#82) tells HTTPS through a trusted proxy from plain HTTP.
        .package(url: "https://github.com/Cocoanetics/SwiftMCP", .upToNextMajor(from: "1.18.0")),
        // 1.9.2 makes IDLE teardown stick: before 1.9.1, disconnect() only
        // closed the dedicated IDLE connection's socket and the self-healing
        // cycle task re-dialed the server, leaking the session's private
        // EventLoopGroup (the IMAP-side share of #30); 1.9.2 also closes the
        // post-cancellation reconnect window in that teardown. watchIdleEvents
        // ends its producers with `try? await idleSession.done()` from
        // already-cancelled tasks, which these releases pin as a tested
        // contract. Floor excludes the leaking 1.9.0 and the racy 1.9.1.
        // The floor has since moved past 1.9.2 for MSGParser (1.12.0): Outlook
        // `.msg` is an OLE2/MAPI container, not RFC 822, so `post msg` needs a
        // parser EMLParser cannot stand in for. 1.12.0 also stops
        // Message.bodies/.attachments/.cids reaching inside an attached
        // message/rfc822, which `post msg --json` relies on so a forwarded
        // mail's body and attachments are not reported as the outer message's
        // own — the normal shape of a saved Outlook message.
        // 1.13.0 reads every address through one RFC 5322 parser and formats
        // them one way for every source (IMAP ENVELOPE, EML, .msg): names are
        // quoted only where needed and `from` lists every From mailbox. The
        // floor keeps Post's address output identical across resolutions.
        // 1.14.0 sends the ESEARCH PARTIAL option only to servers that advertise
        // it, so `post search` works on Gmail and iCloud.
        // 1.15.0 adds searchCount, which countMessages uses: it asks for COUNT, MIN
        // and MAX without the UID list, whose reply line for a large mailbox
        // exceeds swift-nio-imap's 8 KiB line limit.
        // Pinned by revision to SwiftMail 1.16.0 (#253), which removes that 8 KiB
        // limit: it pins swift-nio-imap to main for apple/swift-nio-imap#849 and
        // hands IMAPClientHandler its 1 MB responseBufferLimit. Before it, the
        // BODYSTRUCTURE of a mail with 74 attachments was one reply line too long,
        // so every list, search and fetch that touched the mail failed with
        // PayloadTooLargeError. A revision-pinned dependency can't be resolved by
        // version, so return to .upToNextMajor once swift-nio-imap tags a release
        // with #849 and SwiftMail moves back to a version requirement.
        // 1.16.0 also keeps the backslashes in attachment names that Outlook
        // writes unescaped (#254): that mail's files are named after their
        // Windows paths, such as zpo-berufung\reference\akt.md.
        // The pin has since moved to SwiftMail main past 1.16.0, still on the same
        // swift-nio-imap revision: RFC 2231 attachment names (#272, #276), legacy
        // Japanese and GBK charsets (#265, #267, #278), and fetchRawMessage's
        // timeoutSeconds, which MailboxCommandRunning mirrors.
        .package(url: "https://github.com/Cocoanetics/SwiftMail", revision: "d16534fbd609feab8c467f4bbd2999c0582278f9"),
        // 2.2.0 replaced the revision-pinned ZIPFoundation with tagged
        // swift-archive, so SwiftText is a normal version requirement again.
        // It declares swift-tools-version 6.3, below Post's own 6.4 tools
        // version, so it no longer sets the toolchain floor. 2.3.0 subsets CFF
        // fonts when embedding them, which `post pdf` needs: before it, one line
        // of CJK text embedded the whole 23 MB Hiragino collection. 2.5.0 renders
        // HTML email as a browser shows it — remote and transparent images,
        // presentational attributes, browser table sizing, CR LF line ends — which
        // `post pdf` needs for receipts such as Google's. 2.8.0 keeps the blocks
        // mail puts where tables and lines do not expect them — a column in
        // `<td style="display: block">`, `<a href><img style="display: block"></a>`
        // — which `post pdf` dropped: a Billings Pro notice exported as an empty
        // page, Audible lost its covers and App Store receipts their billing
        // address and VAT lines. It also embeds real fonts and draws SVG logos.
        // 2.8.1 loads remote images in release builds: from 2.5.0 to 2.8.0 an
        // optimized build — Homebrew's — drew every one as a grey placeholder.
        // Mail HTML is untrusted, so HTMLToPDF loads its images from the public
        // internet only, and 2.9.0's `RenderOptions.allowsLocalFiles = false`
        // keeps it off the disk: 2.8.0 started reading the `@font-face` sources
        // of a mail's own `<style>`, where `/dev/zero` would hang the daemon.
        // HTMLToPDF also disables `@font-face` itself. Default traits on
        // purpose: traits: ["HTML"] would prune swift-archive, but SwiftPM then
        // fails a fresh `swift package update` with "exhausted attempts to
        // resolve … swift-archive".
        .package(url: "https://github.com/Cocoanetics/SwiftText", .upToNextMajor(from: "2.9.0")),
        .package(url: "https://github.com/apple/swift-argument-parser", from: "1.3.0"),
        // AES-GCM for the encrypted secret store on Linux (#73); CryptoKit on Apple
        // platforms. Already in the graph through SwiftMCP and swift-certificates.
        .package(url: "https://github.com/apple/swift-crypto.git", "3.0.0" ..< "5.0.0"),
        // 1.11.0 introduced LogEvent, which both OSLogHandlers implement.
        .package(url: "https://github.com/apple/swift-log.git", from: "1.11.0"),
        // Not used directly: SwiftPM fails to resolve this trait-gated transitive
        // dependency (via SwiftMCP → JSONFoundation) unless it is declared at the root.
        // JSONFoundation 3.2.1 builds against 0.5 and 1.x, so both majors are allowed.
        .package(url: "https://github.com/swiftlang/swift-subprocess.git", "0.5.0" ..< "2.0.0")
    ],
    targets: [
        .plugin(
            name: "PostVersionGeneratorPlugin",
            capability: .buildTool()
        ),
        .target(name: "CPostAccess"),
        .target(
            name: "PostServer",
            dependencies: [
                "CPostAccess",
                .product(name: "SwiftMCP", package: "SwiftMCP"),
                .product(name: "SwiftMail", package: "SwiftMail"),
                .product(name: "SwiftTextHTML", package: "SwiftText"),
                .product(name: "SwiftTextCore", package: "SwiftText"),
                .product(name: "SwiftTextRender", package: "SwiftText"),
                .product(name: "Logging", package: "swift-log"),
                .product(name: "Crypto", package: "swift-crypto")
            ],
            plugins: [
                .plugin(name: "PostVersionGeneratorPlugin")
            ]
        ),
        .executableTarget(
            name: "post",
            dependencies: [
                "PostServer",
                .product(name: "SwiftMCP", package: "SwiftMCP"),
                .product(name: "ArgumentParser", package: "swift-argument-parser"),
                .product(name: "Logging", package: "swift-log")
            ]
        ),
        .testTarget(
            name: "PostCLITests",
            dependencies: [
                "PostServer",
                "post"
            ]
        )
    ]
)
