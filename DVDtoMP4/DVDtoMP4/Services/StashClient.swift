import Foundation

/// Read-only GraphQL client for Stash (a media server).
///
/// This client NEVER issues mutations — read access only. Any bug here
/// must not modify the user's Stash library. POST requests to the GraphQL
/// endpoint are structured queries that fetch performers and their aliases.
///
/// Never logs the API key, not even truncated or in an error message.
final class StashClient {
    private let baseURL: URL
    private let apiKey: String
    private let session: URLSession

    init(baseURL: URL, apiKey: String) {
        self.baseURL = baseURL
        self.apiKey = apiKey
        self.session = URLSession(configuration: {
            let config = URLSessionConfiguration.default
            config.timeoutIntervalForRequest = 30
            config.timeoutIntervalForResource = 300
            return config
        }())
    }

    /// A GraphQL POST, authenticated.
    ///
    /// The header is a BARE `ApiKey`, not `Authorization: ApiKey <jwt>`. That
    /// is not a style choice and it is not interchangeable — measured against
    /// the user's server, the Authorization form returns 401 and the bare one
    /// returns 200. It is written once, here, because the plausible-looking
    /// wrong version was tried and would have read as "the NAS is unreachable"
    /// rather than as a bad header.
    private func request(_ body: String) throws -> URLRequest {
        guard let data = body.data(using: .utf8) else { throw StashError.invalidRequest }
        var request = URLRequest(url: baseURL.appendingPathComponent("graphql"))
        request.httpMethod = "POST"
        request.httpBody = data
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue(apiKey, forHTTPHeaderField: "ApiKey")
        return request
    }

    /// Test connectivity: fetch the performer count or throw a readable error.
    func testConnection() async throws -> String {
        let query = """
        {"query":"{ findPerformers(filter:{per_page:0}) { count } }"}
        """
        let request = try request(query)

        let (responseData, response) = try await session.data(for: request)
        guard let httpResponse = response as? HTTPURLResponse else {
            throw StashError.networkError("No HTTP response")
        }
        guard httpResponse.statusCode == 200 else {
            throw StashError.httpError(httpResponse.statusCode)
        }

        if let response = try? JSONDecoder().decode(GraphQLResponse<CountResponse>.self, from: responseData),
           let count = response.data?.findPerformers.count {
            return "\(count) performers"
        }
        throw StashError.decodeError
    }

    /// Fetch all performers with their aliases and metadata.
    func allPerformers() async throws -> [StashPerformer] {
        let query = """
        {"query":"{ findPerformers(filter:{per_page:-1}) { count performers { id name alias_list gender birthdate country ethnicity image_path scene_count favorite rating100 } } }"}
        """
        let request = try request(query)

        let (responseData, response) = try await session.data(for: request)
        guard let httpResponse = response as? HTTPURLResponse else {
            throw StashError.networkError("No HTTP response")
        }
        guard httpResponse.statusCode == 200 else {
            throw StashError.httpError(httpResponse.statusCode)
        }

        let decoded = try JSONDecoder().decode(GraphQLResponse<PerformersResponse>.self, from: responseData)
        guard let performers = decoded.data?.findPerformers.performers else {
            throw StashError.decodeError
        }
        return performers
    }

    /// Download headshot image data using the API key authorization.
    func downloadHeadshot(from url: URL) async throws -> Data {
        var request = URLRequest(url: url)
        request.setValue("Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15",
                         forHTTPHeaderField: "User-Agent")
        request.setValue(apiKey, forHTTPHeaderField: "ApiKey")

        let (data, response) = try await session.data(for: request)
        guard let httpResponse = response as? HTTPURLResponse else {
            throw StashError.networkError("No HTTP response")
        }
        guard httpResponse.statusCode == 200 else {
            throw StashError.httpError(httpResponse.statusCode)
        }
        guard data.count > 1000 else {
            throw StashError.imageTooSmall
        }
        return data
    }
}

// MARK: - Models

struct StashPerformer: Codable {
    let id: String
    let name: String
    let alias_list: [String]?
    let gender: String?
    let birthdate: String?
    let country: String?
    let ethnicity: String?
    let image_path: String?
    let scene_count: Int?
    let favorite: Bool?
    let rating100: Int?
}

// MARK: - GraphQL Response Types

private struct GraphQLResponse<T: Decodable>: Decodable {
    let data: T?
    let errors: [GraphQLError]?
}

private struct GraphQLError: Decodable {
    let message: String
}

private struct CountResponse: Decodable {
    let findPerformers: CountData
}

private struct CountData: Decodable {
    let count: Int
}

private struct PerformersResponse: Decodable {
    let findPerformers: PerformersData
}

private struct PerformersData: Decodable {
    let count: Int
    let performers: [StashPerformer]?
}

// MARK: - Error Handling

enum StashError: LocalizedError {
    case invalidRequest
    case networkError(String)
    case httpError(Int)
    case decodeError
    case imageTooSmall

    var errorDescription: String? {
        switch self {
        case .invalidRequest:
            return "Invalid GraphQL request"
        case .networkError(let msg):
            return "Network error: \(msg)"
        case .httpError(let code):
            return "HTTP \(code)"
        case .decodeError:
            return "Could not decode Stash response"
        case .imageTooSmall:
            return "Image too small (possibly an error page)"
        }
    }
}
