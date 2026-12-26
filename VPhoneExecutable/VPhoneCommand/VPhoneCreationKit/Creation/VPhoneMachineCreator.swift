import ArgumentParser
import Darwin
import FirmwarePatcher
import Foundation
import VPhoneArchiveKit
import VPhoneCoreKit
import VPhonePatchKit
import VPhoneRestore

// MARK: - VPhoneMachineCreationError

/// Failure points across single-machine creation.
public enum VPhoneMachineCreationError: Error, CustomStringConvertible, LocalizedError {
    case unsupportedOS(major: Int, minor: Int, patch: Int)
    case nestedVirtualization
    case incompleteFirmwareSources
    case identityTimedOut(URL)
    case invalidUDID(String)
    case invalidECID(String)
    case udidECIDMismatch(udid: String, ecid: String)
    case recoveryTimeout
    case restoreUpdateFailed(String)
    case cfwInstallFailed(Int32)

    public var description: String {
        switch self {
        case let .unsupportedOS(major, minor, patch):
            "\(VPhoneGuestLaunchPlanner.executableName) needs macOS 15.2 or later. This Mac runs macOS \(major).\(minor).\(patch)."
        case .nestedVirtualization:
            "Guest boot is unavailable inside a VM. Run vm create on a Mac that is not itself a VM."
        case .incompleteFirmwareSources:
            "Specify both iPhone and cloudOS IPSW sources."
        case let .identityTimedOut(path):
            "Device identity file not found: \(path.path). Run vm create again to regenerate it."
        case let .invalidUDID(v):
            "Invalid UDID in the device identity file: '\(v)'. Run vm create again to regenerate it."
        case let .invalidECID(v):
            "Invalid ECID in the device identity file: '\(v)'. Run vm create again to regenerate it."
        case let .udidECIDMismatch(udid, ecid):
            "The UDID and ECID in the device identity file do not match (\(udid), 0x\(ecid)). Run vm create again to regenerate it."
        case .recoveryTimeout:
            "The device did not enter recovery mode in time. Run vm create again."
        // No exit code any more: the restore backend is in this process, so
        // what a failure carries is the reason it gave.
        case let .restoreUpdateFailed(reason):
            "Device restore failed: \(reason)"
        case let .cfwInstallFailed(code):
            "Custom firmware installation failed (exit code \(code))."
        }
    }

    public var errorDescription: String? {
        description
    }
}

// MARK: - VPhoneMachineCreator

/// Builds one stopped, CFW-installed machine bundle from selected firmware
/// sources without requiring `vphone-cli` or Launchpad.
///
/// The caller owns the staging library, firmware source selection, optional
/// post-creation configuration, first-boot verification, template management,
/// and export.
public enum VPhoneMachineCreator {
    // MARK: - BuildOptions

    public struct BuildOptions: Sendable {
        /// The guest device to take from an IPSW that covers several models.
        public var device: String?
        /// For a device without an IPSW: its full OTA and the OTA's key. Nil
        /// takes the catalog's for the IPSW's build.
        public var otaSource: String?
        public var otaKey: String?
        /// Optional local GPU driver bundle for offline AEA recovery.
        public var gpuDriverBundle: URL?
        /// Patch preset identifier for the new VM.
        public var patchPreset: String
        /// Preset loaded from a file, if any; copied into the bundle.
        public var patchPresetFile: VPhonePatchPreset?
        /// Logging verbosity for patch and restore steps.
        public var verbosity: VPhoneVerbosity
        /// Keep the prepared restore tree after CFW installation.
        public var keepsRestoreTree: Bool

        public init(
            device: String? = nil,
            otaSource: String? = nil,
            otaKey: String? = nil,
            gpuDriverBundle: URL? = nil,
            patchPreset: String = VPhonePatchPreset.standardIdentifier,
            patchPresetFile: VPhonePatchPreset? = nil,
            verbosity: VPhoneVerbosity = .quiet,
            keepsRestoreTree: Bool = false,
        ) {
            self.device = device
            self.otaSource = otaSource
            self.otaKey = otaKey
            self.gpuDriverBundle = gpuDriverBundle
            self.patchPreset = patchPreset
            self.patchPresetFile = patchPresetFile
            self.verbosity = verbosity
            self.keepsRestoreTree = keepsRestoreTree
        }
    }

    // MARK: - Host Checks

    /// True when running inside an Apple VM (`kern.hv_vmm_present == 1`),
    /// where `vphone-hv` cannot start a guest.
    public static func isNestedVMHost() -> Bool {
        var present: Int32 = 0
        var size = MemoryLayout<Int32>.size
        guard sysctlbyname("kern.hv_vmm_present", &present, &size, nil, 0) == 0 else {
            return false
        }
        return present != 0
    }

    /// Verifies that this Mac can run `vphone-hv` (macOS 15.2+ and not nested).
    public static func checkHost() throws {
        let system = ProcessInfo.processInfo
        guard system.isOperatingSystemAtLeast(OperatingSystemVersion(majorVersion: 15, minorVersion: 2, patchVersion: 0)) else {
            let v = system.operatingSystemVersion
            throw VPhoneMachineCreationError.unsupportedOS(major: v.majorVersion, minor: v.minorVersion, patch: v.patchVersion)
        }
        if isNestedVMHost() {
            throw VPhoneMachineCreationError.nestedVirtualization
        }
    }

    // MARK: - Disk Space Check

    /// The device of a creation as far as it is known without opening the IPSW.
    public static func inferredDevice(device: String?, iphoneSource: String?) -> VPhoneGuestDevice? {
        VPhoneGuestDevice.named(device) ?? iphoneSource.flatMap(VPhoneFirmwareCatalog.device(ofSource:))
    }

    /// Refuses a build the disk cannot hold in any case before anything is
    /// downloaded, instead of in `cfw install`, an hour later. When only the
    /// estimate is not met, or when a template may still turn up
    /// (`mayClone`), it warns and goes on. Returns whether it warned.
    @discardableResult
    public static func requireSpace(
        sources: VPhoneFirmwareSources,
        in library: VPhoneLibrary,
        ipswCacheDirectory: URL,
        resources: VPhoneResources = .resolve(),
        options: BuildOptions = BuildOptions(),
        mayClone: Bool = false,
        warns: Bool = true,
    ) throws -> Bool {
        guard let phone = sources.iphoneSource, !phone.isEmpty,
              let cloud = sources.cloudosSource, !cloud.isEmpty
        else { return false }
        let cache = ipswCacheDirectory
        VPhoneIPSWCache.removeAbandonedDownloads(in: cache)
        let device = inferredDevice(device: options.device, iphoneSource: phone)
        let ota = VPhoneFirmwareCatalog.userlandOTA(source: options.otaSource ?? phone, device: device)
        let hasOTA = ota != nil || options.otaSource != nil
        let ipsw = VPhoneFirmwareCatalog.restoredIPSW(source: phone, device: device?.productType)
        let version = (try? VPhoneIPSWCache.localArchive(ipsw, in: cache))?.version ?? VPhoneFirmwareCatalog.version(ofIPSW: ipsw)
        let downloads = VPhoneCreationDownloads(
            iPhoneSource: phone,
            cloudOSSource: cloud,
            otaSource: options.otaSource,
            ota: ota,
            device: device,
            cache: cache,
            isHere: { (try? VPhoneIPSWCache.localArchive($0, in: cache)) != nil },
        )
        let preset = try options.patchPresetFile ?? VPhonePatchPresetStore.resolve(options.patchPreset, resources: resources).preset
        let restoredSystem = preset.patchSets.contains { $0.identifier == FirmwareRestoreImagePatchSet.identifier }
        func shortage(_ space: VPhoneCreationSpace, _ free: (VPhoneVolumeSpace) -> Int64?) -> VPhoneCreationSpaceError? {
            space.shortage(machines: library.root, cache: cache, downloads: downloads, restoredSystem: restoredSystem, free: free)
        }

        if !mayClone,
           let error = shortage(.minimum(device: device, version: version, ota: ota, hasOTA: hasOTA), \.reclaimableBytes)
        {
            throw error
        }
        guard warns, let short = shortage(.init(device: device, version: version, ota: ota, hasOTA: hasOTA), \.freeBytes) else {
            return false
        }
        let step = restoredSystem ? "the restore" : "cfw install"
        print("warning: \(short.warning) " + (mayClone
                ? "A clone of a template takes far less; a new build can run out of space in \(step)."
                : "It can run out of space in \(step)."))
        return true
    }

    // MARK: - Single-Machine Creation

    /// Creates one stopped machine bundle from `sources` in `library`, running
    /// host & space checks, exclusive bundle allocation, `fw prepare`,
    /// `fw patch`, DFU restore, and host-mount CFW installation.
    ///
    /// Returns the reloaded bundle after the temporary DFU guest has exited
    /// and the disk image is detached. Throws on any failure.
    ///
    /// - Parameter onAllocate: Optional synchronous callback invoked right
    ///   after bundle allocation and before firmware preparation (used by
    ///   template builds to write `template.json` before `buildGuest`).
    /// - Parameter outputs: Optional shared output tracker owned by a broader
    ///   caller (such as `vphone-cli`'s template builder). When nil, this call
    ///   owns its own `VPhoneCreatedOutputs` and finalizes ownership and
    ///   permissions before returning.
    @discardableResult
    public static func create(
        _ configuration: VPhoneBundleOperations.NewBundleConfiguration,
        from sources: VPhoneFirmwareSources,
        in library: VPhoneLibrary,
        resources: VPhoneResources,
        launcher: VPhoneGuestLaunchPlanner,
        ipswCacheDirectory: URL = VPhoneResources.ipswCacheDirectory(),
        options: BuildOptions = BuildOptions(),
        onAllocate: ((VPhoneBundle) throws -> Void)? = nil,
        outputs externalOutputs: VPhoneCreatedOutputs? = nil,
        checksSpace: Bool = true,
    ) throws -> VPhoneBundle {
        try checkHost()
        guard let phoneSource = sources.iphoneSource, !phoneSource.isEmpty,
              let cloudSource = sources.cloudosSource, !cloudSource.isEmpty
        else {
            throw VPhoneMachineCreationError.incompleteFirmwareSources
        }

        try VPhoneBundleOperations.requireValidName(configuration.name)
        let destinationURL = library.url(forName: configuration.name)
        if FileManager.default.fileExists(atPath: destinationURL.path) {
            throw VPhoneLibraryError.alreadyExists(name: configuration.name)
        }

        if checksSpace {
            try requireSpace(
                sources: sources,
                in: library,
                ipswCacheDirectory: ipswCacheDirectory,
                resources: resources,
                options: options,
            )
        }

        let ownedOutputs = externalOutputs == nil ? VPhoneCreatedOutputs(library: library) : nil
        let outputs = externalOutputs ?? ownedOutputs!
        defer { ownedOutputs?.finishBestEffort() }

        print("\n=== vm new ===")
        let allocated = try VPhoneBundleOperations.create(configuration, in: library, resources: resources)
        outputs.add(allocated.url)
        print("created \(allocated.url.path)")

        try onAllocate?(allocated)

        try buildGuest(
            at: allocated.url,
            iphoneSource: phoneSource,
            cloudosSource: cloudSource,
            ipswCacheDirectory: ipswCacheDirectory,
            resources: resources,
            launcher: launcher,
            options: options,
            outputs: outputs,
        )

        try ownedOutputs?.finish()
        return try VPhoneBundle.load(at: allocated.url)
    }

    // MARK: - Build Stages

    private static func buildGuest(
        at bundleURL: URL,
        iphoneSource: String,
        cloudosSource: String,
        ipswCacheDirectory: URL,
        resources: VPhoneResources,
        launcher: VPhoneGuestLaunchPlanner,
        options: BuildOptions,
        outputs: VPhoneCreatedOutputs,
    ) throws {
        let v = options.verbosity
        // `fw prepare` stages what the selection needs (the GPU driver, the seal
        // tool), so the preset has to be on record before it runs.
        try VPhonePatchPresetStore.writePresetFile(options.patchPresetFile, forVM: bundleURL)
        try VPhonePatchPresetStore.write(
            VPhoneVirtualMachinePatchSelection(presetIdentifier: options.patchPreset),
            forVM: bundleURL,
        )

        print("\n=== fw prepare ===")
        let bundle = try VPhoneBundle.load(at: bundleURL)
        try VPhoneFirmwarePreparer.prepare(
            iPhoneSource: iphoneSource,
            cloudOSSource: cloudosSource,
            gpuDriverBundle: options.gpuDriverBundle,
            ipswCacheDirectory: ipswCacheDirectory,
            device: options.device,
            otaSource: options.otaSource,
            otaKey: options.otaKey,
            checksKernelcacheMix: true,
            bundle: bundle,
            resources: resources,
            launcher: launcher,
        )
        print("[+] Firmware prepared (iPhone + cloudOS merged into bundle).")

        print("\n=== fw patch ===")
        try runFWPatch(
            presetIdentifier: options.patchPreset,
            bundleURL: bundleURL,
            resources: resources,
            verbosity: v,
        )

        print("\n=== Restore phase ===")
        try runRestorePhase(
            bundleURL: bundleURL,
            launcher: launcher,
            verbosity: v,
        )

        print("[*] Waiting 5s for cleanup before CFW install...")
        Thread.sleep(forTimeInterval: 5)
        // Under sudo the steps above created the bundle as root, but the CFW
        // installer only accepts a VM folder, Disk.img and restore tree owned
        // by the invoking user. Hand this run's own bundle back first (the
        // same descriptor-relative walk as the final fixup).
        try outputs.handBack(bundleURL)
        print("\n=== CFW install (host-mount) ===")
        try runCustomFirmwareInstall(
            bundleURL: bundleURL,
            resources: resources,
            verbosity: v,
        )

        // CFW install is the last consumer of the built restore tree (it copies
        // the SystemOS/AppOS cryptexes from it onto Disk.img); reclaim it now.
        if !options.keepsRestoreTree, let reloaded = try? VPhoneBundle.load(at: bundleURL),
           let removed = try? VPhoneRestoreInfo.removeBuiltFirmware(fromBundle: reloaded)
        {
            print("[+] Removed built firmware \(removed)/ to save space (--keep-artifacts to keep)")
        }
    }

    // MARK: - trace

    private static func trace(_ msg: String, _ v: VPhoneVerbosity) {
        guard v.tracesInternals else { return }
        print("[trace] \(msg)")
    }

    // MARK: - fw patch

    private static func runFWPatch(
        presetIdentifier: String,
        bundleURL: URL,
        resources: VPhoneResources,
        verbosity v: VPhoneVerbosity,
    ) throws {
        trace("in-process FirmwarePipeline.patchAll variant=jb preset=\(presetIdentifier)", v)
        guard let preset = VPhonePatchPresetStore.preset(named: presetIdentifier, forVM: bundleURL, resources: resources) else {
            let available = VPhonePatchPresetStore.availablePresets(resources: resources).map(\.identifier)
            throw ValidationError(
                "Unknown patch preset '\(presetIdentifier)'. Available: \(available.joined(separator: ", "))",
            )
        }
        let pipeline = FirmwarePipeline(
            vmDirectory: bundleURL,
            variant: .jb,
            verbose: v.showsToolDetail,
            noBinpack: true,
            preset: preset,
            resources: resources,
        )
        let records = try pipeline.patchAll()

        // A new VM records its choice and its plan, so `cfw install` and any later
        // re-patch agree without the preset being named again.
        if let plan = pipeline.resolvedPlan {
            try VPhonePatchPresetStore.write(
                VPhoneVirtualMachinePatchSelection(presetIdentifier: presetIdentifier),
                forVM: bundleURL,
            )
            try VPhonePatchPresetStore.write(
                VPhoneVirtualMachinePatchPlan(
                    plan: plan,
                    iOSBase: pipeline.baseProductVersion,
                    cloudOS: pipeline.cloudOSProductVersion,
                    notApplicablePatches: pipeline.notApplicablePatches,
                    unplacedPatches: pipeline.unplacedPatches,
                ),
                forVM: bundleURL,
            )
        }
        print("[fw patch] applied \(records.count) CFW patches (preset \(presetIdentifier))")
        FirmwarePatchMiss.summary(pipeline.misses).map { print($0) }
    }

    // MARK: - restore phase

    private static func runRestorePhase(
        bundleURL: URL,
        launcher: VPhoneGuestLaunchPlanner,
        verbosity v: VPhoneVerbosity,
    ) throws {
        let configURL = bundleURL.appendingPathComponent("config.plist")
        print("[*] Starting DFU boot in background...")
        // Guest serial is never teed during creation (echo: false); the
        // managed process still reads it internally for panic/prompt matching.
        let dfuBoot = VPhoneBootCommand(config: configURL, dfu: true)
        let (dfuExe, dfuArgs) = launcher.plan(dfuBoot.bootArguments)
        trace("spawn \(dfuExe.path) \(dfuArgs.joined(separator: " ")) (guest serial: off)", v)
        let dfu = VPhoneManagedProcess(dfuExe, dfuArgs, cwd: bundleURL, echo: false)
        try dfu.start()
        defer {
            dfu.terminate()
            VPhoneHypervisorBootPlanner.removeSockets(in: bundleURL)
        }

        let (udid, ecid) = try loadDeviceIdentity(bundleURL: bundleURL)
        print("[+] Device identity loaded: UDID=\(udid) ECID=0x\(ecid)")
        let ecidValue = try VPhoneRestoreIdentity.parseECID(ecid)

        try waitForRecovery(ecid: ecidValue, bundleURL: bundleURL, verbosity: v)

        let onEvent = VPhoneRestoreConsole.handler(level: v.restoreLogLevel)
        print("[*] Restoring...")
        trace("in-process VPhoneRestoreService.restore udid=\(udid) ecid=0x\(ecid) erase=true", v)
        do {
            try VPhoneRestoreService.restore(
                vmDir: bundleURL,
                ecid: ecidValue,
                udid: udid,
                erase: true,
                ticketPath: nil,
                debugLevel: v.restoreDebugLevel,
                onEvent: onEvent,
            )
        } catch {
            dfu.terminate()
            dfu.drainOutput(timeout: 0.5)
            let dfuOutput = dfu.outputText
            if !dfuOutput.isEmpty {
                let failureLogURL = bundleURL.appendingPathComponent("dfu-restore-failure.log")
                let wroteFailureLog: Bool
                do {
                    try dfuOutput.write(to: failureLogURL, atomically: true, encoding: .utf8)
                    wroteFailureLog = true
                } catch {
                    wroteFailureLog = false
                }
                let tailLines = dfuOutput
                    .split(whereSeparator: \.isNewline)
                    .filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
                    .suffix(25)
                if !tailLines.isEmpty {
                    let header = wroteFailureLog
                        ? "[!] DFU / guest serial tail before restore failure (full log: \(failureLogURL.path)):\n"
                        : "[!] DFU / guest serial tail before restore failure:\n"
                    let tail = header + tailLines.joined(separator: "\n") + "\n"
                    try? FileHandle.standardError.write(contentsOf: Data(tail.utf8))
                }
            }
            throw VPhoneMachineCreationError.restoreUpdateFailed("\(error)")
        }

        VPhoneHypervisorBootPlanner.invalidateStagedFirmware(in: bundleURL)
        recordRestoreVersions(bundleURL: bundleURL)

        print("[*] Restore complete; waiting up to 30s for reboot/panic before stopping DFU...")
        let dfuOutcome = dfu.waitForOutput(matching: "(?i)panic|kernel panic", timeout: 30)
        trace("DFU managed-process outcome: \(dfuOutcome)", v)
        switch dfuOutcome {
        case .matched:
            print("[+] Panic marker observed; stopping DFU now.")
        case .exited:
            print("[*] DFU process exited during post-restore reboot window.")
        case .timedOut:
            print("[*] No panic marker observed in 30s; stopping DFU anyway.")
        }
    }

    private static func recordRestoreVersions(bundleURL: URL) {
        guard let bundle = try? VPhoneBundle.load(at: bundleURL),
              let info = VPhoneRestoreInfo.derive(fromBundle: bundle)
        else {
            print("[!] Could not record restore versions (metadata not found)")
            return
        }
        do {
            try info.write(toBundle: bundle)
            print(
                "[+] Recorded versions: iOS \(info.ios.version) (\(info.ios.build)), "
                    + "cloudOS \(info.cloudOS.version) (\(info.cloudOS.build))",
            )
        } catch {
            print("[!] Could not write restore-info.json: \(error)")
        }
    }

    private static func loadDeviceIdentity(bundleURL: URL) throws -> (udid: String, ecid: String) {
        let predictionFile = bundleURL.appendingPathComponent("udid-prediction.txt")
        let deadline = Date().addingTimeInterval(30)
        while !FileManager.default.fileExists(atPath: predictionFile.path), Date() < deadline {
            Thread.sleep(forTimeInterval: 1)
        }
        guard FileManager.default.fileExists(atPath: predictionFile.path) else {
            throw VPhoneMachineCreationError.identityTimedOut(predictionFile)
        }

        let text = (try? String(contentsOf: predictionFile, encoding: .utf8)) ?? ""
        var udid = ""
        var ecid = ""
        for line in text.split(whereSeparator: \.isNewline) {
            guard let eq = line.firstIndex(of: "=") else { continue }
            let key = line[line.startIndex ..< eq]
            let value = String(line[line.index(after: eq)...])
            if key == "UDID" {
                udid = value.uppercased()
            }
            if key == "ECID" {
                ecid = VPhoneBootPatterns.normalizeECID(value) ?? ""
            }
        }

        guard udid.range(of: "^[0-9A-F]{8}-[0-9A-F]{16}$", options: .regularExpression) != nil else {
            throw VPhoneMachineCreationError.invalidUDID(udid)
        }
        if ecid.isEmpty {
            ecid = udid.split(separator: "-", maxSplits: 1).last.map(String.init) ?? ""
        }
        guard ecid.range(of: "^[0-9A-F]{16}$", options: .regularExpression) != nil else {
            throw VPhoneMachineCreationError.invalidECID(ecid)
        }
        let udidSuffix = udid.split(separator: "-", maxSplits: 1).last.map(String.init) ?? ""
        guard udidSuffix == ecid else {
            throw VPhoneMachineCreationError.udidECIDMismatch(udid: udid, ecid: ecid)
        }
        return (udid, ecid)
    }

    private static func waitForRecovery(ecid: UInt64?, bundleURL: URL, verbosity v: VPhoneVerbosity) throws {
        print("[*] Waiting for recovery/DFU endpoint...")
        for _ in 1 ... 90 {
            if let device = try? VPhoneRestoreService.recoveryProbe(ecid: ecid, timeout: 2, vmDir: bundleURL) {
                print("[+] Device endpoint is reachable")
                trace("recovery-probe: \(device.productType ?? "device") in \(device.mode)", v)
                return
            }
            Thread.sleep(forTimeInterval: 2)
        }
        trace("recovery-probe: exhausted 90 retries", v)
        throw VPhoneMachineCreationError.recoveryTimeout
    }

    // MARK: - CFW install

    private static func runCustomFirmwareInstall(
        bundleURL: URL,
        resources: VPhoneResources,
        verbosity v: VPhoneVerbosity,
    ) throws {
        trace("native CFW install for \(bundleURL.path)", v)
        let code = try VPhoneCustomFirmwareInstaller.elevate(bundle: bundleURL, resources: resources)
        guard code == 0 else { throw VPhoneMachineCreationError.cfwInstallFailed(code) }
        print("[+] CFW installed.")
        if let bundle = try? VPhoneBundle.load(at: bundleURL),
           let info = try? VPhoneRestoreInfo.recordVariant("jb", toBundle: bundle), info.variant != nil
        {
            print("[+] Recorded variant jb, device \(info.device ?? "?")")
        }
    }
}
