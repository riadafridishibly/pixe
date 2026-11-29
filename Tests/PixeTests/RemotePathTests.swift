import Foundation
import XCTest

@testable import Pixe

final class RemotePathTests: XCTestCase {
    // MARK: - Internal form

    func testParseInternalForm() {
        let remote = RemotePath.parse("user@host:/photos/a.jpg")
        XCTAssertEqual(remote?.host.name, "user@host")
        XCTAssertEqual(remote?.path, "/photos/a.jpg")
        XCTAssertEqual(remote?.string, "user@host:/photos/a.jpg")
    }

    func testLocalPathsAreNotRemote() {
        XCTAssertFalse(RemotePath.isRemote("/Users/me/a:b.jpg"))
        XCTAssertFalse(RemotePath.isRemote("/tmp/x.jpg"))
    }

    func testInternalFormRequiresAbsolutePath() {
        XCTAssertNil(RemotePath.parse("host:relative/a.jpg"))
    }

    func testNSStringHelpersKeepHost() {
        let path = "host:/photos/trip/a.jpg" as NSString
        XCTAssertEqual(path.deletingLastPathComponent, "host:/photos/trip")
        XCTAssertEqual(path.lastPathComponent, "a.jpg")
        XCTAssertEqual(path.pathExtension, "jpg")
    }

    func testIPv6Host() {
        let remote = RemotePath.parse("me@[::1]:/srv/a.png")
        XCTAssertEqual(remote?.host.name, "me@[::1]")
        XCTAssertEqual(remote?.host.sshDestination, "me@::1")
        XCTAssertEqual(remote?.path, "/srv/a.png")
    }

    // MARK: - Command-line arguments

    func testScpStyleArgument() {
        let parsed = RemotePath.parseArgument("nas:Pictures/2024")
        XCTAssertEqual(parsed?.host.name, "nas")
        XCTAssertNil(parsed?.host.port)
        XCTAssertEqual(parsed?.path, "Pictures/2024")
    }

    func testScpStyleHomeArgument() {
        XCTAssertEqual(RemotePath.parseArgument("nas:")?.path, "")
    }

    func testSSHURLArgumentWithPort() {
        let parsed = RemotePath.parseArgument("ssh://me@nas:2222/photos")
        XCTAssertEqual(parsed?.host.name, "me@nas")
        XCTAssertEqual(parsed?.host.port, 2222)
        XCTAssertEqual(parsed?.path, "/photos")
    }

    func testSSHURLArgumentWithoutPath() {
        let parsed = RemotePath.parseArgument("ssh://nas")
        XCTAssertEqual(parsed?.host.name, "nas")
        XCTAssertEqual(parsed?.path, "")
    }

    func testLocalArgumentsAreNotRemote() {
        XCTAssertNil(RemotePath.parseArgument("/abs/path"))
        XCTAssertNil(RemotePath.parseArgument("~/Pictures"))
        XCTAssertNil(RemotePath.parseArgument("./a:b.jpg"))
        XCTAssertNil(RemotePath.parseArgument("photos/a:b.jpg"))
        XCTAssertNil(RemotePath.parseArgument("photos"))
    }

    func testExistingLocalFileWithColonIsNotRemote() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("pixe-remote-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("a:b.jpg")
        FileManager.default.createFile(atPath: file.path, contents: Data())

        let previous = FileManager.default.currentDirectoryPath
        FileManager.default.changeCurrentDirectoryPath(dir.path)
        defer { FileManager.default.changeCurrentDirectoryPath(previous) }

        guard case .notRemote = RemotePath.resolveArgument("a:b.jpg") else {
            return XCTFail("existing local file was treated as remote")
        }
    }

    // MARK: - Shell quoting

    func testQuoteEscapesSingleQuotes() {
        XCTAssertEqual(SSHConnection.quote("it's"), "'it'\\''s'")
    }

    func testQuoteRoundTripsThroughShell() throws {
        let value = "a b'c\"d$e`f\\g"
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-c", "printf %s \(SSHConnection.quote(value))"]
        let pipe = Pipe()
        process.standardOutput = pipe
        try process.run()
        let output = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        XCTAssertEqual(String(data: output, encoding: .utf8), value)
    }

    // MARK: - Listing output

    func testParseGNURecord() {
        let parsed = SSHDirectoryWalker.parseRecord("1700000000.5000000000 12345 ./sub dir/a b.jpg")
        XCTAssertEqual(parsed?.0, "./sub dir/a b.jpg")
        XCTAssertEqual(parsed?.1, FileSignature(mtime: 1_700_000_000.5, size: 12345))
    }

    func testParseNameOnlyRecord() {
        let parsed = SSHDirectoryWalker.parseRecord("./12 34 a.jpg")
        XCTAssertEqual(parsed?.0, "./12 34 a.jpg")
        XCTAssertNil(parsed?.1)
    }

    func testParseMalformedRecord() {
        XCTAssertNil(SSHDirectoryWalker.parseRecord("garbage"))
    }

    func testListingScriptRunsUnderSh() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("pixe-list-\(UUID().uuidString)")
        let fm = FileManager.default
        try fm.createDirectory(at: dir.appendingPathComponent("sub dir"), withIntermediateDirectories: true)
        try fm.createDirectory(at: dir.appendingPathComponent(".hidden"), withIntermediateDirectories: true)
        try fm.createDirectory(at: dir.appendingPathComponent("skip"), withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: dir) }
        for name in ["a.jpg", "sub dir/it's.PNG", ".hidden/h.jpg", "skip/s.jpg", "notes.txt"] {
            fm.createFile(atPath: dir.appendingPathComponent(name).path, contents: Data())
        }

        let script = SSHDirectoryWalker.listingScript(
            root: dir.path,
            extensions: ["jpg", "png"],
            excludedNames: ["skip"]
        )
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-s"]
        let stdin = Pipe()
        let stdout = Pipe()
        process.standardInput = stdin
        process.standardOutput = stdout
        try process.run()
        try stdin.fileHandleForWriting.write(contentsOf: Data(script.utf8))
        try stdin.fileHandleForWriting.close()
        let output = stdout.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()

        let records = output.split(separator: 0).compactMap { String(data: Data($0), encoding: .utf8) }
        let names = Set(records.compactMap { SSHDirectoryWalker.parseRecord($0)?.0 })
        XCTAssertEqual(names, ["./a.jpg", "./sub dir/it's.PNG"])
    }
}
