import Foundation

/// Which failures of an API call are worth another attempt, how often, and
/// how long to pause in between. Retrying itself happens in `BatchWorkflow`.
nonisolated enum NetworkRetry {
    /// Attempts per step when the connection broke. Generous, because on a
    /// moving hotspot every cell change can interrupt a transfer; time spent
    /// waiting for the connection to return does not use up attempts.
    static let maxConnectionAttempts = 20
    /// Attempts per step when the server answered with a temporary error
    static let maxServerAttempts = 6

    static let maxDelay: Duration = .seconds(30)

    /// The connection failed, not the request: nothing came back from the
    /// server. Listed one by one so that local problems (unreadable file,
    /// full disk, malformed URL) and cancellation are never retried.
    static func isConnectionError(_ error: Error) -> Bool {
        // Failures of a configured proxy arrive in CFNetwork's own domain
        let nsError = error as NSError
        if nsError.domain == kCFErrorDomainCFNetwork as String {
            return (306...311).contains(nsError.code)
        }
        guard let code = (error as? URLError)?.code else { return false }
        switch code {
        case .timedOut, .cannotFindHost, .cannotConnectToHost, .networkConnectionLost,
             .dnsLookupFailed, .notConnectedToInternet, .internationalRoamingOff,
             .callIsActive, .dataNotAllowed, .secureConnectionFailed,
             .badServerResponse, .cannotParseResponse, .cannotLoadFromNetwork,
             // Captive portals answer with their own certificate until signed in
             .serverCertificateUntrusted, .serverCertificateHasBadDate,
             .serverCertificateHasUnknownRoot, .serverCertificateNotYetValid:
            return true
        default:
            return false
        }
    }

    /// How many attempts `error` allows in total; 1 means it is final
    static func maxAttempts(for error: Error) -> Int {
        if isConnectionError(error) { return maxConnectionAttempts }
        if case AuphonicAPIClient.APIError.httpError(let code, _) = error,
           [408, 425, 429, 500, 502, 503, 504].contains(code) {
            return maxServerAttempts
        }
        return 1
    }

    /// Doubles from `base` with every failed attempt, up to `maxDelay`
    static func delay(afterAttempt attempt: Int, base: Duration) -> Duration {
        min(maxDelay, base * (1 << min(max(attempt - 1, 0), 10)))
    }
}
