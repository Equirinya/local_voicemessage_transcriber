//
//  RSIShareViewController.swift
//  receive_sharing_intent
//
//  Created by Kasem Mohamed on 2024-01-25.
//

import UIKit
import Social
import MobileCoreServices
import Photos
import UniformTypeIdentifiers

@available(swift, introduced: 5.0)
open class RSIShareViewController: SLComposeServiceViewController {
    var hostAppBundleIdentifier = ""
    var appGroupId = ""
    var sharedMedia: [SharedMediaFile] = []
    // One slot per attachment, written from the loading callbacks on
    // loadedMediaQueue (see viewDidAppear).
    private var loadedMedia: [SharedMediaFile?] = []
    private let loadedMediaQueue = DispatchQueue(label: "receive_sharing_intent.loaded")

    /// Override this method to return false if you don't want to redirect to host app automatically
    /// Default is true
    open func shouldAutoRedirect() -> Bool {
        return true
    }
    
    open override func isContentValid() -> Bool {
        return true
    }
    
    open override func viewDidLoad() {
        super.viewDidLoad()
        
        // load group and app id from build info
        loadIds()
    }
    
    // Redirect to host app when user click on Post
    open override func didSelectPost() {
        saveAndRedirect(message: contentText)
    }
    
    open override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)

        // Patched: every attachment loads asynchronously. The original saved and
        // opened the host app as soon as the *last in the list* finished, not
        // when all had finished, and appended to `sharedMedia` from several
        // threads at once. A link shared with a preview or a second text item
        // could reach the app empty or half-filled (the app opened and nothing
        // happened), and a failing attachment aborted the whole share. Now each
        // result goes into its own slot on one queue, and the app is opened once
        // all attachments are done, in their original order.
        guard let content = extensionContext?.inputItems.first as? NSExtensionItem,
              let contents = content.attachments else { return }
        loadedMedia = [SharedMediaFile?](repeating: nil, count: contents.count)
        let group = DispatchGroup()

        for (index, attachment) in contents.enumerated() {
            // Patched: audio. Voice messages (WhatsApp, Signal, Voice Memos) often
            // arrive with only an audio type and no file URL, which the type
            // lookup below skips, so the share opened nothing. Load them as a
            // file copy instead; they reach Dart as SharedMediaType.file.
            if let audioType = Self.audioTypeIdentifier(of: attachment) {
                group.enter()
                attachment.loadFileRepresentation(forTypeIdentifier: audioType) { [weak self] url, error in
                    defer { group.leave() }
                    guard let this = self, let url = url, error == nil else { return }
                    // The system deletes this file when the handler returns, so copy it now.
                    let media = this.mediaFile(forFile: url, type: .file)
                    this.loadedMediaQueue.sync { this.loadedMedia[index] = media }
                }
                continue
            }
            guard let type = SharedMediaType.allCases.first(where: {
                attachment.hasItemConformingToTypeIdentifier($0.toUTTypeIdentifier)
            }) else { continue }
            group.enter()
            attachment.loadItem(forTypeIdentifier: type.toUTTypeIdentifier) { [weak self] data, error in
                defer { group.leave() }
                guard let this = self, error == nil else { return }
                var media: SharedMediaFile?
                switch type {
                case .text:
                    if let text = data as? String {
                        media = this.mediaFile(forLiteral: text, type: type)
                    }
                case .url:
                    if let url = data as? URL {
                        media = this.mediaFile(forLiteral: url.absoluteString, type: type)
                    }
                default:
                    if let url = data as? URL {
                        media = this.mediaFile(forFile: url, type: type)
                    } else if let image = data as? UIImage {
                        media = this.mediaFile(forUIImage: image, type: type)
                    } else if let bytes = data as? Data, let image = UIImage(data: bytes) {
                        // A screenshot shared straight from the preview sheet
                        // arrives as in-memory data (upstream PR #407).
                        media = this.mediaFile(forUIImage: image, type: type)
                    }
                }
                this.loadedMediaQueue.sync { this.loadedMedia[index] = media }
            }
        }

        group.notify(queue: .main) { [weak self] in
            guard let this = self else { return }
            this.sharedMedia = this.loadedMediaQueue.sync { this.loadedMedia.compactMap { $0 } }
            if this.sharedMedia.isEmpty {
                this.dismissWithError()
            } else if this.shouldAutoRedirect() {
                this.saveAndRedirect()
            }
        }
    }
    
    open override func configurationItems() -> [Any]! {
        // To add configuration options via table cells at the bottom of the sheet, return an array of SLComposeSheetConfigurationItem here.
        return []
    }
    
    // Patched: the first registered type that is audio. Opus and Ogg (WhatsApp
    // voice messages) are matched by name too, in case iOS does not know them
    // as audio.
    private static func audioTypeIdentifier(of attachment: NSItemProvider) -> String? {
        return attachment.registeredTypeIdentifiers.first { id in
            if #available(iOS 14.0, *), let type = UTType(id), type.conforms(to: .audio) {
                return true
            }
            let lower = id.lowercased()
            return lower.contains("opus") || lower.contains("ogg")
        }
    }

    private func loadIds() {
        // loading Share extension App Id
        let shareExtensionAppBundleIdentifier = Bundle.main.bundleIdentifier!
        
        
        // extract host app bundle id from ShareExtension id
        // by default it's <hostAppBundleIdentifier>.<ShareExtension>
        // for example: "com.kasem.sharing.Share-Extension" -> com.kasem.sharing
        let lastIndexOfPoint = shareExtensionAppBundleIdentifier.lastIndex(of: ".")
        hostAppBundleIdentifier = String(shareExtensionAppBundleIdentifier[..<lastIndexOfPoint!])
        let defaultAppGroupId = "group.\(hostAppBundleIdentifier)"
        
        
        // loading custom AppGroupId from Build Settings or use group.<hostAppBundleIdentifier>
        let customAppGroupId = Bundle.main.object(forInfoDictionaryKey: kAppGroupIdKey) as? String
        
        appGroupId = customAppGroupId ?? defaultAppGroupId
    }
    
    
    private func mediaFile(forLiteral item: String, type: SharedMediaType) -> SharedMediaFile {
        return SharedMediaFile(
            path: item,
            mimeType: type == .text ? "text/plain": nil,
            type: type
        )
    }

    private func mediaFile(forUIImage image: UIImage, type: SharedMediaType) -> SharedMediaFile? {
        // Patched: one name per image. A fixed "TempImage.png" made several
        // in-memory images overwrite each other.
        let tempPath = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: appGroupId)!.appendingPathComponent("\(UUID().uuidString).png")
        guard self.writeTempFile(image, to: tempPath) else { return nil }
        let newPathDecoded = tempPath.absoluteString.removingPercentEncoding!
        return SharedMediaFile(
            path: newPathDecoded,
            mimeType: type == .image ? "image/png": nil,
            type: type
        )
    }
    
    private func mediaFile(forFile url: URL, type: SharedMediaType) -> SharedMediaFile? {
        let fileName = getFileName(from: url, type: type)
        let newPath = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: appGroupId)!.appendingPathComponent(fileName)
        
        guard copyFile(at: url, to: newPath) else { return nil }
        // The path should be decoded because Flutter is not expecting url encoded file names
        let newPathDecoded = newPath.absoluteString.removingPercentEncoding!;
        if type == .video {
            // Get video thumbnail and duration
            guard let videoInfo = getVideoInfo(from: url) else { return nil }
            let thumbnailPathDecoded = videoInfo.thumbnail?.removingPercentEncoding;
            return SharedMediaFile(
                path: newPathDecoded,
                mimeType: url.mimeType(),
                thumbnail: thumbnailPathDecoded,
                duration: videoInfo.duration,
                type: type
            )
        }
        return SharedMediaFile(
            path: newPathDecoded,
            mimeType: url.mimeType(),
            type: type
        )
    }
    
    
    // Save shared media and redirect to host app
    private func saveAndRedirect(message: String? = nil) {
        let userDefaults = UserDefaults(suiteName: appGroupId)
        userDefaults?.set(toData(data: sharedMedia), forKey: kUserDefaultsKey)
        userDefaults?.set(message, forKey: kUserDefaultsMessageKey)
        userDefaults?.synchronize()
        redirectToHostApp()
    }
    
    private func redirectToHostApp() {
        // ids may not loaded yet so we need loadIds here too
        loadIds()
        let url = URL(string: "\(kSchemePrefix)-\(hostAppBundleIdentifier):share")
        var responder = self as UIResponder?
        
        if #available(iOS 18.0, *) {
            while responder != nil {
                if let application = responder as? UIApplication {
                    application.open(url!, options: [:], completionHandler: nil)
                }
                responder = responder?.next
            }
        } else {
            let selectorOpenURL = sel_registerName("openURL:")
            
            while (responder != nil) {
                if (responder?.responds(to: selectorOpenURL))! {
                    _ = responder?.perform(selectorOpenURL, with: url)
                }
                responder = responder!.next
            }
        }

        extensionContext!.completeRequest(returningItems: [], completionHandler: nil)
    }
    
    private func dismissWithError() {
        print("[ERROR] Error loading data!")
        let alert = UIAlertController(title: "Error", message: "Error loading data", preferredStyle: .alert)
        
        let action = UIAlertAction(title: "Error", style: .cancel) { _ in
            self.dismiss(animated: true, completion: nil)
        }
        
        alert.addAction(action)
        present(alert, animated: true, completion: nil)
        extensionContext!.completeRequest(returningItems: [], completionHandler: nil)
    }
    
    private func getFileName(from url: URL, type: SharedMediaType) -> String {
        var name = url.lastPathComponent
        if name.isEmpty {
            switch type {
            case .image:
                name = UUID().uuidString + ".png"
            case .video:
                name = UUID().uuidString + ".mp4"
            case .text:
                name = UUID().uuidString + ".txt"
            default:
                name = UUID().uuidString
            }
        }
        return name
    }

    private func writeTempFile(_ image: UIImage, to dstURL: URL) -> Bool {
        do {
            if FileManager.default.fileExists(atPath: dstURL.path) {
                try FileManager.default.removeItem(at: dstURL)
            }
            let pngData = image.pngData();
            try pngData?.write(to: dstURL);
            return true;
        } catch (let error){
            print("Cannot write to temp file: \(error)");
            return false;
        }
    }
    
    private func copyFile(at srcURL: URL, to dstURL: URL) -> Bool {
        do {
            if FileManager.default.fileExists(atPath: dstURL.path) {
                try FileManager.default.removeItem(at: dstURL)
            }
            try FileManager.default.copyItem(at: srcURL, to: dstURL)
        } catch (let error) {
            print("Cannot copy item at \(srcURL) to \(dstURL): \(error)")
            return false
        }
        return true
    }
    
    private func getVideoInfo(from url: URL) -> (thumbnail: String?, duration: Double)? {
        let asset = AVAsset(url: url)
        let duration = (CMTimeGetSeconds(asset.duration) * 1000).rounded()
        let thumbnailPath = getThumbnailPath(for: url)
        
        if FileManager.default.fileExists(atPath: thumbnailPath.path) {
            return (thumbnail: thumbnailPath.absoluteString, duration: duration)
        }
        
        var saved = false
        let assetImgGenerate = AVAssetImageGenerator(asset: asset)
        assetImgGenerate.appliesPreferredTrackTransform = true
        //        let scale = UIScreen.main.scale
        assetImgGenerate.maximumSize =  CGSize(width: 360, height: 360)
        do {
            let img = try assetImgGenerate.copyCGImage(at: CMTimeMakeWithSeconds(600, preferredTimescale: 1), actualTime: nil)
            try UIImage(cgImage: img).pngData()?.write(to: thumbnailPath)
            saved = true
        } catch {
            saved = false
        }
        
        return saved ? (thumbnail: thumbnailPath.absoluteString, duration: duration): nil
    }
    
    private func getThumbnailPath(for url: URL) -> URL {
        let fileName = Data(url.lastPathComponent.utf8).base64EncodedString().replacingOccurrences(of: "==", with: "")
        let path = FileManager.default
            .containerURL(forSecurityApplicationGroupIdentifier: appGroupId)!
            .appendingPathComponent("\(fileName).jpg")
        return path
    }
    
    private func toData(data: [SharedMediaFile]) -> Data {
        let encodedData = try? JSONEncoder().encode(data)
        return encodedData!
    }
}

extension URL {
    public func mimeType() -> String {
        if #available(iOS 14.0, *) {
            if let mimeType = UTType(filenameExtension: self.pathExtension)?.preferredMIMEType {
                return mimeType
            }
        } else {
            if let uti = UTTypeCreatePreferredIdentifierForTag(kUTTagClassFilenameExtension, self.pathExtension as NSString, nil)?.takeRetainedValue() {
                if let mimetype = UTTypeCopyPreferredTagWithClass(uti, kUTTagClassMIMEType)?.takeRetainedValue() {
                    return mimetype as String
                }
            }
        }
        
        return "application/octet-stream"
    }
}
