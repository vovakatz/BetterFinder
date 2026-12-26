import Foundation

/// What `netstat` counts for all interfaces together.
private func netstatTotals() async -> (received: UInt64, sent: UInt64) {
    let output = await ProcessRunner.run("/usr/sbin/netstat", arguments: ["-ibn"]).stdout
    var received: UInt64 = 0, sent: UInt64 = 0
    for line in output.split(separator: "\n") where line.contains("<Link#") {
        // The address is missing for some interfaces, so count from the end.
        let columns = line.split(separator: " ")
        guard columns.count >= 10 else { continue }
        received += UInt64(columns[columns.count - 5]) ?? 0
        sent += UInt64(columns[columns.count - 2]) ?? 0
    }
    return (received, sent)
}

func runSystemMonitorTests() async {
    await test("network figures") { _ in
        let monitor = SystemMonitorService(), clock = ContinuousClock()
        monitor.refresh()
        check(monitor.netInRate == 0 && monitor.diskReadRate == 0, "network: no speed from a single look")
        let (firstIn, start) = (monitor.netBytesIn, clock.now)
        // Some traffic that stays on this Mac.
        _ = await ProcessRunner.run("/sbin/ping", arguments: ["-c", "4", "-i", "0.1", "-s", "4000", "127.0.0.1"])
        monitor.refresh()
        let seconds = start.duration(to: clock.now) / .seconds(1)
        let expected = Double(monitor.netBytesIn - firstIn) / seconds, shown = Double(monitor.netInRate)
        check(expected > 10_000 && shown > expected * 0.8 && shown < expected * 1.25, "network: speed is \(shown), not \(expected)")

        let counted = await netstatTotals()
        let slack: UInt64 = 200_000_000
        check(monitor.netBytesIn + slack > counted.received && counted.received + slack > monitor.netBytesIn, "network: received \(monitor.netBytesIn), not \(counted.received)")
        check(monitor.netBytesOut + slack > counted.sent && counted.sent + slack > monitor.netBytesOut, "network: sent \(monitor.netBytesOut), not \(counted.sent)")
    }

    await test("GPU names") { _ in
        check(SystemMonitorService.gpuUsage(in: ["Device Utilization %": 37, "Renderer Utilization %": 12]) == 37, "gpu: Apple silicon")
        check(SystemMonitorService.gpuUsage(in: ["GPU Activity(%)": 5]) == 5, "gpu: AMD")
        check(SystemMonitorService.gpuUsage(in: ["GPU Core Utilization": 2_500_000]) == 25, "gpu: scaled")
        check(SystemMonitorService.gpuUsage(in: ["Alloc system memory": 1]) == nil, "gpu: not reported")
    }

    await test("CPU counters") { _ in
        let usage = SystemMonitorService.cpuUsage(from: (10, 20, 100, 0), to: (30, 30, 160, 10))
        check(usage?.user == 30 && usage?.system == 10 && usage?.idle == 60, "cpu: share of each \(String(describing: usage))")
        check(SystemMonitorService.cpuUsage(from: (1, 1, 1, 1), to: (1, 1, 1, 1)) == nil, "cpu: no time has passed")
        // They're 32-bit and start over at the end.
        let wrapped = SystemMonitorService.cpuUsage(from: (10, 20, .max - 49, 0), to: (30, 30, 10, 10))
        check(wrapped?.idle == 60 && wrapped?.user == 30, "cpu: a counter that starts over \(String(describing: wrapped))")
    }
}
