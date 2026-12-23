import Foundation

struct HttpResponse {
    let statusCode: Int
    let body: Data
    let headers: [String: String]
}

enum HttpError: Error {
    case invalidUrl(String)
    case invalidResponse
    case encodingFailed
    case transport(Error)
}

/// Answers every redirect with the redirect response itself, so a request, its signature and its
/// body go only to the address they were made for.
final class RedirectRefusal: NSObject, URLSessionTaskDelegate {
    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping @Sendable (URLRequest?) -> Void
    ) {
        completionHandler(nil)
    }
}

@available(macOS 12.0, iOS 15.0, *)
final class HttpClient : Sendable {
    private let session: URLSession
    private let timeoutInterval: TimeInterval
    private let delegate: (any URLSessionTaskDelegate)?

    init(
        session: URLSession = .shared,
        timeoutInterval: TimeInterval = 30,
        delegate: (any URLSessionTaskDelegate)? = nil
    ) {
        self.delegate = delegate
        self.session = session
        self.timeoutInterval = timeoutInterval
    }

    func postJson(
        baseUrl: String,
        path: String,
        body: String,
        headers: [String: String] = [:]
    ) async throws -> HttpResponse {
        let urlString = baseUrl.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            + "/"
            + path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))

        guard let url = URL(string: urlString) else {
            throw HttpError.invalidUrl(urlString)
        }

        var request = URLRequest(url: url, timeoutInterval: timeoutInterval)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        for (key, value) in headers {
            request.setValue(value, forHTTPHeaderField: key)
        }

        guard let bodyData = body.data(using: .utf8) else {
            throw HttpError.encodingFailed
        }
        request.httpBody = bodyData

        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await dataWithinTimeout(for: request)
        } catch is CancellationError {
            throw CancellationError()
        } catch let error as URLError where error.code == .cancelled {
            throw CancellationError()
        } catch {
            throw HttpError.transport(error)
        }

        guard let httpResponse = response as? HTTPURLResponse else {
            throw HttpError.invalidResponse
        }

        return HttpResponse(
            statusCode: httpResponse.statusCode,
            body: data,
            headers: httpResponse.allHeaderFields.reduce(into: [:]) { headers, entry in
                headers[String(describing: entry.key).lowercased()] = String(describing: entry.value)
            }
        )
    }

    /// Bounds the whole call by `timeoutInterval`; `URLRequest`'s own timeout only limits the time
    /// between received bytes.
    private func dataWithinTimeout(for request: URLRequest) async throws -> (Data, URLResponse) {
        let session = self.session
        let delegate = self.delegate
        let timeoutInterval = self.timeoutInterval
        return try await withThrowingTaskGroup(of: (Data, URLResponse).self) { group in
            group.addTask {
                try await session.data(for: request, delegate: delegate)
            }
            group.addTask {
                try await Task.sleep(nanoseconds: UInt64(timeoutInterval * 1_000_000_000))
                throw URLError(.timedOut)
            }
            defer { group.cancelAll() }
            guard let result = try await group.next() else {
                throw URLError(.unknown)
            }
            return result
        }
    }
}
