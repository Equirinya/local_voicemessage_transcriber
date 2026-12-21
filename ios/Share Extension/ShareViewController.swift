import receive_sharing_intent

/// Share Extension entry point. `RSIShareViewController` (from the vendored
/// receive_sharing_intent plugin in packages/) copies the shared voice message
/// into the App Group container and opens the app through the
/// `ShareMedia-<bundleId>` URL scheme, where the Flutter side picks it up.
class ShareViewController: RSIShareViewController {
    // Open the app as soon as the file is copied, without a compose sheet.
    override func shouldAutoRedirect() -> Bool {
        return true
    }
}
