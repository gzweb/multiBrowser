import Foundation

struct ResourceRow: Encodable {
    let id: UUID
    let cpu: Double?
    let memory: Int64?
    let disk: Int64?
    let processes: Int
}

/// Only numeric usage counters are collected. No process arguments, URLs or
/// filenames are returned to the web view.
actor ResourceSampler {
    struct Target {
        let id: UUID
        let pid: Int32?
        let folder: URL
    }
    private var diskCache: [UUID: (Date, Int64)] = [:]

    private func disk(_ target: Target, refresh: Bool) -> Int64? {
        if !refresh, let cached = diskCache[target.id], Date().timeIntervalSince(cached.0) < 60 { return cached.1 }
        let fm = FileManager.default
        do {
            try Isolation.validate(target.folder)
            if !fm.fileExists(atPath:target.folder.path) { return 0 }
            let keys: Set<URLResourceKey> = [.isSymbolicLinkKey,.isRegularFileKey,.fileAllocatedSizeKey,.fileSizeKey]
            var complete = true
            guard let entries = fm.enumerator(at:target.folder,includingPropertiesForKeys:Array(keys),
                errorHandler:{ _,_ in complete = false; return true }) else { return nil }
            var bytes:Int64 = 0
            for case let url as URL in entries {
                if Task.isCancelled { return nil }
                guard let meta = try? url.resourceValues(forKeys:keys) else { complete = false; continue }
                if meta.isSymbolicLink == true { entries.skipDescendants(); continue }
                if meta.isRegularFile == true { bytes += Int64(meta.fileAllocatedSize ?? meta.fileSize ?? 0) }
            }
            guard complete else { return nil }
            diskCache[target.id] = (Date(),bytes)
            return bytes
        } catch { return nil }
    }

    func sample(_ targets: [Target], refresh: Bool) -> [ResourceRow] {
        var counters: [Int32: (Double, Int64)] = [:]
        var children: [Int32: [Int32]] = [:]
        if targets.contains(where: { $0.pid != nil }) {
            let process = Process(), pipe = Pipe()
            process.executableURL = URL(fileURLWithPath:"/bin/ps")
            process.arguments = ["-A","-o","pid=,ppid=,%cpu=,rss="]
            process.environment = ["LC_ALL":"C"]
            process.standardOutput = pipe
            process.standardError = FileHandle.nullDevice
            if (try? process.run()) != nil {
                let data = pipe.fileHandleForReading.readDataToEndOfFile()
                process.waitUntilExit()
                for line in String(decoding:data,as:UTF8.self).split(separator:"\n") {
                    let fields = line.split(whereSeparator: \.isWhitespace)
                    guard fields.count == 4, let pid = Int32(fields[0]), let parent = Int32(fields[1]),
                          let cpu = Double(fields[2]), cpu.isFinite, let rss = Int64(fields[3]) else { continue }
                    counters[pid] = (cpu, rss * 1024)
                    children[parent, default:[]].append(pid)
                }
            }
        }
        return targets.map { target in
            var cpu = 0.0, bytes:Int64 = 0
            var pending = target.pid.map { [$0] } ?? [], seen = Set<Int32>()
            while let next = pending.popLast() {
                guard let value = counters[next], seen.insert(next).inserted else { continue }
                cpu += value.0
                bytes += value.1
                pending += children[next] ?? []
            }
            return ResourceRow(id:target.id,cpu:seen.isEmpty ? nil : cpu,memory:seen.isEmpty ? nil : bytes,
                               disk:disk(target,refresh:refresh),processes:seen.count)
        }
    }
}
