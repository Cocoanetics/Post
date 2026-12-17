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
