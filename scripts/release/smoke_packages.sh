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
development_debs=("$build_dir"/*-Development.deb)
if [ "${#runtime_debs[@]}" -eq 0 ] || [ "${#development_debs[@]}" -eq 0 ]; then
  echo "missing runtime or development DEB under $build_dir" >&2
  exit 1
fi
runtime_deb="${runtime_debs[0]}"
development_deb="${development_debs[0]}"
runtime_package=$(dpkg-deb --field "$runtime_deb" Package)
development_package=$(dpkg-deb --field "$development_deb" Package)
if [ "$runtime_package" != "keystone-runtime" ]; then
  echo "runtime DEB package name is '$runtime_package', expected keystone-runtime" >&2
  exit 1
fi
runtime_contents=$(dpkg-deb --contents "$runtime_deb")
for expected in keystone-server keystone-fleet-gateway; do
  grep -Eq "(^|/)${expected}$" <<< "$runtime_contents" || {
    echo "runtime DEB is missing ${expected}: $runtime_deb" >&2
    exit 1
  }
done
grep -Eq 'libnats[^/]*\.so' <<< "$runtime_contents" || {
  echo "runtime DEB does not contain libnats shared library: $runtime_deb" >&2
  exit 1
}
if [ "$development_package" != "keystone-development" ]; then
  echo "development DEB package name is '$development_package', expected keystone-development" >&2
  exit 1
fi
development_contents=$(dpkg-deb --contents "$development_deb")
grep -Eq '\.a$' <<< "$development_contents" || {
  echo "development DEB has no static library archives: $development_deb" >&2
  exit 1
}
grep -Eq 'include/keystone/' <<< "$development_contents" || {
  echo "development DEB has no Keystone headers: $development_deb" >&2
  exit 1
}
sudo apt-get install -y "$(realpath "$runtime_deb")" "$(realpath "$development_deb")"
dpkg --status "$runtime_package" >/dev/null
dpkg --status "$development_package" >/dev/null
runtime_files=$(dpkg --listfiles "$runtime_package")
for expected in keystone-server keystone-fleet-gateway; do
  grep -Eq "(^|/)${expected}$" <<< "$runtime_files" || {
    echo "installed runtime package does not own ${expected}" >&2
    exit 1
  }
done
grep -Eq 'libnats[^/]*\.so' <<< "$runtime_files" || {
  echo "installed runtime package does not own libnats" >&2
  exit 1
}
installed_files=$(dpkg --listfiles "$development_package")
grep -Eq '\.a$' <<< "$installed_files" || {
  echo "installed development package does not own static libraries" >&2
  exit 1
}
grep -Eq 'include/keystone/' <<< "$installed_files" || {
  echo "installed development package does not own Keystone headers" >&2
  exit 1
}

echo "OK: verified ${#debs[@]} DEB, ${#rpms[@]} RPM, ${#tars[@]} TGZ, ${#zips[@]} ZIP package(s)"
