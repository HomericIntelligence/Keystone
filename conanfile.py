from conan import ConanFile
from conan.tools.cmake import CMakeToolchain, CMakeDeps


class KeystoneConan(ConanFile):
    name = "keystone"
    version = "0.1.2"  # x-release-please-version
    settings = "os", "compiler", "build_type", "arch"

    def requirements(self) -> None:
        self.requires("spdlog/1.12.0")
        self.requires("concurrentqueue/1.0.4")
        self.requires("cnats/3.12.0")

    def build_requirements(self) -> None:
        self.test_requires("gtest/1.14.0")
        self.test_requires("benchmark/1.8.3")

    def generate(self) -> None:
        CMakeDeps(self).generate()
        CMakeToolchain(self).generate()
