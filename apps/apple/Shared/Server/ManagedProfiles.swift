import Foundation

/// The profile administration screen operates on profiles belonging to the signed-in account.
public enum ManagedProfileAction: Sendable {
    case create(name: String, role: String, audienceTier: String)
    case edit(id: Int64, name: String?, role: String?, audienceTier: String?)
    case delete(id: Int64)
    case resetPIN(id: Int64)

    public var profileID: Int64? {
        switch self {
        case .create: nil
        case .edit(let id, _, _, _), .delete(let id), .resetPIN(let id): id
        }
    }
}

extension ServerClient {
    /// Reuse the account session and the server's authorization for all profile writes.
    public func applyManagedProfileAction(_ action: ManagedProfileAction) async throws -> Profile? {
        switch action {
        case .create(let name, let role, let audienceTier):
            return try await request(Profile.self, path: "/api/profiles", method: "POST",
                                     body: ManagedProfileFields(name: name, role: role, audienceTier: audienceTier))
        case .edit(let id, let name, let role, let audienceTier):
            // Omitted fields preserve edits made from another device.
            return try await request(Profile.self, path: "/api/profiles/\(id)", method: "PATCH",
                                     body: ManagedProfileFields(name: name, role: role, audienceTier: audienceTier))
        case .delete(let id):
            _ = try await requestData(path: "/api/profiles/\(id)", method: "DELETE")
            return nil
        case .resetPIN(let id):
            return try await updateProfilePIN(id, pin: nil)
        }
    }
}

private struct ManagedProfileFields: Encodable {
    let name: String?
    let role: String?
    let audienceTier: String?
}
