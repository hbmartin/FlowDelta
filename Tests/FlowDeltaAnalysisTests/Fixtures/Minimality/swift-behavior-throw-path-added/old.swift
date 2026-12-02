func parsePort(_ text: String) throws -> Int {
    let value = Int(text) ?? 0
    let port = value % 65536
    return port
}
