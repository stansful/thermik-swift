import ThermikHelperShared

public enum HelperMaintenanceError: Error, Equatable, Sendable {
    case releaseUnconfirmed
    case postflightFailed(String)
    case unexpectedBuild(installed: String, expected: String)
    case unexpectedProtocol(installed: Int, expected: Int)
}

public enum HelperMaintenanceOperation {
    public static func install(client: any FanHelperClient, install: () async throws -> Void,
                               reconnect: () async throws -> any FanHelperClient,
                               expectedBuild: String) async throws -> any FanHelperClient {
        try await install()
        let reconnected = try await reconnect()
        return try await verify(reconnected, expectedBuild: expectedBuild)
    }

    public static func reauthorize(prepareEngine: () async -> Void,
                                   install: () async throws -> Void,
                                   reconnect: () async throws -> any FanHelperClient,
                                   expectedBuild: String) async throws -> any FanHelperClient {
        await prepareEngine()
        try await install()
        let reconnected = try await reconnect()
        return try await verify(reconnected, expectedBuild: expectedBuild)
    }

    public static func upgrade(client: any FanHelperClient, prepareEngine: () async -> Void,
                               install: () async throws -> Void,
                               reconnect: () async throws -> any FanHelperClient,
                               expectedBuild: String) async throws -> any FanHelperClient {
        await prepareEngine()
        try await client.resetAllFans()
        try await requireRelease(client, failure: .releaseUnconfirmed)
        try await install()
        let reconnected = try await reconnect()
        return try await verify(reconnected, expectedBuild: expectedBuild)
    }

    private static func verify(_ client: any FanHelperClient,
                               expectedBuild: String) async throws -> any FanHelperClient {
        let info = try await client.hello()
        try validate(info, expectedBuild: expectedBuild)
        try await requireRelease(client, failure: .postflightFailed("helper still controls fans after maintenance"))
        return client
    }

    private static func requireRelease(_ client: any FanHelperClient, failure: HelperMaintenanceError) async throws {
        let state = try await client.state()
        guard !state.isControlling else { throw failure }
    }

    private static func validate(_ info: HelperInfo, expectedBuild: String) throws {
        guard info.helperBuild == expectedBuild else {
            throw HelperMaintenanceError.unexpectedBuild(installed: info.helperBuild, expected: expectedBuild)
        }
        guard info.protocolVersion == ThermikHelper.protocolVersion else {
            throw HelperMaintenanceError.unexpectedProtocol(installed: info.protocolVersion, expected: ThermikHelper.protocolVersion)
        }
    }
}
