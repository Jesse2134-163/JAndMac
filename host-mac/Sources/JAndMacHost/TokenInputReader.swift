import Darwin
import Foundation

/// Reads newline-delimited Token/control lines from an inherited stdin pipe.
/// Lines are delivered verbatim except CR/LF; contents are never logged.
final class TokenInputReader {
    static let maxLineBytes = 256
    private let fd: Int32
    private let onLine: (String) -> Void
    private let onEOF: () -> Void

    init(fd: Int32 = STDIN_FILENO, onLine: @escaping (String) -> Void, onEOF: @escaping () -> Void) {
        self.fd = fd
        self.onLine = onLine
        self.onEOF = onEOF
    }

    func start() {
        Thread.detachNewThread { [self] in run() }
    }

    private func run() {
        var line: [UInt8] = []
        var overflow = false
        var buf = [UInt8](repeating: 0, count: 512)
        var eof = false
        while !eof {
            let n = buf.withUnsafeMutableBytes { read(fd, $0.baseAddress!, $0.count) }
            if n < 0 {
                if errno == EINTR { continue }
                break
            }
            if n == 0 { eof = true; break }
            for byte in buf[0..<n] {
                if byte == 0x0A {
                    if !overflow, !line.isEmpty, let text = String(bytes: line, encoding: .utf8) {
                        onLine(text)
                    } else if overflow {
                        // Report a token-free invalid marker; never echo the oversized content.
                        onLine("")
                    }
                    line.removeAll(keepingCapacity: true)
                    overflow = false
                } else if !overflow {
                    if line.count >= Self.maxLineBytes {
                        // Never echo an oversized line (it could contain sensitive material).
                        overflow = true
                        line.removeAll(keepingCapacity: true)
                    } else if byte != 0x0D {
                        line.append(byte)
                    }
                }
            }
        }
        if !overflow, !line.isEmpty, let text = String(bytes: line, encoding: .utf8) {
            onLine(text)
        }
        // Scrub the line buffer before reporting EOF.
        for i in line.indices { line[i] = 0 }
        onEOF()
    }
}
