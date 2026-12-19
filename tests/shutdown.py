"""Integration checks for graceful drain and shutdown deadline."""
import concurrent.futures
import http.client
import subprocess
import time


def request(path):
    client = http.client.HTTPConnection("127.0.0.1", 39181, timeout=4)
    try:
        client.request("GET", path)
        response = client.getresponse()
        return response.status, response.read()
    finally:
        client.close()


for path, grace in [("/slow", 2), ("/busy", 0.1)]:
    server = subprocess.Popen(["lua", "tests/shutdown-server.lua"],
                              stdout=subprocess.PIPE, stderr=subprocess.PIPE)
    try:
        for _ in range(100):
            if server.poll() is not None:
                raise RuntimeError(server.stderr.read().decode())
            try:
                assert request("/ready") == (200, b"ready")
                break
            except ConnectionRefusedError:
                time.sleep(0.03)
        else:
            raise RuntimeError("server startup timed out")
        with concurrent.futures.ThreadPoolExecutor() as pool:
            pending = pool.submit(request, path)
            time.sleep(0.1)
            started = time.monotonic()
            assert request("/stop?grace=" + str(grace)) == (200, b"stopping")
            if path == "/slow":
                assert pending.result() == (200, b"completed")
            else:
                try:
                    pending.result()
                except (http.client.RemoteDisconnected, ConnectionResetError,
                        http.client.IncompleteRead):
                    pass
                else:
                    raise AssertionError("request must be closed at shutdown deadline")
            out, err = server.communicate(timeout=3)
            assert server.returncode == 0, err.decode()
            assert b"shutdown completed" in out
            if path == "/busy":
                assert time.monotonic() - started < 1.5, "CPU worker cancellation did not finish"
        print("Shutdown test passed:", path)
    finally:
        if server.poll() is None:
            server.terminate()
            server.wait(timeout=5)
