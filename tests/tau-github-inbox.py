"""Exercise crash recovery through independent helper invocations."""

import json
import subprocess
import sys
import tempfile


def inbox(*args, record=None, fail=False):
    result = subprocess.run(
        [sys.executable, sys.argv[1], root, *map(str, args)],
        input=json.dumps(record),
        text=True,
        capture_output=True,
    )
    assert (result.returncode != 0) == fail, result
    return [json.loads(line) for line in result.stdout.splitlines()]


with tempfile.TemporaryDirectory() as root:
    base = {
        "repository_id": 369010411,
        "thread_id": 42,
        "version": "github-triage:" + "a" * 64,
        "evidence": {
            "subject_kind": "PullRequest",
            "subject_number": 9411,
            "last_read_at": None,
            "updated_at": "2026-12-30T19:21:53Z",
            "latest_kind": "review",
            "latest_id": 2**53 + 1,
        },
    }
    admitted = dict(
        base,
        activities=["github-activity:" + "b" * 64],
        ordinary_fingerprint="f" * 64,
        native=[
            dict(
                kind="reviewed",
                id=2**53 + 1,
                timestamp="2026-12-30T19:21:53Z",
                actor_id=7,
            )
        ],
        disposition="root/abcd",
    )
    gap = dict(
        base,
        schema="github_unread_triage_v1",
        coverage="incomplete",
        reason={"kind": "latest_comment_unverified"},
        disposition="root/abcd; recovery root/efgh",
    )
    inbox("prepare", record=dict(gap, notification_id="secret"), fail=True)
    inbox("prepare", record=dict(admitted, activities=[]), fail=True)
    inbox("prepare", record=dict(admitted, native=[]), fail=True)
    inbox("prepare", record=dict(admitted, ordinary_fingerprint=""), fail=True)
    (first,) = inbox("prepare", record=admitted)
    assert first["record"] == admitted and first["outcome"] is None
    (second,) = inbox("prepare", record=gap)
    assert inbox("pending") == [first, second]
    assert inbox("pending", "--after", first["attempt"]) == [second]
    assert inbox("next") == [first]
    assert inbox("next") == [second]
    assert inbox("next") == [first]
    inbox("confirmed", second["attempt"])
    assert inbox("pending") == [first]
    inbox("reconciled", first["attempt"])
    inbox("confirmed", first["attempt"], fail=True)
    assert not inbox("pending")
    assert not inbox("next")
    assert inbox("history", base["version"]) == [
        dict(second, outcome="confirmed"),
        dict(first, outcome="reconciled"),
    ]
    (exchange,) = inbox("prepare", record=admitted)
    inbox("exchanged", exchange["attempt"])
    assert not inbox("pending")
    assert inbox("history", base["version"])[0] == dict(exchange, outcome="exchanged")
