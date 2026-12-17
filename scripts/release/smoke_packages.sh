#!/usr/bin/env bash
# Verify every CPack package produced by the Linux x86-64 build and install
# the runtime DEB into the clean hosted runner.
set -euo pipefail

build_dir="build/x86.release"
shopt -s nullglob
debs=("$build_dir"/*.deb)
rpms=("$build_dir"/*.rpm)
tars=("$build_dir"/*.tar.gz)
zips=("$build_dir"/*.zip)

for kind in debs rpms tars zips; do
  eval "count=\${#${kind}[@]}"
  if [ "$count" -eq 0 ]; then
    echo "missing CPack artifacts of type: $kind" >&2
    exit 1
  fi
done

for package in "${debs[@]}"; do
  dpkg-deb --info "$package" >/dev/null
done
for package in "${rpms[@]}"; do
  rpm -qip "$package" >/dev/null
done
for package in "${tars[@]}"; do
  tar -tzf "$package" >/dev/null
done
for package in "${zips[@]}"; do
  unzip -tqq "$package" >/dev/null
done

runtime_deb=$(ls "$build_dir"/keystone-runtime_*.deb | head -n 1)
contents=$(dpkg-deb --contents "$runtime_deb")
printf '%s\n' "$contents" | grep -Eq 'libkeystone[^/]*\.so' || {
  echo "runtime DEB does not contain libkeystone shared library: $runtime_deb" >&2
  exit 1
}
sudo dpkg --install "$runtime_deb"
dpkg --status keystone-runtime >/dev/null
dpkg --listfiles keystone-runtime | grep -Eq 'libkeystone[^/]*\.so' || {
  echo "installed runtime package does not own libkeystone" >&2
  exit 1
}

echo "OK: verified ${#debs[@]} DEB, ${#rpms[@]} RPM, ${#tars[@]} TGZ, ${#zips[@]} ZIP package(s)"
