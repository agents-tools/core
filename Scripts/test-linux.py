#!/usr/bin/env python3
"""Run the package tests in the pinned Linux toolchain as the checkout owner."""

import json
import os
from pathlib import Path
import subprocess
import sys


RUN_TESTS = """\
cfg=$1
test_home=$(mktemp -d)
trap 'rm -rf "$test_home"' 0
trap 'exit 1' HUP INT TERM
for key in $(env | sed -n 's/^\\(XDG_[A-Za-z0-9_]*\\)=.*/\\1/p'); do
  unset "$key"
done
unset CODEX_HOME CLAUDE_CONFIG_DIR SWT_EXPERIMENTAL_MAXIMUM_PARALLELIZATION_WIDTH
unset AGENTS_TEST_LIFECYCLE_TLS AGENTS_TEST_HOSTED_TLS AGENTS_PUBLICATION_MATRIX
export HOME="$test_home"
swift build --build-tests -c "$cfg" --jobs 2 -Xswiftc -enable-testing &&
  swift test --skip-build -c "$cfg" -Xswiftc -enable-testing
"""


def main(image):
    root = Path(__file__).resolve().parents[1]
    config = json.loads((root / ".github/swift-package.json").read_text())
    if os.getuid() == 0:
        raise SystemExit("Run Linux validation as a regular user for filesystem permission tests.")

    dockerfile = root / ".github/ci/linux-tests.Dockerfile"
    test_image = subprocess.check_output(
        [
            "docker", "build", "--quiet", "--file", str(dockerfile),
            "--build-arg", f"SWIFT_IMAGE={image}",
            "--build-arg", f"TEST_UID={os.getuid()}",
            "--build-arg", f"TEST_GID={os.getgid()}",
            str(dockerfile.parent),
        ],
        text=True,
    ).strip()
    for configuration in config["test_configurations"]:
        subprocess.run(
            [
                "docker", "run", "--rm", "--init", "--volume", f"{root}:/workspace",
                "-e", "GIT_CONFIG_NOSYSTEM=1", "-e", "GIT_CONFIG_GLOBAL=/dev/null",
                test_image, "sh", "-ec", RUN_TESTS, "sh", configuration,
            ],
            check=True,
        )


if __name__ == "__main__":
    main(sys.argv[1])
