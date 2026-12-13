#!/usr/bin/env python3
"""Record mirrored Ethernet traffic in PCAP with periodic durable sync."""
import argparse
from datetime import datetime
import ipaddress
import math
import os
from pathlib import Path
import shutil
import signal
import socket
import subprocess
import sys
import time


def parse_ip(value):
    try:
        return str(ipaddress.ip_address(value))
    except ValueError as exc:
        raise argparse.ArgumentTypeError(str(exc)) from exc


def positive_seconds(value):
    try:
        number = float(value)
        if not math.isfinite(number) or number <= 0:
            raise ValueError
        return number
    except ValueError:
        raise argparse.ArgumentTypeError('must be a finite positive number') from None


def sync_directory(path):
    fd = os.open(path, os.O_RDONLY | os.O_DIRECTORY)
    try:
        os.fsync(fd)
    finally:
        os.close(fd)


def ensure_directory(path):
    # Sync newly created directory entries as well as the capture file entry.
    if not path.exists():
        ensure_directory(path.parent)
        path.mkdir(exist_ok=True)
        sync_directory(path.parent)
    if not path.is_dir():
        raise NotADirectoryError(str(path))


def stop_capture(child):
    if child.poll() is None:
        child.send_signal(signal.SIGINT)
        try:
            child.wait(timeout=5)
        except subprocess.TimeoutExpired:
            child.terminate()
            try:
                child.wait(timeout=2)
            except subprocess.TimeoutExpired:
                child.kill()
                child.wait()


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('-i', '--iface', required=True, help='USB-LAN interface name')
    parser.add_argument('--ip', nargs='+', type=parse_ip, required=True, help='One or more IP addresses')
    parser.add_argument('--src-only', action='store_true', help='Only packets FROM the specified IPs')
    parser.add_argument('--sync', type=positive_seconds, default=0.25, metavar='SECONDS', help='Target fsync interval (default: 0.25 s)')
    parser.add_argument('--out-dir', type=Path, default=Path('./logs'), help='Capture directory (default: ./logs)')
    args = parser.parse_args()
    try:
        socket.if_nametoindex(args.iface)
    except OSError:
        parser.error(f'Interface not found: {args.iface}')
    tcpdump = shutil.which('tcpdump')
    if not tcpdump:
        parser.error('tcpdump not found; install with sudo apt install tcpdump')
    kind = 'src host' if args.src_only else 'host'
    expression = '(' + ' or '.join(f'{kind} {ip}' for ip in args.ip) + ')'
    cmd = [tcpdump, '-i', args.iface, '-Q', 'in', '-nn', '-s', '0', '-B', '4096',
           '--immediate-mode', '-U', '-w', '-', expression]

    stopping = False

    def request_stop(_signum, _frame):
        nonlocal stopping
        stopping = True

    signal.signal(signal.SIGINT, request_stop)
    signal.signal(signal.SIGTERM, request_stop)
    directory = args.out_dir.expanduser().resolve()
    stamp = datetime.now().astimezone().strftime('%Y%m%d_%H%M%S_%f%z')
    safe_iface = args.iface.replace('/', '_')
    path = directory / f'capture_{safe_iface}_{stamp}.pcap'
    try:
        ensure_directory(directory)
        # The capture is private by default, because it contains packet payloads.
        fd = os.open(path, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600)
        with os.fdopen(fd, 'wb', buffering=0) as capture:
            os.fsync(capture.fileno())
            sync_directory(directory)
            print(f'Interface: {args.iface}\nFilter: {expression}\nOutput: {path}\n'
                  f'Target sync interval: {args.sync:g} s\nPress Ctrl+C to stop.', flush=True)
            # tcpdump writes PCAP directly to this open file descriptor; Python
            # does not decode, re-encode or buffer packets in userspace.
            child = subprocess.Popen(cmd, stdout=capture, start_new_session=True)
            last_size = 0
            try:
                while not stopping and child.poll() is None:
                    deadline = time.monotonic() + args.sync
                    size = os.fstat(capture.fileno()).st_size
                    if size != last_size:
                        os.fsync(capture.fileno())
                        last_size = size
                    # Poll for signals while waiting for the next sync deadline.
                    while not stopping and child.poll() is None:
                        remaining = deadline - time.monotonic()
                        if remaining <= 0:
                            break
                        time.sleep(min(remaining, 0.05))
            finally:
                try:
                    stop_capture(child)
                finally:
                    os.fsync(capture.fileno())
            result = child.returncode
            size = os.fstat(capture.fileno()).st_size
            print(f'Saved: {path} ({size:,} bytes)', flush=True)
            if result != 0:
                print(f'tcpdump exited with status {result}; inspect stderr and capture file.', file=sys.stderr)
                return 1
            if size < 24:
                print('No complete PCAP header was saved.', file=sys.stderr)
                return 1
            return 0
    except OSError as exc:
        print(f'Capture error: {exc}', file=sys.stderr)
        return 1


if __name__ == '__main__':
    sys.exit(main())
