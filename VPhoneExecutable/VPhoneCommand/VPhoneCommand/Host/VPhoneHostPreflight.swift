import ArgumentParser
import Foundation
import VPhoneCoreKit
import VPhoneCreationKit

/// The launch gate shared by direct boot, VM-library boot and `vm create`. It
/// checks this Mac and the entitled `vphone-hv` itself, so an unentitled
/// Command starting successfully does not give a false positive.
enum VPhoneHostPreflight {
    /// Printed as one `Error: …` line, without the usage text a
    /// `ValidationError` adds; Launchpad shows it as it is.
    struct Refusal: Error, CustomStringConvertible {
        let description: String
        init(_ description: String) { self.description = description }
    }

    static func check() throws -> VPhoneGuestLaunchPlanner {
        do {
            try VPhoneMachineCreator.checkHost()
        } catch VPhoneMachineCreationError.nestedVirtualization {
            let name = VPhoneGuestLaunchPlanner.executableName
            throw Refusal("This Mac is running inside a VM, so \(name) cannot start a guest. Run it on a macOS host that is not itself a VM.")
        } catch let error as VPhoneMachineCreationError {
            throw Refusal(error.description)
        }
        return try VPhoneGuestLaunchPlanner()
    }
}

struct VPhoneHostCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "host",
        subcommands: [VPhoneHostPreflightCommand.self],
    )
}

struct VPhoneHostPreflightCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "preflight",
        abstract: "Check whether vphone-hv can start a guest on this Mac",
        discussion: """
        Checks for macOS 15.2 or later, a Mac that is not itself a VM, and a vphone-hv \
        beside this command that carries the hypervisor entitlement.
        """,
    )

    @Flag(help: "Suppress the success message") var quiet = false

    func run() throws {
        _ = try VPhoneHostPreflight.check()
        if !quiet {
            print("Host preflight passed: \(VPhoneGuestLaunchPlanner.executableName) can launch")
        }
    }
}
