import Foundation
import Logging

#if canImport(OSLog)
@preconcurrency import OSLog

struct OSLogHandler: LogHandler {
    let label: String
    let log: OSLog

    var logLevel: Logging.Logger.Level = .debug
    var metadata = Logging.Logger.Metadata()
    var metadataProvider: Logging.Logger.MetadataProvider?

    subscript(metadataKey metadataKey: String) -> Logging.Logger.Metadata.Value? {
        get { metadata[metadataKey] }
        set { metadata[metadataKey] = newValue }
    }

    init(label: String, log: OSLog) {
        self.label = label
        self.log = log
    }

    func log(event: Logging.LogEvent) {
        os_log("%{public}@", log: log, type: event.level.osLogType, event.message.description)
    }
}
#endif
