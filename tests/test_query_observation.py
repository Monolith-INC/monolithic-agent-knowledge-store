"""The read-only query result is observed by the trusted host, not the worker."""
from __future__ import annotations
import errno
import json
import shlex
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

SCRIPTS = Path(__file__).resolve().parents[1] / "scripts"
sys.path.insert(0, str(SCRIPTS))
from maks import Ok
from maks.query_observation import observe_result, DEFERRED
from tests.test_agent_hooks import run_cli


class QueryObservationTest(unittest.TestCase):
    def test_host_observes_exact_deferred_read_without_disabling_gate(self):
        with tempfile.TemporaryDirectory() as tmp:
            project = Path(tmp) / "app"
            project.mkdir()
            run_cli("setup", "--project", str(project))
            run_cli("curate", "--project", str(project), "--session", "setup", "--unit", "rules/deploy", "--fact-id", "deploy.target", "--title", "Deploy rules", "--tier", "4", "--type", "rules", "--area", "ops", "--owner", "store", "--direction", "derived", "--origin", "discovery", "--source", "README.md", "--event", "init", "--text", "Deploy in Cloud Run.", "--if-version", "new")
            launcher = project / ".upf-tools/bin/maks"
            launcher.parent.mkdir(parents=True)
            launcher.write_text("#!/bin/sh\nexit 0\n")
            launcher.chmod(0o755)
            for session, command, result, field in [
                ("worker-find", "find", {"query": "Cloud Run", "hits": [{"unit_id": "rules/deploy"}]}, {"terms": "Cloud Run"}),
                ("worker-fetch", "fetch", {"id": "rules/deploy", "content": "Deploy in Cloud Run."}, {"unit_id": "rules/deploy"}),
            ]:
                with self.subTest(command=command):
                    run_cli("orient", "--project", str(project), "--session", session)
                    with patch("maks.query_observation.record_observed_query", side_effect=OSError(errno.EROFS, "read-only scratch")):
                        output = observe_result(project, session, Ok(result), command=command, hit_count=1, **field)
                    self.assertEqual(output.value["query_observation"], DEFERRED)
                    gate = lambda sid: run_cli("gate", "--project", str(project), "--session", sid, "--action", "read", "--target", "README.md")
                    self.assertEqual(gate(session)[1]["decision"], "block")
                    invocation = shlex.join(["node", str(launcher), command, "--project", str(project), "--session", session, next(iter(field.values()))])
                    payload = {"hook_event_name":"PostToolUse", "tool_name":"Bash", "tool_input":{"command":invocation}, "tool_response":"Chunk ID: demo\nProcess exited with code 0\nOutput:\n" + json.dumps({"ok": True, **output.value}), "session_id":session,"cwd":str(project)}
                    def hook(value):
                        p = subprocess.run([sys.executable, str(SCRIPTS / "query.py"), "observe-query", "--launcher", str(launcher)], input=json.dumps(value), text=True, capture_output=True)
                        self.assertEqual(p.returncode, 0, p.stderr)
                    for invalid in [
                        {**payload, "hook_event_name":"PreToolUse"},
                        {**payload, "tool_response":payload["tool_response"].replace("code 0", "code 1")},
                        {**payload, "tool_input":{"command":"echo " + invocation}},
                        {**payload, "tool_input":{"command":invocation + " ; echo ok"}},
                        {**payload, "session_id":"wrong-session"},
                        {**payload, "tool_response":json.dumps({"ok":True, **result})},
                    ]:
                        hook(invalid)
                        self.assertEqual(gate(session)[1]["decision"], "block")
                    hook(payload)
                    self.assertEqual(gate(session)[1]["decision"], "allow")
                    self.assertEqual(gate("unrelated-session")[1]["decision"], "block")

    def test_normal_success_is_unchanged_and_unexpected_errors_propagate(self):
        project=Path.cwd()
        with patch("maks.query_observation.record_observed_query") as record:
            result=observe_result(project,"w",Ok({"query":"q","hits":[]}),command="find",terms="q",hit_count=0)
            self.assertEqual(result.value,{"query":"q","hits":[]})
            record.assert_called_once()
        with patch("maks.query_observation.record_observed_query",side_effect=OSError(errno.EIO,"disk I/O")):
            with self.assertRaises(OSError):
                observe_result(project,"w",Ok({}),command="find")
