"""Check the deployed notifier's protocol and generated config without live credentials.

Run only in the network-isolated Nix build sandbox. Stop at startup readiness;
this does not assert GitHub connectivity or exercise live notification delivery.
"""

import json
import signal
import subprocess
import sys

import cbor2


def timeout(_signum, _frame):
    raise TimeoutError("notifier startup did not finish")


signal.signal(signal.SIGALRM, timeout)
signal.alarm(30)

# Match the locked Tau harness and GitHub extension protocol versions. A
# compatible extension may use an older minor of the same wire major.
harness_protocol = {"major": 30, "minor": 3}
notifier_protocol = {"major": 30, "minor": 0}

with open(sys.argv[2], encoding="utf-8") as source:
    harness = json.load(source)
config = harness["extensions"]["github-notifications"]["config"]

assert "filtered_unread_expiry_seconds" not in config
assert config["triage_enabled"] is True
assert config["target"] == "canonical_main"
assert config["diagnostic_triage"] is True
assert {route["repository"]: route["repository_id"] for route in config["diagnostic_repositories"]} == {
    "fedimint/fedimint": 369010411,
    "fedimint/fedimint-sdk": 852387793,
    "fedimint/fedimint-infra": 790854003,
    "fedimint/fedimint-observer": 779649850,
    "fedimint/fedimint.org": 515093199,
}
assert len(config["diagnostic_repositories"]) == len(config["repositories"])
assert {route["repository"] for route in config["diagnostic_repositories"]} == set(config["repositories"])
profile = harness["profiles"]["fedimint-coordinator"]
assert profile["timers"]["github-unread-diagnostics"] == {
    "delay_seconds": 600,
    "interval_seconds": 600,
    "replace": False,
    "message": "Record unresolved GitHub notification diagnostics.",
}
inbox_tools = {"github_mark_read", "github_next_diagnostic", "github_next_triage"}
assert inbox_tools.issubset(profile["tool_policy"]["canonical_main_only"])
for name in inbox_tools:
    assert [
        (group, role)
        for group, group_config in harness["agents"]["role_groups"].items()
        for role, role_config in group_config.get("roles", {}).items()
        if name in role_config.get("enable_tools", [])
    ] == [("coordinator", "coordinator")]

with subprocess.Popen(
    [sys.argv[1]], stdin=subprocess.PIPE, stdout=subprocess.PIPE, bufsize=0
) as process:
    try:
        decoder = cbor2.CBORDecoder(process.stdout)
        hello = decoder.decode()
        assert hello["message"] == "hello", hello
        assert hello["payload"]["protocol_version"] == notifier_protocol, hello
        cbor2.dump(
            {
                "message": "configure",
                "payload": {
                    "instance_name": "github-notifications",
                    "harness_protocol_version": harness_protocol,
                    "config": config,
                    "secrets": {
                        config["token_secret"]: "offline-test-token",
                        config["identity_key_secret"]: "01" * 32,
                    },
                },
            },
            process.stdin,
        )
        process.stdin.flush()
        tools = {}
        for _ in range(32):
            message = decoder.decode()
            assert message["message"] != "config_error", message
            if message["message"] == "emit":
                event = message["payload"]["event"]
                if event["event"] == "tool.registration_declared":
                    tool = event["payload"]["tool"]
                    name = tool.get("model_visible_name")
                    if name in inbox_tools:
                        assert name not in tools, message
                        tools[name] = tool
            if message["message"] == "ready":
                break
        else:
            raise AssertionError("notifier did not declare readiness")
        assert set(tools) == inbox_tools
        mark_read = tools["github_mark_read"]
        assert mark_read["enabled_by_default"] is False, mark_read
        assert mark_read["parameters"] == {
            "type": "object",
            "properties": {"notification_id": {"type": "string"}},
            "required": ["notification_id"],
            "additionalProperties": False,
        }, mark_read
        triage = tools["github_next_triage"]
        assert triage["enabled_by_default"] is False, triage
        assert triage["parameters"] == {
            "type": "object",
            "properties": {"repository_id": {"type": "integer", "minimum": 1}},
            "required": ["repository_id"],
            "additionalProperties": False,
        }, triage
        diagnostic = tools["github_next_diagnostic"]
        assert diagnostic["enabled_by_default"] is False, diagnostic
        assert diagnostic["parameters"] == {
            "type": "object",
            "properties": {
                "repository_id": {"type": "integer", "minimum": 1},
                "pressure": {"type": "boolean", "enum": [True]},
            },
            "required": ["repository_id"],
            "additionalProperties": False,
        }, diagnostic
    finally:
        process.kill()
        process.wait()
        signal.alarm(0)
