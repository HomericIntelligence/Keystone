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

runtime_debs=("$build_dir"/*-Runtime.deb)
if [ "${#runtime_debs[@]}" -eq 0 ]; then
  echo "missing runtime DEB under $build_dir" >&2
  exit 1
fi
runtime_deb="${runtime_debs[0]}"
runtime_package=$(dpkg-deb --field "$runtime_deb" Package)
if [ "$runtime_package" != "keystone-runtime" ]; then
  echo "runtime DEB package name is '$runtime_package', expected keystone-runtime" >&2
  exit 1
fi
contents=$(dpkg-deb --contents "$runtime_deb")
grep -Eq 'libkeystone[^/]*\.so' <<< "$contents" || {
  echo "runtime DEB does not contain libkeystone shared library: $runtime_deb" >&2
  exit 1
}
sudo dpkg --install "$runtime_deb"
dpkg --status "$runtime_package" >/dev/null
installed_files=$(dpkg --listfiles "$runtime_package")
grep -Eq 'libkeystone[^/]*\.so' <<< "$installed_files" || {
  echo "installed runtime package does not own libkeystone" >&2
  exit 1
}

echo "OK: verified ${#debs[@]} DEB, ${#rpms[@]} RPM, ${#tars[@]} TGZ, ${#zips[@]} ZIP package(s)"
