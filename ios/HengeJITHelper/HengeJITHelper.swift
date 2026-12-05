// SPDX-License-Identifier: GPL-2.0-or-later
import Foundation
import StikJIT

/// The debugger half of Built-in StikJIT (docs/06-built-in-jit.md).
///
/// A process cannot synchronously debug itself, so Henge starts this extension,
/// sends it its PID, the pairing file and henge-jit.js, and StikJIT attaches over
/// LocalDevVPN and services the script's trap requests until Henge detaches.
private enum HengeJITWork {
    /// One request at a time: enabling JIT holds this queue while the debugger is attached.
    static let queue = DispatchQueue(label: "com.henge.app.jit-helper")

    static func handle(_ request: HengeJITRequest) -> HengeJITRequest.Response {
        // Each step goes to the system log and, when Foundry listens, into henge.log, so a hang shows where it stopped.
        let sender = HelperLogSender(port: request.logPort)
        let started = Date()
        let report: (String) -> Void = { line in
            NSLog("[HengeJIT] %@", line)
            sender?.send(String(format: "+%.1fs %@", Date().timeIntervalSince(started), line))
        }
        report("\(request.operation.rawValue): helper pid \(getpid()) running")
        let manager = FileManager.default
        let root = manager.urls(for: .libraryDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("StikJIT", isDirectory: true)
        let paths = DDIPaths.default(in: root)
        var configuration = StikJIT.Configuration.default
        /// Appended to the reply so Henge's log shows how the port was chosen.
        var portNote = ""
        /// Every port worth trying before the scan, this device's own advertisement first.
        var portCandidates: [UInt16] = []
        var checkPort = false
        if let rsdPort = request.rsdPort {
            // Henge's lookup can see another device's service first too, so its port is a hint, not an answer.
            configuration.rsdPort = rsdPort
            portCandidates = [rsdPort]
            checkPort = request.operation != .resetDDI
        } else if request.operation != .resetDDI {
            // Henge found no advertised port. StikJIT's 49152 is closed when the device picked another at boot.
            let lookup = RSDPortResolver.resolve()
            report("RemotePairing port: \(lookup.detail)")
            portCandidates = lookup.candidates
            if let port = lookup.port { configuration.rsdPort = port }
            portNote = " [helper port lookup: \(lookup.detail)]"
            checkPort = true
        }

        do {
            try manager.createDirectory(at: root, withIntermediateDirectories: true)
            if request.operation == .resetDDI {
                try StikJIT.resetCachedDDI(at: paths)
                return .init(success: true, message: "Developer Disk Image cache reset.",
                             txmPresent: StikJIT.isTXMPresent)
            }

            guard let pairingData = request.pairingData, !pairingData.isEmpty else {
                throw NSError(domain: "HengeJITHelper", code: 1,
                              userInfo: [NSLocalizedDescriptionKey: "The pairing file was not provided."])
            }
            let pairingURL = root.appendingPathComponent("pairingFile-\(UUID().uuidString).plist")
            try pairingData.write(to: pairingURL, options: .atomic)
            defer { try? manager.removeItem(at: pairingURL) }
            if checkPort {
                report("checking RemotePairing ports")
                if let port = findWorkingPort(candidates: portCandidates, lookedUp: request.rsdPort == nil,
                                              pairingFile: pairingURL, base: configuration) {
                    configuration.rsdPort = port
                    // StikJIT 2.0 looks the port up again unless told not to, and could replace this checked one.
                    configuration.automaticallyDiscoverRSDPort = false
                    report("using port \(port)")
                    portNote += " [using port \(port)]"
                } else {
                    report("no working RemotePairing port found")
                    portNote += " [no working RemotePairing port found]"
                }
            }

            switch request.operation {
            case .prepare:
                let readiness = StikJIT.prepareDevice(
                    pairingFile: pairingURL, paths: paths, configuration: configuration,
                    progress: { if let line = stageLine($0) { report(line) } })
                switch readiness {
                case .ready(let security):
                    return .init(success: true,
                                 message: "LocalDevVPN is reachable and the Developer Disk Image is ready." + portNote,
                                 txmPresent: security.isTXMPresent)
                case .unreachable(let reason), .preparationFailed(let reason):
                    return .init(success: false, message: reason + portNote, txmPresent: StikJIT.isTXMPresent)
                @unknown default:
                    return .init(success: false, message: "StikJIT returned an unknown preparation state.",
                                 txmPresent: StikJIT.isTXMPresent)
                }
            case .enable:
                guard let targetPID = request.targetPID,
                      let scriptBase64 = request.scriptBase64, !scriptBase64.isEmpty else {
                    throw NSError(domain: "HengeJITHelper", code: 2,
                                  userInfo: [NSLocalizedDescriptionKey:
                                    "The target process or Foundry's JIT script was not provided."])
                }
                report("enable: target pid \(targetPID), device \(configuration.deviceAddress):\(configuration.rsdPort), "
                     + "TXM \(StikJIT.isTXMPresent.map { $0 ? "yes" : "no" } ?? "unknown")")
                // StikJIT reports nothing between a ready device and its script starting: no line after "prepare: ready"
                // and before "Running …" means it is stuck opening the RSD tunnel or the debugproxy service.
                var sawScript = false
                try StikJIT.enableJIT(
                    targetPID: targetPID,
                    pairingFile: pairingURL,
                    ddiPaths: paths,
                    configuration: configuration,
                    script: .customBase64(scriptBase64),
                    forceScript: true,
                    preparationProgress: { stage in
                        if let line = stageLine(stage) { report(line) }
                        if case .ready = stage { report("enable: opening the RSD tunnel and debugproxy") }
                    },
                    progress: { line in
                        if !sawScript { sawScript = true; report("enable: debugproxy answered") }
                        report("script: \(line)")
                    })
                report("enable: detached")
                return .init(success: true, message: "Foundry detached cleanly from its built-in JIT helper." + portNote,
                             txmPresent: StikJIT.isTXMPresent)
            case .resetDDI:
                preconditionFailure("Handled above")
            }
        } catch {
            report("\(request.operation.rawValue) failed: \(error.localizedDescription)")
            return .init(success: false, message: error.localizedDescription + portNote,
                         txmPresent: StikJIT.isTXMPresent)
        }
    }

    /// One line per preparation stage; download and mount progress only at the start, so they don't flood the log.
    private static func stageLine(_ stage: StikJIT.PreparationStage) -> String? {
        switch stage {
        case .downloadingDDI(let fraction, let status):
            return fraction == 0 ? "prepare: downloading the Developer Disk Image (\(status))" : nil
        case .mountingDDI(let fraction):
            return fraction == 0 ? "prepare: mounting the Developer Disk Image" : nil
        default:
            return "prepare: \(String(describing: stage))"
        }
    }

    private static let lastPortKey = "henge.lastRSDPort"

    /// The last port that worked, then every advertised port, then every open port in iOS's range, each probed
    /// with a real StikJIT call. The port changes at each reboot of the device, so a stale remembered one just
    /// falls through. Bonjour alone is not enough: every device on the network advertises the same service, and
    /// a Mac or another iPhone is often resolved first (see RSDPortResolver).
    private static func findWorkingPort(candidates: [UInt16], lookedUp: Bool,
                                        pairingFile: URL, base: StikJIT.Configuration) -> UInt16? {
        func works(_ port: UInt16) -> Bool {
            var probe = base
            probe.rsdPort = port
            probe.automaticallyDiscoverRSDPort = false
            probe.connectionTimeout = 2
            return (try? StikJIT.isDDIMounted(pairingFile: pairingFile, configuration: probe)) != nil
        }
        func remember(_ port: UInt16) -> UInt16 {
            UserDefaults.standard.set(Int(port), forKey: lastPortKey)
            return port
        }
        var tried = Set<UInt16>()
        let last = UInt16(exactly: UserDefaults.standard.integer(forKey: lastPortKey)) ?? 0
        if last != 0, tried.insert(last).inserted, works(last) { return last }

        // Henge's own lookup and this one can both see another device's service first, so the port a caller
        // passes is only a hint: every advertised port is tried before scanning.
        var advertised: [UInt16] = []
        if !lookedUp {
            let lookup = RSDPortResolver.resolve()
            NSLog("[HengeJIT] RemotePairing port: %@", lookup.detail)
            advertised = lookup.candidates
        }
        for port in candidates + advertised where tried.insert(port).inserted {
            if works(port) { return remember(port) }
        }

        let open = RSDPortScanner.openPorts(host: base.deviceAddress)
        NSLog("[HengeJIT] open ports: %@", open.map(String.init).joined(separator: ","))
        for port in open where tried.insert(port).inserted {
            if works(port) { return remember(port) }
        }
        return nil
    }
}

/// NSExtensionPrincipalClass (Info.plist). The request arrives as JSON in the
/// first input item; the response goes back as JSON in the item the request
/// completes with. Enable completes only once Henge's script has detached, so
/// the request, and this process, last as long as the debugger does.
@objc(HengeJITHelperHandler)
final class HengeJITHelperHandler: NSObject, NSExtensionRequestHandling {
    func beginRequest(with context: NSExtensionContext) {
        let info = (context.inputItems.first as? NSExtensionItem)?.userInfo
        let data = info?[HengeJITRequest.itemKey] as? Data
        HengeJITWork.queue.async {
            let response: HengeJITRequest.Response
            if let data, let request = try? JSONDecoder().decode(HengeJITRequest.self, from: data) {
                response = HengeJITWork.handle(request)
            } else {
                response = .init(success: false, message: "Foundry's JIT helper received no request.",
                                 txmPresent: nil)
            }
            let item = NSExtensionItem()
            item.userInfo = [HengeJITRequest.Response.itemKey: (try? JSONEncoder().encode(response)) ?? Data()]
            context.completeRequest(returningItems: [item], completionHandler: nil)
        }
    }
}
