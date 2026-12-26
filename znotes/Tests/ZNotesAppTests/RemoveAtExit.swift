import Foundation

nonisolated(unsafe) private var leftovers: Set<URL> = []
private let registration: Void = {
    atexit { for url in leftovers { try? FileManager.default.removeItem(at: url) } }
}()

/// Removes `url` when the test process ends. For what stays in the temporary folder after its test: a library built once
/// for all tests, or a folder that late work of a window closed in `tearDown` writes again.
func removeAtExit(_ url: URL) {
    registration
    leftovers.insert(url)
}
