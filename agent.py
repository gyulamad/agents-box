#!/usr/bin/env python3
"""agent.py - runs one agent inside the sandbox.  Usage: agent.py <user>

Runs as root. The prompt, gateway key, logs and state live in root-only
directories; only the shell tool's commands are executed as <user>.

  /etc/agents/<user>/{env,prompt.txt,loop}   config (loop = seconds, 0 = run once)
  /etc/agents/<user>/{max_steps,cmd_timeout} optional limits (max_steps 0 = unlimited)
  /etc/agents/<user>/context_limit           optional history size limit in characters
  /var/log/agents/<user>/stream.jsonl        live feed of the API stream (tokens, tool calls, results)
  /etc/agents/<user>/plugins                 context plugins, "<name> on|off" per line (self-healing)
  /var/log/agents/<user>/log.jsonl           full conversation log
  /var/lib/agents/<user>/{result.md,results.log,done,runs,notes.md}
  /var/lib/agents/<user>/{inbox/,replies/,chat.jsonl}  operator messages (sandbox.sh)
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
DEFAULT_CONTEXT_LIMIT = int(os.environ.get("CONTEXT_LIMIT", "32000"))  # history chars, ~4 per token
KEEP_RESULTS = 3        # newest tool results that are trimmed last
STUB_CHARS = 200        # what is left of a trimmed result
NOTES_LIMIT = 4000
REPEAT_LIMIT = 3
CHAT_RETRY = 60         # seconds to wait if a message could not be answered
STREAM_LIMIT = 5_000_000  # stream.jsonl is emptied when it grows past this many bytes
CHAT_HISTORY = 5        # past exchanges shown in the system prompt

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
    "Web search: use the search tool (SearXNG).\n"
    "To read a web page, use fetch_url first (tor=true for .onion); use a browser only if "
    "the page needs JavaScript or interaction.\n"
    "To read files, use read_file (line numbers, paged) rather than cat; use list_files to "
    "see what exists.\n"
    "Old tool results are trimmed from your history to save space; run the call again if "
    "you need one.\n"
    "Memory: you forget everything between runs. Use remember to save short facts that a "
    "later run needs (progress, what failed, where things are); recall shows them.\n"
    "The operator may send you messages. Answer them with the reply_message tool; "
    "plain text is not delivered.\n"
    "The last message of every request is live status from plugins (e.g. [inbox], [datetime]). "
    "It always shows the current state and is not kept in the history."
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
        "name": "read_file",
        "description": "Read a text file with line numbers. Long files are returned in pages; "
                       "the last line says where to continue.",
        "parameters": {"type": "object",
                       "properties": {
                           "path": {"type": "string", "description": "file path (relative to home or absolute)"},
                           "start": {"type": "integer", "description": "first line, default 1"},
                           "end": {"type": "integer", "description": "last line (inclusive), default: end of file"}},
                       "required": ["path"]}}},
    {"type": "function", "function": {
        "name": "list_files",
        "description": "List a directory, or with glob, search it recursively for matching names.",
        "parameters": {"type": "object",
                       "properties": {
                           "path": {"type": "string", "description": "directory, default: home"},
                           "glob": {"type": "string", "description": "name pattern, e.g. *.py"}},
                       "required": []}}},
    {"type": "function", "function": {
        "name": "fetch_url",
        "description": "HTTP GET a page and return it as readable text. No JavaScript. "
                       "Long pages are returned in pages; continue with start.",
        "parameters": {"type": "object",
                       "properties": {
                           "url": {"type": "string", "description": "http(s) URL"},
                           "tor": {"type": "boolean", "description": "go through Tor (needed for .onion)"},
                           "start": {"type": "integer", "description": "character offset, default 0"}},
                       "required": ["url"]}}},
    {"type": "function", "function": {
        "name": "remember",
        "description": "Save a short note that you will see in future runs.",
        "parameters": {"type": "object",
                       "properties": {"note": {"type": "string", "description": "fact to keep"}},
                       "required": ["note"]}}},
    {"type": "function", "function": {
        "name": "recall",
        "description": "Show your saved notes.",
        "parameters": {"type": "object", "properties": {}, "required": []}}},
    {"type": "function", "function": {
        "name": "reply_message",
        "description": "Send your reply to the operator's waiting message(s). Only use it when "
                       "a message is waiting.",
        "parameters": {"type": "object",
                       "properties": {"text": {"type": "string", "description": "your reply"}},
                       "required": ["text"]}}},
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
    emit(event, f"(system prompt, {len(content)} chars)" if event == "system" else content, run)


def emit(event, content="", run=None, **extra):
    """Append to stream.jsonl, the live feed for the stream monitor (log events plus API tokens)."""
    path = f"{LOGD}/stream.jsonl"
    try:
        if event == "request" and os.path.getsize(path) > STREAM_LIMIT:
            open(path, "w").close()
    except OSError:
        pass
    try:
        rec = {"ts": now(), "run": run, "event": event, "content": content, **extra}
        with open(path, "a") as f:
            f.write(json.dumps(rec, ensure_ascii=False) + "\n")
    except OSError:
        pass    # monitoring must never break the agent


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


def history_size(messages):
    return len(json.dumps(messages, ensure_ascii=False))


def trim_history(messages, limit):
    """Return a copy of the history shrunk to about limit characters.

    In order, until it fits: shorten old tool results and call arguments, drop the
    oldest turns, shorten the newest results. The system prompt and task stay.
    """
    if history_size(messages) <= limit:
        return messages
    messages = [dict(m) for m in messages]

    def shorten(m):
        text = m.get("content") or ""
        if m["role"] == "tool" and len(text) > STUB_CHARS * 2:
            m["content"] = text[:STUB_CHARS] + "\n[trimmed from history; run again if needed]"
        if m.get("tool_calls"):
            m["tool_calls"] = [
                {**c, "function": {**c["function"], "arguments": '{"trimmed": true}'}}
                if len(c["function"].get("arguments") or "") > STUB_CHARS * 2 else c
                for c in m["tool_calls"]]

    results = [i for i, m in enumerate(messages) if m["role"] == "tool"]
    recent = results[-KEEP_RESULTS:]
    for m in messages[:recent[0] if recent else 0]:
        if history_size(messages) <= limit:
            return messages
        shorten(m)

    # A turn is an assistant message plus its replies; dropped whole so ids stay paired.
    head, turns = messages[:2], []
    for m in messages[2:]:
        if m["role"] == "assistant" or not turns:
            turns.append([])
        turns[-1].append(m)
    while len(turns) > 1 and history_size(head + sum(turns, [])) > limit:
        turns.pop(0)
    messages = head + sum(turns, [])

    for m in messages[2:]:
        if history_size(messages) <= limit:
            break
        shorten(m)
    return messages


CONTEXT_ERRORS = ("context_length", "context length", "context window", "maximum context",
                  "too many tokens", "request too large", "reduce the length",
                  "input token count")


class StreamError(Exception):
    """An error the gateway reported inside the event stream."""

    def __init__(self, raw):
        super().__init__(raw[:300])
        self.raw = raw


def read_stream(r, run):
    """Read a streamed chat completion. Every delta goes to the stream feed as it arrives.
    Returns the assembled message, like a non-streamed reply."""
    if r.headers.get_content_type() == "application/json":   # gateway ignored stream=true
        msg = json.load(r)["choices"][0]["message"]
        emit("token", msg.get("content") or "", run)
        emit("end", "non-streamed reply", run)
        return msg
    content, calls, finish = [], {}, ""
    for raw in r:
        line = raw.decode("utf-8", "replace").strip()
        if not line.startswith("data:"):
            continue
        data = line[5:].strip()
        if data == "[DONE]":
            break
        try:
            chunk = json.loads(data)
        except ValueError:
            continue
        if chunk.get("error"):
            raise StreamError(json.dumps(chunk["error"], ensure_ascii=False))
        for ch in chunk.get("choices") or []:
            d = ch.get("delta") or {}
            reasoning = d.get("reasoning_content") or d.get("reasoning")
            if reasoning:
                emit("reasoning", reasoning, run)
            if d.get("content"):
                content.append(d["content"])
                emit("token", d["content"], run)
            for tc in d.get("tool_calls") or []:
                fn = tc.get("function") or {}
                i = tc.get("index")
                if i is None:   # provider without indexes: an id starts a new call
                    i = len(calls) if (tc.get("id") or not calls) else max(calls)
                if tc.get("id") and calls.get(i, {}).get("id") not in (None, "", tc["id"]):
                    i = max(calls) + 1      # index reused for a new call
                slot = calls.setdefault(i, {"id": "", "name": "", "args": []})
                slot["id"] = slot["id"] or tc.get("id") or ""
                slot["name"] = slot["name"] or fn.get("name") or ""
                if fn.get("arguments"):
                    slot["args"].append(fn["arguments"])
                emit("tool_delta", fn.get("arguments") or "", run, index=i, name=fn.get("name") or "")
            finish = ch.get("finish_reason") or finish
    emit("end", finish, run)
    msg = {"content": "".join(content) or None}
    if calls:
        msg["tool_calls"] = [{"id": c["id"] or f"call_{i}", "type": "function",
                              "function": {"name": c["name"], "arguments": "".join(c["args"])}}
                             for i, c in sorted(calls.items())]
    return msg


def llm(messages, run):
    headers = {"Content-Type": "application/json", "Authorization": "Bearer " + API_KEY}
    nudged = False
    for attempt in range(5):
        body = json.dumps({"model": MODEL, "messages": messages, "stream": True,
                           "tools": TOOLS, "tool_choice": "auto"}).encode()
        try:
            emit("request", f"attempt {attempt + 1}/5, {len(messages)} messages", run)
            req = urllib.request.Request(GATEWAY_URL + "/v1/chat/completions", body, headers)
            with urllib.request.urlopen(req, timeout=300) as r:
                return read_stream(r, run)
        except Exception as e:  # network, HTTP error, bad JSON, error inside the stream
            detail = ""
            bad_tool_call = False
            too_long = False
            if isinstance(e, StreamError):
                raw = e.raw
                detail = raw[:500]
                bad_tool_call = "tool_use_failed" in raw or "parse tool call" in raw.lower()
                too_long = any(x in raw.lower() for x in CONTEXT_ERRORS)
            elif isinstance(e, urllib.error.HTTPError):
                raw = e.read()[:2000].decode(errors="replace")
                detail = raw[:500]
                bad_tool_call = e.code == 400 and ("tool_use_failed" in raw or
                                                   "parse tool call" in raw.lower())
                too_long = e.code == 413 or (e.code in (400, 429) and
                                             any(x in raw.lower() for x in CONTEXT_ERRORS))
            log("error", f"gateway request failed (attempt {attempt + 1}/5): {e} {detail}", run)
            if too_long:
                messages = trim_history(messages, history_size(messages) // 2)
                log("info", f"request too large; history cut to {history_size(messages)} chars", run)
                time.sleep(1)
            elif bad_tool_call:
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


READ_SCRIPT = r"""
import os, sys
path, start, end = sys.argv[1], int(sys.argv[2]), int(sys.argv[3])
if not os.path.isfile(path):
    sys.exit(f"error: {path} is not a file")
out, size, n = [], 0, 0
try:
    with open(path, errors="replace") as f:
        for n, line in enumerate(f, 1):
            if n < start:
                continue
            if end and n > end:
                break
            line = line.rstrip("\n")
            if len(line) > 2000:
                line = line[:2000] + " [line cut]"
            line = f"{n}: {line}"
            if size + len(line) > 3700:
                out.append(f"[more: continue with start={n}]")
                break
            out.append(line)
            size += len(line) + 1
except OSError as e:
    sys.exit(f"error: cannot read {path}: {e}")
print("\n".join(out) if out else f"no lines in range (file has {n} lines)")
"""

LIST_SCRIPT = r"""
import fnmatch, os, sys
path, pattern = sys.argv[1], sys.argv[2]
if not os.path.isdir(path):
    sys.exit(f"error: {path} is not a directory")
def entries():
    if not pattern:
        for e in sorted(os.scandir(path), key=lambda e: e.name):
            yield e.name + "/" if e.is_dir() else f"{e.name}  ({e.stat(follow_symlinks=False).st_size} bytes)"
        return
    for root, dirs, files in os.walk(path):
        dirs[:] = sorted(d for d in dirs if d not in (".git", "node_modules", ".cache"))
        for name in sorted(files + dirs):
            rel = os.path.relpath(os.path.join(root, name), path)
            if fnmatch.fnmatch(rel if "/" in pattern else name, pattern):
                yield rel + ("/" if name in dirs else "")
size = count = 0
try:
    for line in entries():
        if size + len(line) > 3700:
            print("[more entries not shown; narrow the path or glob]")
            break
        print(line)
        size += len(line) + 1
        count += 1
except OSError as e:
    sys.exit(f"error: cannot list {path}: {e}")
if not count:
    print("no matches" if pattern else "empty directory")
"""

# Runs as the agent user: curl does the request, HTML is reduced to text.
FETCH_SCRIPT = r"""
import re, subprocess, sys
from html.parser import HTMLParser
url, tor, start, timeout = sys.argv[1], sys.argv[2] == "1", int(sys.argv[3]), sys.argv[4]
MAX = 2_000_000
argv = ["curl", "-sSL", "--compressed", "--max-time", timeout, "--max-redirs", "10",
        "--proto", "=http,https", "--proto-redir", "=http,https",
        "-A", "Mozilla/5.0 (X11; Linux x86_64; rv:128.0) Gecko/20100101 Firefox/128.0",
        "-w", "%{stderr}\n%{http_code}\t%{content_type}"]
if tor:
    argv += ["--socks5-hostname", "127.0.0.1:9050"]
p = subprocess.Popen(argv + ["--", url], stdout=subprocess.PIPE, stderr=subprocess.PIPE)
data = p.stdout.read(MAX)
if len(data) == MAX:
    p.kill()
    p.communicate()
    status, ctype = "200", ""
else:
    err = p.communicate()[1].decode(errors="replace")
    msg, _, meta = err.rpartition("\n")
    if p.returncode:
        sys.exit(f"error: fetch failed: {msg.strip()}")
    status, _, ctype = meta.partition("\t")

class Text(HTMLParser):
    SKIP = {"script", "style", "noscript", "svg", "template"}
    BLOCK = {"p", "div", "br", "li", "tr", "h1", "h2", "h3", "h4", "h5", "h6", "title",
             "section", "article", "header", "footer", "nav", "table", "ul", "ol", "pre"}
    def __init__(self):
        super().__init__()
        self.out, self.skip, self.href = [], 0, None
    def handle_starttag(self, tag, attrs):
        if tag in self.SKIP:
            self.skip += 1
        elif tag in self.BLOCK:
            self.out.append("\n")
        elif tag in ("td", "th"):
            self.out.append(" ")
        elif tag == "a":
            href = dict(attrs).get("href") or ""
            self.href = None if href.startswith(("#", "javascript:")) else href
    def handle_endtag(self, tag):
        if tag in self.SKIP:
            self.skip = max(0, self.skip - 1)
        elif tag in self.BLOCK:
            self.out.append("\n")
        elif tag == "a" and self.href and not self.skip:
            self.out.append(f" <{self.href}>")
            self.href = None
    def handle_data(self, data):
        if not self.skip:
            self.out.append(data)

m = re.search(r"charset=([\w-]+)", ctype) or re.search(r"charset=[\"']?([\w-]+)", data[:2000].decode("ascii", "replace"))
try:
    text = data.decode(m.group(1) if m else "utf-8", "replace")
except LookupError:
    text = data.decode("utf-8", "replace")
if "html" in ctype or text.lstrip()[:15].lower().startswith(("<!doctype html", "<html")):
    h = Text()
    h.feed(text)
    h.close()
    text = re.sub(r"[ \t\r\f\v]+", " ", "".join(h.out))
    text = re.sub(r" ?\n[ \n]*", "\n", text).strip()
elif b"\0" in data[:2000]:
    sys.exit(f"error: binary content ({ctype or 'unknown type'}); download it with curl -o")
page = text[start:start + 3600]
print(f"HTTP {status}")
print(page or "(no text)")
if start + len(page) < len(text):
    print(f"[more: continue with start={start + len(page)}; {len(text)} chars total]")
sys.exit(0 if status[:1] == "2" else 1)
"""


def as_int(value, default):
    try:
        return int(value)
    except (TypeError, ValueError):
        return default


def run_read(args, timeout):
    path = str(args.get("path", ""))
    if not path:
        return "error: 'path' is required"
    start = max(1, as_int(args.get("start"), 1))
    end = max(0, as_int(args.get("end"), 0))
    if end and end < start:
        return "error: 'end' is before 'start'"
    return run_argv(["python3", "-I", "-c", READ_SCRIPT, path, str(start), str(end)], timeout)


def run_list(args, timeout):
    return run_argv(["python3", "-I", "-c", LIST_SCRIPT, str(args.get("path") or "."),
                     str(args.get("glob") or "")], timeout)


def run_fetch(args, timeout):
    url = str(args.get("url", "")).strip()
    if not url:
        return "error: 'url' is required"
    if "://" not in url:
        url = "http://" + url if ".onion" in url else "https://" + url
    host = urllib.parse.urlsplit(url).hostname or ""
    tor = args.get("tor") in (True, "true", "True", 1) or host.endswith(".onion")
    # curl gets a little less than the command timeout, so its own error is reported.
    return run_argv(["python3", "-I", "-c", FETCH_SCRIPT, url, "1" if tor else "0",
                     str(max(0, as_int(args.get("start"), 0))), str(max(1, timeout - 5))], timeout)


def read_notes():
    return read(f"{STATE}/notes.md").strip()


def run_remember(args):
    note = " ".join(str(args.get("note", "")).split())
    if not note:
        return "error: 'note' is required"
    if len(note) > 500:
        return "error: note is too long (max 500 characters)"
    lines = [x for x in read_notes().splitlines() if x != "- " + note] + ["- " + note]
    dropped = 0
    while len("\n".join(lines)) > NOTES_LIMIT:
        lines.pop(0)
        dropped += 1
    with open(f"{STATE}/notes.md", "w") as f:
        f.write("\n".join(lines) + "\n")
    return "ok: saved" + (f" (dropped {dropped} oldest note(s) to make room)" if dropped else "")


def failed(result):
    if result.startswith(("error", "unknown tool")):
        return True
    return result.startswith("exit code: ") and not result.startswith("exit code: 0\n")


def check_repeat(failures, name, args, result):
    """Count identical failing calls; add a nudge to the result from the third on."""
    key = name + " " + json.dumps(args, sort_keys=True)
    if not failed(result):
        failures.pop(key, None)
        return result
    failures[key] = failures.get(key, 0) + 1
    if failures[key] < REPEAT_LIMIT:
        return result
    return (result + f"\n\n[This exact call has failed {failures[key]} times. Do not repeat it. "
            "Change approach: check your assumptions, use different arguments or another tool.]")


# ---------------------------------------------------------------- context plugins
#
# A context plugin adds text to the END of the context for every model request. The text
# is rebuilt from the current state on each request and is never stored in the history, so
# the model always sees the actual state (inbox, time, ...) and old output never piles up.
#
# To add a plugin: subclass Plugin, set name/description/default, implement render(),
# and decorate the class with @plugin. It then shows up in each agent's "plugins" file
# (new plugins are added to existing agents automatically, keeping their other choices).

PLUGINS = {}


def plugin(cls):
    PLUGINS[cls.name] = cls()
    return cls


class Plugin:
    name = ""           # id used in the config file
    description = ""
    default = True      # state for agents that do not have a choice for it yet
    log = True          # log the output (only when it changes)

    def render(self, ctx):
        """Text for the end of the context, or "" for nothing. ctx: dict with run, chat, step, shown."""
        return ""


def plugin_states():
    """{name: enabled} from the agent's plugins file; plugins it lacks get their default (self-heal)."""
    states, lines = {}, []
    for line in read(f"{CONF}/plugins", "").splitlines():
        parts = line.split()
        if len(parts) == 2 and parts[1] in ("on", "off") and parts[0] in PLUGINS:
            states[parts[0]] = parts[1] == "on"
    for name, p in PLUGINS.items():
        states.setdefault(name, p.default)
        lines.append(f"{name} {'on' if states[name] else 'off'}")
    text = "\n".join(lines) + "\n"
    if read(f"{CONF}/plugins", "") != text:
        try:
            with open(f"{CONF}/plugins", "w") as f:
                f.write(text)
        except OSError:
            pass
    return states


def plugin_enabled(name):
    return plugin_states().get(name, False)


def render_plugins(ctx):
    """Joined output of the enabled plugins. A failing plugin is logged and skipped."""
    parts = []
    for name, on in plugin_states().items():
        if not on:
            continue
        p = PLUGINS[name]
        try:
            text = (p.render(ctx) or "").strip()
        except Exception as e:
            log("error", f"plugin {name} failed: {e}", ctx["run"])
            continue
        if not text:
            continue
        if p.log and ctx["logged"].get(name) != text:
            ctx["logged"][name] = text
            log("plugin", f"[{name}]\n{text}", ctx["run"])
        parts.append(text)
    return "\n\n".join(parts)


@plugin
class InboxPlugin(Plugin):
    name = "inbox"
    description = "Queued operator messages, with a nudge to answer them (reply_message)"

    def render(self, ctx):
        ids = pending()
        ctx["shown"].update(ids)
        if not ids:
            return ""
        texts = "\n".join("- " + read(f"{STATE}/inbox/{i}").strip() for i in ids)
        return (f"[inbox] Message(s) from the operator, waiting for your answer:\n{texts}\n"
                "Answer with the reply_message tool. If a message asks for work, do it first.")


@plugin
class DateTimePlugin(Plugin):
    name = "datetime"
    description = "Current date and time (UTC)"
    log = False

    def render(self, ctx):
        return "[datetime] Now: " + datetime.now(timezone.utc).strftime("%A %Y-%m-%d %H:%M:%S UTC")


def pending():
    """Ids of unanswered operator messages, oldest first (none if the inbox plugin is off)."""
    if not plugin_enabled("inbox"):
        return []
    try:
        return sorted(x for x in os.listdir(f"{STATE}/inbox") if not x.startswith("."))
    except OSError:
        return []


def chat_history():
    out = []
    for line in read(f"{STATE}/chat.jsonl").splitlines()[-CHAT_HISTORY:]:
        e = json.loads(line)
        out.append(f"Operator: {' / '.join(e['messages'])[:500]}\nYou: {e['reply'][:500]}")
    return "\n".join(out)


def send_reply(args, shown, run):
    """Answer the messages the model has been shown; later ones stay queued."""
    # Control characters are removed: the reply is printed on the host's terminal.
    text = "".join(c for c in str(args.get("text", "")) if c in "\n\t" or c.isprintable()).strip()
    if not text:
        return "error: 'text' is required"
    ids = [i for i in pending() if i in shown]
    if not ids:
        return "error: no message is waiting for a reply"
    texts = [read(f"{STATE}/inbox/{i}").strip() for i in ids]
    lines = read(f"{STATE}/chat.jsonl").splitlines()[-19:]
    lines.append(json.dumps({"messages": texts, "reply": text}, ensure_ascii=False))
    with open(f"{STATE}/chat.jsonl", "w") as f:
        f.write("\n".join(lines) + "\n")
    os.makedirs(f"{STATE}/replies", exist_ok=True)
    for i in ids:
        with open(f"{STATE}/replies/.{i}", "w") as f:
            f.write(text + "\n")
        os.replace(f"{STATE}/replies/.{i}", f"{STATE}/replies/{i}")
        os.remove(f"{STATE}/inbox/{i}")
    # Replies nobody collected (the sender gave up) do not pile up.
    for old in sorted(os.listdir(f"{STATE}/replies"))[:-20]:
        os.remove(f"{STATE}/replies/{old}")
    log("reply", text, run)
    return "ok: reply sent"


def answer(run):
    """A short session only for waiting messages. True if none are left."""
    try:
        run_once(run, chat=True)
    except Exception as e:
        log("error", f"could not answer message: {e}", run)
    return not pending()


def idle(seconds, run):
    """Wait for the next run, answering messages that arrive meanwhile."""
    end, retry = time.monotonic() + seconds, 0
    while time.monotonic() < end:
        if pending() and time.monotonic() >= retry and not answer(run):
            retry = time.monotonic() + CHAT_RETRY
        time.sleep(max(0, min(1, end - time.monotonic())))


def run_once(run, chat=False):
    """One full run from the main prompt. Returns (status, summary).

    With chat=True the task is not started; the run ends once all messages are answered.
    """
    prompt = read(f"{CONF}/prompt.txt").strip()
    if not prompt:
        raise RuntimeError("prompt is empty")
    home = pwd.getpwnam(USER).pw_dir
    max_steps = conf_int("max_steps", DEFAULT_MAX_STEPS, 0)      # 0 = unlimited
    cmd_timeout = conf_int("cmd_timeout", DEFAULT_CMD_TIMEOUT, 1)
    system = prompt + SYSTEM_SUFFIX.format(user=USER, home=home, timeout=cmd_timeout,
                                           steps=max_steps or "unlimited")
    notes = read_notes()
    if notes:
        system += "\n\nYour notes from earlier runs:\n" + notes
    history = chat_history()
    if history:
        system += "\n\nRecent messages between you and the operator:\n" + history
    if chat:
        max_steps = max_steps or 40
        start = ("Do not start the task above now. Only answer the operator's message(s), "
                 "using tools if needed.")
        last = read(f"{STATE}/result.md").strip()
        if last:
            start += f"\nResult of your last run:\n{last[:1500]}"
    else:
        start = "Start the task now. Call finish when done."
    ctx = {"run": run, "chat": chat, "step": 0, "shown": set(), "logged": {}}
    context_limit = conf_int("context_limit", DEFAULT_CONTEXT_LIMIT, 4000)
    failures = {}
    messages = [{"role": "system", "content": system},
                {"role": "user", "content": start}]
    log("system", system, run)

    step = 0
    while not max_steps or step < max_steps:
        step += 1
        ctx["step"] = step
        messages = trim_history(messages, context_limit)
        # Plugin output goes at the very end of this request only; it is not kept in messages.
        extra = render_plugins(ctx)
        msg = llm(messages + [{"role": "user", "content": extra}] if extra else messages, run)
        content = msg.get("content") or ""
        calls = msg.get("tool_calls") or []
        entry = {"role": "assistant", "content": content or None}
        if calls:
            entry["tool_calls"] = calls
        messages.append(entry)
        if content:
            log("assistant", content, run)

        if not calls:
            if pending():
                continue    # the inbox plugin shows the waiting message again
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
            if name == "finish" and not pending():
                summary = str(args.get("summary", "")).strip() or "(no summary)"
                log("finish", summary, run)
                return "finished", summary
            if name == "finish":
                result = "error: a message from the operator is waiting; call reply_message first"
                log("nudge", result, run)
            elif name == "reply_message":
                result = send_reply(args, ctx["shown"], run)
            elif name == "shell":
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
            elif name in ("read_file", "list_files", "fetch_url"):
                log("tool_call", f"{name}: " + json.dumps(args, ensure_ascii=False), run)
                handler = {"read_file": run_read, "list_files": run_list, "fetch_url": run_fetch}[name]
                result = handler(args, cmd_timeout)
                log("tool_result", result, run)
            elif name in ("remember", "recall"):
                log("tool_call", f"{name}: " + json.dumps(args, ensure_ascii=False), run)
                result = run_remember(args) if name == "remember" else read_notes() or "no notes yet"
                log("tool_result", result, run)
            else:
                result = f"unknown tool: {name}"
                log("error", result, run)
            checked = check_repeat(failures, name, args, result)
            if checked != result:
                log("nudge", checked[len(result):].strip(), run)
            messages.append({"role": "tool", "tool_call_id": c["id"], "content": checked})
        if chat and not pending():
            return "replied", ""

    summary = f"(step limit of {max_steps} reached without finish)"
    log("info", summary, run)
    return "max_steps", summary


def save_result(run, status, summary):
    with open(f"{STATE}/result.md", "w") as f:
        f.write(summary + "\n")
    with open(f"{STATE}/results.log", "a") as f:
        f.write(f"=== run {run} | {now()} | {status} ===\n{summary}\n\n")


def main():
    if len(sys.argv) > 2 and sys.argv[2] == "--plugins":   # for sandbox.sh: "name<TAB>on|off<TAB>description"
        for name, on in plugin_states().items():
            print(f"{name}\t{'on' if on else 'off'}\t{PLUGINS[name].description}")
        return 0
    os.umask(0o077)
    plugin_states()     # self-heal: add plugins this agent does not have a choice for yet
    os.makedirs(LOGD, mode=0o700, exist_ok=True)
    os.makedirs(STATE, mode=0o700, exist_ok=True)
    done = f"{STATE}/done"
    run = int(read(f"{STATE}/runs", "0").strip() or 0)
    if os.path.exists(done):
        if not pending():
            log("info", "already finished (run once); nothing to do")
        while pending():
            if not answer(run):
                time.sleep(CHAT_RETRY)
        return 0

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
            while pending():
                if not answer(run):
                    time.sleep(CHAT_RETRY)
            return 0
        log("info", f"run {run} {status}; next run in {wait}s", run)
        idle(wait, run)


if __name__ == "__main__":
    sys.exit(main())
