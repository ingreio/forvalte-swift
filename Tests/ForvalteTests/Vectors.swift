import Foundation

/// Loads the shared conformance vectors from the package's `testdata/` directory.
func loadVectors(_ name: String) throws -> [String: Any] {
    var url = URL(fileURLWithPath: #filePath)
    for _ in 0..<3 { url.deleteLastPathComponent() }
    let data = try Data(contentsOf: url.appendingPathComponent("testdata/\(name)"))
    return try JSONSerialization.jsonObject(with: data) as! [String: Any]
}
