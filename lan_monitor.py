#!/usr/bin/env python3
"""Display mirrored Ethernet traffic with tcpdump on Raspberry Pi OS."""
import argparse
import ipaddress
import shutil
import socket
import subprocess
import sys


def parse_ip(value):
    try:
        return str(ipaddress.ip_address(value))
    except ValueError as exc:
        raise argparse.ArgumentTypeError(str(exc)) from exc


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('-i', '--iface', required=True, help='USB-LAN interface name')
    parser.add_argument('--ip', nargs='+', type=parse_ip, help='One or more IP addresses (default: all)')
    parser.add_argument('--src-only', action='store_true', help='Only packets FROM the specified IPs')
    parser.add_argument('--hex', action='store_true', help='Also display packet bytes in hex/ASCII')
    args = parser.parse_args()
    if args.src_only and not args.ip:
        parser.error('--src-only requires --ip')
    try:
        socket.if_nametoindex(args.iface)
    except OSError:
        parser.error(f'Interface not found: {args.iface}')
    tcpdump = shutil.which('tcpdump')
    if not tcpdump:
        parser.error('tcpdump not found; install with sudo apt install tcpdump')
    cmd = [tcpdump, '-i', args.iface, '-Q', 'in', '-nn', '-tttt', '-S', '-vv', '-l',
           '-s', '0', '-B', '4096', '--immediate-mode']
    if args.hex:
        cmd.append('-X')
    if args.ip:
        kind = 'src host' if args.src_only else 'host'
        cmd.append('(' + ' or '.join(f'{kind} {ip}' for ip in args.ip) + ')')
    print(f'Monitoring {args.iface}; filter: {cmd[-1] if args.ip else "all"}', flush=True)
    print('Press Ctrl+C to stop.', flush=True)
    try:
        with subprocess.Popen(cmd) as child:
            try:
                return child.wait()
            except KeyboardInterrupt:
                # The terminal also sends SIGINT to tcpdump.
                try:
                    child.wait(timeout=5)
                except subprocess.TimeoutExpired:
                    child.terminate()
                    try:
                        child.wait(timeout=2)
                    except subprocess.TimeoutExpired:
                        child.kill()
                        child.wait()
                return 0
    except OSError as exc:
        print(f'Error: {exc}', file=sys.stderr)
        return 1


if __name__ == '__main__':
    sys.exit(main())
