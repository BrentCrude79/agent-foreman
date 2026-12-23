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
chronology) decides carry within a file. A call copied into a second
transcript (a resumed session) counts once, in the first file read.
"""
import argparse
import csv
import io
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
ID_PATTERN = re.compile(r"^[A-Za-z0-9][A-Za-z0-9._-]{0,127}$")
ID_TOKEN = re.compile(r"[A-Za-z0-9][A-Za-z0-9._-]*")
END_LINE = re.compile(
    r"^((?:[0-9]{4}-[0-9][0-9]-[0-9][0-9])|(?:[0-9][0-9]-[0-9][0-9])) "
    r"([0-9][0-9]):([0-9][0-9]) end ([^ ]+) rc=[^ ]+ Outcome: [^ ]+ "
    r"\(turns: ([0-9]{0,9}), wall: [0-9]+s, changes: [^ ]+, denied tool calls: ([0-9]{1,9})\)"
)
YEAR_IN_NAME = re.compile(r"(?<![0-9])((?:19|20)[0-9][0-9])(?![0-9])")
PRINTABLE_MODEL = re.compile(r"^claude[A-Za-z0-9._-]{0,60}$")
USAGE_KEYS = ("input_tokens", "cache_creation_input_tokens", "cache_read_input_tokens", "output_tokens")
MAX_TOKENS = 10 ** 12
MAX_RATE = 10 ** 6
MAX_COST = 10 ** 9
SUFFIXES = (".md", ".job", ".log", ".out", ".report")


def fail(message):
    print("error: " + message, file=sys.stderr)
    sys.exit(2)


def is_number(value):
    return isinstance(value, (int, float)) and not isinstance(value, bool) and 0 <= value <= MAX_RATE


def warn_count(count, what):
    # Counts only: the skipped text could be anything, so it is never printed.
    if count:
        print("warning: " + str(count) + " " + what, file=sys.stderr)


def walk(top, problems):
    """os.walk without links; a folder that cannot be read is counted."""
    for current, dirs, files in os.walk(top, followlinks=False, onerror=lambda exc: problems.append(1)):
        dirs[:] = sorted(d for d in dirs if not os.path.islink(os.path.join(current, d)))
        yield current, dirs, sorted(files)


def family(jid, pin_names=()):
    pins = set(pin_names)
    parts = [p for p in jid.split("-") if p not in pins]
    while len(parts) > 1 and re.match(r"^k[0-9]+$", parts[-1]):
        parts.pop()
    return "-".join(parts) or jid


def known_jobs(queue_dir):
    ids = {}
    invalid, problems = 0, []
    for state in QUEUE_SUBFOLDERS:
        folder = os.path.join(queue_dir, state)
        if os.path.islink(folder) or not os.path.isdir(folder):
            continue
        try:
            names = sorted(os.listdir(folder))
        except OSError:
            problems.append(1)
            continue
        for name in names:
            path = os.path.join(folder, name)
            if not name.endswith(".job") or os.path.islink(path):
                continue
            try:
                with open(path, encoding="utf-8-sig", errors="replace") as fh:
                    first = fh.readline().split()
            except OSError:
                problems.append(1)
                continue
            if not first:
                continue
            if not ID_PATTERN.match(first[0]):
                invalid += 1
                continue
            ids.setdefault(first[0], set()).add(state)
    warn_count(invalid, "job file(s) skipped: invalid job id")
    warn_count(len(problems), "queue file(s) or folder(s) could not be read")
    return ids


def weight(model, weights=WEIGHTS):
    if not isinstance(model, str) or not model.lower().startswith("claude"):
        return None
    m = model.lower()
    names = [k for k in weights if k in m]
    return weights[max(names, key=len)] if names else 1.0


def is_unknown_claude(model, weights=WEIGHTS):
    if not isinstance(model, str) or not model.lower().startswith("claude"):
        return False
    m = model.lower()
    return not any(k in m for k in weights)


def parse_ts(value, zone=timezone.utc):
    if not isinstance(value, str):
        return None
    try:
        dt = datetime.fromisoformat(value.replace("Z", "+00:00"))
    except Exception:
        return None
    if dt.tzinfo is None:
        dt = dt.replace(tzinfo=zone)
    return dt


def ids_in(text, families, pin_names=()):
    if not isinstance(text, str):
        return []
    fam_set = set(families)
    out = []
    for tok in ID_TOKEN.findall(text):
        cand = tok.rstrip(".,;:!?)]}\"'")
        f = family(cand, pin_names)
        if f not in fam_set:
            for suffix in SUFFIXES:
                if cand.lower().endswith(suffix):
                    f = family(cand[:-len(suffix)], pin_names)
                    break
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
        with open(path, encoding="utf-8-sig") as fh:
            data = json.load(fh)
    except OSError:
        raise ValueError("cannot read weights file")
    except Exception:
        raise ValueError("bad weights file")
    if not isinstance(data, dict):
        raise ValueError("weights file must be a JSON object")
    if set(data) - {"rates", "weights"}:
        raise ValueError("weights file may only contain rates and weights")
    rates = RATES
    if "rates" in data:
        raw = data["rates"]
        if not isinstance(raw, (list, tuple)) or len(raw) != 4 or not all(is_number(v) for v in raw):
            raise ValueError("rates must be exactly four numbers from 0 to 1000000")
        rates = tuple(float(v) for v in raw)
    weights = WEIGHTS
    if "weights" in data:
        raw = data["weights"]
        if not isinstance(raw, dict) or not raw:
            raise ValueError("weights must be a mapping of name to a number from 0 to 1000000")
        checked = {}
        for key, value in raw.items():
            if not isinstance(key, str) or not key or not is_number(value):
                raise ValueError("weights must be a mapping of name to a number from 0 to 1000000")
            checked[key.lower()] = float(value)
        weights = checked
    if "rates" not in data and "weights" not in data:
        raise ValueError("weights file must contain rates and/or weights")
    return rates, weights


def valid_usage(usage):
    if not isinstance(usage, dict) or "input_tokens" not in usage or "output_tokens" not in usage:
        return False
    for key in USAGE_KEYS:
        value = usage.get(key, 0)
        if not isinstance(value, int) or isinstance(value, bool) or not 0 <= value <= MAX_TOKENS:
            return False
    return True


def units_for(usage, model, rates=RATES, weights=WEIGHTS):
    w = weight(model, weights)
    if w is None or not valid_usage(usage):
        return None
    total = 0.0
    for key, rate in zip(USAGE_KEYS, rates):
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


def tool_ids(blocks, families, pin_names):
    ids = []
    for b in blocks:
        if b.get("type") == "tool_use" and b.get("input"):
            for j in ids_in(json.dumps(b["input"]), families, pin_names):
                if j not in ids:
                    ids.append(j)
    return ids


def scan(since, until, known, transcripts_dir, pin_names=(), rates=RATES, weights=WEIGHTS, skip_older=False):
    families = set(family(j, pin_names) for j in known)
    files, problems = [], []

    def is_sub(path):
        # Only folders below --transcripts count, not a parent that happens to be named subagents.
        return "subagents" in os.path.relpath(path, transcripts_dir).replace(os.sep, "/").split("/")[:-1]

    for current, dirs, names in walk(transcripts_dir, problems):
        for name in names:
            if name.endswith(".jsonl"):
                path = os.path.join(current, name)
                if not os.path.islink(path):
                    files.append(path)
    files.sort(key=lambda f: (is_sub(f), f))
    rec = defaultdict(lambda: {"direct": 0.0, "carried": 0.0, "calls": 0,
                                "first": None, "last": None, "sub": 0.0})
    tot = {"all": 0.0, "direct": 0.0, "carried": 0.0, "sub": 0.0}
    skipped = 0
    unknown = set()
    counted = {}  # call id -> the job ids it was counted with
    read_count = 0
    for f in files:
        sub = is_sub(f)
        calls, order = {}, []
        sub_ids = []
        first_turn_seen = False
        early = []  # calls of this turn from before the window: they can still set carry
        try:
            if skip_older and os.path.getmtime(f) < since.timestamp():
                continue
            fh = open(f, encoding="utf-8-sig", errors="replace")
        except OSError:
            problems.append(1)
            continue
        read_count += 1
        with fh:
            for line in fh:
                if not line.strip():
                    continue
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
                        for c in early:
                            c["raw"] = []
                        early = []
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
                if t >= until:
                    continue  # nothing after the window counts, and a late repeat must not change a call in it
                if t < since and mid in calls and calls[mid]["t"] >= since:
                    continue  # the same for a repeat stamped before the window
                if mid not in calls:
                    calls[mid] = {"t": t, "ids": [], "raw": [], "model": model, "u": usage, "out": -1}
                    order.append(("call", mid))
                    if t < since:
                        early.append(calls[mid])
                c = calls[mid]
                if c["t"] < since:
                    c["raw"].extend(content)
                else:
                    c["ids"].extend(j for j in tool_ids(content, families, pin_names) if j not in c["ids"])
                out_tokens = usage.get("output_tokens", 0)
                if out_tokens >= c["out"]:
                    c["out"], c["u"], c["model"] = out_tokens, usage, model
        carry = []
        for kind, x in order:
            if kind == "turn":
                carry = []
                continue
            c = calls[x]
            if c["t"] < since:
                if c["raw"] and weight(c["model"], weights) is not None:
                    carry = tool_ids(c["raw"], families, pin_names) or carry
                continue
            if x in counted:
                carry = list(counted[x]) or carry
                continue
            units = units_for(c["u"], c["model"], rates, weights)
            if units is None:
                continue
            counted[x] = c["ids"]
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
    warn_count(len(problems), "transcript file(s) or folder(s) could not be read")
    return rec, tot, read_count, skipped, unknown


def api_costs(since, until, api_ledger, families=(), pin_names=()):
    out = defaultdict(float)
    if not api_ledger:
        return out
    columns = {"timestamp": 0, "job": 1, "cost_usd": 2}
    bad = 0
    with open(api_ledger, encoding="utf-8-sig", errors="replace", newline="") as fh:
        for number, row in enumerate(csv.reader(fh)):
            names = [v.strip().lower() for v in row]
            if number == 0 and "cost_usd" in names:
                job = "job" if "job" in names else "name"
                if "timestamp" not in names or job not in names:
                    raise ValueError("--api-ledger header needs timestamp, job (or name) and cost_usd")
                columns = {"timestamp": names.index("timestamp"), "job": names.index(job),
                           "cost_usd": names.index("cost_usd")}
                continue
            if not row:
                continue
            if len(row) <= max(columns.values()):
                bad += 1
                continue
            ts = parse_ts(row[columns["timestamp"]], since.tzinfo)
            try:
                cost = float(row[columns["cost_usd"]])
            except ValueError:
                cost = -1.0
            if ts is None or not 0 <= cost <= MAX_COST:
                bad += 1
                continue
            if not since <= ts < until:
                continue
            ids = ids_in(row[columns["job"]], families, pin_names)
            for j in ids:
                out[j] += cost / len(ids)
    warn_count(bad, "API ledger row(s) skipped: bad time or cost")
    return out


def commit_lines(since, until, fams, repo, branch="master"):
    res = defaultdict(lambda: [0, 0])
    if not repo:
        return res
    try:
        result = subprocess.run(
            ["git", "-C", repo, "log", branch,
             "--since=" + since.isoformat(), "--until=" + until.isoformat(),
             "--format=@%ct %s", "--numstat"],
            capture_output=True, text=True, errors="replace", timeout=600)
    except Exception:
        raise ValueError("git log failed or timed out")
    if result.returncode != 0:
        detail = (result.stderr or "").strip().splitlines()
        raise ValueError("git log failed: " + (detail[0] if detail else "exit " + str(result.returncode)))
    cur = []
    for line in result.stdout.splitlines():
        if line.startswith("@"):
            stamp, _, subj = line[1:].partition(" ")
            cur = []
            # git's --until includes the instant itself; every other source here leaves it out.
            if not since.timestamp() <= int(stamp) < until.timestamp():
                continue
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
    invalid, problems = 0, []
    if known_families is None:
        known_families = set()
    for current, dirs, names in walk(queue_dir, problems):
        for name in names:
            if not name.startswith("fq-run-") or not name.endswith(".log"):
                continue
            path = os.path.join(current, name)
            if os.path.islink(path):
                continue
            try:
                with open(path, encoding="utf-8-sig", errors="replace") as fh:
                    lines = fh.readlines()
            except OSError:
                problems.append(1)
                continue
            name_years = set(YEAR_IN_NAME.findall(name))
            name_year = int(name_years.pop()) if len(name_years) == 1 else None
            last_month = None
            for raw in lines:
                line = raw.strip()
                m = END_LINE.match(line)
                if not m:
                    continue
                date_text, hh, mi, jid, turns, den = m.groups()
                if len(date_text.split("-")) == 3:
                    year, month, daynum = (int(v) for v in date_text.split("-"))
                    years = [year]
                else:
                    month, daynum = (int(v) for v in date_text.split("-"))
                    if name_year:
                        # A log that runs past New Year: the month falls back from December to January.
                        if last_month is not None and last_month - month >= 6:
                            name_year += 1
                        last_month = month
                        years = [name_year]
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
                        when = t
                if fits != 1:
                    continue
                if (when, line) in seen_lines:
                    continue
                seen_lines.add((when, line))
                if not ID_PATTERN.match(jid):
                    invalid += 1
                    continue
                fam_id = family(jid, pin_names)
                if fam_id not in known_families:
                    continue
                r = fam.setdefault(fam_id, [0, 0, 0])
                r[0] += 1
                r[1] += int(turns or 0)
                r[2] += int(den)
                key = when.strftime("%Y-%m-%d")
                dd = day.setdefault(key, [0, 0])
                dd[0] += 1
                dd[1] += int(den)
    warn_count(invalid, "run log line(s) skipped: invalid job id")
    warn_count(len(problems), "run log(s) or queue folder(s) could not be read")
    return fam, day


def parse_window(value):
    dt = parse_ts(value)
    if dt is None:
        raise ValueError("--since and --until must be ISO dates or times")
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


def write_outputs(out, outputs):
    """Write every file beside its target, then swap them in, so a failed write leaves the old pair."""
    temps = []
    if any(os.path.isdir(os.path.join(out, name)) for name, _ in outputs):
        fail("--out cannot be written: " + out)
    try:
        for name, text in outputs:
            temps.append((os.path.join(out, name + ".tmp"), os.path.join(out, name)))
            with open(temps[-1][0], "w", newline="", encoding="utf-8") as fh:
                fh.write(text)
        for temp, target in temps:
            os.replace(temp, target)
    except OSError:
        for temp, _ in temps:
            try:
                os.remove(temp)
            except OSError:
                pass
        fail("--out cannot be written: " + out)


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
        if until <= since:
            fail("--since is in the future")
    if not a.branch or a.branch.startswith("-"):
        fail("--branch is not a branch name")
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
    for name in ("job-cost.csv", "job-cost.md", "job-cost.csv.tmp", "job-cost.md.tmp"):
        if os.path.islink(os.path.join(out, name)):
            fail("--out contains a symlinked output file")
    known = known_jobs(queue_dir)
    families = set(family(j, pin_names) for j in known)
    rec, tot, nf, skipped, unknown = scan(since, until, known, transcripts, pin_names, rates, weights, a.skip_older_files)
    try:
        api = api_costs(since, until, api_ledger, families, pin_names)
    except (OSError, csv.Error):
        fail("--api-ledger cannot be read: " + api_ledger)
    except ValueError as exc:
        fail(str(exc))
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
                     r["first"].astimezone(timezone.utc).strftime("%Y-%m-%d %H:%M") if r["first"] else "",
                     r["last"].astimezone(timezone.utc).strftime("%Y-%m-%d %H:%M") if r["last"] else "", c, added]
                    + lr.get(j, [0, 0, 0]) + [round(api.get(j, 0.0), 2)])
    others = set(lr) | set(api) | set(j for j in lines if lines[j][0])
    for j in sorted(others - set(rec)):
        rows.append([j, "/".join(sorted(state.get(j, []))), 0, 0, 0, 0, "", ""]
                    + list(lines.get(j, [0, 0])) + lr.get(j, [0, 0, 0]) + [round(api.get(j, 0.0), 2)])
    with io.StringIO(newline="") as fh:
        w = csv.writer(fh)
        w.writerow(["job", "queue_state", "direct_units", "carried_units",
                    "subagent_units", "calls", "first_utc", "last_utc",
                    "master_commits", "master_lines_added", "local_runs",
                    "local_turns", "denied_calls", "api_usd"])
        for row in rows:
            w.writerow([cell(v) for v in row])
        csv_text = fh.getvalue()
    direct_total, carried_total, sub_total = tot["direct"], tot["carried"], tot["sub"]
    all_total = tot["all"]
    direct_pct = 100 * direct_total / all_total if all_total else 0
    carried_pct = 100 * carried_total / all_total if all_total else 0
    sub_pct = 100 * sub_total / all_total if all_total else 0
    with io.StringIO() as fh:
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
        md_text = fh.getvalue()
    write_outputs(out, [("job-cost.csv", csv_text), ("job-cost.md", md_text)])
    print("skipped " + str(skipped) + " malformed transcript line(s)", file=sys.stderr)
    odd = [m for m in unknown if not PRINTABLE_MODEL.match(m)]
    warn_count(len(odd), "unknown claude model(s) with an unusual name (weight 1.0)")
    for model in sorted(unknown.difference(odd)):
        print("warning: unknown claude model " + model + " (weight 1.0)", file=sys.stderr)
    print("files " + str(nf) + "; all " + format(all_total / 1e6, ".1f") + "M direct " + format(direct_total / 1e6, ".1f") + "M carried " + format(carried_total / 1e6, ".1f") + "M subagent " + format(sub_total / 1e6, ".1f") + "M; jobs " + str(len(rows)) + "; out " + out)


if __name__ == "__main__":
    main()
