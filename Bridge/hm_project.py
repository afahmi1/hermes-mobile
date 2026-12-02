#!/usr/bin/env python3
"""`hm-project`: let Hermes make a project from a chat, from inside a chat, and keep it growing.

    hm-project create --profile default --session <sid> [--rules "Never ..."]... [--json]
    hm-project refresh <project id> [--json]  # link the chats that belong and refresh its page now
    hm-project detect [--live] [--json]
    hm-project detect --dry-run [--json]      # default; prints what it would make or grow, changes nothing

The `create` command is what Hermes runs when he's asked to "make this a project" in words. `--rules` (one rule
each, repeatable) adds rules he stated in words to the drafted ones. It talks to the bridge on 127.0.0.1 over the
bridge's own local-only path, signed with a key derived from the bridge secret, so it needs no API key, PIN or
bearer token and works from any bot's terminal. It returns the project id (and title) and polls until the draft
is done.

Stdlib only. Installed by Bridge/install.sh into ~/.local/bin.
"""
import argparse
import hashlib
import hmac
import json
import os
import sys
import time
import urllib.error
import urllib.request
from pathlib import Path

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))

import bridge_autoprojects  # noqa: E402  (signing helpers; also resolves the state dir, below)


def _service_env():
    try:
        import bridge_doctor
        return bridge_doctor._service_env()
    except Exception:
        return {}


def _hermes_root(home):
    """The Hermes home the bridge keeps its state under, given any bot's HERMES_HOME.

    A bot other than the main one runs with HERMES_HOME=~/.hermes/profiles/<name>, but the bridge has
    one state dir for every bot, under the root home. Without this the command looked for
    ~/.hermes/profiles/<name>/mobile/secret and died with a traceback on every bot but the main one."""
    path = Path(str(home)).expanduser()
    return path.parent.parent if path.parent.name == "profiles" else path


def _state_dir(environ=None, service=None):
    env = dict(os.environ if environ is None else environ)
    if env.get("HERMES_MOBILE_STATE_DIR"):
        return Path(env["HERMES_MOBILE_STATE_DIR"]).expanduser()
    service = _service_env() if service is None else service
    if service.get("HERMES_MOBILE_STATE_DIR"):
        return Path(service["HERMES_MOBILE_STATE_DIR"]).expanduser()
    # A chat's home may be one bot's profile dir; the bridge's state lives under the root home.
    home = env.get("HERMES_HOME") or service.get("HERMES_HOME") or str(Path.home() / ".hermes")
    return _hermes_root(home) / "mobile"


def _port():
    env = dict(os.environ)
    if env.get("HERMES_MOBILE_PORT"):
        return int(env["HERMES_MOBILE_PORT"])
    service = _service_env()
    if service.get("HERMES_MOBILE_PORT"):
        return int(service["HERMES_MOBILE_PORT"])
    return 9131


def _secret(state_dir):
    return (state_dir / "secret").read_bytes().strip()


def _request(path, body, state_dir, port, method="POST"):
    data = json.dumps(body).encode("utf-8")
    header = bridge_autoprojects.local_header(_secret(state_dir), method, path, data)
    req = urllib.request.Request("http://127.0.0.1:%d%s" % (port, path), data=data, method=method)
    req.add_header("Content-Type", "application/json")
    req.add_header(bridge_autoprojects.LOCAL_HEADER, header)
    try:
        with urllib.request.urlopen(req, timeout=300) as resp:
            raw, status = resp.read(), resp.status
    except urllib.error.HTTPError as e:  # a refusal (403, 404, 409...) carries its reason in the body
        raw, status = e.read(), e.code
    try:
        return status, json.loads(raw) if raw else None
    except ValueError:
        return status, None


def _rules_text(rules):
    lines = []
    for raw in rules or []:
        for line in str(raw).splitlines():
            line = line.strip().lstrip("-*• ").strip()
            if line:
                lines.append("- " + line)
    return "\n".join(lines)


def cmd_create(args):
    state_dir, port = _state_dir(), _port()
    body = {"profile": args.profile, "session_id": args.session}
    if args.rules:
        body["rules"] = _rules_text(args.rules)
    status, job = _request("/m/local/autoprojects/from-chat", body, state_dir, port)
    return _wait(status, job, state_dir, port, args, "Making the project")


def cmd_refresh(args):
    state_dir, port = _state_dir(), _port()
    status, job = _request("/m/local/autoprojects/refresh", {"project": args.project}, state_dir, port)
    return _wait(status, job, state_dir, port, args, "Refreshing the project")


def _wait(status, job, state_dir, port, args, doing="Making the project"):
    if status != 202 or not isinstance(job, dict):
        print("The bridge couldn't start this (HTTP %d)." % status, file=sys.stderr)
        if isinstance(job, dict) and job.get("error"):
            print(job["error"], file=sys.stderr)
        return 1
    jid = job.get("id")
    while True:
        _, cur = _request("/m/local/autoprojects/jobs/" + jid, {}, state_dir, port, method="GET")
        if not isinstance(cur, dict) or cur.get("state") in ("done", "failed"):
            break
        time.sleep(1)
    if cur.get("state") == "done":
        result = cur.get("result") or {}
        if args.json:
            print(json.dumps(result, ensure_ascii=False))
        else:
            print("Project %s: %s" % (result.get("project_id"), result.get("title")))
            filled = [k for k in ("rules", "instructions", "context") if result.get(k)]
            print("  chats linked: %d, files kept: %d%s" % (result.get("chats") or 0, result.get("files") or 0,
                                                            (", wrote " + ", ".join(filled)) if filled else ""))
        return 0
    print("%s failed: %s" % (doing, cur.get("error") or "unknown error"), file=sys.stderr)
    return 1


def cmd_detect(args):
    state_dir, port = _state_dir(), _port()
    body = {"dry_run": not args.live, "force": args.live}
    status, report = _request("/m/local/autoprojects/detect", body, state_dir, port)
    if status != 200 or not isinstance(report, dict):
        print("The bridge couldn't scan (HTTP %d)." % status, file=sys.stderr)
        return 1
    if args.json:
        print(json.dumps(report, ensure_ascii=False, indent=2))
        return 0
    if report.get("skipped"):
        print("Skipped: %s (last pass %s)." % (report["skipped"], report.get("last_run")))
        return 0
    print("Scanned %d chats." % report.get("scanned", 0))
    for c in report.get("candidates") or []:
        tag = "  (%s)" % c["skip"] if c.get("skip") else ""
        print("- %s: %d chats across %d days%s" % (" ".join(c.get("terms") or []), c.get("chats"), c.get("days"), tag))
    made = report.get("would_create") or report.get("created") or []
    if made:
        print("Would make:" if report.get("would_create") else "Made:")
        for p in made:
            print("  - %s" % p.get("title"))
    grown = report.get("would_grow") or report.get("grown") or []
    if grown:
        print("Would grow:" if report.get("would_grow") else "Grew:")
        for p in grown:
            print("  - %s (+%d chats)" % (p.get("title"), p.get("chats") or 0))
    return 0


def current_chat(environ=None):
    """The bot and chat this command runs inside, from the env Hermes gives every tool call.

    HERMES_SESSION_ID is the state.db id of the live chat. The bot is HERMES_SESSION_PROFILE when set, else the
    profile named by HERMES_HOME (~/.hermes is "default", ~/.hermes/profiles/<name> is <name>)."""
    env = os.environ if environ is None else environ
    session = (env.get("HERMES_SESSION_ID") or "").strip() or None
    profile = (env.get("HERMES_SESSION_PROFILE") or "").strip() or None
    if not profile:
        home = (env.get("HERMES_HOME") or "").rstrip("/")
        parts = home.split("/")
        profile = parts[-1] if len(parts) >= 2 and parts[-2] == "profiles" and parts[-1] else "default"
    return profile, session


def main(argv=None):
    parser = argparse.ArgumentParser(prog="hm-project", description="Let Hermes make a project from a chat, and grow it.")
    sub = parser.add_subparsers(dest="cmd", required=True)
    c = sub.add_parser("create", help="make the project for one chat")
    c.add_argument("--profile", help="the bot's profile id; defaults to the bot this runs inside")
    c.add_argument("--session", help="the chat's session id; defaults to the chat this runs inside")
    c.add_argument("--rules", action="append", metavar="RULE",
                   help="a rule he stated for this project (repeat for more); kept in the project's Rules")
    c.add_argument("--json", action="store_true")
    c.set_defaults(fn=cmd_create)
    r = sub.add_parser("refresh", help="link the chats that belong to a project and refresh its page now")
    r.add_argument("project", help="the project id, as the Projects tab or `detect` shows it")
    r.add_argument("--json", action="store_true")
    r.set_defaults(fn=cmd_refresh)
    d = sub.add_parser("detect", help="scan recent chats for a recurring topic")
    d.add_argument("--live", action="store_true", help="really make a spotted project (default: dry-run)")
    d.add_argument("--json", action="store_true")
    d.set_defaults(fn=cmd_detect)
    args = parser.parse_args(argv)
    if args.cmd == "create":
        profile, session = current_chat()
        args.profile = args.profile or profile
        args.session = args.session or session
        if not args.session:
            parser.error("no chat to use: pass --session, or run this from inside a Hermes chat")
    return args.fn(args)


if __name__ == "__main__":
    sys.exit(main())
