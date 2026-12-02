import Foundation

/// Where the benchmark keeps its committed inputs and its downloaded data, relative to the package directory.
public enum BenchPaths {
    /// The committed dataset manifest.
    public static let manifest = "datasets.json"
    /// The ignored directory that holds downloaded and extracted datasets. Nothing in it is committed.
    public static let data = ".data"
    /// The committed synthetic dataset that lets `run` and `compare` work offline.
    public static let fixtures = "Fixtures/synthetic"
    /// The committed baseline that `compare` checks results against, once one exists.
    public static let baseline = "baseline.json"
}
