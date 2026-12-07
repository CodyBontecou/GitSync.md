import Foundation

/// How a GitHub OAuth sign-in attempt ended.
enum GitHubSignInResult: Equatable {
    case signedIn
    /// The person closed the GitHub sheet. Not an error.
    case cancelled
    case failed(message: String, category: OnboardingAnalyticsErrorCategory)

    /// Coarse analytics category for a sign-in error. Offline and timeout
    /// errors are told apart from GitHub or callback failures.
    nonisolated static func category(for error: Error) -> OnboardingAnalyticsErrorCategory {
        if let urlError = error as? URLError {
            switch urlError.code {
            case .notConnectedToInternet, .networkConnectionLost, .timedOut,
                 .cannotFindHost, .cannotConnectToHost, .dnsLookupFailed,
                 .internationalRoamingOff, .dataNotAllowed:
                return .networkUnavailable
            default:
                return .authFailed
            }
        }
        let nsError = error as NSError
        if nsError.domain == NSURLErrorDomain {
            return category(for: URLError(URLError.Code(rawValue: nsError.code)))
        }
        return .authFailed
    }
}
