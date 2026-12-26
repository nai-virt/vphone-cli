import Foundation
import Testing
import VPhoneCoreKit
import VPhoneCreationKit

@Suite("VPhoneCreationKit")
struct MachineCreatorTests {
    private func makeTempDir(_ label: String) throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("vphone-creation-tests-\(label)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    /// Creates a fake executable signed ad hoc with `com.apple.security.hypervisor`
    /// so `VPhoneGuestLaunchPlanner(executable:)` succeeds in unit tests without
    /// needing a prebuilt `vphone-hv` beside the test runner.
    private func makeEntitledHelper(in dir: URL) throws -> URL {
        let helper = dir.appendingPathComponent("vphone-hv")
        try FileManager.default.copyItem(at: URL(fileURLWithPath: "/usr/bin/true"), to: helper)
        let entitlements = dir.appendingPathComponent("entitlements.plist")
        let plist = """
        <?xml version="1.0" encoding="UTF-8"?>
        <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
        <plist version="1.0">
        <dict>
            <key>com.apple.security.hypervisor</key>
            <true/>
        </dict>
        </plist>
        """
        try plist.write(to: entitlements, atomically: true, encoding: .utf8)
        let result = try VPhoneProcessRunner.runCapturing(
            URL(fileURLWithPath: "/usr/bin/codesign"),
            ["--force", "--sign", "-", "--entitlements", entitlements.path, helper.path],
        )
        #expect(result.succeeded, "codesign failed: \(result.stderr)")
        return helper
    }

    @Test("checkHost succeeds on a physical macOS 15.2+ Mac")
    func hostCheckPassesOnPhysicalMac() throws {
        if !VPhoneMachineCreator.isNestedVMHost() {
            try VPhoneMachineCreator.checkHost()
        }
    }

    @Test("rejects incomplete firmware sources before allocating a bundle")
    func rejectsIncompleteSourcesBeforeAllocation() throws {
        let temp = try makeTempDir("incomplete-sources")
        defer { try? FileManager.default.removeItem(at: temp) }

        let library = VPhoneLibrary(root: temp.appendingPathComponent("machines", isDirectory: true))
        let resources = VPhoneResources(base: temp.appendingPathComponent("resources", isDirectory: true))
        let cache = temp.appendingPathComponent("cache", isDirectory: true)
        let launcher = try VPhoneGuestLaunchPlanner(executable: makeEntitledHelper(in: temp))

        let config = VPhoneBundleOperations.NewBundleConfiguration(
            name: "test-incomplete",
            cpuCount: 4,
            memoryMB: 4096,
            diskSizeGB: 32,
        )

        let cases: [VPhoneFirmwareSources] = [
            VPhoneFirmwareSources(iphoneSource: nil, cloudosSource: "/tmp/cloud.ipsw"),
            VPhoneFirmwareSources(iphoneSource: "/tmp/phone.ipsw", cloudosSource: nil),
            VPhoneFirmwareSources(iphoneSource: "", cloudosSource: "/tmp/cloud.ipsw"),
            VPhoneFirmwareSources(iphoneSource: "/tmp/phone.ipsw", cloudosSource: ""),
        ]

        for sources in cases {
            #expect(throws: VPhoneMachineCreationError.self) {
                try VPhoneMachineCreator.create(
                    config,
                    from: sources,
                    in: library,
                    resources: resources,
                    launcher: launcher,
                    ipswCacheDirectory: cache,
                    checksSpace: false,
                )
            }
            #expect(!FileManager.default.fileExists(atPath: library.url(forName: config.name).path))
        }
    }

    @Test("rejects occupied destination without touching existing contents")
    func rejectsOccupiedDestination() throws {
        let temp = try makeTempDir("occupied")
        defer { try? FileManager.default.removeItem(at: temp) }

        let library = VPhoneLibrary(root: temp.appendingPathComponent("machines", isDirectory: true))
        let existing = library.url(forName: "existing-vm")
        try FileManager.default.createDirectory(at: existing, withIntermediateDirectories: true)
        let sentinel = existing.appendingPathComponent("keep-me.txt")
        try "intact".write(to: sentinel, atomically: true, encoding: .utf8)

        let resources = VPhoneResources(base: temp.appendingPathComponent("resources", isDirectory: true))
        let cache = temp.appendingPathComponent("cache", isDirectory: true)
        let launcher = try VPhoneGuestLaunchPlanner(executable: makeEntitledHelper(in: temp))

        let config = VPhoneBundleOperations.NewBundleConfiguration(
            name: "existing-vm",
            cpuCount: 4,
            memoryMB: 4096,
            diskSizeGB: 32,
        )
        let sources = VPhoneFirmwareSources(
            iphoneSource: "/tmp/fake-iphone.ipsw",
            cloudosSource: "/tmp/fake-cloudos.ipsw",
        )

        #expect(throws: VPhoneLibraryError.self) {
            try VPhoneMachineCreator.create(
                config,
                from: sources,
                in: library,
                resources: resources,
                launcher: launcher,
                ipswCacheDirectory: cache,
                checksSpace: false,
            )
        }
        #expect((try? String(contentsOf: sentinel, encoding: .utf8)) == "intact")
    }

    @Test("fails cleanly when external VPhoneResources is missing ROM assets")
    func failsCleanlyOnMissingResources() throws {
        let temp = try makeTempDir("missing-resources")
        defer { try? FileManager.default.removeItem(at: temp) }

        let library = VPhoneLibrary(root: temp.appendingPathComponent("machines", isDirectory: true))
        let emptyResources = VPhoneResources(base: temp.appendingPathComponent("empty-resources", isDirectory: true))
        try FileManager.default.createDirectory(at: emptyResources.base, withIntermediateDirectories: true)
        let cache = temp.appendingPathComponent("cache", isDirectory: true)
        let launcher = try VPhoneGuestLaunchPlanner(executable: makeEntitledHelper(in: temp))

        let config = VPhoneBundleOperations.NewBundleConfiguration(
            name: "missing-rom-vm",
            cpuCount: 4,
            memoryMB: 4096,
            diskSizeGB: 32,
        )
        let sources = VPhoneFirmwareSources(
            iphoneSource: "/tmp/fake-iphone.ipsw",
            cloudosSource: "/tmp/fake-cloudos.ipsw",
        )

        #expect(throws: (any Error).self) {
            try VPhoneMachineCreator.create(
                config,
                from: sources,
                in: library,
                resources: emptyResources,
                launcher: launcher,
                ipswCacheDirectory: cache,
                checksSpace: false,
            )
        }
        // Allocation rolls back its partial directory on missing ROMs.
        #expect(!FileManager.default.fileExists(atPath: library.url(forName: config.name).path))
    }

    @Test("VPhoneGuestBinaries resolves from explicit external VPhoneResources")
    func guestBinariesResolvesFromExternalResources() throws {
        let temp = try makeTempDir("guest-binaries")
        defer { try? FileManager.default.removeItem(at: temp) }

        let resources = VPhoneResources(base: temp)
        try FileManager.default.createDirectory(at: resources.guestResources, withIntermediateDirectories: true)
        let fakeDaemon = resources.guestResources.appendingPathComponent("vphoned")
        try Data("stub".utf8).write(to: fakeDaemon)

        let resolved = try VPhoneGuestBinaries.resolve("vphoned", resources: resources)
        #expect(resolved.standardizedFileURL == fakeDaemon.standardizedFileURL)

        #expect(throws: VPhoneGuestBinaries.Error.self) {
            _ = try VPhoneGuestBinaries.resolve("nonexistent-guest-binary", resources: resources)
        }
    }

    @Test("VPhoneCustomFirmwarePatchVerbs exposes patch subcommands for CLI and in-process use")
    func cfwPatchVerbsAvailable() {
        #expect(!VPhoneCustomFirmwarePatchVerbs.all.isEmpty)
        let names = Set(VPhoneCustomFirmwarePatchVerbs.all.map { $0._commandName })
        #expect(names.contains("cryptex-paths"))
        #expect(names.contains("patch-watchdogd"))
        #expect(names.contains("patch-post-restore-dt"))
        #expect(names.contains("inject-dylib"))
    }
}
