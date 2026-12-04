#!/bin/sh
set -eu
cd "$(dirname "$0")/.."

python3 - <<'PY'
import gzip
import subprocess
import tempfile
import threading
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path


class Handler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"
    paths = []
    reusable_connections = []

    def log_message(self, *args):
        pass

    def respond(self, status, values, keep_alive=False):
        self.send_response(status)
        for name, value in values.items():
            self.send_header(name, str(value))
        if not keep_alive:
            self.send_header("Connection", "close")
        self.end_headers()
        self.wfile.flush()

    def do_GET(self):
        self.paths.append(self.path)
        try:
            if self.path.startswith("/reusable/"):
                self.reusable_connections.append(self.client_address)
                self.respond(200, {"Content-Length": 0, "Set-Cookie": "synthetic=1"}, keep_alive=True)
                assert not self.headers.get("Cookie")
            elif self.path == "/retry-once":
                if self.paths.count(self.path) == 1:
                    self.respond(503, {"Content-Length": 0, "Retry-After": "0"})
                else:
                    self.respond(200, {"Content-Length": 2})
                    self.wfile.write(b"OK")
            elif self.path == "/retry-forbidden":
                self.respond(403, {"Content-Length": 0})
            elif self.path == "/retry-later":
                self.respond(429, {"Content-Length": 0, "Retry-After": "60"})
            elif self.path == "/sized":
                count = 4 * 1024 * 1024
                chunk = b"\x5a" * (128 * 1024)
                self.respond(200, {"Content-Length": count, "Set-Cookie": "synthetic=1"})
                for _ in range(count // len(chunk)):
                    self.wfile.write(chunk)
                    self.wfile.flush()
                    time.sleep(0.012)
            elif self.path == "/short":
                self.respond(206, {"Transfer-Encoding": "chunked"})
                self.wfile.write(b"5\r\nHello\r\n5\r\nWorld\r\n0\r\n\r\n")
            elif self.path == "/cookie":
                cookie = self.headers.get("Cookie", "").encode()
                self.respond(200, {"Content-Length": len(cookie)})
                self.wfile.write(cookie)
            elif self.path == "/redirect":
                body = b"See the new URL."
                self.respond(302, {"Content-Length": len(body), "Location": "/followed"})
                self.wfile.write(body)
                self.wfile.flush()
                time.sleep(5)
            elif self.path == "/not-modified":
                self.respond(304, {})
            elif self.path == "/too-large":
                self.respond(200, {"Content-Length": 1 << 30, "Content-Type": "application/octet-stream"})
                self.wfile.write(b"x" * 128)
                self.wfile.flush()
                time.sleep(5)
            elif self.path == "/chunked-overflow":
                self.respond(200, {"Transfer-Encoding": "chunked"})
                self.wfile.write(b"800\r\n" + b"x" * 2048 + b"\r\n0\r\n\r\n")
            elif self.path == "/decoded-overflow":
                compressed = gzip.compress(b"x" * 4096)
                self.respond(200, {"Content-Encoding": "gzip", "Content-Length": len(compressed)})
                self.wfile.write(compressed)
            elif self.path == "/stall":
                self.respond(200, {"Content-Length": 512, "Content-Type": "application/octet-stream"})
                self.wfile.write(b"x")
                self.wfile.flush()
                time.sleep(5)
            else:
                self.respond(404, {"Content-Length": 0})
        except (BrokenPipeError, ConnectionResetError):
            # The cap, redirect handling, and cancellation end the connection early.
            pass

swift = r'''
import Foundation

final class Recorder: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [(Int, Int?)] = []

    func record(_ received: Int, _ expected: Int?) {
        lock.withLock { values.append((received, expected)) }
    }

    var reports: [(Int, Int?)] {
        lock.withLock { values }
    }
}

let clock = ContinuousClock()
let base = URL(string: "http://127.0.0.1:\(CommandLine.arguments[1])")!
func request(_ path: String, timeout: TimeInterval = 3) -> URLRequest {
    URLRequest(url: base.appendingPathComponent(path), timeoutInterval: timeout)
}

for number in 1...2 {
    let reply = try await PanelHTTPTransfer.load(request("reusable/\(number)"), limit: 0)
    precondition(reply.response.statusCode == 200)
}
let retried = try await PanelHTTPTransfer.load(request("retry-once"), limit: 2, retriesAssetRequest: true)
precondition(retried.response.statusCode == 200 && retried.body == Data("OK".utf8))
for (path, status) in [("retry-forbidden", 403), ("retry-later", 429)] {
    let reply = try await PanelHTTPTransfer.load(request(path), limit: 0, retriesAssetRequest: true)
    precondition(reply.response.statusCode == status)
}

let sizedProgress = Recorder()
let size = 4 * 1024 * 1024
let sized = try await PanelHTTPTransfer.load(request("sized"), limit: size, progress: sizedProgress.record)
let reports = sizedProgress.reports
precondition(sized.response.statusCode == 200 && sized.body == Data(repeating: 0x5a, count: size))
precondition(reports.first?.0 == 0 && reports.first?.1 == size)
precondition(reports.last?.0 == size && reports.last?.1 == size)
precondition((3...8).contains(reports.count), "Unexpected progress cadence: \(reports)")
precondition(zip(reports, reports.dropFirst()).allSatisfy { $0.0.0 <= $0.1.0 })

let shortProgress = Recorder()
let short = try await PanelHTTPTransfer.load(request("short"), limit: 10, progress: shortProgress.record)
precondition(short.response.statusCode == 206 && short.body == Data("HelloWorld".utf8))
precondition(shortProgress.reports.first?.0 == 0 && shortProgress.reports.first?.1 == nil)
precondition(shortProgress.reports.last?.0 == 10 && shortProgress.reports.last?.1 == 10)
let cookie = try await PanelHTTPTransfer.load(request("cookie"), limit: 0)
precondition(cookie.body.isEmpty)

let redirectStart = clock.now
let redirect = try await PanelHTTPTransfer.load(request("redirect"), limit: 0)
precondition(redirect.response.statusCode == 302 && redirect.body.isEmpty)
precondition(redirect.response.value(forHTTPHeaderField: "Location") == "/followed")
precondition(redirectStart.duration(to: clock.now) < .seconds(2), "Redirect waited for its body.")
let notModified = try await PanelHTTPTransfer.load(request("not-modified"), limit: 0)
precondition(notModified.response.statusCode == 304 && notModified.body.isEmpty)

for endpoint in ["too-large", "chunked-overflow", "decoded-overflow"] {
    let start = clock.now
    do {
        _ = try await PanelHTTPTransfer.load(request(endpoint), limit: 1024)
        fatalError("Accepted an oversized response for \(endpoint).")
    } catch {
        precondition(error.localizedDescription.contains("too large"), error.localizedDescription)
        precondition(start.duration(to: clock.now) < .seconds(2), "Over-limit response waited for its body.")
    }
}

let timedStart = clock.now
do {
    _ = try await PanelHTTPTransfer.load(request("stall", timeout: 0.4), limit: 1024)
    fatalError("The stalled response did not time out.")
} catch let error as URLError {
    precondition(error.code == .timedOut && timedStart.duration(to: clock.now) < .seconds(3))
}

let stalledProgress = Recorder()
let stalled = Task { try await PanelHTTPTransfer.load(request("stall"), limit: 1024, progress: stalledProgress.record) }
for _ in 0..<100 {
    if !stalledProgress.reports.isEmpty { break }
    try await Task.sleep(for: .milliseconds(10))
}
precondition(!stalledProgress.reports.isEmpty, "The server did not begin the cancellable response.")
async let concurrent = PanelHTTPTransfer.load(request("short"), limit: 10)
let cancelStart = clock.now
stalled.cancel()
do {
    _ = try await stalled.value
    fatalError("The stalled response did not cancel.")
} catch is CancellationError {
    precondition(cancelStart.duration(to: clock.now) < .seconds(1))
}
let concurrentReply = try await concurrent
precondition(concurrentReply.body == Data("HelloWorld".utf8), "Cancel interrupted a different transfer.")

let alreadyCancelled = Task {
    withUnsafeCurrentTask { $0?.cancel() }
    return try await PanelHTTPTransfer.load(request("pre-cancelled"), limit: 1024)
}
do {
    _ = try await alreadyCancelled.value
    fatalError("An already-cancelled request started.")
} catch is CancellationError {}

print("Bulk panel HTTP verified connection reuse, scoped retries, bytes, progress, limits, redirects, timeouts, and task-specific cancellation.")
'''

with tempfile.TemporaryDirectory() as directory:
    root = Path(directory)
    (root / "main.swift").write_text(swift)
    checker = root / "check"
    arch = subprocess.check_output(["uname", "-m"], text=True).strip()
    subprocess.run(
        [
            "xcrun", "swiftc", "-swift-version", "6", "-warnings-as-errors", "-target",
            f"{arch}-apple-macos13.0", "Sources/PanelHTTPTransfer.swift", root / "main.swift", "-o", checker,
        ],
        check=True,
    )
    with ThreadingHTTPServer(("127.0.0.1", 0), Handler) as server:
        server.daemon_threads = True
        thread = threading.Thread(target=server.serve_forever, daemon=True)
        thread.start()
        try:
            subprocess.run([checker, str(server.server_port)], check=True, timeout=20)
            assert len(Handler.reusable_connections) == 2 and len(set(Handler.reusable_connections)) == 1, Handler.reusable_connections
            assert Handler.paths.count("/retry-once") == 2
            assert Handler.paths.count("/retry-forbidden") == Handler.paths.count("/retry-later") == 1
            assert "/followed" not in Handler.paths, "The transfer followed a redirect."
            assert "/pre-cancelled" not in Handler.paths, "The transfer sent an already-cancelled request."
        finally:
            server.shutdown()
            thread.join()
PY
