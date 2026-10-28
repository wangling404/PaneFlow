import Foundation
import Dispatch
import Darwin

/// Watches only the visible directory. Each pane owns at most one descriptor.
public final class DirectoryWatcher {
    private let queue = DispatchQueue(label: "app.paneflow.directory-watcher", qos: .utility)
    private let source: DispatchSourceFileSystemObject
    private var pending: DispatchWorkItem?
    private let onChange: () -> Void
    private let lock = NSLock()
    private var cancelled = false

    public init(url: URL, onChange: @escaping () -> Void) throws {
        let descriptor = open(url.path, O_EVTONLY)
        guard descriptor >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        self.onChange = onChange
        source = DispatchSource.makeFileSystemObjectSource(fileDescriptor: descriptor,
            eventMask: [.write, .delete, .rename, .attrib, .extend, .revoke], queue: queue)
        source.setCancelHandler { close(descriptor) }
        source.setEventHandler { [weak self] in self?.scheduleChange() }
        source.resume()
    }

    private func scheduleChange() {
        lock.lock()
        guard !cancelled else { lock.unlock(); return }
        pending?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.lock.lock()
            let active = !self.cancelled
            self.lock.unlock()
            guard active else { return }
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.lock.lock()
                let active = !self.cancelled
                self.lock.unlock()
                if active { self.onChange() }
            }
        }
        pending = work
        lock.unlock()
        queue.asyncAfter(deadline: .now() + 0.15, execute: work)
    }

    public func cancel() {
        lock.lock()
        guard !cancelled else { lock.unlock(); return }
        cancelled = true
        pending?.cancel()
        pending = nil
        lock.unlock()
        source.cancel()
    }
    deinit { cancel() }
}
