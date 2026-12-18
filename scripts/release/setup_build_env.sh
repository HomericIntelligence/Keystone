#!/usr/bin/env bash
# Prepare the Ubuntu x86-64 hosted runner for Keystone's containerised build.
# Mirrors the essential steps of .github/actions/install-build-deps/action.yml
# without requiring the composite action (the shared Proteus workflow runs
# repository-provided shell setup commands).
set -euo pipefail

sudo apt-get update
sudo apt-get install -y \
  build-essential \
  cmake \
  ninja-build \
  clang-18 \
  clang++-18 \
  clang-format-18 \
  libc++-18-dev \
  libc++abi-18-dev \
  podman \
  podman-compose \
  rpm \
  unzip

python3 -m pip install --user conan
"${HOME}/.local/bin/conan" profile detect --force

sudo update-alternatives --install /usr/bin/clang clang /usr/bin/clang-18 100
sudo update-alternatives --install /usr/bin/clang++ clang++ /usr/bin/clang++-18 100
sudo update-alternatives --install /usr/bin/clang-format clang-format /usr/bin/clang-format-18 100
sudo update-alternatives --install /usr/bin/cc cc /usr/bin/clang-18 100
sudo update-alternatives --install /usr/bin/c++ c++ /usr/bin/clang++-18 100

systemctl --user start podman.socket
export BUILD_UID="$(id -u)"
export BUILD_GID="$(id -g)"
export GIT_COMMIT="${GITHUB_SHA:-local}"
{
  echo "DOCKER_HOST=unix:///run/user/${BUILD_UID}/podman/podman.sock"
  echo "GIT_COMMIT=${GIT_COMMIT}"
  echo "BUILD_UID=${BUILD_UID}"
  echo "BUILD_GID=${BUILD_GID}"
} >> "$GITHUB_ENV"

export DOCKER_HOST="unix:///run/user/${BUILD_UID}/podman/podman.sock"
chmod -R a+rwX .

rm -f /tmp/keystone-dev-image.tar
DOCKER_HOST="$DOCKER_HOST" podman-compose build dev
DOCKER_HOST="$DOCKER_HOST" podman-compose up -d dev

for attempt in $(seq 1 15); do
  if DOCKER_HOST="$DOCKER_HOST" podman-compose exec -T dev true 2>/dev/null; then
    echo "Keystone dev container ready after ${attempt} attempt(s)"
    break
  fi
  echo "Waiting for Keystone dev container (attempt ${attempt}/15)"
  sleep 2
done

if ! DOCKER_HOST="$DOCKER_HOST" podman-compose exec -T dev true >/dev/null 2>&1; then
  echo "Keystone dev container failed to become ready" >&2
  DOCKER_HOST="$DOCKER_HOST" podman-compose logs dev >&2
  exit 1
fi

# The bind mount masks build/conan-deps baked into the image, so install the
# Conan toolchain and test dependencies into the mounted workspace first.
DOCKER_HOST="$DOCKER_HOST" make deps
