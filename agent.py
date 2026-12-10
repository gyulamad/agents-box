#!/usr/bin/env python3
"""agent.py - runs one agent inside the sandbox.  Usage: agent.py <user>

Runs as root. The prompt, gateway key, logs and state live in root-only
directories; only the shell tool's commands are executed as <user>.

  /etc/agents/<user>/{env,prompt.txt,loop}   config (loop = seconds, 0 = run once)
  /etc/agents/<user>/{max_steps,cmd_timeout} optional limits (max_steps 0 = unlimited)
  /var/log/agents/<user>/log.jsonl           full conversation log
  /var/lib/agents/<user>/{result.md,results.log,done,runs}
"""
import json
import os
import pwd
import signal
import subprocess
import sys
import time
import urllib.error
import urllib.parse
import urllib.request
from datetime import datetime, timezone

USER = sys.argv[1]
CONF = f"/etc/agents/{USER}"
LOGD = f"/var/log/agents/{USER}"
STATE = f"/var/lib/agents/{USER}"

GATEWAY_URL = os.environ["GATEWAY_URL"].rstrip("/")
MODEL = os.environ["MODEL"]
API_KEY = os.environ["API_KEY"]
# Defaults; per-agent overrides live in /etc/agents/<user>/{max_steps,cmd_timeout}.
DEFAULT_MAX_STEPS = int(os.environ.get("MAX_STEPS", "40"))      # 0 = unlimited
DEFAULT_CMD_TIMEOUT = int(os.environ.get("CMD_TIMEOUT", "120"))
OUT_LIMIT = 4000

SYSTEM_SUFFIX = (
    "\n\n---\n"
    "You are an autonomous agent running as Linux user '{user}' in a sandbox. "
    "Your home directory is {home}; work there. Use the shell tool to act "
    "(commands are non-interactive and are killed after {timeout}s). "
    "When the task above is complete, call the finish tool with a summary of "
    "the results. Never stop without calling finish.\n"
    "Long-running tasks: a command that runs longer than {timeout}s is killed, so "
    "start it in the background and poll it instead, e.g. "
    "`nohup setsid CMD > ~/task.log 2>&1 < /dev/null &`, then check on it with "
    "`tail ~/task.log` or `pgrep -af CMD` (a `sleep N` between checks must stay "
    "under {timeout}s). Background tasks stop when you stop. "
    "Step limit per run: {steps}.\n"
    "Prefer the search, agent_browser and tor_browser tools over curl/agent-browser in the shell: "
    "they take plain arguments, so no quoting is needed.\n"
    "tor_browser works exactly like agent_browser but every request goes through Tor, "
    "so use it to browse .onion sites (and for anonymous browsing). It is a separate "
    "browser session from agent_browser; close it when done.\n"
    "File tools: use edit_file to replace an exact string with another in a file "
    "(old must match exactly once unless replace_all is true), write_file to create a file "
    "or overwrite it with the given content (parent directories are created), delete_file "
    "to remove a file (or a directory with recursive), and grep_files to search your local "
    "files (regex, line numbers). Prefer them over shell heredocs/sed/rm: no quoting needed.\n"
    "Scripts: use run_script to run python, bash or node code given as plain text "
    "(multi-line is fine, no quoting or heredocs needed). It has the same timeout as shell; "
    "for longer jobs write the script with write_file and start it in the background.\n"
    "Available: curl, git, python3/pip, node/npm, playwright (python), "
    "agent-browser, chromium, tor (SOCKS5 at 127.0.0.1:9050; use "
    "curl --socks5-hostname, torsocks, or Chromium --proxy-server=$TOR_SOCKS "
    "to reach .onion sites).\n"
    "Web search: use the search tool (SearXNG)."
)

BROWSER_ACTIONS = ["open", "snapshot", "click", "fill", "type", "press", "get_text",
                   "scroll", "screenshot", "back", "close"]
SCRIPT_LANGS = ["python", "bash", "node"]
SCRIPT_CMDS = {"python": ["python3", "-c"], "python3": ["python3", "-c"], "py": ["python3", "-c"],
               "bash": ["bash", "-c"], "sh": ["bash", "-c"], "shell": ["bash", "-c"],
               "node": ["node", "-e"], "javascript": ["node", "-e"], "js": ["node", "-e"]}
SEARXNG_URL = os.environ.get("SEARXNG_URL", "http://127.0.0.1:8888")

TOOLS = [
    {"type": "function", "function": {
        "name": "shell",
        "description": "Run a bash command in your home directory. Returns the exit code and output.",
        "parameters": {"type": "object",
                       "properties": {"cmd": {"type": "string", "description": "bash command"}},
                       "required": ["cmd"]}}},
    {"type": "function", "function": {
        "name": "search",
        "description": "Web search (SearXNG). Returns titles, URLs and snippets.",
        "parameters": {"type": "object",
                       "properties": {"query": {"type": "string", "description": "plain search text"}},
                       "required": ["query"]}}},
    {"type": "function", "function": {
        "name": "agent_browser",
        "description": "Drive a headless browser (agent-browser). Typical flow: open a URL, "
                       "snapshot (lists elements as @refs), then click/fill using a @ref, "
                       "get_text to read, close when done.",
        "parameters": {"type": "object",
                       "properties": {
                           "action": {"type": "string", "enum": BROWSER_ACTIONS},
                           "url": {"type": "string", "description": "open: URL to load"},
                           "target": {"type": "string",
                                      "description": "open: URL; click/fill/type/get_text: @ref "
                                                     "(get_text: optional); press: key name; "
                                                     "scroll: up|down; screenshot: file path"},
                           "value": {"type": "string", "description": "fill/type: text to enter"}},
                       "required": ["action"]}}},
    {"type": "function", "function": {
        "name": "tor_browser",
        "description": "Same as agent_browser, but all traffic goes through Tor. Use it to open "
                       ".onion sites. Separate session: open a URL, snapshot, click/fill, "
                       "get_text, close when done. Onion sites can be slow; retry on timeout.",
        "parameters": {"type": "object",
                       "properties": {
                           "action": {"type": "string", "enum": BROWSER_ACTIONS},
                           "url": {"type": "string", "description": "open: URL to load"},
                           "target": {"type": "string",
                                      "description": "open: URL; click/fill/type/get_text: @ref "
                                                     "(get_text: optional); press: key name; "
                                                     "scroll: up|down; screenshot: file path"},
                           "value": {"type": "string", "description": "fill/type: text to enter"}},
                       "required": ["action"]}}},
    {"type": "function", "function": {
        "name": "run_script",
        "description": "Run code directly: python (python3), bash or node. Multi-line code is "
                       "fine, no quoting needed. Runs in your home directory, non-interactive. "
                       "Returns the exit code and output.",
        "parameters": {"type": "object",
                       "properties": {
                           "language": {"type": "string", "enum": SCRIPT_LANGS},
                           "code": {"type": "string", "description": "source code to run"}},
                       "required": ["language", "code"]}}},
    {"type": "function", "function": {
        "name": "edit_file",
        "description": "Replace a string with another in a file. 'old' must match exactly once "
                       "(include surrounding lines to make it unique) unless replace_all is true.",
        "parameters": {"type": "object",
                       "properties": {
                           "path": {"type": "string", "description": "file path (relative to home or absolute)"},
                           "old": {"type": "string", "description": "exact text to replace"},
                           "new": {"type": "string", "description": "replacement text (may be empty)"},
                           "replace_all": {"type": "boolean", "description": "replace every occurrence"}},
                       "required": ["path", "old", "new"]}}},
    {"type": "function", "function": {
        "name": "write_file",
        "description": "Create a file with the given content, or overwrite it if it exists. "
                       "Missing parent directories are created.",
        "parameters": {"type": "object",
                       "properties": {
                           "path": {"type": "string", "description": "file path (relative to home or absolute)"},
                           "content": {"type": "string", "description": "full file content"}},
                       "required": ["path", "content"]}}},
    {"type": "function", "function": {
        "name": "delete_file",
        "description": "Delete a file. A directory is deleted only with recursive=true.",
        "parameters": {"type": "object",
                       "properties": {
                           "path": {"type": "string", "description": "file or directory path"},
                           "recursive": {"type": "boolean", "description": "allow deleting a directory and its contents"}},
                       "required": ["path"]}}},
    {"type": "function", "function": {
        "name": "grep_files",
        "description": "Search local files (grep -rnE). Returns file:line:text matches.",
        "parameters": {"type": "object",
                       "properties": {
                           "pattern": {"type": "string", "description": "regex (or literal if fixed is true)"},
                           "path": {"type": "string", "description": "file or directory, default: home"},
                           "glob": {"type": "string", "description": "only files matching, e.g. *.py"},
                           "ignore_case": {"type": "boolean"},
                           "fixed": {"type": "boolean", "description": "treat pattern as literal text"}},
                       "required": ["pattern"]}}},
    {"type": "function", "function": {
        "name": "finish",
        "description": "Call this when the task defined by your prompt is finished. Ends the run.",
        "parameters": {"type": "object",
                       "properties": {"summary": {"type": "string", "description": "results of the task"}},
                       "required": ["summary"]}}},
]


def now():
    return datetime.now(timezone.utc).isoformat(timespec="seconds")


def read(path, default=""):
    try:
        with open(path) as f:
            return f.read()
    except OSError:
        return default


def log(event, content, run=None):
    rec = {"ts": now(), "run": run, "event": event, "content": content}
    with open(f"{LOGD}/log.jsonl", "a") as f:
        f.write(json.dumps(rec, ensure_ascii=False) + "\n")


def conf_int(name, default, minimum):
    """Integer setting from /etc/agents/<user>/<name>, else the default."""
    try:
        v = int(read(f"{CONF}/{name}", "").strip())
    except ValueError:
        return default
    return v if v >= minimum else default


def loop_seconds():
    try:
        return max(0, int(read(f"{CONF}/loop", "0").strip() or 0))
    except ValueError:
        return 0


BAD_TOOL_CALL_NUDGE = (
    "Your last tool call was rejected because its arguments were not valid JSON. "
    "Retry with a simpler command: short, no nested quotes or backslash escapes. "
    "Split complex work into several small commands."
)


def llm(messages, run):
    headers = {"Content-Type": "application/json", "Authorization": "Bearer " + API_KEY}
    nudged = False
    for attempt in range(5):
        body = json.dumps({"model": MODEL, "messages": messages,
                           "tools": TOOLS, "tool_choice": "auto"}).encode()
        try:
            req = urllib.request.Request(GATEWAY_URL + "/v1/chat/completions", body, headers)
            with urllib.request.urlopen(req, timeout=300) as r:
                return json.load(r)["choices"][0]["message"]
        except Exception as e:  # network, HTTP error, bad JSON
            detail = ""
            bad_tool_call = False
            if isinstance(e, urllib.error.HTTPError):
                raw = e.read()[:2000].decode(errors="replace")
                detail = raw[:500]
                bad_tool_call = e.code == 400 and ("tool_use_failed" in raw or
                                                   "parse tool call" in raw.lower())
            log("error", f"gateway request failed (attempt {attempt + 1}/5): {e} {detail}", run)
            if bad_tool_call:
                # The model produced a malformed tool call: not an outage. Tell it and retry soon.
                if not nudged:
                    messages = messages + [{"role": "user", "content": BAD_TOOL_CALL_NUDGE}]
                    log("nudge", BAD_TOOL_CALL_NUDGE, run)
                    nudged = True
                time.sleep(1)
            else:
                time.sleep(min(60, 5 * 2 ** attempt))
    raise RuntimeError("gateway unavailable")


def run_shell(cmd, timeout):
    return run_argv(["bash", "-c", cmd], timeout)


def run_argv(argv, timeout):
    pw = pwd.getpwnam(USER)
    groups = os.getgrouplist(USER, pw.pw_gid)

    def demote():
        os.setgroups(groups)
        os.setgid(pw.pw_gid)
        os.setuid(pw.pw_uid)

    env = {"HOME": pw.pw_dir, "USER": USER, "LOGNAME": USER, "SHELL": "/bin/bash",
           "LANG": "C.UTF-8",
           "PLAYWRIGHT_BROWSERS_PATH": "/opt/playwright",
           "AGENT_BROWSER_EXECUTABLE_PATH": "/usr/local/bin/chromium",
           "TOR_SOCKS": "socks5h://127.0.0.1:9050",
           "SEARXNG_URL": "http://127.0.0.1:8888", "PATH": "/usr/local/bin:/usr/bin:/bin:/usr/local/sbin:/usr/sbin:/sbin"}
    p = subprocess.Popen(argv, cwd=pw.pw_dir, env=env, preexec_fn=demote,
                         stdin=subprocess.DEVNULL, stdout=subprocess.PIPE,
                         stderr=subprocess.STDOUT, start_new_session=True)
    try:
        out, _ = p.communicate(timeout=timeout)
        note = ""
    except subprocess.TimeoutExpired:
        os.killpg(p.pid, signal.SIGKILL)
        out, _ = p.communicate()
        note = f"\n[killed: timeout after {timeout}s]"
    text = out.decode(errors="replace")
    if len(text) > OUT_LIMIT:
        text = text[:OUT_LIMIT] + f"\n[truncated {len(text) - OUT_LIMIT} chars]"
    return f"exit code: {p.returncode}\n{text}{note}"


def run_search(query, timeout=30, limit=8):
    if not query.strip():
        return "error: empty query"
    url = SEARXNG_URL + "/search?" + urllib.parse.urlencode({"q": query, "format": "json"})
    try:
        with urllib.request.urlopen(url, timeout=timeout) as r:
            results = json.load(r).get("results", [])[:limit]
    except Exception as e:
        return f"error: search failed: {e}"
    if not results:
        return "no results"
    text = "\n\n".join(f"{i}. {x.get('title', '')}\n{x.get('url', '')}\n{(x.get('content') or '')[:300]}"
                       for i, x in enumerate(results, 1))
    return text[:OUT_LIMIT]


def run_browser(args, timeout, tor=False):
    action = str(args.get("action", ""))
    action = {"goto": "open", "navigate": "open", "visit": "open", "text": "get_text",
              "read": "get_text"}.get(action, action)
    target = str(args.get("target") or args.get("url") or "")
    value = str(args.get("value", "") or "")
    if action not in BROWSER_ACTIONS:
        return f"error: unknown action '{action}'; use one of {', '.join(BROWSER_ACTIONS)}"
    if action in ("open", "click", "fill", "type", "press", "screenshot") and not target:
        return f"error: '{action}' needs target"
    if action in ("fill", "type") and not value:
        return f"error: '{action}' needs value"
    argv = {"snapshot": ["snapshot", "-i"],
            "get_text": ["get", "text"] + ([target] if target else []),
            "scroll": ["scroll", target or "down"]}.get(action)
    if argv is None:
        argv = [action] + [x for x in (target, value) if x]
    pre = ["--session", "tor", "--proxy", "socks5://127.0.0.1:9050"] if tor else []
    return run_argv(["agent-browser"] + pre + argv, timeout)


EDIT_SCRIPT = r"""
import os, sys
path, old, new, every = sys.argv[1], sys.argv[2], sys.argv[3], sys.argv[4] == "1"
if not old:
    sys.exit("error: 'old' is empty")
if old == new:
    sys.exit("error: 'old' and 'new' are identical")
try:
    with open(path, newline="") as f:
        text = f.read()
except (OSError, UnicodeDecodeError) as e:
    sys.exit(f"error: cannot read {path}: {e}")
n = text.count(old)
if n == 0:
    sys.exit("error: 'old' not found in file")
if n > 1 and not every:
    sys.exit(f"error: 'old' matches {n} times; add context to make it unique or set replace_all")
tmp = path + ".edit.tmp"
try:
    with open(tmp, "w", newline="") as f:
        f.write(text.replace(old, new))
    os.chmod(tmp, os.stat(path).st_mode & 0o7777)
    os.replace(tmp, path)
except OSError as e:
    sys.exit(f"error: cannot write {path}: {e}")
print(f"ok: replaced {n} occurrence(s) in {path}")
"""


def run_edit(args, timeout):
    path = str(args.get("path", ""))
    if not path:
        return "error: 'path' is required"
    if "old" not in args or "new" not in args:
        return "error: 'old' and 'new' are required"
    every = "1" if args.get("replace_all") in (True, "true", "True", 1) else "0"
    return run_argv(["python3", "-I", "-c", EDIT_SCRIPT, path,
                     str(args["old"]), str(args["new"]), every], timeout)


WRITE_SCRIPT = r"""
import os, sys
path, content = sys.argv[1], sys.argv[2]
if os.path.isdir(path):
    sys.exit(f"error: {path} is a directory")
try:
    d = os.path.dirname(path)
    if d:
        os.makedirs(d, exist_ok=True)
    existed = os.path.exists(path)
    with open(path, "w", newline="") as f:
        f.write(content)
except OSError as e:
    sys.exit(f"error: cannot write {path}: {e}")
print(f"ok: {'overwrote' if existed else 'created'} {path} ({len(content.encode())} bytes)")
"""

DELETE_SCRIPT = r"""
import os, shutil, sys
path, rec = sys.argv[1], sys.argv[2] == "1"
real = os.path.realpath(path)
if real in (os.path.realpath(os.path.expanduser("~")), "/"):
    sys.exit("error: refusing to delete the home or root directory")
try:
    if os.path.islink(path) or os.path.isfile(path):
        os.remove(path)
    elif os.path.isdir(path):
        if not rec:
            sys.exit(f"error: {path} is a directory; set recursive=true to delete it")
        shutil.rmtree(path)
    else:
        sys.exit(f"error: {path} does not exist")
except OSError as e:
    sys.exit(f"error: cannot delete {path}: {e}")
print(f"ok: deleted {path}")
"""


def run_write(args, timeout):
    path = str(args.get("path", ""))
    if not path:
        return "error: 'path' is required"
    if "content" not in args:
        return "error: 'content' is required"
    return run_argv(["python3", "-I", "-c", WRITE_SCRIPT, path, str(args["content"])], timeout)


def run_delete(args, timeout):
    path = str(args.get("path", ""))
    if not path:
        return "error: 'path' is required"
    rec = "1" if args.get("recursive") in (True, "true", "True", 1) else "0"
    return run_argv(["python3", "-I", "-c", DELETE_SCRIPT, path, rec], timeout)


def run_script(args, timeout):
    lang = str(args.get("language", "")).lower()
    code = str(args.get("code", ""))
    if lang not in SCRIPT_CMDS:
        return f"error: unknown language '{lang}'; use one of {', '.join(SCRIPT_LANGS)}"
    if not code.strip():
        return "error: 'code' is required"
    return run_argv(SCRIPT_CMDS[lang] + [code], timeout)


def run_grep(args, timeout):
    pattern = str(args.get("pattern", ""))
    if not pattern:
        return "error: 'pattern' is required"
    argv = ["grep", "-rnI", "--exclude-dir=.git", "--exclude-dir=node_modules",
            "--exclude-dir=.cache", "-m", "100"]
    argv.append("-F" if args.get("fixed") in (True, "true", "True", 1) else "-E")
    if args.get("ignore_case") in (True, "true", "True", 1):
        argv.append("-i")
    if args.get("glob"):
        argv.append("--include=" + str(args["glob"]))
    argv += ["-e", pattern, "--", str(args.get("path") or ".")]
    out = run_argv(argv, timeout)
    if out.startswith("exit code: 1\n"):
        return "no matches"
    return out


def run_once(run):
    """One full run from the main prompt. Returns (status, summary)."""
    prompt = read(f"{CONF}/prompt.txt").strip()
    if not prompt:
        raise RuntimeError("prompt is empty")
    home = pwd.getpwnam(USER).pw_dir
    max_steps = conf_int("max_steps", DEFAULT_MAX_STEPS, 0)      # 0 = unlimited
    cmd_timeout = conf_int("cmd_timeout", DEFAULT_CMD_TIMEOUT, 1)
    system = prompt + SYSTEM_SUFFIX.format(user=USER, home=home, timeout=cmd_timeout,
                                           steps=max_steps or "unlimited")
    messages = [{"role": "system", "content": system},
                {"role": "user", "content": "Start the task now. Call finish when done."}]
    log("system", system, run)

    step = 0
    while not max_steps or step < max_steps:
        step += 1
        msg = llm(messages, run)
        content = msg.get("content") or ""
        calls = msg.get("tool_calls") or []
        entry = {"role": "assistant", "content": content or None}
        if calls:
            entry["tool_calls"] = calls
        messages.append(entry)
        if content:
            log("assistant", content, run)

        if not calls:
            nudge = "No tool call received. Continue with the shell tool, or call finish if the task is done."
            messages.append({"role": "user", "content": nudge})
            log("nudge", nudge, run)
            continue

        for c in calls:
            name = c["function"]["name"]
            try:
                args = json.loads(c["function"].get("arguments") or "{}")
            except ValueError:
                args = {}
            if name == "finish":
                summary = str(args.get("summary", "")).strip() or "(no summary)"
                log("finish", summary, run)
                return "finished", summary
            if name == "shell":
                cmd = str(args.get("cmd", ""))
                log("tool_call", cmd, run)
                result = run_shell(cmd, cmd_timeout)
                log("tool_result", result, run)
            elif name == "search":
                query = str(args.get("query", ""))
                log("tool_call", f"search: {query}", run)
                result = run_search(query)
                log("tool_result", result, run)
            elif name in ("agent_browser", "agent-browser", "browser"):
                log("tool_call", "browser: " + json.dumps(args, ensure_ascii=False), run)
                result = run_browser(args, cmd_timeout)
                log("tool_result", result, run)
            elif name in ("tor_browser", "tor-browser"):
                log("tool_call", "tor_browser: " + json.dumps(args, ensure_ascii=False), run)
                result = run_browser(args, cmd_timeout, tor=True)
                log("tool_result", result, run)
            elif name == "run_script":
                log("tool_call", f"run_script ({args.get('language')}):\n{args.get('code', '')}", run)
                result = run_script(args, cmd_timeout)
                log("tool_result", result, run)
            elif name == "edit_file":
                log("tool_call", "edit_file: " + json.dumps(args, ensure_ascii=False), run)
                result = run_edit(args, cmd_timeout)
                log("tool_result", result, run)
            elif name == "write_file":
                log("tool_call", "write_file: " + json.dumps(args, ensure_ascii=False), run)
                result = run_write(args, cmd_timeout)
                log("tool_result", result, run)
            elif name == "delete_file":
                log("tool_call", "delete_file: " + json.dumps(args, ensure_ascii=False), run)
                result = run_delete(args, cmd_timeout)
                log("tool_result", result, run)
            elif name == "grep_files":
                log("tool_call", "grep_files: " + json.dumps(args, ensure_ascii=False), run)
                result = run_grep(args, cmd_timeout)
                log("tool_result", result, run)
            else:
                result = f"unknown tool: {name}"
                log("error", result, run)
            messages.append({"role": "tool", "tool_call_id": c["id"], "content": result})

    summary = f"(step limit of {max_steps} reached without finish)"
    log("info", summary, run)
    return "max_steps", summary


def save_result(run, status, summary):
    with open(f"{STATE}/result.md", "w") as f:
        f.write(summary + "\n")
    with open(f"{STATE}/results.log", "a") as f:
        f.write(f"=== run {run} | {now()} | {status} ===\n{summary}\n\n")


def main():
    os.umask(0o077)
    os.makedirs(LOGD, mode=0o700, exist_ok=True)
    os.makedirs(STATE, mode=0o700, exist_ok=True)
    done = f"{STATE}/done"
    if os.path.exists(done):
        log("info", "already finished (run once); nothing to do")
        return 0

    run = int(read(f"{STATE}/runs", "0").strip() or 0)
    while True:
        run += 1
        with open(f"{STATE}/runs", "w") as f:
            f.write(str(run))
        log("info", f"run {run} started", run)
        try:
            status, summary = run_once(run)
            save_result(run, status, summary)
        except Exception as e:
            status = "error"
            log("error", f"run failed: {e}", run)

        wait = loop_seconds()
        if wait <= 0:
            if status == "error":
                return 1  # systemd restarts us
            with open(done, "w") as f:
                f.write(now() + "\n")
            log("info", f"run {run} {status}; agent finished", run)
            return 0
        log("info", f"run {run} {status}; next run in {wait}s", run)
        time.sleep(wait)


if __name__ == "__main__":
    sys.exit(main())
