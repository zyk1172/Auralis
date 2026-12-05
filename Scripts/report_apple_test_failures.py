# SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
"""Surface failed Apple tests even when the runner's log archive is unavailable."""

import re
import sys
from pathlib import Path


FAILURE = re.compile(
    r"XCTAssert\w* failed|Test Case .+ failed \(|recorded an issue at|"
    r"xcodebuild: error:|Timed out waiting for AX loaded notification|"
    r"Failed to initialize for UI testing|Failure collecting diagnostics from simulator"
)
PROGRESS = re.compile(r"Test Case .+ started\.|Test .+ started\.|Executed [0-9]+ tests?")
SWIFT_TEST_EVENT = re.compile(r"^[◇✔✘↷] Test (?!case )(.+?) (started\.|(?:passed|failed) after |skipped)")


def main(paths: list[str]) -> None:
    # The simulator can retry after infrastructure failures. Report its latest attempt.
    log = next((path for path in map(Path, reversed(paths)) if path.is_file()), None)
    if log is None:
        return

    lines = log.read_text(encoding="utf-8", errors="replace").splitlines()
    details = [line for line in lines if FAILURE.search(line)]
    if not details:
        unfinished = {}
        started = completed = 0
        for line in lines:
            if event := SWIFT_TEST_EVENT.search(line):
                name, status = event.groups()
                if status == "started.":
                    unfinished[name] = line
                    started += 1
                else:
                    unfinished.pop(name, None)
                    completed += 1
        if started:
            print(f"::notice title=Apple test log::Swift Testing: {started} tests started, {completed} finished.")
        details = list(unfinished.values()) or [line for line in lines if PROGRESS.search(line)]

    for line in details[-8:]:
        message = line.strip()[:800].replace("%", "%25")
        print(f"::notice title=Apple test log::{message}")


if __name__ == "__main__":
    main(sys.argv[1:])
