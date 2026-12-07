// Headless check of start, attribution and stop, without the window.
// swiftc -D HEADLESS_TEST Sources/Switchboard.swift Tests/main.swift
import Foundation

setlinebuf(stdout)
print("test starting")
let args = CommandLine.arguments
let appId = args[1], serviceId = args[2]
let c = await Controller()
let a = await c.apps.first { $0.id == appId }!
let s = a.services.first { $0.id == serviceId }!
func show(_ label: String) async {
    try? await Task.sleep(nanoseconds: 2_500_000_000)
    let st = await c.state(a, s)
    print(label, st.phase, "ports:", st.ports, "groups:", st.groups, "pids:", st.pids.count, "error:", st.error ?? "-", "conflicts:", st.conflicts)
}
await show("before:")
let ok = await c.start(a, s)
print("start returned", ok)
await show("after start:")
await c.stop(a, s)
await show("after stop:")
print("leftover listeners:", s.ports.map { p in (p.port, run("/usr/sbin/lsof", ["-nP", "-iTCP:\(p.port)", "-sTCP:LISTEN", "-t"]).trimmingCharacters(in: .whitespacesAndNewlines)) })
