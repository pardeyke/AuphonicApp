#!/usr/bin/env python3
"""Fault-injecting HTTPS proxy for LiveNetworkTests (see CLAUDE.md).

Tunnels CONNECT requests to auphonic.com (and the Cloudflare R2 storage its
downloads are redirected to) and disturbs them. TLS stays end to
end, so the proxy sees neither the API token nor the audio. Each port is one
scenario; its state starts over when the proxy is restarted.

  8901 clean       no disturbance, only logging
  8902 upload cut  the first two large uploads are cut off
  8903 stall       the first large upload freezes without an error
  8904 outage      the first large upload is cut, then 25 s without service
  8905 download    the first two large downloads are cut off
  8906 drive       1 MB/s, every connection cut after 2-6 s, regular 10 s gaps
"""
import random, socket, socketserver, struct, sys, threading, time

START = time.time()
LOCK = threading.Lock()
STATE = {}


def log(port, *parts):
    print(f"{time.time() - START:7.1f}s  {port}", *parts, flush=True)


def take(port, key, count):
    """True for the first `count` calls per port and key"""
    with LOCK:
        used = STATE.get((port, key), 0)
        STATE[(port, key)] = used + 1
        return used < count


def in_outage(port):
    if port == 8904:
        return time.time() < STATE.get("outage_until", 0)
    if port == 8906:
        return (time.time() - STATE.setdefault("drive_start", time.time())) % 35 > 25
    return False


class Handler(socketserver.BaseRequestHandler):
    def handle(self):
        port = self.server.server_address[1]
        request = b""
        while b"\r\n\r\n" not in request:
            data = self.request.recv(4096)
            if not data:
                return
            request += data
        target = request.split()[1].decode()
        host = target.split(":")[0]
        if not request.startswith(b"CONNECT") or not (
                host == "auphonic.com" or host.endswith((".auphonic.com", ".r2.cloudflarestorage.com"))):
            log(port, "refused", target)
            return
        if in_outage(port):
            log(port, "no service")
            return
        upstream = socket.create_connection((host, 443), timeout=20)
        upstream.settimeout(None)
        self.request.sendall(b"HTTP/1.1 200 OK\r\n\r\n")

        self.port, self.upstream, self.sent, self.received = port, upstream, 0, 0
        self.closed = False
        self.deadline = time.time() + random.uniform(2, 6) if port == 8906 else None
        back = threading.Thread(target=self.pump, args=(upstream, self.request, False), daemon=True)
        back.start()
        self.pump(self.request, upstream, True)
        back.join()
        log(port, host, f"up {self.sent:,} B, down {self.received:,} B")

    def cut(self, reason):
        if not self.closed:
            self.closed = True
            log(self.port, "CUT:", reason, f"(up {self.sent:,} B, down {self.received:,} B)")
        for s in (self.request, self.upstream):
            try:
                s.setsockopt(socket.SOL_SOCKET, socket.SO_LINGER, struct.pack("ii", 1, 0))
                s.shutdown(socket.SHUT_RDWR)
            except OSError:
                pass

    def pump(self, source, sink, is_upload):
        decided = False
        try:
            while data := source.recv(16384):
                if self.closed:
                    return
                if is_upload:
                    self.sent += len(data)
                else:
                    self.received += len(data)
                if not decided and is_upload and self.sent > 1_500_000:
                    decided = True
                    if self.port == 8902 and take(self.port, "up", 2):
                        return self.cut("upload")
                    if self.port == 8903 and take(self.port, "up", 1):
                        log(self.port, f"STALL after {self.sent:,} B")
                        while self.request.fileno() >= 0 and time.time() - START < 3600:
                            time.sleep(1)   # no reading, no closing
                            try:
                                self.upstream.getpeername()
                            except OSError:
                                break
                        return
                    if self.port == 8904 and take(self.port, "up", 1):
                        STATE["outage_until"] = time.time() + 25
                        return self.cut("upload, outage begins")
                if not decided and not is_upload and self.received > 1_500_000:
                    decided = True
                    if self.port == 8905 and take(self.port, "down", 2):
                        return self.cut("download")
                if self.deadline:
                    time.sleep(len(data) / 1_000_000)
                    if time.time() > self.deadline or in_outage(self.port):
                        return self.cut("drive")
                sink.sendall(data)
        except OSError:
            pass
        finally:
            try:
                sink.shutdown(socket.SHUT_WR)
            except OSError:
                pass


class Server(socketserver.ThreadingTCPServer):
    allow_reuse_address = True
    daemon_threads = True


if __name__ == "__main__":
    random.seed(5)
    for port in range(8901, 8907):
        threading.Thread(target=Server(("127.0.0.1", port), Handler).serve_forever, daemon=True).start()
    log("ready", "")
    while True:
        time.sleep(60)
