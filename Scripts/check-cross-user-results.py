#!/usr/bin/env python3
"""Fail closed unless the six real cross-user XCTest cases each passed once."""
import collections
import pathlib
import re
import sys


SUITE = "PostCLITests.PostDaemonCrossUserTests"
EXPECTED = {
    "testFreshGroupDirectoryAccessMatrix",
    "testPrecreatedGroupDirectoryAccessMatrix",
    "testRestrictiveUmaskAccessMatrix",
    "testGroupUnsetAccessMatrix",
    "testCrossUserStartupNegativeCases",
    "testCrossUserClientReplacementCases",
}


# Serial SwiftPM does not generate XCTest xUnit output. Inspect XCTest's
# anchored case events instead, requiring both a start and a pass for each case.
EVENT = re.compile(
    r"^Test Case '(?:PostCLITests\.)?PostDaemonCrossUserTests\.(test\w+)' "
    r"(started|passed|failed|skipped)(?:[ .]|$)", re.MULTILINE)


def check_results(log):
    events = collections.Counter(EVENT.findall(log))
    errors = []
    for name in sorted(EXPECTED):
        for status in ("started", "passed"):
            if events[name, status] != 1:
                errors.append(f"{name}: expected one {status} event, found {events[name, status]}")
    for (name, status), count in events.items():
        if name not in EXPECTED or status not in ("started", "passed"):
            errors.append(f"unexpected result: {name} {status} ({count})")
    if errors:
        raise ValueError("\n".join(errors))
    return [f"- {name}: passed" for name in sorted(EXPECTED)]


if __name__ == "__main__":
    try:
        print("\n".join(check_results(pathlib.Path(sys.argv[1]).read_text())))
    except (OSError, ValueError) as error:
        sys.exit(f"Cross-user acceptance evidence rejected: {error}")
