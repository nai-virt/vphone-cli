import ArgumentParser
import FirmwarePatcher
import Foundation
import VPhoneArchiveKit
import VPhoneCoreKit
import VPhoneCreationKit
import VPhoneRestore

// MARK: - VPhoneVirtualMachineCreationError

/// Failure points in CLI-level `vm create` orchestration (first boot & bootstrap).
private enum VPhoneVirtualMachineCreationError: Error, CustomStringConvertible {
    case bootAnalysisPanic
    case bootAnalysisExited(Int32)
    case bootAnalysisTimeout
    case bootstrapFailed(String)
    case bootstrapTimeout

    var description: String {
        switch self {
        case .bootAnalysisPanic:
            "Boot check failed: the guest panicked. Run vm create again."
        case let .bootAnalysisExited(code):
            "Boot check ended before the guest connected (exit code \(code)). Run vm create again."
        case .bootAnalysisTimeout:
            "Boot check timed out waiting for the guest. Run vm create again."
        case let .bootstrapFailed(reason):
            "Bootstrap installation failed: \(reason). The machine is kept."
        case .bootstrapTimeout:
            "Bootstrap installation did not finish in time. The machine is kept."
        }
    }
}

extension VPhoneVirtualMachineCreationError: LocalizedError {
    var errorDescription: String? {
        description
    }
}

// MARK: - VPhoneVirtualMachineCreator

/// CLI `vm create` orchestrator: delegates single-machine creation to
/// `VPhoneCreationKit.VPhoneMachineCreator`, and owns CLI-specific template
/// selection, template slimming/freezing, cloning, post-create settings,
/// first-boot verification, and bootstrap installation.
public struct VPhoneVirtualMachineCreator {
    private let library: VPhoneLibrary
    private let resources: VPhoneResources
    /// How to start the guest. A create boots in DFU and once for verification,
    /// so the host preflight runs once before the multi-stage pipeline. Nil
    /// only for a clone from a named template whose first boot is skipped,
    /// which starts no guest.
    private let launcher: VPhoneGuestLaunchPlanner?

    public init(
        library: VPhoneLibrary,
        resources: VPhoneResources,
        launcher: VPhoneGuestLaunchPlanner?,
    ) {
        self.library = library
        self.resources = resources
        self.launcher = launcher
    }

    // MARK: - run

    /// Creates the machine one of three ways (`Options.template`): the full
    /// pipeline into the machine itself (`--no-template`); a clone of the
    /// template the options resolve to, built first into `.templates` when
    /// there is none (the default); or a clone of a template named by its
    /// identifier. A clone takes a fraction of a second and needs neither
    /// an IPSW nor a restore.
    public func run(_ options: Options) throws {
        // Fail fast on a nested-VM host — vphone-hv cannot run there, and the whole
        // create pipeline (download + patch + restore) is wasted otherwise. Mirrors
        // the host preflight that precedes VM launch.
        let startsGuest: Bool = switch options.template {
        case .identifier: !options.skipsFirstBoot
        case .none, .automatic: true
        }
        if startsGuest, VPhoneMachineCreator.isNestedVMHost() {
            throw VPhoneMachineCreationError.nestedVirtualization
        }

        try VPhoneBundleOperations.requireValidName(options.name)
        let bundleURL = library.url(forName: options.name)
        // Check before the fixup below is armed: an existing directory, possibly
        // planted by another account, must never be walked as root.
        if FileManager.default.fileExists(atPath: bundleURL.path) {
            throw VPhoneLibraryError.alreadyExists(name: options.name)
        }
        let outputs = VPhoneCreatedOutputs(library: library)
        defer { outputs.finishBestEffort() }

        switch options.template {
        case .none:
            try createIndependent(options, outputs: outputs)
        case let .identifier(identifier):
            var template = try VPhoneMachineTemplates.template(identifier, in: library)
            let conflicts = options.templateRequest.conflicts(with: template.key)
            guard conflicts.isEmpty else {
                throw VPhoneMachineTemplateError.conflicts(identifier: template.identifier, options: conflicts)
            }
            let eval = VPhoneMachineTemplateKeys.evaluate(template)
            if options.allowsTemplateUpgrade, eval.canUpgrade {
                do {
                    template = try VPhoneTemplateUpgrader.upgrade(
                        template,
                        in: library,
                        resources: resources,
                    ).template
                } catch {
                    print("warning: offline template upgrade failed (\(error)); continuing with existing template \(template.identifier)")
                }
            } else {
                // Named on purpose, so used; but not silently.
                for reason in eval.staleReasons {
                    print("warning: template \(template.identifier) is stale: \(reason)")
                }
            }
            try cloneFromTemplate(template, options: options, outputs: outputs)
        case .automatic:
            if options.keepArtifacts {
                // A template never keeps it: ~11 GB pinned for the template's
                // whole life, which no clone can use.
                print("warning: --keep-artifacts keeps the restore tree only with --no-template; "
                    + "a template build always removes it")
            }
            let template = try templateForCreate(options, outputs: outputs)
            try cloneFromTemplate(template, options: options, outputs: outputs)
        }

        try outputs.finish()
        print("\n=== Done ===")
        if options.skipsFirstBoot {
            print("CFW VM created; its first boot was skipped. Guest user environment is untouched.")
        } else {
            print(options.bootstrapLayout == nil
                ? "CFW VM created; vphoned connected. Guest user environment is untouched."
                : "CFW VM created; vphoned connected and the \(options.bootstrapLayout!) bootstrap and its packages installed.")
        }
    }

    // MARK: - Without a template

    /// The full pipeline into the machine itself: `vm new`, firmware, restore,
    /// CFW and the first boot check. What `vm create` always did.
    private func createIndependent(_ options: Options, outputs: VPhoneCreatedOutputs) throws {
        let bundle = try VPhoneMachineCreator.create(
            VPhoneBundleOperations.NewBundleConfiguration(
                name: options.name,
                cpuCount: options.cpuCount,
                memoryMB: options.memoryMB,
                diskSizeGB: options.diskSizeGB,
            ),
            from: VPhoneFirmwareSources(
                iphoneSource: options.iphoneSource,
                cloudosSource: options.cloudosSource,
            ),
            in: library,
            resources: resources,
            launcher: try requireLauncher(),
            ipswCacheDirectory: options.ipswCacheDirectory,
            options: buildOptions(options, keepsRestoreTree: options.keepArtifacts),
            outputs: outputs,
        )
        try applySettings(options)
        if !options.skipsFirstBoot {
            print("\n=== First boot check ===")
            try runBootAnalysis(bundleURL: bundle.url, bootstrapLayout: options.bootstrapLayout, verbosity: options.verbosity)
        }
    }

    private func buildOptions(_ options: Options, keepsRestoreTree: Bool) -> VPhoneMachineCreator.BuildOptions {
        VPhoneMachineCreator.BuildOptions(
            device: options.device,
            otaSource: options.otaSource,
            otaKey: options.otaKey,
            gpuDriverBundle: options.gpuDriverBundle,
            patchPreset: options.patchPreset,
            patchPresetFile: options.patchPresetFile,
            verbosity: options.verbosity,
            keepsRestoreTree: keepsRestoreTree,
        )
    }

    /// The device of a creation as far as it is known without the IPSW.
    private static func device(_ options: Options) -> VPhoneGuestDevice? {
        VPhoneMachineCreator.inferredDevice(device: options.device, iphoneSource: options.iphoneSource)
    }

    @discardableResult
    private func requireSpace(_ options: Options, mayClone: Bool = false, warns: Bool = true) throws -> Bool {
        try VPhoneMachineCreator.requireSpace(
            sources: VPhoneFirmwareSources(iphoneSource: options.iphoneSource, cloudosSource: options.cloudosSource),
            in: library,
            ipswCacheDirectory: options.ipswCacheDirectory,
            resources: resources,
            options: buildOptions(options, keepsRestoreTree: options.keepArtifacts),
            mayClone: mayClone,
            warns: warns,
        )
    }

    /// The settings `vm config` would set, on the new machine.
    private func applySettings(_ options: Options) throws {
        let bundle = try VPhoneBundleOperations.updateConfig(
            bundleNamed: options.name,
            in: library,
            cpuCount: options.cpuCount,
            memoryMB: options.memoryMB,
            networkEdit: VPhoneNetworkEdit(mode: options.networkMode),
            unlocksAtStartup: options.unlocksAtStartup,
            hardwareBluetooth: options.hardwareBluetooth,
        )
        let manifest = bundle.manifest
        print("[+] \(bundle.name): \(manifest.cpuCount) CPU, \(manifest.memorySize / (1024 * 1024)) MB, "
            + "network \(manifest.networkConfig.mode.rawValue), unlock at startup \(manifest.unlocksScreenAtStartup ? "on" : "off")")
    }

    // MARK: - Templates

    /// The template a create with these options clones from: the one their
    /// key names, or a new one built into `.templates` first. A second create
    /// with the same key waits for a build in progress instead of restoring
    /// a second copy.
    private func templateForCreate(_ options: Options, outputs: VPhoneCreatedOutputs) throws -> VPhoneMachineTemplate {
        guard let phoneSource = options.iphoneSource, let cloudSource = options.cloudosSource else {
            throw ValidationError("Specify both iPhone and cloudOS IPSW sources when running without a terminal.")
        }
        print("\n=== Template ===")
        let slimming = Self.templateSlimming(options)
        guard slimming.problems.isEmpty else {
            throw ValidationError("Cannot build this template: \(slimming.problems.joined(separator: "; ")). Pass --trim none.")
        }
        let preset = try options.patchPresetFile ?? VPhonePatchPresetStore.resolve(options.patchPreset, resources: resources).preset
        var resolver = templateResolver(options)
        // Resolved as vm template find resolves it: from the IPSWs when they
        // are local or cached, else from a template recorded with the same
        // sources. Nothing is downloaded unless no template matches and one
        // has to be built.
        let builds = try VPhoneMachineTemplateKeys.resolveBuilds(
            iPhoneSource: phoneSource,
            cloudOSSource: cloudSource,
            cache: options.ipswCacheDirectory,
            device: options.device,
            in: library,
        )
        if let builds {
            let key = try VPhoneMachineTemplateKeys.key(
                device: builds.device,
                ios: builds.ios,
                cloudOS: builds.cloudOS,
                preset: preset,
                diskSizeGB: options.diskSizeGB,
                slimming: slimming,
            )
            if let found = try resolver.candidate(for: key) {
                print("[*] Template key \(key.identifier): \(key.summary)")
                if builds.origin == .template, let source = builds.template {
                    print("[*] Builds from template \(source), recorded with the same IPSW sources; nothing downloaded")
                }
                if let usable = try resolver.usable(found, holding: nil) {
                    return usable
                }
            }
        }

        // A build: it needs the IPSWs, so they are downloaded now when they
        // are not here, and the key is taken from them. Only then it is certain
        // that no template fits, so the space is a reason to refuse now only when
        // there is none that could.
        let mayClone = VPhoneMachineTemplates.mayFindTemplate(for: Self.device(options)?.productType, in: library)
        let warned = try requireSpace(options, mayClone: mayClone)
        let sources = try VPhoneFirmwarePreparer.resolveSources(
            iPhoneSource: phoneSource,
            cloudOSSource: cloudSource,
            ipswCacheDirectory: options.ipswCacheDirectory,
            device: options.device,
        )
        let key = try VPhoneMachineTemplateKeys.key(
            device: sources.device.productType,
            ios: .init(version: sources.phone.version, build: sources.phone.build),
            cloudOS: .init(version: sources.cloud.version, build: sources.cloud.build),
            preset: preset,
            diskSizeGB: options.diskSizeGB,
            slimming: slimming,
        )
        print("[*] Template key \(key.identifier): \(key.summary)")

        if let found = try resolver.candidate(for: key),
           let usable = try resolver.usable(found, holding: nil)
        {
            return usable
        }
        let lock: VPhoneMachineTemplateLock
        do {
            lock = try VPhoneMachineTemplates.lock(key.identifier, in: library, wait: false)
        } catch VPhoneMachineTemplateError.busy {
            print("[*] Another create is building template \(key.identifier); waiting for it...")
            lock = try VPhoneMachineTemplates.lock(key.identifier, in: library, wait: true)
        }
        defer { lock.release() }
        outputs.addDirectory(VPhoneMachineTemplates.directory(in: library))
        // Built by the create that held the lock before this one, or outdated:
        // then the new build replaces it once it has succeeded.
        if let found = try resolver.candidate(for: key),
           let usable = try resolver.usable(found, holding: lock)
        {
            return usable
        }
        let replacingExisting = try VPhoneMachineTemplates.template(for: key, in: library) != nil
        try requireSpace(options, warns: !warned)
        return try buildTemplate(key, options: options, outputs: outputs, replacingExisting: replacingExisting)
    }

    /// What a template built for these options is slimmed by, part of its
    /// key: the switches `VPhoneTemplateSlimmingRequest` resolved. `--slim off`
    /// resolves to trim none. A trim without the setup boot is refused before
    /// the build (`slimming.problems`): nothing else deletes the guest's
    /// orig-fs snapshot, and without that a trim frees nothing.
    static func templateSlimming(_ options: Options) -> VPhoneMachineTemplateSlimming {
        options.slimming
    }

    private func templateResolver(_ options: Options) -> VPhoneMachineTemplateResolver {
        VPhoneMachineTemplateResolver(
            library: library,
            allowsUpgrade: options.allowsTemplateUpgrade,
            evaluate: { template in
                let evaluation = VPhoneMachineTemplateKeys.evaluate(template)
                return .init(
                    staleReasons: evaluation.staleReasons,
                    canUpgrade: evaluation.canUpgrade,
                    isProtected: evaluation.fromNewerBundle || evaluation.unreadable,
                )
            },
            upgradableMatch: { VPhoneMachineTemplateKeys.findUpgradableMatch(for: $0, in: library)?.template },
            upgrade: { try VPhoneTemplateUpgrader.upgrade($0, in: library, resources: resources).template },
        )
    }

    /// Builds the template for `key` in a staging folder in `.templates` and
    /// freezes it into place. After `cfw install` the template boots once, its
    /// setup boot, and never again once frozen. A failed build is left in its
    /// staging folder for inspection; `vm template list` shows it,
    /// `vm template setup` finishes one whose setup boot failed, and
    /// `vm template delete` removes it.
    private func buildTemplate(
        _ key: VPhoneMachineTemplateKey,
        options: Options,
        outputs: VPhoneCreatedOutputs,
        replacingExisting: Bool = false,
    ) throws -> VPhoneMachineTemplate {
        print("\n=== Template build \(key.identifier) ===")
        let build = try VPhoneMachineTemplates.beginBuild(key, in: library, allowExisting: replacingExisting)
        outputs.add(build.stagingURL)
        do {
            // The template keeps the default hardware; the machine cloned from
            // it gets the requested CPU, memory and network.
            let bundle = try VPhoneMachineCreator.create(
                VPhoneBundleOperations.NewBundleConfiguration(
                    name: key.identifier,
                    cpuCount: 8,
                    memoryMB: 8192,
                    diskSizeGB: options.diskSizeGB,
                ),
                from: VPhoneFirmwareSources(
                    iphoneSource: options.iphoneSource,
                    cloudosSource: options.cloudosSource,
                ),
                in: build.library,
                resources: resources,
                launcher: try requireLauncher(),
                ipswCacheDirectory: options.ipswCacheDirectory,
                options: buildOptions(options, keepsRestoreTree: false),
                onAllocate: { allocated in
                    let bundleVersion = VPhoneBundleVersion.current()
                    try VPhoneMachineTemplates.writeRecord(
                        VPhoneMachineTemplateRecord(
                            key: key,
                            builtWithBundleVersion: bundleVersion,
                            bootChainBundleVersion: bundleVersion,
                            sourceMachine: options.name,
                            // So `vm template find` keys a later request without the
                            // IPSWs, once they are deleted.
                            sources: options.iphoneSource.flatMap { phone in
                                options.cloudosSource.map { VPhoneMachineTemplateSources(iPhone: phone, cloudOS: $0) }
                            },
                        ),
                        inBundle: allocated.url,
                    )
                },
                outputs: outputs,
                checksSpace: false,
            )

            // A template never keeps the restore tree, whatever
            // --keep-artifacts says; freeze removes it too, this says so.
            if let tree = try VPhoneMachineTemplates.removeRestoreTree(of: bundle) {
                print("[+] Removed built firmware \(tree)/ (a template never keeps it)")
            }

            // Offline trim of the System volume, after cfw install. Each
            // stage records its work with VPhoneMachineTemplates.recordSteps
            // before the freeze; freeze refuses steps that do not match the
            // key, and a trim whose orig-fs snapshot was not deleted.
            let trim = try VPhoneSystemTrimSpec(keyValue: key.slimming.trimTier)
            if trim.tier != .none {
                print("\n=== Offline trim ===")
                try VPhoneMachineTemplateTrimmer.trim(
                    VPhoneBundle.load(at: bundle.url),
                    label: key.identifier,
                    spec: trim,
                    newRecord: nil,
                )
            }

            // The setup boot deletes the orig-fs snapshot first, which frees
            // what the trim removed, then records snapshotDeleted, setupDone,
            // the service profile and the removed apps. It leaves trimTier
            // as the trim recorded it.
            if key.slimming.setupBoot {
                print("\n=== Template setup boot ===")
                // With a window, as the first-boot check: this is the guest's
                // first boot (see runBootAnalysis).
                try VPhoneTemplateSetupRun.run(
                    bundleURL: bundle.url,
                    plan: VPhoneTemplateSetupPlan(slimming: key.slimming, requiresEveryApp: true),
                    launcher: requireLauncher(),
                    resources: resources,
                    headless: false,
                    verbosity: options.verbosity,
                )
            }

            // freeze refuses steps that do not match the key.
            try VPhoneTemplateBuildFinisher.requireRecordedKey(build, key: key)
            try outputs.handBack(build.stagingURL)
            let template = try VPhoneMachineTemplates.freeze(build, replacingExisting: replacingExisting)
            outputs.replace(build.stagingURL, with: template.url)
            print("[+] Template \(template.identifier) frozen at \(template.url.path)")
            return template
        } catch {
            print("[-] Template build failed; left at \(build.stagingURL.path).")
            if error is VPhoneTemplateSetupFailure {
                print("    Retry its setup boot with: vphone-cli vm template setup \(build.stagingURL.lastPathComponent)")
            }
            print("    Remove it with: vphone-cli vm template delete \(build.stagingURL.lastPathComponent)")
            throw error
        }
    }

    /// The new machine, cloned from `template` with a new identity, given the
    /// requested settings and booted once to check vphoned answers.
    private func cloneFromTemplate(_ template: VPhoneMachineTemplate, options: Options, outputs: VPhoneCreatedOutputs) throws {
        print("\n=== Clone from template \(template.identifier) ===")
        let clone = try VPhoneMachineTemplates.cloneMachine(from: template, to: options.name, in: library)
        outputs.add(clone.url)
        do {
            // The ROMs are not part of a template's key: they change without a
            // restore. A template built before OpenAVB or OpenSEP still names
            // Apple's, so the machine gets this bundle's ROMs, as a `vm new`
            // would.
            let booted = try VPhoneBundleOperations.installBootROM(
                from: VPhoneBundleOperations.defaultROMSource(resources: resources),
                in: clone,
            )
            try VPhoneBundleOperations.installSEPROM(
                from: VPhoneBundleOperations.defaultSEPROMSource(resources: resources),
                in: booted,
            )
            try applySettings(options)
        } catch {
            try? FileManager.default.removeItem(at: clone.url)
            throw error
        }
        print("[+] \(clone.name) cloned from template \(template.identifier) with a new identity "
            + "(it shares SEP and Data volume keys with every machine from this template)")
        if !options.skipsFirstBoot {
            print("\n=== First boot check ===")
            try runBootAnalysis(bundleURL: clone.url, bootstrapLayout: options.bootstrapLayout, verbosity: options.verbosity)
        }
    }

    private func requireLauncher() throws -> VPhoneGuestLaunchPlanner {
        guard let launcher else {
            throw ValidationError("This create starts the guest, but the host preflight did not run.")
        }
        return launcher
    }

    // MARK: - trace

    /// Internal spawn/outcome trace, gated on `.trace` (`-vvv`). Never prints
    /// secret environment values — callers pass only key names.
    private func trace(_ msg: String, _ v: VPhoneVerbosity) {
        guard v.tracesInternals else { return }
        print("[trace] \(msg)")
    }

    // MARK: - first boot check

    private func runBootAnalysis(bundleURL: URL, bootstrapLayout: String?, verbosity v: VPhoneVerbosity) throws {
        let bundle = try VPhoneBundle.load(at: bundleURL)
        let configURL = bundle.configURL
        let bootLauncher = try requireLauncher()
        try VPhoneHypervisorBootPlanner.stageFirmwareIfNeeded(for: bundle)
        // A newly restored guest may need its first graphical session to
        // finish setup before vphoned accepts a connection. A headless first
        // boot timed out on 26.6.2, while the same disk reached vphoned in
        // GUI mode; later headless boots then connected normally.
        // A clone carries the template's vphoned; boot this bundle's, as vm launch does.
        _ = try VPhoneLaunchLayout(resources: resources).stageVphoned(into: bundle)
        let boot = VPhoneBootCommand(config: configURL)
        let (vmExe, vmArgs) = bootLauncher.plan(boot.bootArguments)
        trace("spawn \(vmExe.path) \(vmArgs.joined(separator: " ")) (guest serial: off)", v)
        let vm = VPhoneManagedProcess(vmExe, vmArgs, cwd: bundleURL, echo: false)
        try vm.start()
        defer {
            vm.terminate()
            VPhoneHypervisorBootPlanner.removeSockets(in: bundleURL)
        }
        let deadline = Date().addingTimeInterval(300)
        while Date() < deadline {
            switch vm.waitForOutput(matching: "(?i:\(VPhoneBootPatterns.panicRegex))", timeout: 0) {
            case .matched:
                print("[-] Boot analysis: panic detected, stopping VM.")
                throw VPhoneVirtualMachineCreationError.bootAnalysisPanic
            case let .exited(code):
                print("[-] Boot analysis: VM process exited before success marker.")
                throw VPhoneVirtualMachineCreationError.bootAnalysisExited(code)
            case .timedOut:
                break
            }
            if VPhoneControlSocket.pingAny(in: bundleURL) {
                print("[+] First boot: vphoned ping succeeded.")
                if let bootstrapLayout {
                    try installBootstrap(layout: bootstrapLayout, in: bundleURL)
                    if !vm.interrupt(waitingUpTo: 30) {
                        print("warning: the guest did not shut down within 30 s; stopping it")
                    }
                }
                return
            }
            Thread.sleep(forTimeInterval: 1)
        }
        print("[-] Boot analysis timeout (300s); stopping VM.")
        throw VPhoneVirtualMachineCreationError.bootAnalysisTimeout
    }

    /// vphoned's `bootstrap.install`, then `bootstrap.packages`: Irisin, then
    /// the first packages through irisin-cli's Bootstrap Install.
    private func installBootstrap(layout: String, in bundleURL: URL) throws {
        print("\n=== Bootstrap (\(layout)) ===")
        let irisin = try followBootstrap("bootstrap.install", params: ["layout": layout], in: bundleURL, within: 900) {
            $0["packages"] == nil
        }
        print("[+] Irisin \(irisin["version"] as? String ?? "") installed in \(irisin["jbroot"] as? String ?? "")")
        if let warning = irisin["service_start_warning"] as? String {
            print("warning: \(warning)")
        }

        print("\n=== Bootstrap packages ===")
        let packages = try followBootstrap("bootstrap.packages", params: [:], in: bundleURL, within: 1800) {
            $0["packages"] != nil
        }
        if let skipped = packages["skipped"] as? String {
            print("note: no packages installed: \(skipped)")
        } else {
            print("[+] Installed \((packages["packages"] as? [String] ?? []).joined(separator: ", ")) with Bootstrap Install")
        }
    }

    /// One bootstrap call. The VM gives up relaying a request after 180 s
    /// while the guest carries on, so a lost reply is followed by
    /// `bootstrap.status` until a status `isThisCall` recognizes ends.
    private func followBootstrap(
        _ method: String,
        params: [String: Any],
        in bundleURL: URL,
        within seconds: Int,
        isThisCall: ([String: Any]) -> Bool,
    ) throws -> [String: Any] {
        let deadline = Date().addingTimeInterval(TimeInterval(seconds))
        do {
            return try VPhoneHostAutomationProbe.rpc(method, params: params, in: bundleURL, timeout: seconds)
        } catch let error as VPhoneGuestCallError where error.kind == .refused {
            throw VPhoneVirtualMachineCreationError.bootstrapFailed(error.message)
        } catch let error as VPhoneGuestCallError {
            print("    no reply yet (\(error.message)); waiting for the guest to finish")
        }
        while Date() < deadline {
            if let status = try? VPhoneHostAutomationProbe.rpc("bootstrap.status", params: [:], in: bundleURL, timeout: 10),
               isThisCall(status)
            {
                switch status["phase"] as? String {
                case "completed":
                    return status
                case "failed":
                    throw VPhoneVirtualMachineCreationError.bootstrapFailed(status["message"] as? String ?? "unknown error")
                default:
                    break
                }
            }
            Thread.sleep(forTimeInterval: 2)
        }
        throw VPhoneVirtualMachineCreationError.bootstrapTimeout
    }
}
