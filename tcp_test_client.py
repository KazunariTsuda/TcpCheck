#!/usr/bin/env python3
"""TCP test client: receive newline-delimited messages and echo them to the server."""
import argparse
import datetime
import ipaddress
import math
import socket
import time


def stamp():
    return datetime.datetime.now().astimezone().isoformat(sep=' ', timespec='milliseconds')


def log(message):
    print(f'{stamp()} {message}', flush=True)


def positive(value):
    value = float(value)
    if not math.isfinite(value) or value <= 0:
        raise argparse.ArgumentTypeError('must be a finite positive number')
    return value


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('host', type=lambda s: str(ipaddress.IPv4Address(s)), help='Windows server IPv4 address')
    parser.add_argument('--port', type=int, default=5000)
    parser.add_argument('--bind', type=lambda s: str(ipaddress.IPv4Address(s)), help='Pi eth0 IPv4 address (optional)')
    parser.add_argument('--timeout', type=positive, default=5.0, help='connect/receive/send timeout in seconds')
    parser.add_argument('--retry', type=positive, default=2.0, help='reconnect interval in seconds')
    parser.add_argument('--nagle', action='store_true', help='enable Nagle algorithm (default: TCP_NODELAY)')
    args = parser.parse_args()
    if not 1 <= args.port <= 65535:
        parser.error('--port must be between 1 and 65535')
    log(f'TARGET {args.host}:{args.port}; NoDelay={not args.nagle}; Ctrl+C to stop')
    try:
        while True:
            try:
                with socket.socket(socket.AF_INET, socket.SOCK_STREAM) as sock:
                    sock.settimeout(args.timeout)
                    sock.setsockopt(socket.IPPROTO_TCP, socket.TCP_NODELAY, int(not args.nagle))
                    if args.bind:
                        sock.bind((args.bind, 0))
                    log('CONNECTING')
                    sock.connect((args.host, args.port))
                    log(f'CONNECTED local={sock.getsockname()} peer={sock.getpeername()}')
                    with sock.makefile('rb') as reader:
                        while True:
                            line = reader.readline(131072)
                            if not line:
                                raise ConnectionError('server closed connection')
                            if not line.endswith(b'\n'):
                                raise ValueError('incomplete or oversized message')
                            seq = line.split(b' ', 1)[0].decode('ascii', errors='replace')
                            log(f'RX {seq} bytes={len(line)}')
                            sock.sendall(line)
                            log(f'TX {seq} echo bytes={len(line)}')
            except (OSError, ValueError) as exc:
                log(f'DISCONNECTED {type(exc).__name__}: {exc}; retry in {args.retry:g}s')
                time.sleep(args.retry)
    except KeyboardInterrupt:
        log('STOPPED')
    return 0


if __name__ == '__main__':
    raise SystemExit(main())
