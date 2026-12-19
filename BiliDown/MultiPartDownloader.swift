import Foundation

/// v2 多线程分段下载器
///
/// 相比 v1 的三处改动：
/// 1. 连接数上限 32（v1 只有 16），默认 16
/// 2. 每个分片边下边落盘（Data 流直接 append），所以**断掉后能从那一片的
///    已下载字节继续**，不用整片重下
/// 3. 看门狗：每 2 秒算一次每个分片的速度，低于阈值就被判定为「慢片」，
///    取消该连接并从断点重开一条新连接（最多重试 6 次）
///
/// 不支持 Range 的地址会自动回退成单连接。
final class MultiPartDownloader: NSObject {

    struct Config {
        var connections: Int = 16
        var minChunkSize: Int64 = 3 * 1024 * 1024     // 单片最小 3MB
        var stallWindow: TimeInterval = 2             // 看门狗采样间隔
        var minSpeed: Double = 40 * 1024              // 低于 40KB/s 视为慢片
        var maxRetries: Int = 6
    }

    private final class Part {
        let index: Int
        let start: Int64
        let end: Int64
        let fileURL: URL
        var handle: FileHandle?
        var task: URLSessionDataTask?
        var received: Int64 = 0
        var retries: Int = 0
        var lastBytes: Int64 = 0
        var lastStamp = Date()
        var stalled = false
        var closed = false
        var gen = 0

        init(index: Int, start: Int64, end: Int64, fileURL: URL) {
            self.index = index
            self.start = start
            self.end = end
            self.fileURL = fileURL
        }

        var expected: Int64 { end - start + 1 }
    }

    private let config: Config
    private var session: URLSession?
    private var parts: [Part] = []
    private var remaining = 0
    private var totalSize: Int64 = 0
    private var receivedTotal: Int64 = 0
    private var remoteURL: URL?
    private var destination: URL?
    private var workDir: URL?
    private var progressHandler: ((Int64, Int64) -> Void)?
    private var continuation: CheckedContinuation<Void, Error>?
    private var failure: Error?
    private var watchdog: DispatchSourceTimer?
    private var ignoredRange = false
    /// taskIdentifier -> 该分片第几轮任务，防止「被取消的旧任务」还在往同一个文件里写
    private var genByTask: [Int: Int] = [:]

    init(connections: Int) {
        var c = Config()
        c.connections = max(1, min(connections, 32))
        config = c
        super.init()
    }

    // MARK: - 入口

    func download(url: URL, to dest: URL, progress: @escaping (Int64, Int64) -> Void) async throws {
        destination = dest
        progressHandler = progress
        remoteURL = url

        let probed = await Self.probeTotalSize(url)
        if let size = probed, size > config.minChunkSize * 2 {
            do {
                try await multiPart(url: url, total: size)
                // 合并完自检：盒子结构对不上就丢掉，退回单连接重下一遍
                if Self.boxesOK(dest) { return }
                try? FileManager.default.removeItem(at: dest)
            } catch {
                try? FileManager.default.removeItem(at: dest)
            }
        }
        try await singleFile(url: url, to: dest)
    }

    /// 顺序走一遍 MP4 盒子：首盒必须是 ftyp，每个盒子长度都要自洽，且正好走到文件尾
    static func boxesOK(_ url: URL) -> Bool {
        guard let h = try? FileHandle(forReadingFrom: url) else { return false }
        defer { try? h.close() }
        let total = ((try? FileManager.default.attributesOfItem(atPath: url.path)[.size]) as? NSNumber)?.int64Value ?? 0
        guard total > 4096 else { return false }
        var off: Int64 = 0
        var first = true
        while off + 8 <= total {
            guard let hdr = try? h.read(upToCount: 8), hdr.count == 8 else { return false }
            let size = hdr.withUnsafeBytes { $0.load(as: UInt32.self).bigEndian }
            let type = String(bytes: hdr[4..<8], encoding: .isoLatin1) ?? ""
            if first {
                guard type == "ftyp" else { return false }
                first = false
            }
            var box: Int64 = Int64(size)
            if size == 1 {
                guard let ext = try? h.read(upToCount: 8), ext.count == 8 else { return false }
                box = Int64(ext.withUnsafeBytes { $0.load(as: UInt64.self).bigEndian })
            } else if size == 0 {
                box = total - off
            }
            guard box >= 8, off + box <= total else { return false }
            off += box
            if off < total, (try? h.seek(toOffset: UInt64(off))) == nil { return false }
        }
        return off == total
    }

    // MARK: - 分段

    private func multiPart(url: URL, total: Int64) async throws {
        totalSize = total
        receivedTotal = 0

        let maxParts = Int(max(1, total / config.minChunkSize))
        let count = max(1, min(config.connections, maxParts))
        let span = (total + Int64(count) - 1) / Int64(count)

        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("bili-parts-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        workDir = dir

        parts = (0..<count).map { i in
            let start = Int64(i) * span
            let end = min(total - 1, start + span - 1)
            let fileURL = dir.appendingPathComponent(String(format: "part-%03d", i))
            FileManager.default.createFile(atPath: fileURL.path, contents: nil)
            let part = Part(index: i, start: start, end: end, fileURL: fileURL)
            part.handle = try? FileHandle(forWritingTo: fileURL)
            return part
        }

        let queue = OperationQueue()
        queue.maxConcurrentOperationCount = 1
        queue.name = "bilidown.delegate"

        let conf = URLSessionConfiguration.default
        conf.httpMaximumConnectionsPerHost = max(6, count)   // 关键：默认只有 6
        conf.timeoutIntervalForRequest = 20
        conf.timeoutIntervalForResource = 60 * 60
        conf.requestCachePolicy = .reloadIgnoringLocalCacheData
        conf.httpShouldUsePipelining = false
        let s = URLSession(configuration: conf, delegate: self, delegateQueue: queue)
        session = s

        remaining = parts.count

        try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, Error>) in
            continuation = c
            for part in parts { startTask(part, url: url) }
            startWatchdog(queue: queue)
        }

        stopWatchdog()
        if let failure { throw failure }
        try merge()
        try? FileManager.default.removeItem(at: dir)
    }

    /// 重开一个分片前，把它的临时文件截回已确认的字节数，避免重试数据叠在坏数据后面
    private func trim(_ part: Part) {
        try? part.handle?.close()
        part.handle = nil
        if let h = try? FileHandle(forWritingTo: part.fileURL) {
            try? h.truncate(atOffset: UInt64(part.received))
            part.handle = h
        }
    }

    private func startTask(_ part: Part, url: URL) {
        let begin = part.start + part.received
        if begin > part.end {
            finish(part)
            return
        }
        var req = BiliHTTP.request(url)
        req.setValue("bytes=\(begin)-\(part.end)", forHTTPHeaderField: "Range")
        req.setValue("identity", forHTTPHeaderField: "Accept-Encoding")

        let task = session?.dataTask(with: req)
        part.gen += 1
        if let task { genByTask[task.taskIdentifier] = part.gen }
        part.task = task
        part.lastBytes = part.received
        part.lastStamp = Date()
        part.stalled = false
        task?.resume()
    }

    /// 看门狗：找出「连接还在但速度不达标」的分片，踢掉重开
    private func startWatchdog(queue: OperationQueue) {
        let timer = DispatchSource.makeTimerSource(queue: DispatchQueue(label: "bilidown.watchdog"))
        timer.schedule(deadline: .now() + config.stallWindow, repeating: config.stallWindow)
        timer.setEventHandler { [weak self, weak queue] in
            guard let self, let queue else { return }
            queue.addOperation { self.checkStalls() }
        }
        timer.resume()
        watchdog = timer
    }

    private func stopWatchdog() {
        watchdog?.cancel()
        watchdog = nil
    }

    private func checkStalls() {
        let now = Date()
        for part in parts where part.closed == false {
            guard let task = part.task, part.received < part.expected else { continue }
            let dt = now.timeIntervalSince(part.lastStamp)
            guard dt > 0 else { continue }
            let speed = Double(part.received - part.lastBytes) / dt
            part.lastBytes = part.received
            part.lastStamp = now

            if speed < config.minSpeed {
                part.stalled = true
                task.cancel()
            }
        }
    }

    // MARK: - 合并

    private func merge() throws {
        guard let destination else { throw BiliError.api("输出路径为空") }
        try? FileManager.default.removeItem(at: destination)
        FileManager.default.createFile(atPath: destination.path, contents: nil)

        let out = try FileHandle(forWritingTo: destination)
        defer { try? out.close() }

        for part in parts.sorted(by: { $0.index < $1.index }) {
            let input = try FileHandle(forReadingFrom: part.fileURL)
            while true {
                let chunk = input.readData(ofLength: 4 * 1024 * 1024)
                if chunk.isEmpty { break }
                try out.write(contentsOf: chunk)
            }
            try? input.close()
        }
        if totalSize > 0 { try? out.truncate(atOffset: UInt64(totalSize)) }
    }

    // MARK: - 单连接回退

    private func singleFile(url: URL, to dest: URL) async throws {
        let (tmp, resp) = try await URLSession.shared.download(for: BiliHTTP.request(url))
        if let http = resp as? HTTPURLResponse, (200..<300).contains(http.statusCode) == false {
            throw BiliError.http(http.statusCode)
        }
        try? FileManager.default.removeItem(at: dest)
        try FileManager.default.moveItem(at: tmp, to: dest)
        let size = ((try? FileManager.default.attributesOfItem(atPath: dest.path)[.size]) as? NSNumber)?.int64Value ?? 0
        progressHandler?(size, size)
    }

    // MARK: - 收尾

    private func finish(_ part: Part) {
        guard part.closed == false else { return }
        part.closed = true
        try? part.handle?.close()
        part.handle = nil
        part.task = nil
        remaining -= 1
        guard remaining <= 0 else { return }

        stopWatchdog()
        session?.finishTasksAndInvalidate()
        session = nil

        let c = continuation
        continuation = nil
        if let failure {
            c?.resume(throwing: failure)
        } else {
            c?.resume()
        }
    }

    private func fail(_ error: Error) {
        if failure == nil { failure = error }
    }

    private func part(for task: URLSessionTask) -> Part? {
        parts.first { $0.task === task }
    }

    // MARK: - 探测

    static func probeTotalSize(_ url: URL) async -> Int64? {
        await RangeProbe().run(url)
    }
}

extension MultiPartDownloader: URLSessionDataDelegate {
    func urlSession(_ session: URLSession,
                    dataTask: URLSessionDataTask,
                    didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        guard part(for: dataTask) != nil else { completionHandler(.cancel); return }
        guard let http = response as? HTTPURLResponse else {
            completionHandler(.cancel)
            fail(BiliError.api("响应类型异常"))
            return
        }
        if http.statusCode == 200 {
            // 服务器忽略了 Range，分段拼接会得到错误文件，直接判定失败走单连接
            completionHandler(.cancel)
            ignoredRange = true
            fail(BiliError.api("该地址不支持分段下载"))
            return
        }
        guard http.statusCode == 206 else {
            completionHandler(.cancel)
            fail(BiliError.http(http.statusCode))
            return
        }
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        guard let part = part(for: dataTask), part.closed == false else { return }
        // 只认当前这一轮任务写入，上一轮被取消/踢掉的任务迟到的数据一律丢弃
        guard genByTask[dataTask.taskIdentifier] == part.gen else { return }
        guard let handle = part.handle else { return }
        let room = part.expected - part.received
        guard room > 0 else { return }
        let payload = Int64(data.count) > room ? data.prefix(Int(room)) : data
        do {
            try handle.write(contentsOf: payload)
        } catch {
            fail(error)
            dataTask.cancel()
            return
        }
        part.received += Int64(payload.count)
        receivedTotal += Int64(payload.count)
        progressHandler?(receivedTotal, totalSize)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard let part = part(for: task) else { return }
        // 这一轮已经不是当前任务了（旧任务迟到收尾），别再动它，否则会重复开连接
        guard genByTask[task.taskIdentifier] == part.gen, part.task === task else { return }
        part.task = nil

        if part.received >= part.expected {
            finish(part)
            return
        }
        if ignoredRange || failure != nil {
            finish(part)
            return
        }

        let cancelled = (error as NSError?)?.code == NSURLErrorCancelled
        guard cancelled || part.stalled || error != nil else {
            // 正常结束但字节不够，也按重试处理
            retry(part)
            return
        }
        retry(part)
    }

    private func retry(_ part: Part) {
        guard part.closed == false else { return }
        part.retries += 1
        guard part.retries <= config.maxRetries, let url = remoteURL else {
            fail(BiliError.api("分片 \(part.index) 重试 \(config.maxRetries) 次仍失败"))
            finish(part)
            return
        }
        trim(part)
        startTask(part, url: url)
    }
}

/// `Range: bytes=0-0` 探测是否支持分段
private final class RangeProbe: NSObject, URLSessionDataDelegate {
    private var continuation: CheckedContinuation<Int64?, Never>?
    private var session: URLSession?
    private var task: URLSessionDataTask?
    private var finished = false

    func run(_ url: URL) async -> Int64? {
        await withCheckedContinuation { (c: CheckedContinuation<Int64?, Never>) in
            continuation = c
            let conf = URLSessionConfiguration.ephemeral
            conf.timeoutIntervalForRequest = 15
            let s = URLSession(configuration: conf, delegate: self, delegateQueue: nil)
            session = s
            var req = BiliHTTP.request(url)
            req.setValue("bytes=0-0", forHTTPHeaderField: "Range")
            let t = s.dataTask(with: req)
            task = t
            t.resume()
        }
    }

    private func finish(_ value: Int64?) {
        guard finished == false else { return }
        finished = true
        task?.cancel()
        continuation?.resume(returning: value)
        continuation = nil
        session?.invalidateAndCancel()
        session = nil
    }

    func urlSession(_ session: URLSession,
                    dataTask: URLSessionDataTask,
                    didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        completionHandler(.cancel)
        guard let http = response as? HTTPURLResponse, http.statusCode == 206,
              let raw = http.value(forHTTPHeaderField: "Content-Range"),
              let totalPart = raw.split(separator: "/").last,
              let total = Int64(totalPart) else {
            finish(nil)
            return
        }
        finish(total)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        finish(nil)
    }
}
