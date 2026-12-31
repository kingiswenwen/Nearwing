"""Exercise private endpoints in both families and require refusal on teardown."""
from contextlib import ExitStack
import errno
from pathlib import Path
import socket
import subprocess
import sys
import time


def assert_closed(family, host, port):
    for _ in range(30):
        with socket.socket(family, socket.SOCK_STREAM) as stream:
            stream.settimeout(0.25)
            result = stream.connect_ex((host, port))
        if result == errno.ECONNREFUSED:
            return
        if result != 0:
            raise RuntimeError(f"Inconclusive loopback teardown, socket error {result}")
        time.sleep(0.05)
    raise RuntimeError("The selected loopback port is still accepting")


def main(binary):
    local = [(socket.AF_INET6, "::1"), (socket.AF_INET, "127.0.0.1")] * 4
    ports = []
    with ExitStack() as stack:
        for family, host in local:
            stream = stack.enter_context(socket.socket(family, socket.SOCK_STREAM))
            stream.bind((host, 0))
            ports.append(stream.getsockname()[1])
    try:
        subprocess.run([binary, *map(str, ports)], timeout=100, check=True)
    finally:
        for (family, host), port in zip(local, ports):
            assert_closed(family, host, port)
    print("Eight TCP listeners closed in both families")


if __name__ == "__main__":
    main(Path(sys.argv[1]).resolve())
