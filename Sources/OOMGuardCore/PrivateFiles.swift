import Darwin
import Foundation

/// The state directory holds the command lines of the user's jobs, so only the owner may read
/// it, whatever the umask of the process that starts the guard.
public enum PrivateFiles {
    /// Creates `path` if needed. Afterwards only the owner can enter it.
    public static func directory(_ path: String) {
        try? FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
        chmod(path, 0o700)
    }

    /// Opens `path` for appending. Afterwards only the owner can read it, also if it existed.
    public static func append(_ path: String) -> UnsafeMutablePointer<FILE>? {
        let descriptor = open(path, O_WRONLY | O_APPEND | O_CREAT, 0o600)
        guard descriptor >= 0 else { return nil }
        fchmod(descriptor, 0o600)
        guard let file = fdopen(descriptor, "a") else {
            close(descriptor)
            return nil
        }
        // Unlike fopen, fdopen starts at 0, and the recorder reads the position as the file size.
        fseeko(file, 0, SEEK_END)
        return file
    }
}
