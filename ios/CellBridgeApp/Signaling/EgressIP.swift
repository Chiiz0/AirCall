import Foundation
import Network

/// A hint for the gateway screen only. Never use the lookup to route signaling or media.
struct EgressIP: Sendable {
    let address: String
    let countryCode: String?

    var countryName: String? {
        guard let countryCode else { return nil }
        if countryCode == "CN" { return "中国大陆" }
        return Locale(identifier: "zh-Hans").localizedString(forRegionCode: countryCode)
    }

    func suggestedRegion(for endpoints: [String]) -> SharedKeychain.NodeRegion? {
        guard let countryCode else { return nil }
        let region: SharedKeychain.NodeRegion = countryCode == "CN" ? .domestic : .international
        return endpoints.contains { SharedKeychain.nodeRegion(for: $0) == region } ? region : nil
    }

    private struct Response: Decodable {
        struct Location: Decodable { let country_code: String? }
        let ip: String
        let location: Location?
    }

    static func parse(_ data: Data) throws -> Self {
        let result = try JSONDecoder().decode(Response.self, from: data)
        let ip = result.ip
        guard ip.utf8.count <= 45, !ip.contains("%"), !ip.utf8.contains(0),
              IPv4Address(ip) != nil || IPv6Address(ip) != nil else {
            throw URLError(.cannotParseResponse)
        }
        // Use the exit location, never the country of the address registry or network operator.
        let code = result.location?.country_code?.uppercased()
        let known = code.flatMap { value in
            value.utf8.count == 2 && value != "ZZ" && Locale.Region.isoRegions.contains(Locale.Region(value)) ? value : nil
        }
        return Self(address: ip, countryCode: known)
    }

    static func lookup() async throws -> Self {
        let config = URLSessionConfiguration.ephemeral
        config.urlCache = nil
        config.httpCookieStorage = nil
        config.urlCredentialStorage = nil
        config.timeoutIntervalForResource = 7
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        var request = URLRequest(url: URL(string: "https://ezip.net.cn/api/ip")!)
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("AirCall/1.0", forHTTPHeaderField: "User-Agent")
        let (data, response) = try await session.data(for: request, delegate: NoRedirect())
        guard (response as? HTTPURLResponse)?.statusCode == 200, data.count <= 65536 else {
            throw URLError(.badServerResponse)
        }
        return try parse(data)
    }

    private final class NoRedirect: NSObject, URLSessionTaskDelegate {
        func urlSession(_ session: URLSession, task: URLSessionTask,
                        willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest) async -> URLRequest? { nil }
    }
}
