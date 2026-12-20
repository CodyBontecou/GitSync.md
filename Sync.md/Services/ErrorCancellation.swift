import Foundation

extension Error {
    /// True for the ways a cancelled operation surfaces: Swift task
    /// cancellation, a cancelled URL load, or a user-cancelled Cocoa call.
    /// Callers check this type, never the message text.
    var isCancellation: Bool {
        if self is CancellationError { return true }
        if let urlError = self as? URLError, urlError.code == .cancelled { return true }
        if let cocoaError = self as? CocoaError, cocoaError.code == .userCancelled { return true }
        let nsError = self as NSError
        if nsError.domain == NSURLErrorDomain, nsError.code == NSURLErrorCancelled { return true }
        if let underlying = nsError.userInfo[NSUnderlyingErrorKey] as? Error {
            return underlying.isCancellation
        }
        return false
    }
}
