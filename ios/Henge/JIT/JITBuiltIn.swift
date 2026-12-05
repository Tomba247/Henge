// SPDX-License-Identifier: GPL-2.0-or-later
import Foundation

/// The private NSExtension API (ExtensionFoundation) that starts an app
/// extension of Henge's own: the same calls LiveContainer uses to start its
/// LiveProcess.
@objc private protocol NSExtensionClassShim {
    @objc(extensionWithIdentifier:error:)
    func `extension`(withIdentifier identifier: String) throws -> AnyObject
}

@objc private protocol NSExtensionShim {
    @objc(beginExtensionRequestWithInputItems:completion:)
    func beginExtensionRequest(withInputItems items: [Any], completion: @escaping (NSUUID?) -> Void)
    @objc(pidForRequestIdentifier:)
    func pid(forRequestIdentifier identifier: NSUUID) -> Int32
    @objc(setRequestCompletionBlock:)
    func setRequestCompletionBlock(_ block: @escaping (NSUUID?, [Any]?) -> Void)
    @objc(setRequestCancellationBlock:)
    func setRequestCancellationBlock(_ block: @escaping (NSUUID?, NSError?) -> Void)
    @objc(setRequestInterruptionBlock:)
    func setRequestInterruptionBlock(_ block: @escaping (NSUUID?) -> Void)
    @objc(cancelExtensionRequestWithIdentifier:)
    func cancelExtensionRequest(withIdentifier identifier: NSUUID)
}

/// Starts the separate helper process (PlugIns/HengeJITHelper.appex) that debugs Henge.
///
/// The helper is found by the bundle identifier it has in this installation,
/// read from its own Info.plist. Sideloaders that sign with the user's own
/// Apple ID (SideStore, AltStore, Plume, Impactor) append the team ID to Henge's
/// identifier and the helper's alike, so that lookup survives them. An
/// ExtensionKit extension point, which the helper used before, is named in
/// files they do not rewrite, and iOS registered none for a renamed Henge
/// ("Failed to add observer").
///
/// One extension request per HengeJITRequest. For `enable` the request lasts
/// until Henge detaches. Log category "jit-helper".
@MainActor
enum HengeBuiltInJIT {
    static let helperFile = "HengeJITHelper.appex"

    /// Requests that have started and not finished, kept alive until they do.
    private static var running: [HelperRequest] = []

    static var unavailableReason: String? {
#if targetEnvironment(simulator)
        return "Built-in JIT is available only on a physical device."
#else
        guard #available(iOS 26.0, *) else {
            return "Built-in JIT needs iOS 26 or later. Use StikDebug instead."
        }
        if getenv("LC_HOME_PATH") != nil {
            return "Built-in JIT is unavailable inside LiveContainer. Use StikDebug instead."
        }
        return nil
#endif
    }

    static var isAvailable: Bool { unavailableReason == nil }

    /// The helper's bundle identifier in this installation; nil when a sideloader left it out.
    static var helperIdentifier: String? {
        guard let url = Bundle.main.builtInPlugInsURL?.appendingPathComponent(helperFile) else { return nil }
        return Bundle(url: url)?.bundleIdentifier
    }

    /// Returns a handle whose `cancel()` stops the helper, or nil when it could not be started (`completion` has
    /// been called then). Cancel a helper that has not answered in time: a stuck one otherwise stays alive and
    /// can still attach after the next one has, and a second debugger slows every trap.
    @discardableResult
    static func send(_ request: HengeJITRequest,
                     started: @escaping () -> Void = {},
                     completion: @escaping (Result<HengeJITRequest.Response, Error>) -> Void) -> HengeJITHelperHandle? {
        func fail(_ code: Int, _ message: String) {
            HengeLog.log("jit-helper", message)
            completion(.failure(HelperRequest.error(code, message)))
        }
        guard unavailableReason == nil else {
            fail(1, unavailableReason ?? "Built-in JIT is unavailable.")
            return nil
        }
        guard let identifier = helperIdentifier else {
            fail(2, "Foundry's JIT helper is missing from this installation. Reinstall Foundry, and keep "
                  + "its app extensions if your sideloader asks, or use StikDebug.")
            return nil
        }
        if NSClassFromString("NSExtension") == nil {
            dlopen("/System/Library/Frameworks/ExtensionFoundation.framework/ExtensionFoundation", RTLD_NOW)
        }
        guard let extensionClass = NSClassFromString("NSExtension") else {
            fail(3, "iOS did not provide the extension API Foundry's JIT helper needs.")
            return nil
        }
        let factory = unsafeBitCast(extensionClass as AnyObject, to: NSExtensionClassShim.self)
        let found: AnyObject
        do { found = try factory.extension(withIdentifier: identifier) }
        catch {
            fail(2, "Foundry's JIT helper (\(identifier)) could not be found: \(error.localizedDescription) "
                  + "Reinstall Foundry.")
            return nil
        }
        let listener = HelperLogListener(operation: request.operation.rawValue)
        guard let data = try? JSONEncoder().encode(request.withLogPort(listener?.port)) else {
            listener?.stop()
            fail(4, "The request for Foundry's JIT helper could not be encoded.")
            return nil
        }
        let helper = HelperRequest(extension: found, operation: request.operation.rawValue,
                                   listener: listener, completion: completion)
        running.append(helper)
        helper.begin(data: data, identifier: identifier, started: started)
        return HengeJITHelperHandle(helper)
    }

    fileprivate static func finished(_ helper: HelperRequest) {
        running.removeAll { $0 === helper }
    }
}

/// A started helper request, for stopping it.
@MainActor
final class HengeJITHelperHandle {
    private weak var request: HelperRequest?
    fileprivate init(_ request: HelperRequest) { self.request = request }

    /// Stop the helper and end its request with `reason`. Does nothing once it has answered.
    func cancel(_ reason: String) { request?.cancel(reason) }
}

/// One request to the helper, from its start to its one result.
@MainActor
private final class HelperRequest {
    private let shim: NSExtensionShim
    private let `extension`: AnyObject   // the NSExtension, kept alive for the request
    private let operation: String
    private let listener: HelperLogListener?
    private var completion: ((Result<HengeJITRequest.Response, Error>) -> Void)?
    private var uuid: NSUUID?
    /// Cancelled before iOS said which request it started; cancelled again once it does.
    private var cancelPending = false

    init(extension found: AnyObject, operation: String, listener: HelperLogListener?,
         completion: @escaping (Result<HengeJITRequest.Response, Error>) -> Void) {
        self.extension = found
        self.shim = unsafeBitCast(found, to: NSExtensionShim.self)
        self.operation = operation
        self.listener = listener
        self.completion = completion
    }

    func cancel(_ reason: String) {
        guard completion != nil else { return }
        if let uuid {
            HengeLog.log("jit-helper", "\(operation): stopping pid \(shim.pid(forRequestIdentifier: uuid))")
            shim.cancelExtensionRequest(withIdentifier: uuid)
        } else {
            cancelPending = true
        }
        end(.failure(Self.error(9, reason)))
    }

    func begin(data: Data, identifier: String, started: @escaping () -> Void) {
        // The blocks can arrive on any queue; everything below runs on the main thread.
        shim.setRequestCompletionBlock { [weak self] _, items in
            let info = (items?.first as? NSExtensionItem)?.userInfo
            let payload = info?[HengeJITRequest.Response.itemKey] as? Data
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.returned(payload) } }
        }
        shim.setRequestCancellationBlock { [weak self] _, error in
            let message = error?.localizedDescription ?? "the request was cancelled"
            DispatchQueue.main.async { MainActor.assumeIsolated {
                self?.end(.failure(Self.error(5, "Foundry's JIT helper stopped: \(message)")))
            } }
        }
        shim.setRequestInterruptionBlock { [weak self] _ in
            DispatchQueue.main.async { MainActor.assumeIsolated {
                self?.end(.failure(Self.error(6, "Foundry's JIT helper stopped unexpectedly. Try again.")))
            } }
        }
        let item = NSExtensionItem()
        item.userInfo = [HengeJITRequest.itemKey: data]
        // Holds self until iOS answers, so a request cancelled before then can still be stopped once it starts.
        shim.beginExtensionRequest(withInputItems: [item]) { uuid in
            DispatchQueue.main.async { MainActor.assumeIsolated {
                guard let uuid else {
                    self.end(.failure(Self.error(7, "Foundry's JIT helper did not start. Reinstall Foundry, and "
                                                  + "keep its app extensions if your sideloader asks.")))
                    return
                }
                self.uuid = uuid
                if self.cancelPending {
                    HengeLog.log("jit-helper", "\(self.operation): stopping pid "
                                            + "\(self.shim.pid(forRequestIdentifier: uuid)) as it starts")
                    self.shim.cancelExtensionRequest(withIdentifier: uuid)
                    return
                }
                HengeLog.log("jit-helper", "\(self.operation): started \(identifier) as pid "
                                        + "\(self.shim.pid(forRequestIdentifier: uuid))")
                started()
            } }
        }
    }

    private func returned(_ payload: Data?) {
        guard let payload,
              let response = try? JSONDecoder().decode(HengeJITRequest.Response.self, from: payload) else {
            end(.failure(Self.error(8, "Foundry's JIT helper finished without an answer.")))
            return
        }
        HengeLog.log("jit-helper", "\(operation): finished success=\(response.success ? 1 : 0)")
        end(.success(response))
    }

    private func end(_ result: Result<HengeJITRequest.Response, Error>) {
        guard let completion else { return }   // the first result counts
        self.completion = nil
        // Let the helper's last lines (its failure, "detached") arrive before the listener closes.
        if let listener { DispatchQueue.main.asyncAfter(deadline: .now() + 1) { listener.stop() } }
        if case .failure(let error) = result {
            HengeLog.log("jit-helper", "\(operation): \(error.localizedDescription)")
        }
        HengeBuiltInJIT.finished(self)
        completion(result)
    }

    nonisolated static func error(_ code: Int, _ message: String) -> NSError {
        NSError(domain: "HengeBuiltInJIT", code: code, userInfo: [NSLocalizedDescriptionKey: message])
    }
}

/// Receives the helper's progress lines (HelperLogSender) on a UDP port of 127.0.0.1 and writes them
/// into henge.log under "jit-helper", so the log shows the step a stuck helper stopped at.
private final class HelperLogListener: @unchecked Sendable {
    let port: UInt16
    private let socketFD: Int32
    private let source: DispatchSourceRead
    private let lock = NSLock()
    private var stopped = false

    init?(operation: String) {
        let fd = socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
        guard fd >= 0 else { return nil }
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = 0
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let bound = withUnsafeMutablePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                bind(fd, sa, length) == 0 && getsockname(fd, sa, &length) == 0
            }
        }
        guard bound else { close(fd); return nil }
        _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK)
        socketFD = fd
        port = UInt16(bigEndian: address.sin_port)
        source = DispatchSource.makeReadSource(fileDescriptor: fd,
                                               queue: DispatchQueue(label: "com.henge.app.jit-helper-log"))
        source.setEventHandler { [fd] in
            var buffer = [UInt8](repeating: 0, count: 2048)
            while true {
                let count = recv(fd, &buffer, buffer.count, 0)
                guard count > 0 else { break }
                let line = String(decoding: buffer[0..<count], as: UTF8.self)
                HengeLog.log("jit-helper", "\(operation) step: \(line)")
            }
        }
        source.setCancelHandler { [fd] in close(fd) }
        source.resume()
    }

    func stop() {
        lock.lock()
        defer { lock.unlock() }
        guard !stopped else { return }
        stopped = true
        source.cancel()
    }
}
