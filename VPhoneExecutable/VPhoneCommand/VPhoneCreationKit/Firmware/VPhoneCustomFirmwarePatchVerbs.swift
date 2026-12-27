import ArgumentParser
import Darwin
import Foundation
import VPhoneCoreKit
import VPhoneRestore

// MARK: - Verbosity → restore logging

public extension VPhoneVerbosity {
    /// What `-v` meant when the restore ran as a Python subprocess: one `-v`
    /// for `.info` (pymobiledevice3's colorful INFO), two for `.debug` and
    /// `.trace`. In process that single count becomes two knobs, and both are
    /// needed — see `restoreDebugLevel`.
    var restoreLogLevel: VPhoneRestoreLogLevel {
        self >= .debug ? .debug : .info
    }

    /// idevicerestore's own level ceiling (`-d`). Raising the console sink
    /// without raising this one prints nothing extra, because the messages it
    /// would show are never emitted.
    var restoreDebugLevel: Int32 {
        self >= .debug ? 1 : 0
    }
}

// MARK: - VPhoneCustomFirmwarePatchVerbs

/// The per-step `cfw` patch subcommands shared by `vphone-cli cfw` and
/// in-process `VPhoneCustomFirmwareInstaller` execution.
public enum VPhoneCustomFirmwarePatchVerbs {
    public static var all: [any ParsableCommand.Type] {
        [
            VPhoneCustomFirmwareCryptexPathsCommand.self,
            VPhoneCustomFirmwareInjectDaemonsCommand.self,
            VPhoneCustomFirmwareInjectDaemonCommand.self,
            VPhoneCustomFirmwarePatchDropbearPlistCommand.self,
            VPhoneCustomFirmwareInjectDylibCommand.self,
            VPhoneCustomFirmwarePatchBuildVersionCommand.self,
            VPhoneCustomFirmwarePatchLocationdCohortingCommand.self,
            VPhoneCustomFirmwarePatchTVSetupCommand.self,
            VPhoneCustomFirmwarePatchVirtualBluetoothCommand.self,
            VPhoneCustomFirmwarePatchJetsamDisableAllowedCommand.self,
            VPhoneCustomFirmwarePatchVirtualAudioGraphConfigurationsCommand.self,
            VPhoneCustomFirmwarePatchVirtualAudioSpeakerRawCommand.self,
            VPhoneCustomFirmwarePatchVirtualAudioMicrophoneChainsCommand.self,
            VPhoneCustomFirmwarePatchVirtualAudioMicrophoneGainCommand.self,
            VPhoneCustomFirmwarePatchCampoEntitlementsCommand.self,
            VPhoneCustomFirmwarePatchPostRestoreDeviceTreeCommand.self,
            VPhoneCustomFirmwarePatchBoardAudioCommand.self,
            VPhoneCustomFirmwarePatchHomePodAudioProductCommand.self,
            VPhoneCustomFirmwarePatchHomePodCryptexClassCommand.self,
            VPhoneCustomFirmwarePatchVisionOSVirtualProductCommand.self,
            VPhoneCustomFirmwarePatchIPhoneProductCommand.self,
            VPhoneCustomFirmwarePatchDriverKitCommand.self,
            VPhoneCustomFirmwarePatchFoldableVMSubtypeCommand.self,
            VPhoneCustomFirmwarePatchFoldableProductIdCommand.self,
            VPhoneCustomFirmwarePatchFoldableDisplaysCommand.self,
            VPhoneCustomFirmwarePatchHapticsCommand.self,
            VPhoneCustomFirmwareBluetoothAddressCommand.self,
            VPhoneCustomFirmwarePatchIOS16EphemeralCommand.self,
            VPhoneCustomFirmwarePatchMicrophoneArrayCommand.self,
        ] + VPhoneCustomFirmwareMachOVerbs.all + VPhoneCustomFirmwareDyldSharedCacheVerbs.all
    }

    private struct Dispatcher: ParsableCommand {
        static let configuration = CommandConfiguration(
            commandName: "cfw",
            subcommands: VPhoneCustomFirmwarePatchVerbs.all,
        )
    }

    /// Runs a `cfw <verb>` patcher in-process while streaming its stdout live
    /// and returning the captured stdout text, so callers without `vphone-cli`
    /// never spawn the running executable as a subprocess.
    static func runInProcess(_ verb: String, _ arguments: [String]) throws -> String {
        var command = try Dispatcher.parseAsRoot([verb] + arguments)
        return try captureStdoutWhileRunning {
            try command.run()
        }
    }

    private static func captureStdoutWhileRunning(_ body: () throws -> Void) throws -> String {
        fflush(stdout)
        var pipeFDs: [Int32] = [-1, -1]
        guard pipe(&pipeFDs) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        let readFD = pipeFDs[0]
        let writeFD = pipeFDs[1]

        let savedStdout = dup(STDOUT_FILENO)
        guard savedStdout >= 0 else {
            close(readFD)
            close(writeFD)
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }

        guard dup2(writeFD, STDOUT_FILENO) >= 0 else {
            let err = errno
            close(savedStdout)
            close(readFD)
            close(writeFD)
            throw POSIXError(POSIXErrorCode(rawValue: err) ?? .EIO)
        }
        close(writeFD)

        final class Collector: @unchecked Sendable {
            var data = Data()
            let done = DispatchSemaphore(value: 0)
        }
        let collector = Collector()
        DispatchQueue.global(qos: .userInitiated).async {
            var buffer = [UInt8](repeating: 0, count: 8192)
            while true {
                let count = read(readFD, &buffer, buffer.count)
                if count > 0 {
                    collector.data.append(contentsOf: buffer[0 ..< count])
                    // Tee live to the real stdout so progress logs remain visible.
                    buffer.withUnsafeBytes { raw in
                        guard let base = raw.baseAddress else { return }
                        var written = 0
                        while written < count {
                            let n = write(savedStdout, base.advanced(by: written), count - written)
                            if n <= 0 { break }
                            written += n
                        }
                    }
                } else if count == 0 {
                    break
                } else if errno == EINTR {
                    continue
                } else {
                    break
                }
            }
            close(readFD)
            collector.done.signal()
        }

        let runResult: Result<Void, Error> = Result {
            try body()
        }
        fflush(stdout)
        _ = dup2(savedStdout, STDOUT_FILENO)
        close(savedStdout)
        collector.done.wait()

        try runResult.get()
        return String(decoding: collector.data, as: UTF8.self)
    }
}
