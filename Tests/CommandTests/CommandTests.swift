// Copyright © 2026 Amar Micro Inc.
// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import Testing
import ScanCore
@testable import dirstatmac

@Test func refusedProcessPolicy() throws {
    let file = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: file) }
    var calls: [String] = []
    let status = runCommand(policy: { calls.append("policy"); return EPERM },
                            account: { calls.append("account"); return "/unused" },
                            scan: { _ in calls.append("scan"); return Tree(policyFailure: EIO) },
                            output: {
        calls.append("export")
        export($0, to: file.path, caseID: "policy", step: "start", workers: 4)
    })
    #expect(status == 1 && calls == ["policy", "export"])
    let rows = try Data(contentsOf: file).split(separator: 10).map {
        try #require(JSONSerialization.jsonObject(with: $0) as? [String: Any])
    }
    #expect(rows.compactMap { $0["record"] as? String } == ["header", "event", "summary"])
    #expect(rows.first?["rootID"] is NSNull)
    #expect(rows.dropFirst().first?["stage"] as? String == "policy")
    #expect(rows.dropFirst().first?["code"] as? String == "policy")
    #expect(rows.dropFirst().first?["errno"] as? Int32 == EPERM)
    #expect(rows.last?["state"] as? String == "failed")
}
