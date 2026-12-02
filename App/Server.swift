import Foundation

struct Workspace: Decodable, Identifiable {
    let id: String
    let name: String
}

struct Account: Decodable {
    struct User: Decodable { let name: String }
    let user: User
    let workspaces: [Workspace]
}

struct RoomInfo: Decodable {
    struct Meeting: Decodable {
        let title: String
        let status: String
        let waitingRoom: Bool
    }
    let room: Meeting
    let canManage: Bool
}

struct MeetingGrant: Decodable {
    let status: String
    let waitingToken: String?
    let token: String?
    let serverUrl: String?
    let workspaceId: String?
    let roomId: String?
    let canManage: Bool?
}

struct WaitingRequest: Decodable, Identifiable {
    let id: String
    let name: String
}

enum WildMeetsError: LocalizedError {
    case message(String)
    var errorDescription: String? {
        guard case let .message(text) = self else { return nil }
        return text
    }
}

struct ServerAddress: Equatable {
    let base: URL

    init(_ text: String) throws {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let parts = URLComponents(string: trimmed),
              parts.scheme?.lowercased() == "https", parts.host != nil,
              parts.user == nil, parts.password == nil, parts.query == nil,
              parts.fragment == nil, ["", "/"].contains(parts.path),
              let url = parts.url else {
            throw WildMeetsError.message("Укажите HTTPS-адрес сервера WildMeets.")
        }
        base = url
    }

    var origin: String { base.absoluteString.trimmingCharacters(in: .init(charactersIn: "/")) }

    func slug(from input: String) throws -> String {
        let value = input.trimmingCharacters(in: .whitespacesAndNewlines)
        var slug = value
        if let url = URL(string: value), url.scheme != nil {
            let path = url.path.split(separator: "/")
            if url.scheme == "wildmeets", url.host == "join", path.count == 1 {
                slug = String(path[0])
            } else if url.scheme == "https", url.host == base.host, path.count == 2, path[0] == "join" {
                slug = String(path[1])
            } else {
                throw WildMeetsError.message("Ссылка должна вести на встречу на выбранном сервере.")
            }
        }
        guard slug.range(of: "^[A-Za-z0-9_-]{16,128}$", options: .regularExpression) != nil else {
            throw WildMeetsError.message("Вставьте ссылку на встречу или её код.")
        }
        return slug
    }

    func socketURL(path: String = "") -> URL {
        var parts = URLComponents(url: base, resolvingAgainstBaseURL: false)!
        parts.scheme = "wss"
        parts.path = path
        return parts.url!
    }

    func mediaURL(for grant: String) throws -> String {
        // The extra LAN gateway forwards /rtc to the same LiveKit server. Its
        // certificate and port differ from the original desktop gateway.
        if base.port == 3544, let original = URL(string: grant),
           original.scheme == "wss", original.host == base.host, original.port == 3542 {
            return socketURL().absoluteString
        }
        guard URL(string: grant)?.scheme == "wss" else {
            throw WildMeetsError.message("Сервер видеосвязи вернул неверный адрес.")
        }
        return grant
    }

    func invite(_ slug: String) -> URL {
        var parts = URLComponents(url: base, resolvingAgainstBaseURL: false)!
        if parts.port == 3544 { parts.port = 3542 }
        parts.path = "/join/\(slug)"
        return parts.url!
    }
}

private final class NoRedirect: NSObject, URLSessionTaskDelegate {
    func urlSession(
        _ session: URLSession, task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) { completionHandler(nil) }
}

final class WildMeetsAPI {
    struct Empty: Decodable {}
    struct Config: Decodable { let voiceTranslatorConfigured: Bool? }
    struct Ticket: Decodable { let ticket: String }
    struct CreatedRoom: Decodable { struct Result: Decodable { let slug: String }; let room: Result }
    struct CreatedWorkspace: Decodable { let workspace: Workspace }
    struct WaitingStatus: Decodable { let status: String }
    struct WaitingList: Decodable { let requests: [WaitingRequest] }
    struct Login: Decodable { let twoFactorRedirect: Bool? }
    private struct Failure: Decodable {
        struct Detail: Decodable { let message: String }
        let error: Detail?
        let message: String?
    }

    let address: ServerAddress
    let session: URLSession

    init(address: ServerAddress) {
        self.address = address
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 15
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        session = URLSession(configuration: configuration, delegate: NoRedirect(), delegateQueue: nil)
    }

    deinit { session.invalidateAndCancel() }

    func request<Result: Decodable>(
        _ path: String, method: String = "GET", body: [String: Any]? = nil
    ) async throws -> Result {
        let url = URL(string: address.origin + "/api/" + path)!
        var request = URLRequest(url: url)
        request.httpMethod = method
        if let body {
            request.setValue(address.origin, forHTTPHeaderField: "Origin")
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = try JSONSerialization.data(withJSONObject: body)
        }
        let (data, response) = try await session.data(for: request)
        guard let response = response as? HTTPURLResponse, (200..<300).contains(response.statusCode) else {
            let failure = try? JSONDecoder().decode(Failure.self, from: data)
            throw WildMeetsError.message(failure?.error?.message ?? failure?.message ?? "Сервер не принял запрос.")
        }
        return try JSONDecoder().decode(Result.self, from: data.isEmpty ? Data("{}".utf8) : data)
    }
}
