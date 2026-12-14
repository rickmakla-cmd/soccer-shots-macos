import Foundation

struct AWSServerConfiguration: Equatable, Sendable {
    static let instanceKey = "SoccerShots.awsInstanceID"
    static let regionKey = "SoccerShots.awsRegion"
    static let profileKey = "SoccerShots.awsCLIProfile"

    let instanceID: String
    let region: String
    let profile: String

    static func load(from defaults: UserDefaults = .standard) -> AWSServerConfiguration? {
        guard let instanceID = defaults.string(forKey: instanceKey), !instanceID.isEmpty,
              let region = defaults.string(forKey: regionKey), !region.isEmpty,
              let profile = defaults.string(forKey: profileKey), !profile.isEmpty else { return nil }
        return AWSServerConfiguration(instanceID: instanceID, region: region, profile: profile)
    }

    func save(to defaults: UserDefaults = .standard) {
        defaults.set(instanceID, forKey: Self.instanceKey)
        defaults.set(region, forKey: Self.regionKey)
        defaults.set(profile, forKey: Self.profileKey)
    }
}

enum AWSServerState: Equatable {
    case unknown, stopped, running, starting, waitingForSSM, connecting, waitingForModel, ready, stopping
    case retryingCapacity(attempt: Int, retries: Int)
    case failed(String)

    var label: String {
        switch self {
        case .unknown: "Status unchecked"
        case .stopped: "Stopped · AWS"
        case .running: "Running · AWS (not connected)"
        case .starting: "Starting AWS instance…"
        case .waitingForSSM: "Waiting for AWS Systems Manager…"
        case .connecting: "Opening secure model connection…"
        case .waitingForModel: "Waiting for Qwen model…"
        case .ready: "Ready · AWS Qwen"
        case .stopping: "Shutting down AWS instance…"
        case .retryingCapacity(let attempt, let retries): "No AWS GPU capacity · retry \(attempt)/\(retries) in 10 minutes"
        case .failed(let message): "AWS error: \(message)"
        }
    }

    var isRetryingCapacity: Bool {
        if case .retryingCapacity = self { return true }
        return false
    }
}

/// Controls only the SoccerShots AWS inference instance. It does not touch the
/// Linux Video Director host or any service configuration.
@MainActor
final class AWSServerController {
    static let localPort = 18080

    private(set) var state: AWSServerState = .unknown
    var onStateChange: (@MainActor (AWSServerState) -> Void)?
    private var tunnel: Process?
    private var operation: Task<Void, Never>?

    func refreshStatus() {
        guard operation == nil else { return }
        guard let configuration = AWSServerConfiguration.load() else {
            setState(.unknown)
            return
        }
        operation = Task {
            defer { operation = nil }
            do {
                let current = try await instanceState(configuration)
                setState(current == "stopped" ? .stopped : current == "running" ? .running : .unknown)
            } catch {
                setState(.failed(error.localizedDescription))
            }
        }
    }

    func start() {
        guard operation == nil else { return }
        guard let configuration = AWSServerConfiguration.load() else {
            setState(.failed("Enter the AWS instance ID, region, and CLI profile in Settings first."))
            return
        }
        operation = Task {
            defer { operation = nil }
            do {
                try Self.verifyLocalAWSComponents()
                try await startAndConnect(configuration)
                setState(.ready)
            } catch is CancellationError {
                setState(.unknown)
            } catch {
                setState(.failed(error.localizedDescription))
            }
        }
    }

    /// Starts the SoccerShots batch worker's EC2 host without opening an SSM
    /// model tunnel. Batch inference remains entirely server-side.
    func startForBatch(onCapacityRetry: (@MainActor (Int, String) -> Void)? = nil) {
        guard operation == nil else { return }
        guard let configuration = AWSServerConfiguration.load() else {
            setState(.failed("Enter the AWS instance ID, region, and CLI profile in Settings first."))
            return
        }
        closeTunnel()
        setState(.starting)
        operation = Task {
            defer { operation = nil }
            do {
                try Self.verifyAWSCLI()
                var current = try await instanceState(configuration)
                if current == "stopped" || current == "stopping" {
                    if current == "stopping" {
                        try await waitForInstanceState("stopped", configuration: configuration, timeout: 600)
                    }
                    let maximumRetries = 5
                    var retriesPerformed = 0
                    while true {
                        try Task.checkCancellation()
                        setState(.starting)
                        do {
                            _ = try await Self.runAWS([
                                "ec2", "start-instances", "--profile", configuration.profile, "--region", configuration.region,
                                "--instance-ids", configuration.instanceID, "--output", "json"
                            ])
                            break
                        } catch {
                            guard Self.isCapacityError(error), retriesPerformed < maximumRetries else { throw error }
                            retriesPerformed += 1
                            setState(.retryingCapacity(attempt: retriesPerformed, retries: maximumRetries))
                            onCapacityRetry?(retriesPerformed, error.localizedDescription)
                            try await Task.sleep(for: .seconds(600))
                        }
                    }
                }
                try await waitForInstanceState("running", configuration: configuration, timeout: 900)
                current = try await instanceState(configuration)
                setState(current == "running" ? .running : .unknown)
            } catch is CancellationError {
                setState(.unknown)
            } catch {
                setState(.failed(error.localizedDescription))
            }
        }
    }

    func cancelBatchStart() {
        guard state == .starting || state.isRetryingCapacity else { return }
        operation?.cancel()
    }

    func stop() {
        guard operation == nil else { return }
        guard let configuration = AWSServerConfiguration.load() else { return }
        operation = Task {
            defer { operation = nil }
            setState(.stopping)
            closeTunnel()
            do {
                let current = try await instanceState(configuration)
                if current != "stopped" {
                    _ = try await Self.runAWS([
                        "ec2", "stop-instances", "--profile", configuration.profile, "--region", configuration.region,
                        "--instance-ids", configuration.instanceID, "--output", "json"
                    ])
                    try await waitForInstanceState("stopped", configuration: configuration, timeout: 600)
                }
                setState(.stopped)
            } catch {
                setState(.failed(error.localizedDescription))
            }
        }
    }

    private func startAndConnect(_ configuration: AWSServerConfiguration) async throws {
        let current = try await instanceState(configuration)
        if current == "stopped" {
            setState(.starting)
            _ = try await Self.runAWS([
                "ec2", "start-instances", "--profile", configuration.profile, "--region", configuration.region,
                "--instance-ids", configuration.instanceID, "--output", "json"
            ])
        }
        if current == "stopping" {
            try await waitForInstanceState("stopped", configuration: configuration, timeout: 600)
            setState(.starting)
            _ = try await Self.runAWS([
                "ec2", "start-instances", "--profile", configuration.profile, "--region", configuration.region,
                "--instance-ids", configuration.instanceID, "--output", "json"
            ])
        }
        try await waitForInstanceState("running", configuration: configuration, timeout: 900)
        setState(.waitingForSSM)
        try await waitForSSM(configuration: configuration, timeout: 900)
        try Task.checkCancellation()

        // Reuse an already reachable local tunnel; never terminate a process
        // that this app did not create.
        if await Self.modelHealthIsReady() {
            setState(.ready)
            return
        }
        try Self.ensurePortIsFree(Self.localPort)
        setState(.connecting)
        try openTunnel(configuration)
        setState(.waitingForModel)
        let deadline = Date().addingTimeInterval(1_200)
        while Date() < deadline {
            try Task.checkCancellation()
            if tunnel?.isRunning != true {
                throw SoccerShotsError.message("The SSM port-forward process exited. Check AWS SSM permissions and session-manager-plugin installation.")
            }
            if await Self.modelHealthIsReady() { return }
            try await Task.sleep(for: .seconds(2))
        }
        throw SoccerShotsError.message("Qwen did not become healthy within 20 minutes. The AWS instance may still be running; use Shut Down Server when finished.")
    }

    private func openTunnel(_ configuration: AWSServerConfiguration) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: Self.awsExecutable)
        process.arguments = [
            "ssm", "start-session", "--profile", configuration.profile, "--region", configuration.region,
            "--target", configuration.instanceID, "--document-name", "AWS-StartPortForwardingSession",
            "--parameters", "portNumber=[\"8080\"],localPortNumber=[\"\(Self.localPort)\"]"
        ]
        process.environment = Self.processEnvironment
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        tunnel = process
    }

    private func closeTunnel() {
        guard let tunnel else { return }
        if tunnel.isRunning { tunnel.terminate() }
        self.tunnel = nil
    }

    private func instanceState(_ configuration: AWSServerConfiguration) async throws -> String {
        let value = try await Self.runAWS([
            "ec2", "describe-instances", "--profile", configuration.profile, "--region", configuration.region,
            "--instance-ids", configuration.instanceID,
            "--query", "Reservations[0].Instances[0].State.Name", "--output", "text"
        ])
        return value.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func waitForInstanceState(_ target: String, configuration: AWSServerConfiguration, timeout: TimeInterval) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            try Task.checkCancellation()
            if try await instanceState(configuration) == target { return }
            try await Task.sleep(for: .seconds(5))
        }
        throw SoccerShotsError.message("AWS instance did not reach state ‘\(target)’ before timeout.")
    }

    private func waitForSSM(configuration: AWSServerConfiguration, timeout: TimeInterval) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            try Task.checkCancellation()
            let ping = try? await Self.runAWS([
                "ssm", "describe-instance-information", "--profile", configuration.profile, "--region", configuration.region,
                "--filters", "Key=InstanceIds,Values=\(configuration.instanceID)",
                "--query", "InstanceInformationList[0].PingStatus", "--output", "text"
            ])
            if ping?.trimmingCharacters(in: .whitespacesAndNewlines) == "Online" { return }
            try await Task.sleep(for: .seconds(5))
        }
        throw SoccerShotsError.message("AWS Systems Manager did not report the instance Online. Verify SSM permissions and the instance role.")
    }

    private func setState(_ newState: AWSServerState) {
        state = newState
        onStateChange?(newState)
    }

    private nonisolated static func isCapacityError(_ error: Error) -> Bool {
        let message = error.localizedDescription.lowercased()
        return message.contains("insufficientinstancecapacity")
            || message.contains("insufficient instance capacity")
            || message.contains("insufficienthostcapacity")
            || message.contains("insufficient host capacity")
    }

    nonisolated private static let awsExecutable = "/opt/homebrew/bin/aws"
    nonisolated private static let sessionManagerPlugin = "/opt/homebrew/bin/session-manager-plugin"
    nonisolated private static var processEnvironment: [String: String] {
        var values = ProcessInfo.processInfo.environment
        values["PATH"] = "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"
        values["AWS_PAGER"] = ""
        return values
    }

    private static func runAWS(_ arguments: [String]) async throws -> String {
        try await Task.detached(priority: .utility) {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: awsExecutable)
            process.arguments = arguments
            process.environment = processEnvironment
            let stdout = Pipe()
            let stderr = Pipe()
            process.standardOutput = stdout
            process.standardError = stderr
            try process.run()
            process.waitUntilExit()
            let output = stdout.fileHandleForReading.readDataToEndOfFile()
            let error = stderr.fileHandleForReading.readDataToEndOfFile()
            guard process.terminationStatus == 0 else {
                let detail = String(data: error, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                throw SoccerShotsError.message("AWS CLI failed (\(process.terminationStatus)): \(detail.prefix(500))")
            }
            return String(data: output, encoding: .utf8) ?? ""
        }.value
    }

    private static func verifyLocalAWSComponents() throws {
        try verifyAWSCLI()
        guard FileManager.default.isExecutableFile(atPath: sessionManagerPlugin) else {
            throw SoccerShotsError.message("AWS Session Manager plugin was not found at /opt/homebrew/bin/session-manager-plugin. Install it before connecting.")
        }
    }

    private static func verifyAWSCLI() throws {
        guard FileManager.default.isExecutableFile(atPath: awsExecutable) else {
            throw SoccerShotsError.message("AWS CLI was not found at /opt/homebrew/bin/aws. Install AWS CLI v2 before connecting.")
        }
    }

    private static func ensurePortIsFree(_ port: Int) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/sbin/lsof")
        process.arguments = ["-nP", "-iTCP:\(port)", "-sTCP:LISTEN"]
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        process.waitUntilExit()
        guard process.terminationStatus != 0 else {
            throw SoccerShotsError.message("Local port \(port) is already in use. Close its existing tunnel and try again.")
        }
    }

    private static func modelHealthIsReady() async -> Bool {
        var request = URLRequest(url: URL(string: "http://127.0.0.1:\(localPort)/health")!)
        request.timeoutInterval = 2
        guard let (_, response) = try? await URLSession.shared.data(for: request),
              let http = response as? HTTPURLResponse else { return false }
        return (200..<300).contains(http.statusCode)
    }
}
