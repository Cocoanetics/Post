import Foundation
import Testing
@testable import PostServer

/// musl's glob(3) has no GLOB_BRACE, so Post expands braces itself there.
struct BraceExpansionTests {
    @Test func noBracesIsUnchanged() {
        #expect(PostServer.expandBraces("~/docs/*.pdf") == ["~/docs/*.pdf"])
    }

    @Test func simpleGroup() {
        #expect(PostServer.expandBraces("a{b,c}d") == ["abd", "acd"])
    }

    @Test func repeatedAndNestedGroups() {
        #expect(PostServer.expandBraces("{x,y}.{pdf,png}") == ["x.pdf", "x.png", "y.pdf", "y.png"])
        #expect(PostServer.expandBraces("f{a,b{1,2}}") == ["fa", "fb1", "fb2"])
    }

    @Test func groupWithoutCommaStaysLiteral() {
        #expect(PostServer.expandBraces("a{b}c") == ["a{b}c"])
        #expect(PostServer.expandBraces("a{b,c") == ["a{b,c"])
    }
}

/// musl's glob(3) has no GLOB_TILDE, so Post expands `~` and `~user` itself there.
struct TildeExpansionTests {
    @Test func bareTildeAndSlashUseHome() {
        let home = PostServer.expandTilde("~")
        let fromEnvironment = ProcessInfo.processInfo.environment["HOME"].flatMap { $0.isEmpty ? nil : $0 }
            ?? NSHomeDirectory()
        let expected = fromEnvironment.count > 1 && fromEnvironment.hasSuffix("/")
            ? String(fromEnvironment.dropLast())
            : fromEnvironment
        #expect(home == expected)
        #expect(PostServer.expandTilde("~/docs/*.pdf") == home + "/docs/*.pdf")
    }

    @Test func namedUserComesFromThePasswordDatabase() {
        let user = NSUserName()
        let home = PostServer.expandTilde("~\(user)")
        #expect(home != "~\(user)")
        #expect(!home.hasPrefix("~"))
        #expect(PostServer.expandTilde("~\(user)/docs/*.pdf") == home + "/docs/*.pdf")
    }

    @Test func unknownUserStaysLiteral() {
        let pattern = "~nosuch-post-user-88/docs/*.pdf"
        #expect(PostServer.expandTilde(pattern) == pattern)
        #expect(PostServer.expandTilde("~nosuch-post-user-88") == "~nosuch-post-user-88")
    }

    @Test func tildeOnlyAtTheStart() {
        #expect(PostServer.expandTilde("/tmp/*.pdf") == "/tmp/*.pdf")
        #expect(PostServer.expandTilde("docs/~alice/*.pdf") == "docs/~alice/*.pdf")
    }

    @Test func braceAlternativesExpandTildeSeparately() {
        let user = NSUserName()
        let home = PostServer.expandTilde("~\(user)")
        let expanded = PostServer.expandBraces("~{\(user),nosuch-post-user-88}/docs/*.pdf").map(PostServer.expandTilde)
        #expect(expanded == [home + "/docs/*.pdf", "~nosuch-post-user-88/docs/*.pdf"])
    }
}
