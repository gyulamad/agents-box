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
    "Available: curl, git, python3/pip, node/npm, playwright (python), "
    "agent-browser, chromium, tor (SOCKS5 at 127.0.0.1:9050; use "
    "curl --socks5-hostname, torsocks, or Chromium --proxy-server=$TOR_SOCKS "
    "to reach .onion sites).\n"
    "Web search: curl -s 'http://127.0.0.1:8888/search?q=QUERY&format=json' "
    "(SearXNG; URL-encode the query; results are in the 'results' list)."
)

TOOLS = [
    {"type": "function", "function": {
        "name": "shell",
        "description": "Run a bash command in your home directory. Returns the exit code and output.",
        "parameters": {"type": "object",
                       "properties": {"cmd": {"type": "string", "description": "bash command"}},
                       "required": ["cmd"]}}},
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
    p = subprocess.Popen(["bash", "-c", cmd], cwd=pw.pw_dir, env=env, preexec_fn=demote,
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
