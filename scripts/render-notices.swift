import Foundation

// Collects the license text of every crate compiled into the helpers.
func cargo(_ arguments: [String]) throws -> Data {
  let process = Process()
  let pipe = Pipe()
  process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
  process.arguments = ["cargo", "+1.100.1"] + arguments + ["--offline", "--locked"]
  process.standardOutput = pipe
  try process.run()
  let data = pipe.fileHandleForReading.readDataToEndOfFile()
  process.waitUntilExit()
  guard process.terminationStatus == 0 else { throw CocoaError(.executableLoad) }
  return data
}

guard CommandLine.arguments.count == 2 else { fatalError("Usage: render-notices.swift <output>") }
let tree = String(
  decoding: try cargo([
    "tree", "--edges", "normal", "--target", "aarch64-apple-darwin", "--prefix", "none", "--format",
    "{p}",
  ]), as: UTF8.self)
let used = Set(
  tree.split(separator: "\n").map { $0.split(separator: " ").prefix(2).joined(separator: " ") })
let metadata =
  try JSONSerialization.jsonObject(
    with: cargo(["metadata", "--format-version", "1", "--filter-platform", "aarch64-apple-darwin"]))
  as? [String: Any]
let packages = (metadata?["packages"] as? [[String: Any]] ?? []).filter { package in
  package["source"] is String
    && used.contains("\(package["name"] as? String ?? "") v\(package["version"] as? String ?? "")")
}
guard !packages.isEmpty else { fatalError("No dependencies found.") }

var output = "AppSnip includes these open-source Rust packages.\n"
var missing = [String]()
for package in packages.sorted(by: { ($0["name"] as! String) < ($1["name"] as! String) }) {
  let title = "\(package["name"] as! String) \(package["version"] as! String)"
  let license = package["license"] as? String ?? "See the package source"
  output += "\n\n==== \(title)\nLicense: \(license)\n"
  if let link = package["repository"] as? String { output += "Source: \(link)\n" }
  let folder = URL(fileURLWithPath: package["manifest_path"] as! String).deletingLastPathComponent()
  let files = try FileManager.default.contentsOfDirectory(
    at: folder, includingPropertiesForKeys: nil
  )
  .filter { file in
    ["LICENSE", "LICENCE", "COPYING", "NOTICE", "COPYRIGHT"].contains {
      file.lastPathComponent.uppercased().hasPrefix($0)
    }
  }
  .sorted { $0.lastPathComponent < $1.lastPathComponent }
  let texts = files.compactMap { try? String(contentsOf: $0, encoding: .utf8) }
  if texts.isEmpty { missing.append(title) }
  for text in texts { output += "\n" + text }
}
try output.write(toFile: CommandLine.arguments[1], atomically: true, encoding: .utf8)
print(
  "Notices: \(packages.count) packages. Without a license file: \(missing.joined(separator: ", "))")
