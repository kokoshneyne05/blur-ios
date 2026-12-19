import Foundation

@main
struct SearchTests {
    static func main() async throws {
        try await OnlineTests.run()
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? fm.removeItem(at: root) }
        for directory in ["b", "a"] {
            try fm.createDirectory(at: root.appendingPathComponent(directory), withIntermediateDirectories: true)
        }
        func add(_ path: String) throws {
            try Data("<html>".utf8).write(to: root.appendingPathComponent(path))
        }
        func expect(_ list: [String]) throws {
            let actual = try Library.entries(in: root)
            precondition(actual == list, "\(actual)")
        }
        do { _ = try Library.entries(in: root); fatalError() } catch LaunchError.noHTML {}
        try add("a/INDEX.html")
        try add("b/index.html")
        try add("b/index.htm")
        try fm.createSymbolicLink(at: root.appendingPathComponent("index.html"), withDestinationURL: root.appendingPathComponent("b/index.html"))
        try expect(["a/INDEX.html","b/index.html"])
        let file = "старт 1#%.html"
        try add(file)
        try expect([file])
        try Library.validate(root,file)
        let url = try Library.address(50000,file)
        precondition(url.path == "/" + file && url.fragment == nil)
        try add("index.htm")
        try expect(["index.htm"])
        try fm.removeItem(at: root.appendingPathComponent("index.html"))
        try add("index.html")
        try expect(["index.html"])
        precondition(!RaceOnline.offersOnline(root: root, file: "a/index.html"))
        try add("a/play.html")
        precondition(RaceOnline.offersOnline(root: root, file: "a/index.html"))
        precondition(!RaceOnline.offersOnline(root: root, file: "b/index.html"))
        let listener = try Listener(root: root, preferred: 0) { _,_ in }
        precondition(listener.ready && listener.port > 0 && listener.token.count == 32)
        do {
            _ = try Listener(root: root, preferred: listener.port) { _,_ in }
            fatalError("Port collision was ignored")
        } catch LaunchError.busy {}
        print("Swift listener lifecycle, busy port passed")
        print("Entry selection, validation and URL encoding passed")
    }
}
