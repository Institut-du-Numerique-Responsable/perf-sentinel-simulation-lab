#!/usr/bin/env python3
"""A fake Jira for the hub-jira scenario, standard library only.

Serves the endpoints the Hub calls, Cloud (rest/api/3, Basic email:token) or
Data Center (rest/api/2, Bearer token), and refuses any other auth header with
a 401. Every request is appended to an NDJSON journal (method, path, query,
auth scheme, status, body), never the token itself.

Admin (not journaled), POST /__admin/<op> with a JSON body:
  category {key, category[, changed]}   new | indeterminate | done
  move     {key, project}               the issue gets a key in that project
  delete   {key}
  token    {state}                      valid | expired (every call is then a 401)
GET /__admin/state dumps the issues, comments and links.

Like real Jira, a search whose JQL names a key that does not exist answers
400 for the whole batch, a single read of it answers 404, and an old key of a
moved issue answers the issue under its new key.
"""
import argparse
import base64
import json
import re
import threading
import time
from datetime import datetime, timedelta, timezone
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import parse_qs, urlsplit

ap = argparse.ArgumentParser()
ap.add_argument("--flavor", choices=["cloud", "datacenter"], required=True)
ap.add_argument("--port", type=int, required=True)
ap.add_argument("--journal", required=True)
ap.add_argument("--user", default="robot@lab.example")
ap.add_argument("--token-file", required=True, help="the token, read once, never logged")
ap.add_argument("--page-size", type=int, default=2, help="issues per search page, below the Hub's 50 to make it page")
args = ap.parse_args()

CLOUD = args.flavor == "cloud"
API = "/rest/api/3/" if CLOUD else "/rest/api/2/"
TOKEN = open(args.token_file, encoding="utf-8").read().strip()
GOOD_AUTH = ("Basic " + base64.b64encode(f"{args.user}:{TOKEN}".encode()).decode()) if CLOUD else ("Bearer " + TOKEN)
PEOPLE = [{"accountId": "5b10ac8d82e05b22cc7d4ef5", "name": "ada", "displayName": "Ada Lovelace"},
          {"accountId": "5b10a2844c20165700ede21g", "name": "grace", "displayName": "Grace Hopper"}]

lock = threading.Lock()
state = {"token": "valid", "issues": {}, "moved": {}, "deleted": set(), "counters": {}, "comments": {}, "links": []}


# Jira writes the server's zone, and an offset without a colon: never UTC here, so the Hub must do the arithmetic.
ZONE = timezone(timedelta(hours=1))


def jira_date(ms):
    d = datetime.fromtimestamp(ms / 1000, ZONE)
    return d.strftime("%Y-%m-%dT%H:%M:%S.") + "%03d" % (ms % 1000) + d.strftime("%z")


def now_ms():
    return int(time.time() * 1000)


def resolve(key):
    """The current key of an issue, following moves, or None for one Jira does not show."""
    while key in state["moved"]:
        key = state["moved"][key]
    return key if key in state["issues"] and key not in state["deleted"] else None


# Status names unlike their category keys, as a workflow names them: only a comparison by key reads them right.
STATUS_NAMES = {"new": "To Do", "indeterminate": "In Review", "done": "Closed"}


def view(key, fields=None):
    """The issue with the fields asked for only; None is every field, [] none (id and key alone)."""
    i = state["issues"][key]
    person = next((p for p in PEOPLE if p["accountId" if CLOUD else "name"] == i["assignee"]), None)
    every = {
        "status": {"name": STATUS_NAMES[i["category"]], "statusCategory": {"key": i["category"]}},
        "assignee": {"displayName": person["displayName"]} if person else None,
        "statuscategorychangedate": jira_date(i["changed_ms"]),
        "resolutiondate": jira_date(i["changed_ms"]) if i["category"] == "done" else None,
        "summary": i["fields"].get("summary"), "labels": i["fields"].get("labels")}
    out = {"id": i["id"], "key": key}
    asked = every if fields is None else {f: every[f] for f in fields if f in every}
    if asked:
        out["fields"] = asked
    return out


def asked_fields(value):
    """fields from a query string or a body: a list, a comma-separated string, or absent (None)."""
    if value is None:
        return None
    names = value.split(",") if isinstance(value, str) else value
    return None if any(n in ("*all", "*navigable") for n in names) else [n.strip() for n in names if n.strip()]


def text_ok(body):
    """ADF on Cloud, wiki markup on Data Center."""
    return isinstance(body, dict) and body.get("type") == "doc" if CLOUD else isinstance(body, str)


def new_key(project):
    n = state["counters"][project] = state["counters"].get(project, 0) + 1
    return f"{project}-{n}"


class H(BaseHTTPRequestHandler):
    # Keep-alive like Jira: an HTTP/1.0 close after each answer makes .NET's pooled client send the next
    # request on a socket the fake already closed (connection reset, response ended prematurely).
    protocol_version = "HTTP/1.1"

    def reply(self, code, obj=None):
        raw = b"" if obj is None else json.dumps(obj).encode()
        self.send_response(code)
        if raw:
            self.send_header("Content-Type", "application/json;charset=UTF-8")
        self.send_header("Content-Length", str(len(raw)))
        self.end_headers()
        self.wfile.write(raw)
        self.excerpt = raw[:300].decode("utf-8", "replace")
        return code

    def body(self):
        n = int(self.headers.get("Content-Length") or 0)
        raw = self.rfile.read(n) if n else b""
        try:
            return json.loads(raw) if raw else None
        except ValueError:
            return "<invalid json>"

    def handle_any(self, method):
        url = urlsplit(self.path)
        body = self.body()
        if url.path.startswith("/__admin/"):
            return self.admin(method, url.path[len("/__admin/"):], body)
        auth = self.headers.get("Authorization") or ""
        with lock:
            if auth != GOOD_AUTH or state["token"] != "valid":
                code = self.reply(401, {"errorMessages": ["You are not authenticated. Authentication required to perform this operation."]})
            elif not url.path.startswith(API):
                code = self.reply(404, {"errorMessages": ["No such API on this flavor."]})
            else:
                code = self.api(method, url.path[len(API):], parse_qs(url.query), body)
        entry = {"ts_ms": now_ms(), "method": method, "path": url.path, "query": url.query,
                 "auth": auth.split(" ", 1)[0] if auth else None, "status": code, "body": body,
                 "reply": getattr(self, "excerpt", "")}
        with lock, open(args.journal, "a", encoding="utf-8") as f:
            f.write(json.dumps(entry) + "\n")

    do_GET = lambda self: self.handle_any("GET")
    do_POST = lambda self: self.handle_any("POST")
    do_PUT = lambda self: self.handle_any("PUT")

    def api(self, method, path, query, body):
        m = re.fullmatch(r"issue/([A-Z][A-Z0-9_]*-\d+)(/comment)?", path)
        if method == "POST" and path == "issue":
            return self.create(body)
        if m and method == "GET" and not m.group(2):
            key = resolve(m.group(1))
            return self.reply(200, view(key, asked_fields((query.get("fields") or [None])[0]))) if key else self.reply(
                404, {"errorMessages": ["Issue does not exist or you do not have permission to see it."], "errors": {}})
        if m and method == "POST" and m.group(2):
            key = resolve(m.group(1))
            if not key:
                return self.reply(404, {"errorMessages": ["Issue does not exist or you do not have permission to see it."]})
            if not isinstance(body, dict) or not text_ok(body.get("body")):
                return self.reply(400, {"errorMessages": [], "errors": {"comment": "Comment body is not valid."}})
            state["comments"].setdefault(key, []).append(body["body"])
            return self.reply(201, {"id": str(10000 + sum(map(len, state["comments"].values())))})
        if method == "POST" and path == ("search/jql" if CLOUD else "search"):
            return self.search(body)
        if method == "GET" and path == "user/assignable/search":
            q = (query.get("query" if CLOUD else "username") or [""])[0].lower()
            people = [p for p in PEOPLE if q in p["displayName"].lower() or q in p["name"]]
            return self.reply(200, [{("accountId" if CLOUD else "name"): p["accountId" if CLOUD else "name"],
                                     "displayName": p["displayName"]} for p in people])
        if method == "POST" and path == "issueLink":
            ends = [resolve(((body or {}).get(s) or {}).get("key", "")) for s in ("inwardIssue", "outwardIssue")]
            if None in ends or ((body or {}).get("type") or {}).get("name") != "Relates":
                return self.reply(404, {"errorMessages": ["No issue link type or issue."]})
            state["links"].append({"type": "Relates", "inward": ends[0], "outward": ends[1]})
            return self.reply(201)
        return self.reply(404, {"errorMessages": ["Not served by the fake."]})

    def create(self, body):
        f = (body or {}).get("fields") if isinstance(body, dict) else None
        errors = {}
        if not isinstance(f, dict):
            return self.reply(400, {"errorMessages": ["No fields."], "errors": {}})
        project = (f.get("project") or {}).get("key")
        if not project:
            errors["project"] = "Specify a valid project ID or key"
        if not f.get("summary"):
            errors["summary"] = "You must specify a summary of the issue."
        if not (f.get("issuetype") or {}).get("name"):
            errors["issuetype"] = "Specify an issue type"
        if not text_ok(f.get("description")):
            errors["description"] = "Operation value must be an Atlassian Document" if CLOUD else "Operation value must be a string"
        assignee = f.get("assignee")
        if assignee is not None:
            field = "accountId" if CLOUD else "name"
            if not isinstance(assignee, dict) or set(assignee) != {field} or not any(p[field] == assignee[field] for p in PEOPLE):
                errors["assignee"] = "User cannot be assigned issues."
        if errors:
            return self.reply(400, {"errorMessages": [], "errors": errors})
        key = new_key(project)
        state["issues"][key] = {"id": str(10000 + len(state["issues"]) + 1), "project": project, "fields": f,
                                "category": "new", "changed_ms": now_ms(),
                                "assignee": assignee[field] if assignee else None}
        return self.reply(201, {"id": state["issues"][key]["id"], "key": key, "self": f"{API}issue/{key}"})

    def search(self, body):
        jql = (body or {}).get("jql", "") if isinstance(body, dict) else ""
        m = re.fullmatch(r"key in \(([A-Z0-9_, -]+)\)", jql)
        if not m:
            return self.reply(400, {"errorMessages": [f"The fake only reads key in (...)."]})
        asked = [k.strip() for k in m.group(1).split(",")]
        missing = [k for k in asked if resolve(k) is None]
        if missing:
            return self.reply(400, {"errorMessages": [f"An issue with key '{missing[0]}' does not exist for field 'key'."]})
        keys = list(dict.fromkeys(resolve(k) for k in asked))
        size = min(args.page_size, int(body.get("maxResults") or 50))
        # search/jql returns only the id by default; Data Center's search every navigable field.
        fields = asked_fields(body.get("fields"))
        if fields is None and CLOUD:
            fields = []
        if CLOUD:
            start = int(body.get("nextPageToken") or 0)
            page = keys[start:start + size]
            more = start + size < len(keys)
            out = {"issues": [view(k, fields) for k in page], "isLast": not more}
            if more:
                out["nextPageToken"] = str(start + size)
            return self.reply(200, out)
        start = int(body.get("startAt") or 0)
        return self.reply(200, {"startAt": start, "maxResults": size, "total": len(keys),
                                "issues": [view(k, fields) for k in keys[start:start + size]]})

    def admin(self, method, op, body):
        with lock:
            if method == "GET" and op == "state":
                return self.reply(200, {"token": state["token"], "issues": state["issues"], "moved": state["moved"],
                                        "deleted": sorted(state["deleted"]), "comments": state["comments"],
                                        "links": state["links"]})
            b = body or {}
            key = resolve(b.get("key", ""))
            if op == "token" and b.get("state") in ("valid", "expired"):
                state["token"] = b["state"]
            elif op == "category" and key and b.get("category") in ("new", "indeterminate", "done"):
                state["issues"][key]["category"] = b["category"]
                state["issues"][key]["changed_ms"] = int(b.get("changed_ms") or now_ms())
            elif op == "move" and key and b.get("project"):
                moved = new_key(b["project"])
                state["issues"][moved] = dict(state["issues"].pop(key), project=b["project"])
                state["moved"][key] = moved
                state["comments"][moved] = state["comments"].pop(key, [])
                return self.reply(200, {"key": moved})
            elif op == "delete" and key:
                state["deleted"].add(key)
            else:
                return self.reply(400, {"error": "bad admin call"})
            return self.reply(200, {"key": key})


ThreadingHTTPServer(("127.0.0.1", args.port), H).serve_forever()
