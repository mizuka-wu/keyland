import XCTest
import Foundation
@testable import KeylandCore

/// launchd 只认绝对路径：plist 里写相对路径的话装的时候一切正常、开机后 agent 默默不起。
final class LaunchAgentTests: XCTestCase {
    private var dir: URL!

    override func setUpWithError() throws {
        dir = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("kl-la-\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let script = dir.appendingPathComponent("kl-dummy")
        try "#!/bin/sh\necho ok\n".write(to: script, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: dir)
        super.tearDown()
    }

    func testRelativePathBecomesAbsolute() throws {
        let cwd = FileManager.default.currentDirectoryPath
        FileManager.default.changeCurrentDirectoryPath(dir.path)
        defer { FileManager.default.changeCurrentDirectoryPath(cwd) }

        let exe = try LaunchAgent.absoluteExecutable("./kl-dummy")
        XCTAssertTrue((exe as NSString).isAbsolutePath, exe)
        XCTAssertEqual(exe, PathUtil.canonical(dir.appendingPathComponent("kl-dummy").path))
    }

    func testRejectsThingsLaunchdCannotRun() {
        XCTAssertThrowsError(try LaunchAgent.absoluteExecutable("/definitely/not/here/kl")) { e in
            XCTAssertTrue("\(e)".contains("/definitely/not/here/kl"), "\(e)")
        }
        XCTAssertThrowsError(try LaunchAgent.absoluteExecutable("kl-not-on-path-xyz"))
        // 目录也能 access(X_OK) 通过，不能让它混进 plist
        XCTAssertThrowsError(try LaunchAgent.absoluteExecutable(dir.path))
    }
}

final class PathUtilTests: XCTestCase {
    /// /tmp 是 /private/tmp 的软链，而数据目录常常还不存在（`keyland init` 之前）——
    /// 这时 URL.resolvingSymlinksInPath() 什么都不做，同一个目录会算出两个身份。
    func testResolvesSymlinksOfNotYetExistingPaths() {
        XCTAssertEqual(PathUtil.canonical("/tmp/kl-not-created-yet"),
                       "/private/tmp/kl-not-created-yet")
        XCTAssertEqual(PathUtil.canonical(URL(fileURLWithPath: "/tmp/kl-x/../kl-y")),
                       PathUtil.canonical("/private/tmp/kl-y"))
    }
}
