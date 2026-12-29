import Darwin
import Foundation

// The app an agent helper was started from, such as Claude or a terminal. Some agents start a
// new helper for every request, so permission belongs to the app rather than to one helper.
struct AgentHost: Equatable {
  // Changes if the app quits, even if macOS reuses its process number.
  let id: String
  let name: String

  // The helper reports its own process number. Checking that it's really a helper stops a
  // mix-up, but a program on this Mac that sets out to impersonate one could still do so.
  static func find(_ helper: pid_t) -> AgentHost? {
    guard path(helper)?.hasSuffix("/AppSnipAgent") == true else { return nil }
    var host: AgentHost?
    var pid = helper
    for _ in 0..<32 {
      var info = proc_bsdinfo()
      let size = Int32(MemoryLayout<proc_bsdinfo>.size)
      guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size else { break }
      if pid != helper, let path = path(pid),
        let end = path.range(of: ".app/Contents/")?.lowerBound
      {
        // Keep going, because the outermost app is the one people recognize.
        let name = (String(path[..<end]) as NSString).lastPathComponent
        host = AgentHost(id: "\(pid)-\(info.pbi_start_tvsec)-\(info.pbi_start_tvusec)", name: name)
      }
      guard info.pbi_ppid > 1 else { break }
      pid = pid_t(info.pbi_ppid)
    }
    return host
  }

  private static func path(_ pid: pid_t) -> String? {
    var buffer = [CChar](repeating: 0, count: 4096)
    guard proc_pidpath(pid, &buffer, UInt32(buffer.count)) > 0 else { return nil }
    return String(cString: buffer)
  }
}
