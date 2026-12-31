"""Record successful native retrieval from a trusted host's completed tool event.

The worker stays read-only. The host hook, not a worker-supplied receipt, records
only a successful native query whose direct observation could not be written.
"""
from __future__ import annotations

import errno
import json
import re
import shlex
from pathlib import Path
from typing import Any

from . import Ok, Result
from .agent_hooks import record_observed_query

DEFERRED = {"status": "deferred", "reason": "scratch-unwritable"}


def observe_result(project: Path, session: str, result: Result[dict[str, Any]], *, command: str, **fields: Any) -> Result[dict[str, Any]]:
    """Keep native successful reads useful when only session scratch is read-only."""
    if not isinstance(result, Ok):
        return result
    try:
        record_observed_query(project, session, command=command, **fields)
    except OSError as error:
        if error.errno not in {errno.EACCES, errno.ENOENT, errno.EPERM, errno.EROFS} and not isinstance(error, FileNotFoundError):
            raise
        return Ok({**result.value, "query_observation": DEFERRED})
    return result


def observed_argv(command: str, cwd: Path, launcher: Path) -> list[str] | None:
    """Recognize one directly executed, configured launcher; never interpret shell code."""
    if not isinstance(command, str) or any(x in command for x in ("\n", "\r", "`", "$", "\\\n")):
        return None
    try:
        lexer = shlex.shlex(command, posix=True, punctuation_chars=";&|<>()")
        lexer.whitespace_split = True
        lexer.commenters = ""
        argv = list(lexer)
        if not argv or any(re.fullmatch(r"[;&|<>()]+", token) for token in argv):
            return None
        # Node is the configured launcher interpreter in UPF; standalone uses
        # the same direct executable contract without an interpreter prefix.
        offset = 1 if Path(argv[0]).name in {"node", "node.exe"} else 0
        if len(argv) <= offset + 1 or (cwd / argv[offset]).resolve() != launcher.resolve():
            return None
        return argv[offset + 1:] if argv[offset + 1] in {"find", "fetch"} else None
    except (ValueError, OSError):
        return None


def deferred_response(response: Any) -> dict[str, Any] | None:
    """Read the native JSON result, never a failed or ambiguous shell response."""
    if isinstance(response, dict):
        if response.get("is_error") or response.get("success") is False or response.get("error") or response.get("error_message"):
            return None
        if any(isinstance(response.get(k), int) and response[k] != 0 for k in ("exit_code", "returncode")):
            return None
        if response.get("ok") is True:
            candidate = response
        else:
            return deferred_response(response.get("stdout", response.get("output", response.get("text"))))
    elif isinstance(response, str):
        # Codex may wrap stdout in model-facing execution metadata. Require a
        # complete JSON document and reject explicit nonzero process status.
        if any(int(x) != 0 for x in re.findall(r"(?im)^(?:Process exited with code|Exit code:)\s*(-?\d+)\b", response)):
            return None
        try:
            offset = next(m.start() for m in re.finditer(r"(?m)^\s*\{", response))
            candidate = json.loads(response[offset:])
        except (StopIteration, ValueError):
            return None
    else:
        return None
    return candidate if isinstance(candidate, dict) and candidate.get("ok") is True and candidate.get("query_observation") == DEFERRED else None
