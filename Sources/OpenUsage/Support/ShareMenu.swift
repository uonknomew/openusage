import AppKit
import Photos

/// One menu for sending a file to people from the menu-bar panel: Copy, Share (Messages, AirDrop, Mail…),
/// Save to Photos, Save to Downloads. The system share picker can't draw from a menu-bar panel, so each share
/// service is offered directly, and the panel is held open while a menu or a service takes the click.
@MainActor
final class ShareMenu: NSObject {
    static let shared = ShareMenu()

    private var file: URL?
    private var downloadsName = "OpenUsage"

    /// The menu for `file`. `copyTitle` names the copy item ("Copy Meme", "Copy Image").
    func menu(for file: URL, copyTitle: String, downloadsName: String) -> NSMenu {
        self.file = file
        self.downloadsName = downloadsName
        let m = NSMenu()
        m.addItem(withTitle: copyTitle, action: #selector(copyFile), keyEquivalent: "").target = self
        let share = NSMenuItem(title: "Share", action: nil, keyEquivalent: "")
        let sub = NSMenu()
        // Messages has no share service for files on this macOS: the file is opened in Messages instead.
        if let app = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.MobileSMS") {
            let item = NSMenuItem(title: "Messages", action: #selector(openInMessages), keyEquivalent: "")
            item.image = NSWorkspace.shared.icon(forFile: app.path)
            item.image?.size = NSSize(width: 16, height: 16)
            item.target = self
            sub.addItem(item)
        }
        for service in NSSharingService.sharingServices(forItems: [file]) {
            let item = NSMenuItem(title: service.menuItemTitle, action: #selector(shareVia(_:)), keyEquivalent: "")
            item.image = service.image
            item.representedObject = service
            item.target = self
            sub.addItem(item)
        }
        share.submenu = sub
        share.isEnabled = !sub.items.isEmpty
        m.addItem(share)
        m.addItem(withTitle: "Save to Photos", action: #selector(saveToPhotos), keyEquivalent: "").target = self
        m.addItem(withTitle: "Save to Downloads", action: #selector(saveToDownloads), keyEquivalent: "").target = self
        return m
    }

    /// Writes `data` into the app's cache folder as `<name>.<ext>` and returns it (Messages and Mail keep a GIF
    /// animated only when it is sent as a file).
    static func cacheFile(_ data: Data, name: String, ext: String) -> URL? {
        let dir = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0].appendingPathComponent("OpenUsage/Share")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let url = dir.appendingPathComponent("\(name).\(ext)")
        do { try data.write(to: url, options: .atomic) } catch { return nil }
        return url
    }

    /// ONE pasteboard item carrying every form of the file (file URL, its own bytes, TIFF), so a paste drops a
    /// single image: two items (URL + image) pasted as two attachments.
    @objc private func copyFile() {
        guard let file, let data = try? Data(contentsOf: file) else { return }
        let item = NSPasteboardItem()
        switch file.pathExtension {
        case "gif": item.setData(data, forType: NSPasteboard.PasteboardType("com.compuserve.gif"))
        case "png": item.setData(data, forType: .png)
        default: item.setData(data, forType: NSPasteboard.PasteboardType("public.jpeg"))
        }
        if let tiff = NSImage(data: data)?.tiffRepresentation { item.setData(tiff, forType: .tiff) }
        item.setString(file.absoluteString, forType: .fileURL)
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.writeObjects([item])
    }

    /// OpenUsage comes forward first so the service's window (a Messages or Mail compose sheet) opens in front,
    /// and the panel stays open meanwhile.
    @objc private func shareVia(_ sender: NSMenuItem) {
        guard let service = sender.representedObject as? NSSharingService, let file else { return }
        PanelDismissalHold.hold()
        NSApp.activate(ignoringOtherApps: true)
        DispatchQueue.main.async {
            service.perform(withItems: [file])
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { PanelDismissalHold.release() }
        }
    }

    @objc private func openInMessages() {
        guard let file, let app = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.MobileSMS") else { return }
        NSWorkspace.shared.open([file], withApplicationAt: app, configuration: NSWorkspace.OpenConfiguration())
    }

    /// Adds the file to the Photos library (and so to iCloud Photos when that is on). Asks for add-only access once.
    @objc private func saveToPhotos() {
        guard let file else { return }
        PHPhotoLibrary.requestAuthorization(for: .addOnly) { status in
            guard status == .authorized || status == .limited else {
                AppLog.warn(.notifications, "Save to Photos: access \(status.rawValue), not saved")
                return
            }
            PHPhotoLibrary.shared().performChanges({
                PHAssetCreationRequest.forAsset().addResource(with: .photo, fileURL: file, options: nil)
            }) { ok, error in
                AppLog.info(.notifications, "Save to Photos: \(ok ? "saved" : "failed \(error?.localizedDescription ?? "")")")
            }
        }
    }

    @objc private func saveToDownloads() {
        guard let file else { return }
        let downloads = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask)[0]
        let ext = file.pathExtension
        var dest = downloads.appendingPathComponent("\(downloadsName).\(ext)")
        var n = 2
        while FileManager.default.fileExists(atPath: dest.path) {
            dest = downloads.appendingPathComponent("\(downloadsName) \(n).\(ext)"); n += 1
        }
        try? FileManager.default.copyItem(at: file, to: dest)
    }
}
