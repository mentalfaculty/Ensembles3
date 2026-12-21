#if canImport(AuthenticationServices) && !os(watchOS) && !os(tvOS)
import Testing
import Foundation
@_spi(Auth) @_spi(Testing) import Ensembles

/// On macOS, `ASWebAuthenticationSession` calls its completion handler from an XPC
/// reply on a background queue. Up to 3.2.1 the handler was made inside a
/// `@MainActor` function, so it was main-actor isolated, and Swift's isolation check
/// trapped when the sign-in finished (Massimo, Google Drive on the Mac, 2026-12-20).
/// iOS calls it on the main thread, which hid the fault.
@Suite("WebAuthenticationFlowTests")
@MainActor
struct WebAuthenticationFlowTests {

    @Test("The completion handler can be called off the main thread")
    func completionHandlerRunsOffTheMainThread() async throws {
        let expected = URL(string: "com.example.app:/oauthredirect?code=abc")!
        let url = try await withCheckedThrowingContinuation { continuation in
            // Held as AuthenticationServices holds it: an Objective-C block, called
            // from a queue it picks.
            nonisolated(unsafe) let handler = WebAuthenticationFlow.completionHandler(resuming: continuation, keepingAlive: NSObject())
            DispatchQueue.global().async {
                handler(expected, nil)
            }
        }
        #expect(url == expected)
    }

    @Test("A completion with no URL and no error fails the sign-in")
    func completionWithoutURLFails() async throws {
        await #expect(throws: EnsembleError.authenticationFailure) {
            _ = try await withCheckedThrowingContinuation { continuation in
                nonisolated(unsafe) let handler = WebAuthenticationFlow.completionHandler(resuming: continuation, keepingAlive: NSObject())
                DispatchQueue.global().async {
                    handler(nil, nil)
                }
            }
        }
    }
}
#endif
