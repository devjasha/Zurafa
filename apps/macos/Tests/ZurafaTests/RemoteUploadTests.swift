import XCTest
@testable import Zurafa

/// Files a chat on a remote workspace copies to the host: refused here before they are read.
@MainActor final class RemoteUploadTests: XCTestCase {
    func testAFolderOrAFileOver11MBIsRefusedBeforeReading() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("zurafa-upload-test-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let big = dir.appendingPathComponent("recording.mov")
        FileManager.default.createFile(atPath: big.path, contents: nil)
        try FileHandle(forWritingTo: big).truncate(atOffset: 4 << 30) // sparse: reading it would take 4 GB
        for (url, message) in [(dir, "is not a file"), (big, "recording.mov is over 11 MB, too large to send to mac")] {
            do {
                _ = try await Workspace.upload(url, session: "w1", host: "mac")
                XCTFail("\(url.lastPathComponent) was sent")
            } catch {
                XCTAssertTrue(error.localizedDescription.contains(message), error.localizedDescription)
            }
        }
    }
}
