/// Display-only evidence from an existing connection. A timeout, refusal or
/// local disconnect cannot establish whether the remote machine is offline.
enum DevicePresence: Equatable {
    case unknown, connecting, online, offline

    init(after error: Error?) {
        self = (error as? ViewerError) == .offlineDevice ? .offline : .unknown
    }
}
