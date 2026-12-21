"""Per-job Claude cost for local-queue jobs.

For every Claude call (main sessions and subagents) in the window, find the
local-queue jobs it worked on:
  direct  - a known job id appears in the call's tool inputs;
  carried - the call names no job, but an earlier counted Claude call in
            the same turn of the same session did (a turn ends at the
            next real user or peer message). User prompts and
            non-counted calls never set carry. Carried units are kept
            apart so a reader can use the direct figure alone as the
            lower bound.
  sub     - a call in a subagents transcript naming no job, attributed
            from the first prompt of that subagent transcript. Explicit
            tool-input job ids always win over this attribution, and
            sub units never count as direct.
A call naming several jobs splits its units evenly. Calls by non-Claude
models are skipped; an unknown Claude model gets weight 1.0 and is
reported once on stderr. Job families fold continuations and pins:
dr-x-1221-k2 and dr-x-PIN1-1221 count under dr-x-1221 when PIN1 is given
with --pin-names. Pin names are matched case-sensitively as given.

Units: input 1, cache write 1.25, cache read 0.1, output 5 per token,
times the model weight (opus 1.0, sonnet 0.6, haiku 0.2, fable 1.0).

Usage: python -I job_cost.py --since 2026-12-13 [--until 2026-12-20]
  --transcripts DIR --queue DIR [--out DIR] [--weights FILE]
  [--pin-names PIN1,PIN2] [--repo DIR] [--api-ledger FILE] [--branch master]
  [--skip-older-files]
Writes job-cost.csv and job-cost.md in --out (default ./job-cost-<since>).
Locations come from flags or, failing that, AF_TRANSCRIPTS, AF_QUEUE,
AF_REPO and AF_API_LEDGER. No machine-specific default is used.
--until is exclusive. --api-ledger adds an api_usd column per job
family for rows in [since, until). Exit 0 on success, 2 on any bad
input (one line on stderr, no traceback). --skip-older-files skips
transcripts last modified before --since: much faster, but it misses
calls in files whose modified time was changed. Known limits: streaming
duplicates keep the first line timestamp, and file order (not
chronology) decides carry within a file.
"""
import argparse
import csv
import json
import math
import os
import re
import subprocess
import sys
from collections import defaultdict
from datetime import datetime, timezone

RATES = (1.0, 1.25, 0.1, 5.0)
WEIGHTS = {"opus": 1.0, "sonnet": 0.6, "haiku": 0.2, "fable": 1.0}
QUEUE_SUBFOLDERS = ("done", "held", "pending", "running", "cancelled", "failed")
ID_PATTERN = re.compile(r"^[A-Za-z0-9][A-Za-z0-9._-]{0,127}$")
ID_TOKEN = re.compile(r"[A-Za-z0-9][A-Za-z0-9._-]*")
END_LINE = re.compile(
    r"^((?:[0-9]{4}-[0-9][0-9]-[0-9][0-9])|(?:[0-9][0-9]-[0-9][0-9])) "
    r"([0-9][0-9]):([0-9][0-9]) end ([^ ]+) rc=[^ ]+ Outcome: [^ ]+ "
    r"\(turns: ([0-9]*), wall: [0-9]+s, changes: [^ ]+, denied tool calls: ([0-9]+)\)"
)
YEAR_IN_NAME = re.compile(r"(20[0-9][0-9]|19[0-9][0-9])")
SUFFIXES = (".md", ".job", ".log", ".out", ".report")


def fail(message):
    print("error: " + message, file=sys.stderr)
    sys.exit(2)


def is_number(value):
    return isinstance(value, (int, float)) and not isinstance(value, bool) and math.isfinite(value)


def family(jid, pin_names=()):
    pins = set(pin_names)
    parts = jid.split("-")
    changed = True
    while changed:
        changed = False
        new_parts = []
        for part in parts:
            if part and len(part) > 1 and part[0] == "k" and part[1:].isdigit():
                changed = True
                continue
            if part in pins:
                changed = True
                continue
            new_parts.append(part)
        parts = new_parts
    return "-".join(parts)


def known_jobs(queue_dir):
    ids = {}
    for current, dirs, files in os.walk(queue_dir, followlinks=False):
        dirs[:] = [d for d in dirs if not os.path.islink(os.path.join(current, d))]
        state = os.path.basename(current)
        if state not in QUEUE_SUBFOLDERS:
            continue
        for name in sorted(files):
            if not name.endswith(".job"):
                continue
            path = os.path.join(current, name)
            if os.path.islink(path):
                continue
            try:
                with open(path, encoding="utf-8", errors="replace") as fh:
                    first = fh.readline().split()
            except OSError:
                continue
            if not first:
                continue
            jid = first[0]
            if not ID_PATTERN.match(jid):
                print("warning: skipping invalid job id: " + jid, file=sys.stderr)
                continue
            ids.setdefault(jid, set()).add(state)
    return ids


def weight(model, weights=WEIGHTS):
    if not isinstance(model, str) or not model.lower().startswith("claude"):
        return None
    m = model.lower()
    for k, w in weights.items():
        if k in m:
            return w
    return 1.0


def is_unknown_claude(model, weights=WEIGHTS):
    if not isinstance(model, str) or not model.lower().startswith("claude"):
        return False
    m = model.lower()
    return not any(k in m for k in weights)


def parse_ts(value):
    if not isinstance(value, str):
        return None
    try:
        dt = datetime.fromisoformat(value.replace("Z", "+00:00"))
    except Exception:
        return None
    if dt.tzinfo is None:
        dt = dt.replace(tzinfo=timezone.utc)
    return dt


def ids_in(text, families, pin_names=()):
    if not isinstance(text, str):
        return []
    fam_set = set(families)
    out = []
    for tok in ID_TOKEN.findall(text):
        cand = tok.rstrip(".,;:!?)]}\"'")
        for suffix in SUFFIXES:
            if cand.lower().endswith(suffix):
                cand = cand[:-len(suffix)]
                break
        f = family(cand, pin_names)
        if f in fam_set and f not in out:
            out.append(f)
    return out


def is_turn_start(o):
    if not isinstance(o, dict) or o.get("type") != "user" or o.get("isMeta"):
        return False
    message = o.get("message")
    if not isinstance(message, dict):
        return False
    content = message.get("content")
    if isinstance(content, str):
        return True
    if isinstance(content, list):
        for block in content:
            if isinstance(block, dict) and block.get("type") == "text" and isinstance(block.get("text"), str):
                return True
    return False


def load_weights(path):
    try:
        with open(path, encoding="utf-8") as fh:
            data = json.load(fh)
    except OSError as exc:
        raise ValueError("cannot read weights file")
    except Exception:
        raise ValueError("bad weights file")
    if not isinstance(data, dict):
        raise ValueError("weights file must be a JSON object")
    rates = RATES
    if "rates" in data:
        raw = data["rates"]
        if not isinstance(raw, (list, tuple)) or len(raw) != 4 or not all(is_number(v) and v >= 0 for v in raw):
            raise ValueError("rates must be exactly four non-negative numbers")
        rates = tuple(float(v) for v in raw)
    weights = WEIGHTS
    if "weights" in data:
        raw = data["weights"]
        if not isinstance(raw, dict) or not raw:
            raise ValueError("weights must be a mapping of name to non-negative number")
        checked = {}
        for key, value in raw.items():
            if not isinstance(key, str) or not key or not is_number(value) or value < 0:
                raise ValueError("weights must be a mapping of name to non-negative number")
            checked[key.lower()] = float(value)
        weights = checked
    if "rates" not in data and "weights" not in data:
        raise ValueError("weights file must contain rates and/or weights")
    return rates, weights


def valid_usage(usage):
    if not isinstance(usage, dict):
        return False
    for key in ("input_tokens", "cache_creation_input_tokens", "cache_read_input_tokens", "output_tokens"):
        if key in usage and (not isinstance(usage[key], int) or isinstance(usage[key], bool) or usage[key] < 0):
            return False
    return True


def units_for(usage, model, rates=RATES, weights=WEIGHTS):
    w = weight(model, weights)
    if w is None or not valid_usage(usage):
        return None
    total = 0.0
    for key, rate in zip(("input_tokens", "cache_creation_input_tokens", "cache_read_input_tokens", "output_tokens"), rates):
        total += rate * usage.get(key, 0)
    return w * total


def user_text(message):
    content = message.get("content")
    if isinstance(content, str):
        return content
    if isinstance(content, list):
        parts = []
        for block in content:
            if isinstance(block, dict) and isinstance(block.get("text"), str):
                parts.append(block["text"])
        return " ".join(parts)
    return ""


def scan(since, until, known, transcripts_dir, pin_names=(), rates=RATES, weights=WEIGHTS, skip_older=False):
    families = set(family(j, pin_names) for j in known)
    files = []
    for current, dirs, names in os.walk(transcripts_dir, followlinks=False):
        dirs[:] = [d for d in dirs if not os.path.islink(os.path.join(current, d))]
        for name in sorted(names):
            if name.endswith(".jsonl"):
                path = os.path.join(current, name)
                if not os.path.islink(path):
                    files.append(path)
    files.sort(key=lambda f: ("subagents" in f.replace(os.sep, "/").split("/"), f))
    rec = defaultdict(lambda: {"direct": 0.0, "carried": 0.0, "calls": 0,
                                "first": None, "last": None, "sub": 0.0})
    tot = {"all": 0.0, "direct": 0.0, "carried": 0.0, "sub": 0.0}
    skipped = 0
    unknown = set()
    read_count = 0
    for f in files:
        sub = "subagents" in f.replace(os.sep, "/").split("/")
        calls, order = {}, []
        sub_ids = []
        first_turn_seen = False
        try:
            if skip_older and os.path.getmtime(f) < since.timestamp():
                continue
            fh = open(f, encoding="utf-8", errors="replace")
        except OSError:
            continue
        read_count += 1
        with fh:
            for line in fh:
                try:
                    o = json.loads(line)
                except Exception:
                    skipped += 1
                    continue
                if not isinstance(o, dict):
                    skipped += 1
                    continue
                if o.get("type") == "user":
                    message = o.get("message")
                    if not isinstance(message, dict) or not isinstance(message.get("content"), (str, list)):
                        skipped += 1
                        continue
                    if is_turn_start(o):
                        txt = user_text(message)
                        if sub and not first_turn_seen:
                            sub_ids = ids_in(txt, families, pin_names)
                            first_turn_seen = True
                        order.append(("turn", None))
                    continue
                if o.get("type") != "assistant":
                    continue
                message = o.get("message")
                if not isinstance(message, dict):
                    skipped += 1
                    continue
                mid = message.get("id")
                t = parse_ts(o.get("timestamp"))
                model = message.get("model")
                usage = message.get("usage")
                content = message.get("content")
                if not isinstance(mid, str) or not mid or t is None or not isinstance(model, str) or not valid_usage(usage) or not isinstance(content, list):
                    skipped += 1
                    continue
                if any(not isinstance(b, dict) for b in content):
                    skipped += 1
                    continue
                if mid not in calls:
                    calls[mid] = {"t": t, "ids": [], "model": model, "u": usage, "out": -1}
                    order.append(("call", mid))
                c = calls[mid]
                for b in content if since <= c["t"] < until else ():
                    if b.get("type") == "tool_use":
                        for j in ids_in(json.dumps(b.get("input")), families, pin_names):
                            if j not in c["ids"]:
                                c["ids"].append(j)
                out_tokens = usage.get("output_tokens", 0)
                if out_tokens >= c["out"]:
                    c["out"], c["u"], c["model"] = out_tokens, usage, model
        carry = []
        for kind, x in order:
            if kind == "turn":
                carry = []
                continue
            c = calls[x]
            if not c["u"] or not (since <= c["t"] < until):
                continue
            units = units_for(c["u"], c["model"], rates, weights)
            if units is None:
                continue
            if is_unknown_claude(c["model"], weights):
                unknown.add(c["model"])
            tot["all"] += units
            if c["ids"]:
                ids, how = c["ids"], "direct"
            elif sub and sub_ids:
                ids, how = sub_ids, "sub"
            elif carry:
                ids, how = carry, "carried"
            else:
                continue
            tot[how] += units
            for j in ids:
                r = rec[j]
                r[how] += units / len(ids)
                r["calls"] += 1
                r["first"] = min(r["first"] or c["t"], c["t"])
                r["last"] = max(r["last"] or c["t"], c["t"])
            if how == "direct":
                carry = list(ids)
    return rec, tot, read_count, skipped, unknown


def api_costs(since, until, api_ledger, families=(), pin_names=()):
    out = defaultdict(float)
    if not api_ledger:
        return out
    with open(api_ledger, encoding="utf-8", errors="replace", newline="") as fh:
        for row in csv.reader(fh):
            if not row:
                continue
            ts = parse_ts(row[0])
            if ts is None or not (since <= ts < until):
                continue
            cost = None
            for value in reversed(row):
                try:
                    cost = float(value)
                except Exception:
                    continue
                if math.isfinite(cost) and cost >= 0:
                    break
                cost = None
            if cost is None:
                continue
            ids = ids_in(" ".join(row), families, pin_names)
            if not ids:
                continue
            for j in ids:
                out[j] += cost / len(ids)
    return out


def commit_lines(since, until, fams, repo, branch="master"):
    res = defaultdict(lambda: [0, 0])
    if not repo:
        return res
    try:
        result = subprocess.run(
            ["git", "-C", repo, "log", branch,
             "--since=" + since.isoformat(), "--until=" + until.isoformat(),
             "--format=@%s", "--numstat"],
            capture_output=True, text=True, errors="replace", timeout=600)
    except Exception as exc:
        raise ValueError("git log failed: " + str(exc))
    if result.returncode != 0:
        detail = (result.stderr or "").strip().splitlines()
        raise ValueError("git log failed: " + (detail[0] if detail else "exit " + str(result.returncode)))
    cur = []
    for line in result.stdout.splitlines():
        if line.startswith("@"):
            subj = line[1:]
            cur = []
            for f in fams:
                if re.search(r"(?<![A-Za-z0-9._-])" + re.escape(f) + r"(?![A-Za-z0-9._-])", subj):
                    cur.append(f)
            for f in cur:
                res[f][0] += 1
            continue
        p = line.split(chr(9))
        if len(p) == 3 and p[0].isdigit() and cur:
            total = int(p[0])
            base = total // len(cur)
            remainder = total % len(cur)
            for index, f in enumerate(cur):
                res[f][1] += base + (1 if index < remainder else 0)
    return res


def local_runs(since, until, queue_dir, pin_names=(), known_families=None):
    fam, day = {}, {}
    seen_lines = set()
    if known_families is None:
        known_families = set()
    for current, dirs, names in os.walk(queue_dir, followlinks=False):
        dirs[:] = [d for d in dirs if not os.path.islink(os.path.join(current, d))]
        for name in sorted(names):
            if not name.startswith("fq-run-") or not name.endswith(".log"):
                continue
            path = os.path.join(current, name)
            if os.path.islink(path):
                continue
            try:
                with open(path, encoding="utf-8", errors="replace") as fh:
                    lines = fh.readlines()
            except OSError:
                continue
            for raw in lines:
                line = raw.strip()
                if line in seen_lines:
                    continue
                seen_lines.add(line)
                m = END_LINE.match(line)
                if not m:
                    continue
                date_text, hh, mi, jid, turns, den = m.groups()
                year_match = YEAR_IN_NAME.search(name)
                if len(date_text.split("-")) == 3:
                    year, month, daynum = (int(v) for v in date_text.split("-"))
                    years = [year]
                else:
                    month, daynum = (int(v) for v in date_text.split("-"))
                    if year_match:
                        years = [int(year_match.group(1))]
                    else:
                        years = range(since.year, until.astimezone(since.tzinfo).year + 1)
                fits = 0
                for year in years:
                    try:
                        t = datetime(year, month, daynum, int(hh), int(mi), tzinfo=since.tzinfo)
                    except ValueError:
                        continue
                    if since <= t < until:
                        fits += 1
                if fits != 1:
                    continue
                if not ID_PATTERN.match(jid):
                    print("warning: skipping invalid job id: " + jid, file=sys.stderr)
                    continue
                fam_id = family(jid, pin_names)
                if fam_id not in known_families:
                    continue
                r = fam.setdefault(fam_id, [0, 0, 0])
                r[0] += 1
                r[1] += int(turns or 0)
                r[2] += int(den)
                key = f"{month:02d}-{daynum:02d}"
                dd = day.setdefault(key, [0, 0])
                dd[0] += 1
                dd[1] += int(den)
    return fam, day


def parse_window(value):
    dt = parse_ts(value)
    if dt is None:
        raise ValueError("bad timestamp: " + str(value))
    return dt


def cell(value):
    if isinstance(value, str) and value and value[0] in "=+-@":
        return "'" + value
    return value


def md_cell(value):
    text = str(value).replace("|", chr(92) + "|")
    if text and text[0] in "=+-@":
        return "'" + text
    return text


def main(argv=None):
    ap = argparse.ArgumentParser()
    ap.add_argument("--since", required=True)
    ap.add_argument("--until")
    ap.add_argument("--out")
    ap.add_argument("--transcripts")
    ap.add_argument("--queue")
    ap.add_argument("--repo")
    ap.add_argument("--api-ledger")
    ap.add_argument("--weights")
    ap.add_argument("--pin-names", default="")
    ap.add_argument("--branch", default="master")
    ap.add_argument("--skip-older-files", action="store_true")
    a = ap.parse_args(argv)
    transcripts = a.transcripts or os.environ.get("AF_TRANSCRIPTS")
    if not transcripts or not os.path.isdir(transcripts):
        fail("--transcripts is required (or set AF_TRANSCRIPTS) and must be a directory")
    queue_dir = a.queue or os.environ.get("AF_QUEUE")
    if not queue_dir or not os.path.isdir(queue_dir):
        fail("--queue is required (or set AF_QUEUE) and must be a directory")
    repo = a.repo or os.environ.get("AF_REPO") or None
    if repo:
        if not os.path.isdir(repo):
            fail("--repo is not a directory: " + repo)
        try:
            check = subprocess.run(["git", "-C", repo, "rev-parse", "--git-dir"],
                                  capture_output=True, text=True, errors="replace", timeout=60)
        except Exception:
            fail("--repo is not a git repo: " + repo)
        if check.returncode != 0:
            fail("--repo is not a git repo: " + repo)
    api_ledger = a.api_ledger or os.environ.get("AF_API_LEDGER") or None
    if api_ledger and not os.path.isfile(api_ledger):
        fail("--api-ledger is not a file: " + api_ledger)
    try:
        since = parse_window(a.since)
    except ValueError as exc:
        fail(str(exc))
    if a.until:
        try:
            until = parse_window(a.until)
        except ValueError as exc:
            fail(str(exc))
        if until <= since:
            fail("--until must be after --since")
    else:
        until = datetime.now(timezone.utc)
    rates, weights = RATES, WEIGHTS
    if a.weights:
        try:
            rates, weights = load_weights(a.weights)
        except ValueError as exc:
            fail("--weights: " + str(exc))
    pin_names = tuple(p.strip() for p in a.pin_names.split(",") if p.strip())
    out = a.out or os.path.join(".", "job-cost-" + a.since)
    if os.path.islink(out):
        fail("--out is a symlink: " + out)
    if os.path.exists(out) and not os.path.isdir(out):
        fail("--out is not a directory: " + out)
    try:
        os.makedirs(out, exist_ok=True)
    except OSError:
        fail("--out cannot be created: " + out)
    if os.path.islink(os.path.join(out, "job-cost.csv")) or os.path.islink(os.path.join(out, "job-cost.md")):
        fail("--out contains a symlinked output file")
    known = known_jobs(queue_dir)
    families = set(family(j, pin_names) for j in known)
    rec, tot, nf, skipped, unknown = scan(since, until, known, transcripts, pin_names, rates, weights, a.skip_older_files)
    try:
        api = api_costs(since, until, api_ledger, families, pin_names)
    except OSError:
        fail("--api-ledger cannot be read: " + api_ledger)
    commit_fams = sorted(set(families) | set(rec))
    try:
        lines = commit_lines(since, until, commit_fams, repo, a.branch)
    except ValueError as exc:
        fail(str(exc))
    state = {}
    for j, states in known.items():
        state.setdefault(family(j, pin_names), set()).update(states)
    lr, lday = local_runs(since, until, queue_dir, pin_names, families)
    rows = []
    for j, r in sorted(rec.items(), key=lambda kv: -(kv[1]["direct"] + kv[1]["carried"] + kv[1]["sub"])):
        c, added = lines.get(j, [0, 0])
        rows.append([j, "/".join(sorted(state.get(j, []))), round(r["direct"]),
                     round(r["carried"]), round(r["sub"]), r["calls"],
                     r["first"].astimezone(timezone.utc).strftime("%m-%d %H:%M") if r["first"] else "",
                     r["last"].astimezone(timezone.utc).strftime("%m-%d %H:%M") if r["last"] else "", c, added]
                    + lr.get(j, [0, 0, 0]) + [round(api.get(j, 0.0), 2)])
    for j in sorted(set(lr) - set(rec)):
        rows.append([j, "/".join(sorted(state.get(j, []))), 0, 0, 0, 0, "", "", 0, 0] + lr[j] + [round(api.get(j, 0.0), 2)])
    for j in sorted(set(api) - set(rec) - set(lr)):
        rows.append([j, "/".join(sorted(state.get(j, []))), 0, 0, 0, 0, "", "", 0, 0, 0, 0, 0, round(api[j], 2)])
    seen_rows = set(r[0] for r in rows)
    for j in sorted(set(lines) - seen_rows):
        if lines[j][0] or lines[j][1]:
            rows.append([j, "/".join(sorted(state.get(j, []))), 0, 0, 0, 0, "", "", lines[j][0], lines[j][1], 0, 0, 0, round(api.get(j, 0.0), 2)])
    with open(os.path.join(out, "job-cost.csv"), "w", newline="", encoding="utf-8") as fh:
        w = csv.writer(fh)
        w.writerow(["job", "queue_state", "direct_units", "carried_units",
                    "subagent_units", "calls", "first_utc", "last_utc",
                    "master_commits", "master_lines_added", "local_runs",
                    "local_turns", "denied_calls", "api_usd"])
        for row in rows:
            w.writerow([cell(v) for v in row])
    direct_total = sum(r[2] for r in rows)
    carried_total = sum(r[3] for r in rows)
    sub_total = sum(r[4] for r in rows)
    all_total = tot["all"]
    direct_pct = 100 * direct_total / all_total if all_total else 0
    carried_pct = 100 * carried_total / all_total if all_total else 0
    sub_pct = 100 * sub_total / all_total if all_total else 0
    with open(os.path.join(out, "job-cost.md"), "w", encoding="utf-8") as fh:
        fh.write("# Per-job Claude cost, local-queue jobs, " + a.since + " to " + (a.until or "now") + chr(10) + chr(10))
        fh.write("Transcript files read: " + str(nf) + ". Claude units in window: " + format(all_total / 1e6, ".1f") + "M; tied to a local job directly: " + format(direct_total / 1e6, ".1f") + "M (" + format(direct_pct, ".0f") + "%), by carry within a turn: " + format(carried_total / 1e6, ".1f") + "M (" + format(carried_pct, ".0f") + "%), by a subagent's first prompt: " + format(sub_total / 1e6, ".1f") + "M (" + format(sub_pct, ".0f") + "%)." + chr(10) + chr(10))
        fh.write("| job | state | direct M | carried M | subagent M | calls | master commits | lines added | local runs | denied calls | api_usd |" + chr(10))
        fh.write("|---|---|---|---|---|---|---|---|---|---|---|" + chr(10))
        for r in rows[:80]:
            fh.write("| " + md_cell(r[0]) + " | " + md_cell(r[1]) + " | " + format(r[2] / 1e6, ".2f") + " | " + format(r[3] / 1e6, ".2f") + " | " + format(r[4] / 1e6, ".2f") + " | " + str(r[5]) + " | " + str(r[8]) + " | " + str(r[9]) + " | " + str(r[10]) + " | " + str(r[12]) + " | " + format(r[13], ".2f") + " |" + chr(10))
        fh.write(chr(10) + "## Denied tool calls per local run, by day" + chr(10) + chr(10) + "| day | runs | denied | per run |" + chr(10) + "|---|---|---|---|" + chr(10))
        for k in sorted(lday):
            n, dn = lday[k]
            fh.write("| " + md_cell(k) + " | " + str(n) + " | " + str(dn) + " | " + format(dn / n if n else 0, ".2f") + " |" + chr(10))
    print("skipped " + str(skipped) + " malformed transcript line(s)", file=sys.stderr)
    for model in sorted(unknown):
        print("warning: unknown claude model " + model + " (weight 1.0)", file=sys.stderr)
    print("files " + str(nf) + "; all " + format(all_total / 1e6, ".1f") + "M direct " + format(direct_total / 1e6, ".1f") + "M carried " + format(carried_total / 1e6, ".1f") + "M subagent " + format(sub_total / 1e6, ".1f") + "M; jobs " + str(len(rows)) + "; out " + out)


if __name__ == "__main__":
    main()
