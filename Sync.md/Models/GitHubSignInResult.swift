import Foundation

/// How a GitHub OAuth sign-in attempt ended.
enum GitHubSignInResult: Equatable {
    case signedIn
    /// The person closed the GitHub sheet. Not an error.
    case cancelled
    case failed(message: String)
}
