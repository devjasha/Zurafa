import AgentChat
import AppKit

extension ImagePaste {
    static func promptText(from pasteboard: NSPasteboard = .general) -> String? {
        // A file copied in Finder comes with its Finder icon as TIFF; the file itself is what was meant.
        let urls = pasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL]
        if let url = urls?.first, NSImage(contentsOf: url) != nil { return "\(Workspace.shellQuotedPath(url.path)) " }
        guard let image = image(from: pasteboard), let url = try? save(image) else { return nil }
        return "\(url.path) "
    }
}
