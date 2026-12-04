#!/bin/sh
# usage: curl -fsSL https://github.com/codingfisch/niftiview-app/releases/latest/download/install.sh | sh
# a release asset (release.yml): the latest viewer (or NIFTIVIEW_VERSION=v0.1.0), checked against
# SHA256SUMS, runs `niftiview-gui --install` (src/native/install.zig)
set -eu
repo=codingfisch/niftiview-app

case "$(uname -s)" in
  Linux) ;;
  *) echo "install.sh is for Linux; on Windows run:" \
       "irm https://github.com/$repo/releases/latest/download/install.ps1 | iex" >&2
     exit 1 ;;
esac
case "$(uname -m)" in
  x86_64 | amd64) arch=x86_64 ;;
  aarch64 | arm64) arch=aarch64 ;;
  *) echo "no NiftiView build for $(uname -m)" >&2; exit 1 ;;
esac
if [ -n "${NIFTIVIEW_VERSION:-}" ]; then
  base=https://github.com/$repo/releases/download/$NIFTIVIEW_VERSION
else
  base=https://github.com/$repo/releases/latest/download
fi
name=niftiview-gui-linux-$arch

tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
echo "downloading NiftiView ($name)"
curl -fSL --progress-bar "$base/$name" -o "$tmp/$name"
curl -fsSL "$base/SHA256SUMS" -o "$tmp/SHA256SUMS"
(cd "$tmp" && grep "  $name\$" SHA256SUMS | sha256sum -c --quiet) ||
  { echo "checksum of $name does not match SHA256SUMS" >&2; exit 1; }
chmod +x "$tmp/$name"
"$tmp/$name" --install
