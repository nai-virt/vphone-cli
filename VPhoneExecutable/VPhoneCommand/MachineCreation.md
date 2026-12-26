# Creating one machine from Swift

This proposal lets a Swift program build a stopped machine from selected
firmware without launching `vphone-cli` or installing Launchpad. The program
can load the result with `VPhoneBundle.load(at:)`. It owns any later export,
image format and runtime integration.

## Where to split

[`VPhoneVirtualMachineCreator`](VPhoneCommand/VirtualMachine/VPhoneVirtualMachineCreator.swift)
is public inside the command executable. A separate program cannot import
that executable as a library. Both `createIndependent` and `buildTemplate`
allocate a fresh bundle and call `buildGuest`. That shared work belongs in
one Swift static library, `VPhoneCreationKit`, in `VPhoneCommand.xcodeproj`.

```mermaid
flowchart TD
    CLI[vphone-cli] --> VPhoneCreationKit
    Client[Swift client] --> VPhoneCreationKit
    VPhoneCreationKit --> VPhoneCoreKit
    VPhoneCreationKit --> VPhoneRestore
    VPhoneCreationKit --> FirmwarePatcher
    FirmwarePatcher --> VPhoneCoreKit
```

`FirmwarePatcher` already depends on `VPhoneCoreKit`. Keeping creation above
both preserves that dependency direction and keeps the restore dependencies
out of clients that only read bundles. Move the implementation once. Keep
the existing CLI and Launchpad contract.

## One operation

The proposed call for an ordinary build uses existing value types.

```swift
let launcher = try VPhoneGuestLaunchPlanner(executable: helperURL)
let bundle = try VPhoneMachineCreator.create(
    configuration,                        // VPhoneBundleOperations.NewBundleConfiguration
    from: sources,                        // VPhoneFirmwareSources
    in: VPhoneLibrary(root: stagingRoot),
    resources: VPhoneResources(base: resourcesURL),
    launcher: launcher,
    ipswCacheDirectory: cacheURL
)
```

- The caller selects the device and sources and owns the staging library.
  The library rejects incomplete sources before allocating a bundle. Keep
  optional build settings close to their existing implementations. CLI
  parsing, prompts, template selection, cloning and export stay with callers.
- Reuse the host and disk checks, exclusive bundle creation, existing build
  stages and ownership handling. Return the reloaded bundle after the
  temporary guest has exited and the disk is detached. Throw on failure.
  Callers must never infer success from a directory or a log line.
- The CLI still applies its settings and runs its requested first boot.
  A template build uses its staging library and retains its record, trim
  and freeze steps. Preserve the record write between allocation and
  `buildGuest` through a synchronous callback on allocation. A template
  clone that needs no boot still needs no launcher.
- A stopped bundle has completed installation. First boot is a separate
  check. An image builder can boot a disposable copy before publishing
  the original disk and its matching machine state together.

## Dependencies that need explicit ownership

1. **Guest executable.** The client supplies a trusted, compatible
   `vphone-hv` file URL. Keep the executable and hypervisor entitlement
   checks and the CLI's sibling lookup. Creation can boot a temporary guest
   even when the caller defers first boot.
2. **Resources.** Pass the same `VPhoneResources` through bundle allocation,
   guest binary lookup and installation. Today the creator omits
   `resources:` at allocation and `VPhoneGuestBinaries.directories()`
   resolves the running image again. Test with resources outside the
   client's directory. Keep cache paths and the staging root independent.
3. **Process lifetime.** The CLI registers `VPhoneWorkFolderGuard` in
   [main.swift](VPhoneCommand/main.swift). An embedding executable must
   register its own cleanup entry point using the existing public
   `use`, `run` and `finish` functions. Keep process-wide signal setup
   and privilege decisions in the executable. A first client can run one
   build per worker process.
4. **Failure.** Retain exclusive directory creation, output tracking,
   ownership handback and interruption cleanup. Only clean up resources
   owned by this run. The image builder discards its private staging root
   on failure. An existing machine and a shared download cache must survive.

## Delivery and acceptance

1. Expose the checked launcher initializer. Compile a client with an ordinary
   `import VPhoneCoreKit` and exercise both valid and rejected helper URLs.
2. Thread resources through the two build paths and share host checks and
   cleanup with an external executable. Test missing assets, an occupied
   destination and cancellation during a build.
3. Extract the shared work and use it from both CLI paths. Build a separate
   Swift client with no CLI or Launchpad installed. Create from local inputs
   and reopen the result. Boot a copy and verify guest readiness. Repeat
   with CLI independent creation, template build and a boot-free clone.
   Compare machine settings and boot behavior, allowing fresh identities.

Steps 1–3 are implemented in `VPhoneCoreKit`, `FirmwarePatcher`, `VPhoneCreationKit`, and `VPhoneCommand`.
