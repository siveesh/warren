import AppKit
import Darwin
import Foundation
import Security
import SKMoleShared

actor QuarantineAuditService {
    private let fileManager = FileManager.default
    private let guardService: RemovalService
    private let sizer: DirectorySizer
    private let home = FileManager.default.homeDirectoryForCurrentUser
    private let maxDiscoveredApplications = 2_000

    init(guardService: RemovalService, sizer: DirectorySizer) {
        self.guardService = guardService
        self.sizer = sizer
    }

    func discoverQuarantinedApplications(
        progress: @escaping @Sendable (ScanProgress) async -> Void = { _ in }
    ) async -> [QuarantinedApplication] {
        let roots = [
            URL(fileURLWithPath: "/Applications"),
            home.appendingPathComponent("Applications"),
            home.appendingPathComponent("Downloads"),
            home.appendingPathComponent("Desktop"),
            home.appendingPathComponent("Documents")
        ]

        var appURLs: [URL] = []

        for root in roots where fileManager.fileExists(atPath: root.path) {
            if Task.isCancelled {
                return []
            }

            appURLs.append(contentsOf: findApplications(in: root, limit: max(0, maxDiscoveredApplications - appURLs.count)))
            if appURLs.count >= maxDiscoveredApplications {
                break
            }
        }

        let uniqueURLs = Array(Set(appURLs))
        var apps: [QuarantinedApplication] = []

        for (index, url) in uniqueURLs.enumerated() {
            if Task.isCancelled {
                return sorted(apps)
            }

            await progress(
                ScanProgress(
                    title: "Quarantine review",
                    detail: "Inspecting \(url.deletingPathExtension().lastPathComponent)",
                    completedUnits: index + 1,
                    totalUnits: max(uniqueURLs.count, 1)
                )
            )

            guard await guardService.canOperate(on: url, purpose: .quarantine),
                  let app = await inspectApplication(at: url) else {
                continue
            }

            apps.append(app)
        }

        return sorted(apps)
    }

    static let appManagementMessage = "macOS blocked Warren from changing this app. Turn on Warren in System Settings > Privacy & Security > App Management, then run xattr again."

    func removeQuarantine(from apps: [QuarantinedApplication]) async -> [OptimizationLog] {
        var logs: [OptimizationLog] = []

        for app in apps {
            do {
                let identity = try await guardService.operationIdentity(for: app.url, purpose: .quarantine)
                try guardService.validateStableOperationTarget(app.url, expectedIdentity: identity)

                var output = "Removed quarantine attribute from \(app.url.path)"
                do {
                    try removeQuarantineAttribute(from: app.url, expectedIdentity: identity)
                } catch let error as QuarantineNeedsAdministrator {
                    _ = error
                    try await removeQuarantineAsAdministrator(from: app.url)
                    output += " (with administrator approval)"
                }

                logs.append(
                    OptimizationLog(
                        actionTitle: "xattr: \(app.name)",
                        output: output,
                        succeeded: true,
                        timestamp: .now
                    )
                )
            } catch {
                logs.append(
                    OptimizationLog(
                        actionTitle: "xattr: \(app.name)",
                        output: error.localizedDescription,
                        succeeded: false,
                        timestamp: .now
                    )
                )
            }
        }

        return logs
    }

    private func inspectApplication(at url: URL) async -> QuarantinedApplication? {
        let normalized = URLPathSafety.standardized(url)
        guard normalized.pathExtension.lowercased() == "app",
              fileManager.fileExists(atPath: normalized.path),
              let quarantineValue = readExtendedAttribute(named: "com.apple.quarantine", at: normalized) else {
            return nil
        }

        let bundle = Bundle(url: normalized)
        let name = (bundle?.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String)
            ?? (bundle?.object(forInfoDictionaryKey: "CFBundleName") as? String)
            ?? normalized.deletingPathExtension().lastPathComponent
        let size = await sizer.size(of: normalized)
        let lastModified = try? normalized.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate

        return QuarantinedApplication(
            name: name,
            bundleIdentifier: bundle?.bundleIdentifier,
            url: normalized,
            sizeBytes: size,
            quarantineValue: quarantineValue,
            signatureStatus: signatureStatus(for: normalized),
            lastModified: lastModified
        )
    }

    private func findApplications(in root: URL, limit: Int) -> [URL] {
        guard limit > 0 else {
            return []
        }

        guard let enumerator = fileManager.enumerator(
            at: root,
            includingPropertiesForKeys: [.isDirectoryKey, .isPackageKey],
            options: [.skipsHiddenFiles],
            errorHandler: { _, _ in true }
        ) else {
            return []
        }

        var results: [URL] = []

        for case let url as URL in enumerator {
            if url.pathExtension.lowercased() == "app" {
                results.append(url)
                enumerator.skipDescendants()
                if results.count >= limit {
                    break
                }
            }
        }

        return results
    }

    /// Apps installed by another account (RustDesk and other installers run as root) cannot be changed by this user,
    /// so the person approves the one `xattr` command through macOS's own administrator prompt.
    private func removeQuarantineAsAdministrator(from url: URL) async throws {
        guard AdministratorRights.current == .askEachTime else {
            throw NSError(domain: "Warren.Quarantine", code: 1, userInfo: [
                NSLocalizedDescriptionKey: "This app is owned by another account, so changing it needs administrator rights, which are turned off in Settings."
            ])
        }

        let command = "/usr/bin/xattr -d com.apple.quarantine \(AdministratorRemoval.shellQuoted(url.path))"
        let result = await AdministratorRemoval.runWithAdministratorPrivileges(command)
        if result.cancelled {
            throw NSError(domain: "Warren.Quarantine", code: 2, userInfo: [NSLocalizedDescriptionKey: "Administrator approval was cancelled, so nothing changed."])
        }
        if let message = result.error {
            throw NSError(domain: "Warren.Quarantine", code: 3, userInfo: [NSLocalizedDescriptionKey: message])
        }
    }

    private struct QuarantineNeedsAdministrator: Error {}

    private func isOwnedByAnotherAccount(_ url: URL) -> Bool {
        var info = stat()
        guard lstat(url.path, &info) == 0 else { return false }
        return info.st_uid != getuid()
    }

    private func removeQuarantineAttribute(from url: URL, expectedIdentity: GuardedFileIdentity) throws {
        try guardService.validateStableOperationTarget(url, expectedIdentity: expectedIdentity)

        let result = url.path.withCString { pathPointer in
            "com.apple.quarantine".withCString { attributePointer in
                removexattr(pathPointer, attributePointer, 0)
            }
        }

        if result == 0 || errno == ENOATTR {
            return
        }

        // macOS protects other developers' app bundles; without the App Management permission
        // the kernel answers EPERM even for apps the user owns.
        if errno == EPERM || errno == EACCES {
            if isOwnedByAnotherAccount(url) { throw QuarantineNeedsAdministrator() }
            throw NSError(
                domain: NSPOSIXErrorDomain,
                code: Int(errno),
                userInfo: [NSLocalizedDescriptionKey: Self.appManagementMessage]
            )
        }

        throw NSError(
            domain: NSPOSIXErrorDomain,
            code: Int(errno),
            userInfo: [NSLocalizedDescriptionKey: String(cString: strerror(errno))]
        )
    }

    private func readExtendedAttribute(named attribute: String, at url: URL) -> String? {
        let path = url.path

        return path.withCString { pathPointer in
            attribute.withCString { attributePointer in
                let length = getxattr(pathPointer, attributePointer, nil, 0, 0, 0)
                guard length > 0 else {
                    return nil
                }

                var buffer = [UInt8](repeating: 0, count: length)
                let readLength = getxattr(pathPointer, attributePointer, &buffer, length, 0, 0)
                guard readLength >= 0 else {
                    return nil
                }

                return String(decoding: buffer.prefix(readLength), as: UTF8.self)
            }
        }
    }

    private func signatureStatus(for url: URL) -> QuarantineSignatureStatus {
        var staticCode: SecStaticCode?
        let creationStatus = SecStaticCodeCreateWithPath(url as CFURL, [], &staticCode)
        guard creationStatus == errSecSuccess, let staticCode else {
            return .unknown(SecCopyErrorMessageString(creationStatus, nil) as String?)
        }

        let status = SecStaticCodeCheckValidityWithErrors(staticCode, [], nil, nil)
        if status == errSecSuccess {
            return .valid
        }

        if status == errSecCSUnsigned {
            return .unsigned
        }

        return .invalid(SecCopyErrorMessageString(status, nil) as String?)
    }

    private func runProcess(executable: String, arguments: [String]) async throws -> ProcessResult {
        let result = try await ProcessRunner.run(
            executable: executable,
            arguments: arguments,
            timeout: 15,
            maxOutputBytes: 512 * 1_024
        )
        return ProcessResult(output: result.output, terminationStatus: result.terminationStatus)
    }

    private func sorted(_ apps: [QuarantinedApplication]) -> [QuarantinedApplication] {
        apps.sorted { left, right in
            if left.signatureStatus.sortOrder != right.signatureStatus.sortOrder {
                return left.signatureStatus.sortOrder < right.signatureStatus.sortOrder
            }

            return left.name.localizedCaseInsensitiveCompare(right.name) == .orderedAscending
        }
    }
}

private struct ProcessResult {
    let output: String
    let terminationStatus: Int32
}
