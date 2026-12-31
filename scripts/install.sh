#!/usr/bin/env bash
set -euo pipefail

# Monolithic Agent Knowledge Store installer (Interactive & Non-interactive / CI)
# Convention matches Monolith-INC/codex-workflows-plugin:
#   Interactive:     bash <(curl -fsSL https://github.com/Monolith-INC/monolithic-agent-knowledge-store/releases/latest/download/install.sh)
#   Non-interactive: curl -fsSL https://github.com/Monolith-INC/monolithic-agent-knowledge-store/releases/latest/download/install.sh | bash -s -- --dest /abs/path

REPO="Monolith-INC/monolithic-agent-knowledge-store"
DEST=""
TARGET="all-agents"
STORE_ROOT="Project_Knowledge"
LANGUAGE="en"
LOCAL_ONLY="false"
UNINSTALL="false"
HOOKS_ONLY="false"
LAUNCHER=""
VERSION="${MAKS_VERSION:-latest}"
RELEASE_ZIP="${MAKS_RELEASE_ZIP:-}"
PYTHON_BIN="${MAKS_PYTHON:-}"

ALL_SKILLS=(
  setup-project-knowledge
  discover-project-knowledge
  query-project-knowledge
  refresh-project-knowledge
  ingest-docs
  publish-docs
)

usage() {
  cat <<'EOF'
Usage: install.sh [options]

Options:
  --dest <path>         Target project directory (non-interactive when supplied)
  --target <host>       claude | cursor | codex | all-agents (default: all-agents)
  --root <rel-path>     Visible store folder inside project (default: Project_Knowledge)
  --language <lang>     Documentation language for guide & glossary (default: en)
  --local-only          Keep store local via .gitignore instead of Git tracking
  --uninstall           Remove installed plugin copy, host skill links, and MAKS hooks from --dest
  --hooks-only          Manage only hooks; combine with --uninstall to remove them
  --launcher <path>     Absolute project-local MAKS launcher path for hooks
  -h, --help            Show this help

Environment variables:
  MAKS_VERSION          Pin release tag (e.g. v0.4.0); defaults to latest
  MAKS_RELEASE_ZIP      Install offline from a local release .zip archive
  MAKS_PYTHON           Explicit Python 3.12+ executable path
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --dest) DEST="$2"; shift 2 ;;
    --target) TARGET="$2"; shift 2 ;;
    --root) STORE_ROOT="$2"; shift 2 ;;
    --language) LANGUAGE="$2"; shift 2 ;;
    --local-only) LOCAL_ONLY="true"; shift ;;
    --uninstall) UNINSTALL="true"; shift ;;
    --hooks-only) HOOKS_ONLY="true"; shift ;;
    --launcher) LAUNCHER="$2"; shift 2 ;;
    -h|--help) usage; exit 0 ;;
    *) echo "Unknown option: $1" >&2; usage >&2; exit 2 ;;
  esac
done

if [[ -n "$LAUNCHER" && "$HOOKS_ONLY" != "true" ]]; then
  echo "Error: --launcher requires --hooks-only." >&2
  exit 2
fi

find_python312() {
  if [[ -n "$PYTHON_BIN" ]]; then
    echo "$PYTHON_BIN"
    return 0
  fi
  for candidate in python3.12 python3.13 python3 python; do
    if command -v "$candidate" >/dev/null 2>&1; then
      if "$candidate" -c 'import sys; raise SystemExit(0 if sys.version_info >= (3, 12) else 1)' 2>/dev/null; then
        command -v "$candidate"
        return 0
      fi
    fi
  done
  return 1
}

if [[ -z "$DEST" ]]; then
  if [[ -t 0 ]]; then
    read -r -p "Target project directory [${PWD}]: " input_dest
    DEST="${input_dest:-$PWD}"
    read -r -p "Agent host target (claude|cursor|codex|all-agents) [${TARGET}]: " input_target
    TARGET="${input_target:-$TARGET}"
    read -r -p "Visible store directory [${STORE_ROOT}]: " input_root
    STORE_ROOT="${input_root:-$STORE_ROOT}"
    read -r -p "Documentation language [${LANGUAGE}]: " input_lang
    LANGUAGE="${input_lang:-$LANGUAGE}"
  else
    echo "Error: --dest <path> is required in non-interactive / CI mode." >&2
    exit 2
  fi
fi

mkdir -p "$DEST"
DEST="$(cd "$DEST" && pwd)"
INSTALL_DIR="${DEST}/.monolithic-agent-knowledge-store"

wire_targets() {
  case "$TARGET" in
    claude) echo ".claude/skills" ;;
    cursor) echo ".cursor/skills" ;;
    codex) echo ".codex/skills" ;;
    all-agents) echo ".claude/skills .cursor/skills .codex/skills .agents/skills" ;;
    *) echo "Invalid --target: $TARGET" >&2; exit 2 ;;
  esac
}

manage_hooks() {
  local mode="$1"
  local py_exec="$2"
  "$py_exec" - "$mode" "$DEST" "$TARGET" "$LAUNCHER" "$HOOKS_ONLY" <<'PYEOF'
import copy, json, math, os, shlex, stat, sys, tempfile, tomllib
from pathlib import Path

mode, dest_str, target, launcher, hooks_only = sys.argv[1:]
dest = Path(dest_str)
marker = ".monolithic-agent-knowledge-store/bin/maks"
launcher_path = Path(launcher) if launcher else dest / marker
cmd_bin = shlex.quote(str(launcher_path))

def is_maks_entry(entry: object) -> bool:
    if not isinstance(entry, dict):
        return False
    try:
        parts = shlex.split(entry.get("command", ""))
    except (ValueError, TypeError):
        return False
    return (len(parts) >= 2 and (parts[0] == str(launcher_path) or (not launcher and (parts[0] == marker or parts[0].endswith("/" + marker))))
            and parts[1:] in (["orient"], ["inject"], ["gate"], ["gate", "--action", "shell"], ["session-end"], ["observe-query", "--launcher", str(launcher_path)]))

def filter_entry(entry: dict) -> dict | None:
    if "hooks" not in entry:
        return None if is_maks_entry(entry) else entry
    remaining = [hook for hook in entry["hooks"] if not is_maks_entry(hook)]
    return {**entry, "hooks": remaining} if remaining or not entry["hooks"] else None

def check_config_path(path: Path) -> None:
    for candidate in (path.parent, path):
        try:
            info = candidate.lstat()
        except FileNotFoundError:
            continue
        expected = stat.S_ISDIR(info.st_mode) if candidate == path.parent else stat.S_ISREG(info.st_mode)
        if not expected:
            raise ValueError(f"Config path must be a real directory or regular file: {candidate}")

def unique_object(pairs: list) -> dict:
    result = {}
    for key, value in pairs:
        if key in result:
            raise ValueError(f"Duplicate JSON key: {key}")
        result[key] = value
    return result

def invalid_constant(value: str) -> None:
    raise ValueError(f"Invalid JSON number: {value}")

def finite_float(value: str) -> float:
    number = float(value)
    if not math.isfinite(number):
        raise ValueError(f"Invalid JSON number: {value}")
    return number

def load_json(path: Path) -> dict:
    check_config_path(path)
    if not path.exists() and not path.is_symlink():
        return {}
    try:
        data = json.loads(path.read_text(encoding="utf-8"), object_pairs_hook=unique_object, parse_constant=invalid_constant, parse_float=finite_float)
    except (OSError, UnicodeError, ValueError) as error:
        raise ValueError(f"Cannot read valid JSON from {path}: {error}") from error
    if not isinstance(data, dict) or not isinstance(data.get("hooks", {}), dict):
        raise ValueError(f"Expected an object with an optional hooks object in {path}")
    for event, groups in data.get("hooks", {}).items():
        if not isinstance(groups, list) or any(not isinstance(group, dict) for group in groups):
            raise ValueError(f"Expected an array of hook objects for {event} in {path}")
        for group in groups:
            if "matcher" in group and not isinstance(group["matcher"], str):
                raise ValueError(f"Expected a string matcher for {event} in {path}")
            if "hooks" in group:
                leaves = group["hooks"]
                if not isinstance(leaves, list) or any(not isinstance(hook, dict) or not isinstance(hook.get("type"), str) or ("command" in hook and not isinstance(hook["command"], str)) or (hook.get("type") == "command" and not isinstance(hook.get("command"), str)) or (hook.get("type") in ("prompt", "agent") and not isinstance(hook.get("prompt"), str)) for hook in leaves):
                    raise ValueError(f"Expected valid hook objects for {event} in {path}")
            elif not isinstance(group.get("command"), str):
                raise ValueError(f"Expected a hook group or command for {event} in {path}")
    return data

def save_json(path: Path, data: dict) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    with tempfile.NamedTemporaryFile(mode="w", encoding="utf-8", newline="\n", dir=path.parent, delete=False) as output:
        tmp = Path(output.name)
        try:
            json.dump(data, output, indent=2)
            output.write("\n")
            if path.exists():
                os.chmod(tmp, path.stat().st_mode & 0o777)
        except BaseException:
            tmp.unlink(missing_ok=True)
            raise
    try:
        tmp.replace(path)
    finally:
        tmp.unlink(missing_ok=True)

def claude_like_events(include_stop: bool, include_observer: bool = False) -> dict:
    events = {
        "SessionStart": {"matcher": "", "hooks": [{"type": "command", "command": f"{cmd_bin} orient"}]},
        "UserPromptSubmit": {"matcher": "", "hooks": [{"type": "command", "command": f"{cmd_bin} inject"}]},
        "PreToolUse": {"matcher": "Read|Edit|Write|MultiEdit|apply_patch|Bash|Grep|Glob", "hooks": [{"type": "command", "command": f"{cmd_bin} gate"}]},
    }
    if include_observer:
        events["PostToolUse"] = {"matcher": "^Bash$", "hooks": [{"type": "command", "command": f"{cmd_bin} observe-query --launcher {cmd_bin}"}]}
    if include_stop:
        events["Stop"] = {"matcher": "", "hooks": [{"type": "command", "command": f"{cmd_bin} session-end"}]}
    return events

def update_claude_like(path: Path, include_stop: bool, include_observer: bool = False) -> None:
    data = load_json(path)
    original = copy.deepcopy(data)
    hooks = data.get("hooks") if isinstance(data.get("hooks"), dict) else {}
    for ev, spec in claude_like_events(include_stop, include_observer).items():
        entries = hooks.get(ev, [])
        current = []
        inserted = False
        for entry in entries:
            group = filter_entry(entry)
            if group is not None:
                current.append(group)
            elif mode == "install" and not inserted:
                current.append(spec)
                inserted = True
        if mode == "install" and not inserted:
            current.append(spec)
        if current:
            hooks[ev] = current
        elif ev in hooks:
            del hooks[ev]
    if hooks:
        data["hooks"] = hooks
    elif "hooks" in data:
        del data["hooks"]
    if not mode.startswith("check") and (mode == "install" or path.is_file()) and data != original:
        save_json(path, data)

def update_inline_codex(path: Path, include_stop: bool) -> None:
    # Append/remove only our exact recorded block. The TOML parser validates that
    # the resulting document differs semantically only by the intended groups.
    # Unmarked, edited, duplicated or unsupported inline structures are preserved.
    check_config_path(path)
    original = path.read_bytes()
    try:
        text = original.decode("utf-8")
        parsed = tomllib.loads(text)
    except (ValueError, UnicodeError) as error:
        raise ValueError(f"Cannot read valid TOML from {path}: {error}") from error
    hooks = parsed.get("hooks")
    if not isinstance(hooks, dict) or any(
        not isinstance(groups, list) or any(not isinstance(group, dict) or not isinstance(group.get("hooks", []), list) or any(not isinstance(item, dict) for item in group.get("hooks", [])) for group in groups)
        for groups in hooks.values()
    ):
        raise ValueError(f"Invalid inline hooks in {path}; preserve and reconcile")
    events = claude_like_events(include_stop, include_observer=True)
    legacy_events = claude_like_events(include_stop)
    quote = lambda value: json.dumps(value, ensure_ascii=False)
    begin = "\n# BEGIN MAKS managed hooks\n"
    end = "# END MAKS managed hooks\n"
    make_block = lambda selected: begin + "".join(
        f"[[hooks.{event}]]\nmatcher = {quote(spec['matcher'])}\n[[hooks.{event}.hooks]]\ntype = \"command\"\ncommand = {quote(spec['hooks'][0]['command'])}\n"
        for event, spec in selected.items()
    ) + end
    block = make_block(events)
    legacy_block = make_block(legacy_events)
    marker_present = "BEGIN MAKS managed hooks" in text or "END MAKS managed hooks" in text
    marked = (text.count(block) == 1 or text.count(legacy_block) == 1) and text.count("BEGIN MAKS managed hooks") == 1 and text.count("END MAKS managed hooks") == 1
    recorded = legacy_events if marked and text.count(legacy_block) == 1 else events
    recorded_block = make_block(recorded)
    owned = [(event, group) for event, entries in hooks.items() for group in entries
             if is_maks_entry(group) or any(is_maks_entry(item) for item in group.get("hooks", []))]
    expected_owned = [(event, spec) for event, spec in recorded.items()]
    if (marker_present and not marked) or (marked and (len(owned) != len(expected_owned) or any(owned.count(item) != 1 for item in expected_owned))) or (not marked and owned):
        raise ValueError(f"Unproven or edited MAKS inline hook in {path}; preserve and reconcile")
    installing = mode in ("install", "check-install")
    if installing and marked and recorded == events or not installing and not marked:
        return
    expected = copy.deepcopy(parsed)
    desired = expected["hooks"]
    if marked:
        for event, spec in recorded.items():
            desired[event].remove(spec)
            if not desired[event]:
                del desired[event]
    if installing:
        for event, spec in events.items():
            desired.setdefault(event, []).append(spec)
        candidate = text.replace(recorded_block, block, 1) if marked else text + block
    else:
        candidate = text.replace(recorded_block, "", 1)
    try:
        parsed_candidate = tomllib.loads(candidate)
        # When the final managed group is removed, an empty hook registry and
        # an omitted hook table are equivalent; no other setting may change.
        if not installing and not expected.get("hooks", {}) and not parsed_candidate.get("hooks", {}):
            expected = {key: value for key, value in expected.items() if key != "hooks"}
            parsed_candidate = {key: value for key, value in parsed_candidate.items() if key != "hooks"}
        if parsed_candidate != expected:
            raise ValueError("unrelated TOML values would change")
    except ValueError as error:
        raise ValueError(f"Cannot edit inline hooks losslessly in {path}: {error}") from error
    if mode.startswith("check"):
        return
    with tempfile.NamedTemporaryFile(dir=path.parent, delete=False) as output:
        tmp = Path(output.name)
        output.write(candidate.encode("utf-8"))
    try:
        os.chmod(tmp, path.stat().st_mode & 0o777)
        if path.read_bytes() != original:
            raise ValueError(f"Configuration changed while planning {path}")
        tmp.replace(path)
    finally:
        tmp.unlink(missing_ok=True)

def update_cursor(path: Path) -> None:
    data = load_json(path)
    original = copy.deepcopy(data)
    hooks = data.get("hooks") if isinstance(data.get("hooks"), dict) else {}
    events = {
        "beforeSubmitPrompt": {"command": f"{cmd_bin} inject"},
        "beforeShellExecution": {"command": f"{cmd_bin} gate --action shell"},
        "stop": {"command": f"{cmd_bin} session-end"},
    }
    for ev, spec in events.items():
        entries = hooks.get(ev, [])
        current = []
        inserted = False
        for entry in entries:
            group = filter_entry(entry)
            if group is not None:
                current.append(group)
            elif mode == "install" and not inserted:
                current.append(spec)
                inserted = True
        if mode == "install" and not inserted:
            current.append(spec)
        if current:
            hooks[ev] = current
        elif ev in hooks:
            del hooks[ev]
    if mode == "install":
        data.setdefault("version", 1)
    if hooks:
        data["hooks"] = hooks
    elif "hooks" in data:
        del data["hooks"]
    if not mode.startswith("check") and (mode == "install" or path.is_file()) and data != original:
        save_json(path, data)

try:
    if not launcher_path.is_absolute() or not launcher_path.resolve().is_relative_to(dest.resolve()):
        raise ValueError("--launcher must be an absolute path inside the target project")
    if hooks_only == "true" and mode in ("install", "check-install") and (not launcher_path.is_file() or not os.access(launcher_path, os.X_OK)):
        raise ValueError(f"MAKS launcher is missing or not executable: {launcher_path}")
    if target not in ("claude", "codex", "cursor", "all-agents"):
        raise ValueError(f"Invalid --target: {target}")
    paths = []
    codex_inline = False
    if target in ("claude", "all-agents"):
        paths.append(dest / ".claude" / "settings.local.json")
    if target in ("codex", "all-agents"):
        paths.append(dest / ".codex" / "hooks.json")
        toml_path = dest / ".codex" / "config.toml"
        check_config_path(toml_path)
        if toml_path.exists():
            try:
                with toml_path.open("rb") as source:
                    toml = tomllib.load(source)
            except (OSError, ValueError) as error:
                raise ValueError(f"Cannot read valid TOML from {toml_path}: {error}") from error
            if "hooks" in toml:
                if paths[-1].exists() or paths[-1].is_symlink():
                    raise ValueError(f"{toml_path} competes with {paths[-1]}; reconcile before managing MAKS hooks")
                if hooks_only != "true":
                    raise ValueError(f"{toml_path} contains inline hooks; use --hooks-only with a project-local launcher")
                codex_inline = True
                paths.pop()
                # Validate the lossless inline edit before any target is written.
                if mode.startswith("check"):
                    update_inline_codex(toml_path, include_stop=True)
    if target in ("cursor", "all-agents"):
        paths.append(dest / ".cursor" / "hooks.json")
    # Validate every target before the first write.
    for path in paths:
        load_json(path)
    if target in ("claude", "all-agents"):
        update_claude_like(dest / ".claude" / "settings.local.json", include_stop=True)
    if target in ("codex", "all-agents"):
        if codex_inline:
            if not mode.startswith("check"):
                update_inline_codex(toml_path, include_stop=True)
        else:
            update_claude_like(dest / ".codex" / "hooks.json", include_stop=hooks_only == "true", include_observer=True)
    if target in ("cursor", "all-agents"):
        update_cursor(dest / ".cursor" / "hooks.json")
except (OSError, UnicodeError, ValueError) as error:
    print(f"Error: {error}", file=sys.stderr)
    sys.exit(1)
PYEOF
}

PY="$(find_python312)" || {
  echo "Error: Python 3.12+ is required. Install Python 3.12+ or set MAKS_PYTHON." >&2
  exit 1
}

if [[ "$UNINSTALL" == "true" ]]; then
  manage_hooks check-uninstall "$PY"
  if [[ "$HOOKS_ONLY" == "true" ]]; then
    manage_hooks uninstall "$PY"
    echo "Removed MAKS hooks from ${DEST} (target=${TARGET})."
    exit 0
  fi
  for skill_root in $(wire_targets); do
    for skill in "${ALL_SKILLS[@]}"; do
      rm -rf "${DEST}/${skill_root}/${skill}"
    done
  done
  manage_hooks uninstall "$PY"
  rm -rf "$INSTALL_DIR"
  echo "Uninstalled monolithic-agent-knowledge-store from ${DEST} (project knowledge data preserved)."
  exit 0
fi

manage_hooks check-install "$PY"
if [[ "$HOOKS_ONLY" == "true" ]]; then
  manage_hooks install "$PY"
  echo "Installed MAKS hooks into ${DEST} (target=${TARGET}). Review and trust hooks in the host if required."
  exit 0
fi

TMP_DIR="$(mktemp -d)"
trap 'rm -rf "$TMP_DIR"' EXIT

ZIP_PATH="$RELEASE_ZIP"
if [[ -z "$ZIP_PATH" ]]; then
  ZIP_PATH="${TMP_DIR}/release.zip"
  if [[ "$VERSION" == "latest" ]]; then
    URL="https://github.com/${REPO}/releases/latest/download/monolithic-agent-knowledge-store.zip"
  else
    URL="https://github.com/${REPO}/releases/download/${VERSION}/monolithic-agent-knowledge-store-${VERSION#v}.zip"
  fi
  curl -fsSL "$URL" -o "$ZIP_PATH"
fi

rm -rf "$INSTALL_DIR"
mkdir -p "$INSTALL_DIR"
"$PY" - "$ZIP_PATH" "$INSTALL_DIR" <<'PYEOF'
import sys, zipfile
from pathlib import Path
src, dst = Path(sys.argv[1]), Path(sys.argv[2])
with zipfile.ZipFile(src) as zf:
    zf.extractall(dst)
PYEOF

# Create pinned Python 3.12+ launcher so skills & hooks work even when default `python3` is <3.12
mkdir -p "${INSTALL_DIR}/bin"
cat > "${INSTALL_DIR}/bin/maks" <<EOF
#!/usr/bin/env bash
exec "${PY}" "${INSTALL_DIR}/scripts/query.py" "\$@"
EOF
chmod +x "${INSTALL_DIR}/bin/maks"

for skill_root in $(wire_targets); do
  mkdir -p "${DEST}/${skill_root}"
  for skill_dir in "${INSTALL_DIR}"/skills/*; do
    [[ -d "$skill_dir" ]] || continue
    skill_name="$(basename "$skill_dir")"
    rm -rf "${DEST}/${skill_root}/${skill_name}"
    cp -R "$skill_dir" "${DEST}/${skill_root}/${skill_name}"
    if [[ -f "${DEST}/${skill_root}/${skill_name}/SKILL.md" ]]; then
      "$PY" - "${DEST}/${skill_root}/${skill_name}/SKILL.md" <<'PYEOF'
import sys
from pathlib import Path
p = Path(sys.argv[1])
text = p.read_text(encoding="utf-8")
for old in ("python3.12 <plugin-root>/scripts/query.py", "python3.12 scripts/query.py", "<plugin-root>/scripts/query.py", "scripts/query.py"):
    text = text.replace(old, ".monolithic-agent-knowledge-store/bin/maks")
p.write_text(text, encoding="utf-8", newline="\n")
PYEOF
    fi
  done
done

manage_hooks install "$PY"

if [[ -f "${DEST}/.git/HEAD" ]]; then
  EXCLUDE_FILE="${DEST}/.git/info/exclude"
  mkdir -p "$(dirname "$EXCLUDE_FILE")"
  grep -qxF "/.monolithic-agent-knowledge-store/" "$EXCLUDE_FILE" 2>/dev/null || echo "/.monolithic-agent-knowledge-store/" >> "$EXCLUDE_FILE"
fi

SETUP_ARGS=(setup --project "$DEST" --root "$STORE_ROOT" --language "$LANGUAGE")
if [[ "$LOCAL_ONLY" == "true" ]]; then
  SETUP_ARGS+=(--local-only)
fi

"$PY" "${INSTALL_DIR}/scripts/query.py" "${SETUP_ARGS[@]}"
echo "Installed monolithic-agent-knowledge-store into ${DEST} (target=${TARGET})."
echo "  Runtime & launcher: .monolithic-agent-knowledge-store/bin/maks (Python: ${PY})"
echo "  Knowledge store:    ${STORE_ROOT}/ (locator: project-knowledge.json)"
echo "  Host skills & hooks wired for: ${TARGET}. Restart your agent session to reload."
