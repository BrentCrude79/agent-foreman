"""Per-job Claude cost for local-queue jobs.

For every Claude call (main sessions and subagents) in the window, find the
local-queue jobs it worked on:
  direct  - a known job id appears in the call's tool inputs;
  carried - the call names no job, but an earlier call in the same turn of
            the same session did (a turn ends at the next real user or
            peer message). Carried units are kept apart so a reader can
            use the direct figure alone as the lower bound.
A call naming several jobs splits its units evenly. Calls by local or
outside models are skipped. Job families fold continuations and pins:
dr-x-1221-k2 and dr-x-PIN1-1221 count under dr-x-1221 when PIN1 is given
with --pin-names.

Units: input 1, cache write 1.25, cache read 0.1, output 5 per token,
times the model weight (opus 1.0, sonnet 0.6, haiku 0.2, fable 1.0).

Usage: python -I job_cost.py --since 2026-12-13 [--until 2026-12-20]
  --transcripts DIR --queue DIR [--out DIR] [--weights FILE]
  [--pin-names PIN1,PIN2] [--repo DIR] [--api-ledger FILE]
Writes job-cost.csv and job-cost.md in --out (default ./job-cost-<since>).
Locations come from flags or, failing that, AF_TRANSCRIPTS, AF_QUEUE,
AF_REPO and AF_API_LEDGER. No machine-specific default is used.
"""
import argparse
import csv
import glob
import json
import os
import re
import subprocess
import sys
from collections import defaultdict
from datetime import datetime, timezone

RATES = (1.0, 1.25, 0.1, 5.0)
WEIGHTS = {"opus": 1.0, "sonnet": 0.6, "haiku": 0.2, "fable": 1.0}
QUEUE_SUBFOLDERS = ("done", "held", "pending", "running", "cancelled", "failed")
ID_TOKEN = re.compile(r"[A-Za-z0-9][A-Za-z0-9_.-]{4,}")
END_LINE = re.compile(
    r"^(\d\d)-(\d\d) (\d\d):(\d\d) end (\S+) rc=\S+ Outcome: \S+ "
    r"\(turns: (\d*), wall: \d+s, changes: \S+, denied tool calls: (\d+)\)"
)


def family(jid, pin_names=()):
    j = re.sub(r"-k\d+$", "", jid)
    for pin in pin_names:
        if pin:
            j = re.sub(r"-" + re.escape(pin) + r"(?=-|$)", "", j)
    j = re.sub(r"-k\d+$", "", j)
    return j


def known_jobs(queue_dir):
    ids = {}
    for sub in QUEUE_SUBFOLDERS:
        for f in glob.glob(os.path.join(queue_dir, sub, "*.job")):
            try:
                with open(f, encoding="utf-8", errors="replace") as fh:
                    first = fh.readline().split()
                if first:
                    ids[first[0]] = sub
            except OSError:
                pass
    return ids


def weight(model, weights=WEIGHTS):
    m = (model or "").lower()
    if "claude" not in m and not any(k in m for k in weights):
        return None
    for k, w in weights.items():
        if k in m:
            return w
    return 1.0


def parse_ts(s):
    try:
        return datetime.fromisoformat(s.replace("Z", "+00:00"))
    except Exception:
        return None


def ids_in(text, known, pin_names=()):
    out = []
    for tok in ID_TOKEN.findall(text or ""):
        t = tok
        if "/" in t:
            t = t.rsplit("/", 1)[-1]
        for c in (t,):
            c2 = re.sub(r"\.(md|job|log|out|report)$", "", c)
            if c2 in known:
                f = family(c2, pin_names)
                if f not in out:
                    out.append(f)
                break
    return out


def is_turn_start(o):
    if o.get("type") != "user" or o.get("isMeta"):
        return False
    c = o.get("message", {}).get("content")
    if isinstance(c, str):
        return True
    if isinstance(c, list):
        return any(isinstance(b, dict) and b.get("type") == "text" for b in c)
    return False


def load_weights(path):
    with open(path, encoding="utf-8") as fh:
        data = json.load(fh)
    rates = tuple(data.get("rates", RATES))
    if len(rates) != 4:
        raise ValueError("weights file rates must have exactly four numbers")
    weights = data.get("weights", data)
    if not isinstance(weights, dict) or not weights:
        raise ValueError("weights file must contain a weights mapping")
    return tuple(float(r) for r in rates), dict(weights)


def units_for(usage, model, rates=RATES, weights=WEIGHTS):
    w = weight(model, weights)
    if w is None:
        return None
    u = usage or {}
    return w * (rates[0] * (u.get("input_tokens") or 0)
                + rates[1] * (u.get("cache_creation_input_tokens") or 0)
                + rates[2] * (u.get("cache_read_input_tokens") or 0)
                + rates[3] * (u.get("output_tokens") or 0))


def scan(since, until, known, transcripts_dir, pin_names=(), rates=RATES, weights=WEIGHTS):
    files = []
    for f in glob.glob(os.path.join(transcripts_dir, "**", "*.jsonl"), recursive=True):
        try:
            if datetime.fromtimestamp(os.stat(f).st_mtime, timezone.utc) >= since:
                files.append(f)
        except OSError:
            pass
    files.sort(key=lambda f: ("subagents" in f.replace(os.sep, "/").split("/"), f))
    seen = set()
    rec = defaultdict(lambda: {"direct": 0.0, "carried": 0.0, "calls": 0,
                                "first": None, "last": None, "sub": 0.0})
    tot = {"all": 0.0, "direct": 0.0, "carried": 0.0}
    for f in files:
        sub = "subagents" in f.replace(os.sep, "/").split("/")
        calls, order = {}, []
        sub_ids = None
        try:
            fh = open(f, encoding="utf-8", errors="replace")
        except OSError:
            continue
        with fh:
            for line in fh:
                try:
                    o = json.loads(line)
                except Exception:
                    continue
                if not isinstance(o, dict):
                    continue
                if o.get("type") == "user":
                    if is_turn_start(o):
                        c = o["message"]["content"]
                        txt = c if isinstance(c, str) else " ".join(
                            b.get("text", "") for b in c if isinstance(b, dict))
                        if sub and sub_ids is None:
                            sub_ids = ids_in(txt, known, pin_names)
                        order.append(("turn", ids_in(txt, known, pin_names)))
                    continue
                if o.get("type") != "assistant":
                    continue
                try:
                    m = o["message"]
                    mid, u = m.get("id"), m.get("usage") or {}
                    t = parse_ts(o["timestamp"])
                except Exception:
                    continue
                if not mid or not t:
                    continue
                if mid not in calls:
                    calls[mid] = {"t": t, "ids": [], "model": m.get("model"),
                                   "u": u, "out": -1}
                    order.append(("call", mid))
                c = calls[mid]
                for b in m.get("content") or []:
                    if isinstance(b, dict) and b.get("type") == "tool_use":
                        for j in ids_in(json.dumps(b.get("input")), known, pin_names):
                            if j not in c["ids"]:
                                c["ids"].append(j)
                out = u.get("output_tokens", 0) or 0
                if out >= c["out"]:
                    c["out"], c["u"], c["model"] = out, u, m.get("model")
        carry = []
        for kind, x in order:
            if kind == "turn":
                carry = list(x)
                continue
            c = calls[x]
            if x in seen:
                if c["ids"]:
                    carry = list(c["ids"])
                continue
            seen.add(x)
            units = units_for(c["u"], c["model"], rates, weights)
            if units is None or not (since <= c["t"] < until) or not c["u"]:
                if c["ids"]:
                    carry = list(c["ids"])
                continue
            tot["all"] += units
            if sub and sub_ids:
                ids, how = sub_ids, "direct"
            elif c["ids"]:
                ids, how = c["ids"], "direct"
                carry = list(c["ids"])
            elif carry:
                ids, how = carry, "carried"
            else:
                continue
            tot[how] += units
            for j in ids:
                r = rec[j]
                r[how] += units / len(ids)
                if sub:
                    r["sub"] += units / len(ids)
                r["calls"] += 1
                r["first"] = min(r["first"] or c["t"], c["t"])
                r["last"] = max(r["last"] or c["t"], c["t"])
    return rec, tot, len(files)


def api_costs(since, api_ledger):
    out = defaultdict(float)
    if not api_ledger:
        return out
    try:
        with open(api_ledger, encoding="utf-8", errors="replace") as fh:
            for row in csv.reader(fh):
                if len(row) < 3:
                    continue
                txt = " ".join(row)
                ts = parse_ts(row[0]) if row else None
                if ts and ts.tzinfo is None:
                    ts = ts.replace(tzinfo=timezone.utc)
                if ts and ts < since:
                    continue
                cost = None
                for v in reversed(row):
                    try:
                        cost = float(v)
                        break
                    except ValueError:
                        pass
                if cost is None:
                    continue
                out[txt] += cost
    except OSError:
        pass
    return out


def commit_lines(since, fams, repo):
    res = defaultdict(lambda: [0, 0])
    if not repo:
        return res
    try:
        log = subprocess.run(["git", "-C", repo, "log", "master",
                             "--since=" + since.strftime("%Y-%m-%d"),
                             "--format=@%s", "--numstat"],
                            capture_output=True, text=True, errors="replace",
                            timeout=600).stdout
    except Exception:
        return res
    cur = []
    for line in log.splitlines():
        if line.startswith("@"):
            subj = line[1:]
            cur = [f for f in fams if re.search(
                r"(?<![A-Za-z0-9])" + re.escape(f) + r"(?![A-Za-z0-9])", subj)]
            if not cur:
                short = {f: re.sub(r"-\d{4}$", "", f) for f in fams}
                cur = [f for f, s in short.items() if len(s) > 6 and re.search(
                    r"(?<![A-Za-z0-9-])" + re.escape(s) + r"(?![A-Za-z0-9])", subj)]
            for f in cur:
                res[f][0] += 1
            continue
        p = line.split("\t")
        if len(p) == 3 and p[0].isdigit() and cur:
            for f in cur:
                res[f][1] += int(p[0]) // len(cur)
    return res


def local_runs(since, until, queue_dir, pin_names=()):
    fam, day = {}, {}
    for f in glob.glob(os.path.join(queue_dir, "fq-run-*.log")):
        try:
            fh = open(f, encoding="utf-8", errors="replace")
        except OSError:
            continue
        with fh:
            for line in fh:
                m = END_LINE.match(line)
                if not m:
                    continue
                mo, d, hh, mi, jid, turns, den = m.groups()
                try:
                    t = datetime(since.year if int(mo) >= since.month else since.year + 1,
                                 int(mo), int(d), int(hh), int(mi), tzinfo=since.tzinfo)
                except ValueError:
                    continue
                if t < since or t > until:
                    continue
                r = fam.setdefault(family(jid, pin_names), [0, 0, 0])
                r[0] += 1
                r[1] += int(turns or 0)
                r[2] += int(den)
                dd = day.setdefault(f"{mo}-{d}", [0, 0])
                dd[0] += 1
                dd[1] += int(den)
    return fam, day


def parse_window(value):
    dt = parse_ts(value)
    if dt is None:
        raise ValueError("bad timestamp: " + value)
    if dt.tzinfo is None:
        dt = dt.replace(tzinfo=timezone.utc)
    return dt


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
    a = ap.parse_args(argv)
    transcripts = a.transcripts or os.environ.get("AF_TRANSCRIPTS")
    if not transcripts:
        ap.error("--transcripts is required (or set AF_TRANSCRIPTS)")
    if not os.path.isdir(transcripts):
        ap.error("--transcripts is not a directory: " + transcripts)
    queue_dir = a.queue or os.environ.get("AF_QUEUE")
    if not queue_dir:
        ap.error("--queue is required (or set AF_QUEUE)")
    if not os.path.isdir(queue_dir):
        ap.error("--queue is not a directory: " + queue_dir)
    repo = a.repo or os.environ.get("AF_REPO") or None
    api_ledger = a.api_ledger or os.environ.get("AF_API_LEDGER") or None
    try:
        since = parse_window(a.since)
    except ValueError as exc:
        ap.error(str(exc))
    until = parse_window(a.until) if a.until else datetime.now(timezone.utc)
    rates, weights = RATES, WEIGHTS
    if a.weights:
        try:
            rates, weights = load_weights(a.weights)
        except (OSError, ValueError, json.JSONDecodeError) as exc:
            ap.error("--weights: " + str(exc))
    pin_names = tuple(p.strip() for p in a.pin_names.split(",") if p.strip())
    out = a.out or os.path.join(".", "job-cost-" + a.since)
    os.makedirs(out, exist_ok=True)
    known = known_jobs(queue_dir)
    rec, tot, nf = scan(since, until, known, transcripts, pin_names, rates, weights)
    lines = commit_lines(since, list(rec.keys()), repo)
    state = {}
    for j, s in known.items():
        state.setdefault(family(j, pin_names), set()).add(s)
    lr, lday = local_runs(since, until, queue_dir, pin_names)
    rows = []
    for j, r in sorted(rec.items(), key=lambda kv: -(kv[1]["direct"] + kv[1]["carried"])):
        c, added = lines.get(j, [0, 0])
        rows.append([j, "/".join(sorted(state.get(j, []))), round(r["direct"]),
                     round(r["carried"]), round(r["sub"]), r["calls"],
                     r["first"].strftime("%m-%d %H:%M") if r["first"] else "",
                     r["last"].strftime("%m-%d %H:%M") if r["last"] else "", c, added]
                    + lr.get(j, [0, 0, 0]))
    for j in sorted(set(lr) - set(rec)):
        rows.append([j, "/".join(sorted(state.get(j, []))), 0, 0, 0, 0, "", "", 0, 0] + lr[j])
    with open(os.path.join(out, "job-cost.csv"), "w", newline="", encoding="utf-8") as fh:
        w = csv.writer(fh)
        w.writerow(["job", "queue_state", "direct_units", "carried_units",
                    "of_which_subagent", "calls", "first_utc", "last_utc",
                    "master_commits", "master_lines_added", "local_runs",
                    "local_turns", "denied_calls"])
        w.writerows(rows)
    with open(os.path.join(out, "job-cost.md"), "w", encoding="utf-8") as fh:
        fh.write(f"# Per-job Claude cost, local-queue jobs, {a.since} to {a.until or 'now'}\n\n")
        fh.write(f"Transcript files read: {nf}. Claude units in window: {tot['all']/1e6:.1f}M; "
                 f"tied to a local job directly: {tot['direct']/1e6:.1f}M "
                 f"({100*tot['direct']/max(tot['all'],1):.0f}%), by carry within a turn: "
                 f"{tot['carried']/1e6:.1f}M ({100*tot['carried']/max(tot['all'],1):.0f}%).\n\n")
        fh.write("| job | state | direct M | carried M | calls | master commits | lines added | local runs | denied calls |\n"
                 "|---|---|---|---|---|---|---|---|---|\n")
        for r in rows[:80]:
            fh.write(f"| {r[0]} | {r[1]} | {r[2]/1e6:.2f} | {r[3]/1e6:.2f} | {r[5]} | {r[8]} | {r[9]} | {r[10]} | {r[12]} |\n")
        fh.write("\n## Denied tool calls per local run, by day\n\n| day | runs | denied | per run |\n|---|---|---|---|\n")
        for k in sorted(lday):
            n, dn = lday[k]
            fh.write(f"| {k} | {n} | {dn} | {dn/max(n,1):.2f} |\n")
    print(f"files {nf}; all {tot['all']/1e6:.1f}M direct {tot['direct']/1e6:.1f}M "
          f"carried {tot['carried']/1e6:.1f}M; jobs {len(rows)}; out {out}")


if __name__ == "__main__":
    main()
