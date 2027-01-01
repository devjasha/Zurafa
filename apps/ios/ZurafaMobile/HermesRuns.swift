import Foundation

/// Hermes' runs while the app is away: a background download of each run's events (`GET /v1/runs/{id}/events`), which
/// the system keeps going while the app is frozen and which ends when the run does. Then iOS wakes the app, and
/// HermesDirect shows the end and sends the local notification.
///
/// The request's Authorization header is stored by the system's download daemon (nsurlsessiond) with the task, under
/// the system's file protection, so the task survives the app. The key is never in a URL; `stopAll` cancels every task
/// when the app comes back, and when the key is removed or replaced.
final class HermesRuns: NSObject, URLSessionDownloadDelegate {
    static let shared = HermesRuns()
    static let id = "dev.zurafa.hermes-runs"

    /// The system's handler from `handleEventsForBackgroundURLSession`, called once the runs' ends are handled.
    var finished: (() -> Void)?
    /// What each finished download got, from its file (read and deleted at once) until the task completes.
    private var texts: [Int: String] = [:]
    private var work: [Task<Void, Never>] = []

    lazy var session: URLSession = {
        let c = URLSessionConfiguration.background(withIdentifier: Self.id)
        c.isDiscretionary = false
        c.sessionSendsLaunchEvents = true
        // Hermes sends a keepalive every 10 s: this much silence means the connection is gone.
        c.timeoutIntervalForRequest = 120
        c.urlCache = nil
        return URLSession(configuration: c, delegate: self, delegateQueue: .main)
    }()

    /// Follows one run; a run followed already keeps its download.
    func watch(_ request: URLRequest, run: String) {
        session.getAllTasks { tasks in
            DispatchQueue.main.async {
                guard !tasks.contains(where: { $0.taskDescription == run && $0.state == .running }) else { return }
                let task = self.session.downloadTask(with: request)
                task.taskDescription = run
                task.resume()
            }
        }
    }

    func stopAll() { session.getAllTasks { $0.forEach { $0.cancel() } } }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
        let ok = (downloadTask.response as? HTTPURLResponse)?.statusCode == 200
        texts[downloadTask.taskIdentifier] = ok ? (try? String(contentsOf: location, encoding: .utf8)) ?? "" : ""
        try? FileManager.default.removeItem(at: location)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        let text = texts.removeValue(forKey: task.taskIdentifier) ?? ""
        // Cancelled by stopAll: the app is in front and follows the run itself.
        guard let run = task.taskDescription, (error as? URLError)?.code != .cancelled else { return }
        let events = HermesRules.events(text)
        work.append(Task { @MainActor in await HermesDirect.shared.woke(run, events: events) })
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        // The key goes only to the address checked.
        completionHandler(nil)
    }

    func urlSessionDidFinishEvents(forBackgroundURLSession session: URLSession) {
        let pending = work
        work = []
        Task { @MainActor in
            for t in pending { await t.value }
            self.finished?()
            self.finished = nil
        }
    }
}
