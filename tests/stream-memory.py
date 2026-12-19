"""Linux-only streaming RSS probe. Run from the repository root."""
import http.client
import json
import os
from pathlib import Path
import subprocess
import tempfile
import threading
import time
from urllib.parse import quote


def main():
    with tempfile.NamedTemporaryFile() as fixture:
        block = b"\0" * 65536
        for _ in range(512):
            fixture.write(block)
        fixture.flush()
        server = subprocess.Popen(
            ["lua", "tests/server.lua"],
            env={**os.environ, "VELOCE_TEST_WORKERS": "1"},
            stdout=subprocess.DEVNULL,
        )
        stop = threading.Event()
        samples = []

        def rss():
            text = Path(f"/proc/{server.pid}/status").read_text()
            return int(next(line for line in text.splitlines() if line.startswith("VmRSS:")).split()[1])

        def sample():
            while not stop.wait(0.005):
                samples.append(rss())

        monitor = None
        client = None
        try:
            for _ in range(100):
                if server.poll() is not None:
                    raise RuntimeError("test server failed to start")
                try:
                    client = http.client.HTTPConnection("127.0.0.1", 38081, timeout=10)
                    client.request("GET", "/fast?id=ready")
                    assert client.getresponse().read() == b"ready"
                    break
                except ConnectionRefusedError:
                    client.close()
                    time.sleep(0.05)
            else:
                raise RuntimeError("server startup timed out")
            baseline = rss()
            monitor = threading.Thread(target=sample)
            monitor.start()
            client.request("GET", "/stream-test?path=" + quote(fixture.name))
            response = client.getresponse()
            assert response.status == 200
            assert "etag" not in dict(response.getheaders())
            size = 0
            while True:
                chunk = response.read(65536)
                if not chunk:
                    break
                assert chunk == block[:len(chunk)]
                size += len(chunk)
            assert size == 32 * 1024 * 1024
            client.request("GET", "/fast?id=after")
            assert client.getresponse().read() == b"after"
            samples.append(rss())
            print(json.dumps({"fileBytes": size, "baselineRssKiB": baseline,
                              "peakRssKiB": max(samples),
                              "rssIncreaseKiB": max(samples) - baseline}))
        finally:
            stop.set()
            if monitor:
                monitor.join()
            if client:
                client.close()
            server.terminate()
            server.wait(timeout=5)


if __name__ == "__main__":
    main()
