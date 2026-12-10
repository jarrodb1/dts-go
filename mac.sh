#!/bin/bash
# DTS Go kit for Mac - one-line installer. In Terminal:  /bin/bash -c "$(curl -fsSL https://go.diligenttech.net/mac.sh)"
# Downloads DTS-GoKit-Mac.tar.gz from https://go.diligenttech.net, checks its SHA-256, unpacks it to /Library/DTS/GoKit/Mac
# and opens the Go menu (asks for this Mac's administrator password). Built 2026-12-09. Holds no secrets.
set -e
WANT='c1a7e2bb4bd367dd8ef20144c381f4d1263d1866336982017b529805dbf0e052'
TMP="$(mktemp -d)"
echo 'Downloading the DTS Go kit for Mac...'
/usr/bin/curl -fsSL -o "$TMP/kit.tar.gz" 'https://go.diligenttech.net/DTS-GoKit-Mac.tar.gz'
HAVE="$(/usr/bin/shasum -a 256 "$TMP/kit.tar.gz" | /usr/bin/awk '{print $1}')"
if [ "$HAVE" != "$WANT" ]; then rm -rf "$TMP"; echo "Download check failed (SHA-256 $HAVE, expected $WANT) - nothing was run."; exit 1; fi
echo 'Checked. Your Mac password is needed (administrator).'
sudo /bin/mkdir -p /Library/DTS/GoKit
sudo /bin/rm -rf /Library/DTS/GoKit/Mac
sudo /usr/bin/tar -xzf "$TMP/kit.tar.gz" -C /Library/DTS/GoKit
sudo /usr/sbin/chown -R root:wheel /Library/DTS/GoKit/Mac
rm -rf "$TMP"
exec sudo /bin/bash /Library/DTS/GoKit/Mac/go.sh