import Logging

#if canImport(OSLog)
@preconcurrency import OSLog

public extension Logging.Logger.Level {
    /// The unified log's type for this level, the same in every `OSLogHandler`. `.notice` and
    /// `.warning` map to `.default`, the lowest type macOS keeps on disk, so the audit log of
    /// management calls (`.notice`) can be read back later with `log show`; `.info` and below
    /// stay in memory.
    var osLogType: OSLogType {
        switch self {
        case .trace, .debug:
            return .debug
        case .info:
            return .info
        case .notice, .warning:
            return .default
        case .error:
            return .error
        case .critical:
            return .fault
        }
    }
}
#endif
