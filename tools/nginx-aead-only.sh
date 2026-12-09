#!/bin/sh
# Restrict TLS 1.2 to the vendor's existing ephemeral AES-GCM suites.
# nginx's ssl_ciphers does not select TLS 1.3 suites.
set -eu

[ "$#" -eq 1 ] || { echo "usage: $0 <ssl.conf>" >&2; exit 2; }
if ! awk '$1 == "ssl_ciphers" { count++; if (index($0, ";")) complete++ }
          END { exit !(count == 1 && complete == 1) }' "$1"; then
    echo "expected one standalone ssl_ciphers directive in $1" >&2
    exit 1
fi
sed -i 's/^\([[:space:]]*\)ssl_ciphers[[:space:]][^;]*;/\1ssl_ciphers "EECDH+AESGCM:EDH+AESGCM";/' "$1"
