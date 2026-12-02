import CryptoKit
import Darwin
import Foundation

struct ModuleTarget: Codable, Equatable {
    let profile: SurgeModule.Profile
    let endpoint: String?
    let label: String?
    let batch: RuleBatch?
    let rules: [String]

    var bytes: Data { SurgeModule.contents(rules: rules) }
}

struct ModuleJournal: Codable {
    struct Pending: Codable {
        let intent: UUID
        let target: ModuleTarget
        let old: Data?
        let oldSHA256: String?
        let targetSHA256: String
        let stage: String
        let retained: Set<RuleBatch>
        var retainedContents: Set<Data> = []
    }

    var confirmed: ModuleTarget?
    var pending: Pending?

    static func digest(_ data: Data?) -> String? {
        data.map { SHA256.hash(data: $0).map { String(format: "%02x", $0) }.joined() }
    }

    func stageURL(_ pending: Pending, module: URL) throws -> URL {
        guard pending.stage.hasPrefix(".uwvpn-stage-"), RuleBatch.isID(String(pending.stage.dropFirst(".uwvpn-stage-".count))),
              pending.oldSHA256 == Self.digest(pending.old), pending.targetSHA256 == Self.digest(pending.target.bytes),
              pending.target.batch?.valid != false, pending.retained.allSatisfy(\.valid) else {
            throw ConfigurationError("Invalid pending Surge module journal for \(module.path).")
        }
        return module.deletingLastPathComponent().appendingPathComponent(pending.stage)
    }

    enum DiskState { case prepared, swapped }

    func inspect(_ pending: Pending, module: URL) throws -> DiskState {
        let stage = try stageURL(pending, module: module)
        let moduleHash = Self.digest(try readRegularFile(module))
        let stageHash = Self.digest(try readRegularFile(stage))
        // An exchange can look successful at the destination while the stage holds an intervening edit.
        if moduleHash == pending.targetSHA256 && stageHash == pending.oldSHA256 { return .swapped }
        if moduleHash == pending.oldSHA256 && stageHash == pending.targetSHA256 { return .prepared }
        throw ConfigurationError("Surge module changed outside UWVPN. Inspect \(module.path) and \(stage.path).")
    }

    func exchange(_ pending: Pending, module: URL, afterPreflight: (URL) -> Void = { _ in }, afterExchange: (URL) -> Void = { _ in }) throws {
        guard try inspect(pending, module: module) == .prepared else { return }
        let stage = try stageURL(pending, module: module)
        afterPreflight(module)
        let flags = pending.old == nil ? UInt32(RENAME_EXCL) : UInt32(RENAME_SWAP)
        guard renameatx_np(AT_FDCWD, stage.path, AT_FDCWD, module.path, flags) == 0 else {
            throw storageError("Exchange Surge module with \(stage.path) at", module)
        }
        afterExchange(stage)
        try syncFile(module.deletingLastPathComponent())
        guard try inspect(pending, module: module) == .swapped else {
            throw ConfigurationError("Could not verify the Surge module exchange at \(module.path).")
        }
    }
}
