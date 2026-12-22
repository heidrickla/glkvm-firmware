#!/usr/bin/env python3
"""rfb-banner.py <ip> - print the VNC server's version banner, or nothing and exit 1."""
import socket
import sys

try:
    with socket.create_connection((sys.argv[1], 5900), 6) as s:
        s.settimeout(6)
        banner = s.recv(11).decode("ascii", "replace")
except OSError:
    banner = ""
print(banner)
sys.exit(0 if banner.startswith("RFB") else 1)
