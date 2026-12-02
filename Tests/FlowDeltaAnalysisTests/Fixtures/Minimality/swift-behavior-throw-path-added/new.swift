func parsePort(_ text: String) throws -> Int {
    let value = Int(text) ?? 0
    if value < 0 {
        throw PortError.negative(value)
    }
    let port = value % 65536
    return port
}
