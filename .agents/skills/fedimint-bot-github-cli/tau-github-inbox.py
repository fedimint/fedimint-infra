"""Local write-ahead record for checked notification marks. Never calls GitHub."""

import argparse
import json
import os
import re
import sqlite3
import sys
import time
from pathlib import Path


def prepare(db):
    record = json.load(sys.stdin)
    if any(
        type(record[k]) is not int or record[k] <= 0
        for k in ("repository_id", "thread_id")
    ):
        sys.exit("expected positive numeric repository and thread IDs")
    if not re.fullmatch(r"github-triage:[0-9a-f]{64}", record["version"]):
        sys.exit("invalid version")
    evidence = record["evidence"]
    for key in ("updated_at", "last_read_at", "subject_kind", "subject_number"):
        if key not in evidence:
            sys.exit(f"missing evidence: {key}")
    if not evidence["updated_at"] or not evidence["subject_number"]:
        sys.exit("missing recovery locator or time")
    if record.get("schema") == "github_unread_triage_v1":
        if (
            record["coverage"] not in ("complete", "incomplete")
            or not record["reason"]["kind"]
        ):
            sys.exit("missing triage disposition evidence")
    elif not record.get("activities") or not all(
        re.fullmatch(r"github-activity:[0-9a-f]{64}", item)
        for item in record["activities"]
    ):
        sys.exit("expected all ordinary activity IDs")
    elif len(record.get("native", [])) != len(record["activities"]) or not all(
        event["kind"]
        and event["timestamp"]
        and all(type(event[k]) is int and event[k] > 0 for k in ("id", "actor_id"))
        for event in record["native"]
    ):
        sys.exit("expected matching native activity records")
    elif not re.fullmatch("[0-9a-f]{64}", record.get("ordinary_fingerprint", "")):
        sys.exit("missing ordinary group fingerprint")
    if not record["disposition"].strip():
        sys.exit("missing disposition")
    payload = json.dumps(record, sort_keys=True)
    if (
        "notification_id" in payload
        or "github-disposition:" in payload
        or "github-notification:" in payload
    ):
        sys.exit("omit mark credentials")
    # Even an identical retry must not hide a lost result from an earlier attempt.
    return db.execute(
        "INSERT INTO attempts(record, turn) VALUES (?, ?)", (payload, time.time_ns())
    ).lastrowid


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("root", type=Path)
    commands = parser.add_subparsers(required=True, dest="command")
    commands.add_parser("prepare", help="read one sanitized record from stdin")
    commands.add_parser("pending").add_argument("--after", type=int, default=0)
    commands.add_parser("next", help="rotate one pending recovery to the back")
    commands.add_parser("history").add_argument("version")
    for name in ("confirmed", "reconciled", "exchanged"):
        commands.add_parser(name).add_argument("attempt", type=int)
    args = parser.parse_args()

    os.umask(0o077)
    db = sqlite3.connect(args.root / ".github-inbox.sqlite3")
    db.execute("""CREATE TABLE IF NOT EXISTS attempts (
        id INTEGER PRIMARY KEY, created TEXT DEFAULT CURRENT_TIMESTAMP,
        record TEXT NOT NULL, outcome TEXT, turn INTEGER NOT NULL
    )""")
    with db:
        if args.command == "pending":
            where, param = "outcome IS NULL AND id > ? ORDER BY id LIMIT 20", args.after
        elif args.command == "next":
            # Rotate before attempting a read so an interruption cannot starve
            # all subsequent recoveries behind one expensive or unavailable PR.
            row = db.execute(
                '''UPDATE attempts SET turn = ? WHERE id = (
                    SELECT id FROM attempts WHERE outcome IS NULL ORDER BY turn, id LIMIT 1
                ) RETURNING id''',
                (time.time_ns(),),
            ).fetchone()
            if row is None:
                return
            where, param = "id = ?", row[0]
        elif args.command == "history":
            where, param = (
                "json_extract(record, '$.version') = ? ORDER BY id DESC",
                args.version,
            )
        else:
            where = "id = ?"
            if args.command == "prepare":
                param = prepare(db)
            else:
                param = args.attempt
                changed = db.execute(
                    "UPDATE attempts SET outcome = ? WHERE id = ? AND outcome IS NULL",
                    (args.command, param),
                )
                if not changed.rowcount:
                    sys.exit("no such pending attempt")
    # Read back after commit so the coordinator can check the exact stored scope.
    rows = db.execute(
        "SELECT id, created, record, outcome FROM attempts WHERE " + where, (param,)
    )
    for attempt, created, payload, outcome in rows:
        print(
            json.dumps(
                dict(
                    attempt=attempt,
                    created=created,
                    record=json.loads(payload),
                    outcome=outcome,
                )
            )
        )


if __name__ == "__main__":
    main()
