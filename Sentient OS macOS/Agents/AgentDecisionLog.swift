// The local record of every question answered and approval decided for the user's agents,
// by Sentient or by the user themselves, and of every instruction Sentient sent to keep one
// going. It is what the user reviews afterwards, and what the supervisor reads as evidence of
// how they choose. One owner-only file; never leaves the Mac.

import Foundation

nonisolated struct AgentDecisionRecord: Codable, Sendable, Equatable, Identifiable {
    enum Kind: String, Codable, Sendable {
        case question, approval
        /// The agent stopped with work left, and Sentient told it what to do next.
        case instruction
    }
    enum Source: String, Codable, Sendable { case sentient, user }

    var id = UUID()
    var at = Date()
    let agentID: String
    let agent: String
    let folder: String
    let kind: Kind
    /// The question, the action the agent wanted to take, or how its turn ended.
    let asked: String
    /// The answer given, "allowed" / "declined", or the instruction sent.
    let choice: String
    let reason: String
    let by: Source
}

actor AgentDecisionLog {
    static let file = AgentHookEndpoint.directory.appendingPathComponent("decisions.jsonl")
    private static let kept = 400

    private let file: URL
    private var records: [AgentDecisionRecord]?

    init(file: URL = AgentDecisionLog.file) { self.file = file }

    func add(_ record: AgentDecisionRecord) {
        var all = loaded()
        all.append(record)
        if all.count > Self.kept { all.removeFirst(all.count - Self.kept) }
        records = all
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let lines = all.compactMap { try? encoder.encode($0) }.map { String(decoding: $0, as: UTF8.self) }
        try? FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true,
                                                 attributes: [.posixPermissions: 0o700])
        // Replaced in one step so a reader never sees half a file. The folder is owner-only.
        try? Data((lines.joined(separator: "\n") + "\n").utf8).write(to: file, options: .atomic)
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
    }

    func recent(_ limit: Int) -> [AgentDecisionRecord] { Array(loaded().suffix(limit)) }

    /// Earlier decisions most likely to bear on a new one: the same folder first, newest first.
    /// Instructions are Sentient's own words, not evidence of how the user chooses.
    func evidence(folder: String, limit: Int) -> [AgentDecisionRecord] {
        let all = loaded().reversed().filter { $0.kind != .instruction }
        return Array((all.filter { $0.folder == folder } + all.filter { $0.folder != folder }).prefix(limit))
    }

    func clear() {
        records = []
        try? FileManager.default.removeItem(at: file)
    }

    private func loaded() -> [AgentDecisionRecord] {
        if let records { return records }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let all = ((try? String(contentsOf: file, encoding: .utf8)) ?? "").split(separator: "\n")
            .compactMap { try? decoder.decode(AgentDecisionRecord.self, from: Data($0.utf8)) }
        records = all
        return all
    }
}
