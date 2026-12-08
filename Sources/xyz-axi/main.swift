import Darwin
import Foundation
import XYZAXICore

signal(SIGPIPE, SIG_IGN)
let result = await CLI.runAsync(Array(CommandLine.arguments.dropFirst()))
let bytes = Array(result.output.utf8)
var offset = 0
while offset < bytes.count {
    let written = bytes.withUnsafeBytes { buffer in
        Darwin.write(STDOUT_FILENO, buffer.baseAddress!.advanced(by: offset), bytes.count - offset)
    }
    if written < 0 {
        if errno == EINTR { continue }
        exit(errno == EPIPE ? 0 : 1)
    }
    if written == 0 { exit(1) }
    offset += written
}
exit(result.exitCode)
