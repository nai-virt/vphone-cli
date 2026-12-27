import Darwin
import Foundation
import VPhoneCoreKit

// MARK: - VPhoneCreatedOutputs

/// The folders a create made, handed back to the invoking user (under sudo)
/// and made accessible like every other host VM artifact, on every way out.
///
/// Only folders this run created are listed, so an existing directory,
/// possibly planted by another account, is never walked as root. `finish()`
/// is the strict pass at the end; `finishBestEffort()` runs from a `defer`
/// and warns instead, for whatever `finish()` did not get to.
public final class VPhoneCreatedOutputs {
    private let invokingUser = VPhoneInvokingUser.current
    private var outputs: [URL] = []
    private var directories: [URL]
    private var ownershipRestored = false
    private var permissionsRestored = false

    public init(library: VPhoneLibrary) {
        directories = [library.root, VPhoneResources.userDataRoot()]
    }

    public func add(_ url: URL) {
        if !outputs.contains(url) {
            outputs.append(url)
        }
    }

    /// A folder that moved: a template build renamed into place.
    public func replace(_ old: URL, with new: URL) {
        outputs = outputs.map { $0 == old ? new : $0 }
    }

    /// A shared directory this run may have created, such as `.templates`.
    public func addDirectory(_ url: URL) {
        if !directories.contains(url) {
            directories.insert(url, at: directories.count - 1)
        }
    }

    /// Gives one output back to the invoking user now, ahead of the CFW
    /// install, which accepts only a folder its caller owns.
    public func handBack(_ url: URL) throws {
        try invokingUser?.restoreOwnership(at: url)
    }

    public func finish() throws {
        if let invokingUser {
            for output in outputs {
                try invokingUser.restoreOwnership(at: output)
            }
            for directory in directories {
                try invokingUser.restoreOwnerOfDirectory(at: directory)
            }
        }
        ownershipRestored = true
        for output in outputs {
            try VPhoneHostFilePermissions.makeAccessible(at: output)
        }
        for directory in directories {
            try VPhoneHostFilePermissions.makeDirectoryAccessible(at: directory)
        }
        permissionsRestored = true
    }

    public func finishBestEffort() {
        if let invokingUser, !ownershipRestored {
            for output in outputs {
                do { try invokingUser.restoreOwnership(at: output) } catch {
                    fputs("warning: could not restore ownership of \(output.path): \(error)\n", stderr)
                }
            }
            for directory in directories {
                try? invokingUser.restoreOwnerOfDirectory(at: directory)
            }
        }
        if !permissionsRestored {
            for output in outputs {
                do { try VPhoneHostFilePermissions.makeAccessible(at: output) } catch {
                    fputs("warning: could not set permissions on \(output.path): \(error)\n", stderr)
                }
            }
            for directory in directories {
                try? VPhoneHostFilePermissions.makeDirectoryAccessible(at: directory)
            }
        }
    }
}
