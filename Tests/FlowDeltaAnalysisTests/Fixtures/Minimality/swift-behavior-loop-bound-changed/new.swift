func checksum(bytes: [UInt8], count: Int) -> Int {
    var sum = 0
    for index in 0 ..< count - 1 {
        sum = (sum + Int(bytes[index])) % 255
    }
    return sum
}
