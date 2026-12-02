extension Array where Element: Sendable {
    /// Transforms the elements with at most `maximumConcurrency` transforms running at once, and returns the results
    /// in element order.
    ///
    /// After a transform fails, no new transforms start and the running ones are cancelled. The error thrown is the
    /// earliest element's error other than `CancellationError`, or a `CancellationError` when that is all there is.
    func concurrentMap<Transformed: Sendable>(
        maximumConcurrency: Int,
        _ transform: @escaping @Sendable (Element) async throws -> Transformed
    ) async throws -> [Transformed] {
        let elements = self
        let initial = Swift.min(Swift.max(1, maximumConcurrency), elements.count)
        let outcomes = await withTaskGroup(of: (Int, Result<Transformed, any Error>).self) { group in
            var outcomes = [Result<Transformed, any Error>?](repeating: nil, count: elements.count)
            var next = 0
            var failed = false
            while next < initial {
                let index = next
                group.addTask { await (index, Self.outcome { try await transform(elements[index]) }) }
                next += 1
            }
            while let (index, outcome) = await group.next() {
                outcomes[index] = outcome
                if case .failure = outcome, !failed {
                    failed = true
                    group.cancelAll()
                }
                if !failed, next < elements.count {
                    let index = next
                    group.addTask { await (index, Self.outcome { try await transform(elements[index]) }) }
                    next += 1
                }
            }
            return outcomes
        }
        let failures = outcomes.compactMap { outcome -> (any Error)? in
            guard case let .failure(error)? = outcome else { return nil }
            return error
        }
        if let error = failures.first(where: { !($0 is CancellationError) }) ?? failures.first {
            throw error
        }
        return try outcomes.compactMap { try $0?.get() }
    }

    private static func outcome<Value>(_ body: () async throws -> Value) async -> Result<Value, any Error> {
        do {
            return try await .success(body())
        } catch {
            return .failure(error)
        }
    }
}
