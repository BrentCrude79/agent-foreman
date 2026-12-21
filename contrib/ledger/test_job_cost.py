import csv
import json
import os
import subprocess
import sys
import tempfile
import unittest

HERE = os.path.dirname(os.path.abspath(__file__))
SCRIPT = os.path.join(HERE, "job_cost.py")
USAGE = {"input_tokens": 10, "cache_creation_input_tokens": 0,
         "cache_read_input_tokens": 0, "output_tokens": 10}


def user_line(text):
    return {"type": "user", "message": {"role": "user", "content": text}}


def assistant_line(mid, model, usage, tool_texts):
    content = []
    for t in tool_texts:
        content.append({"type": "tool_use", "name": "Bash", "input": {"command": t}})
    return {"type": "assistant", "timestamp": "2026-12-14T12:00:00Z",
            "message": {"id": mid, "model": model, "usage": usage, "content": content}}


def assistant_at(mid, model, usage, tool_texts, ts):
    line = assistant_line(mid, model, usage, tool_texts)
    line["timestamp"] = ts
    return line


def raw_line(text):
    return text


class JobCostTest(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.root = self.tmp.name
        self.transcripts = os.path.join(self.root, "transcripts")
        self.queue = os.path.join(self.root, "queue")
        self.out = os.path.join(self.root, "out")
        os.makedirs(self.transcripts)
        for sub in ("done", "held", "pending", "running", "cancelled", "failed"):
            os.makedirs(os.path.join(self.queue, sub))

    def tearDown(self):
        self.tmp.cleanup()

    def add_job(self, job_id, sub="done"):
        path = os.path.join(self.queue, sub, job_id + ".job")
        with open(path, "w", encoding="utf-8") as fh:
            fh.write(job_id + " fake job\n")
        return job_id

    def write_transcript(self, name, lines):
        path = os.path.join(self.transcripts, name)
        os.makedirs(os.path.dirname(path), exist_ok=True)
        with open(path, "w", encoding="utf-8") as fh:
            for line in lines:
                fh.write(line if isinstance(line, str) else json.dumps(line))
                fh.write("\n")
        import datetime
        stamp = datetime.datetime(2026, 12, 14, tzinfo=datetime.timezone.utc).timestamp()
        os.utime(path, (stamp, stamp))
        return path

    def write_api(self, name, rows):
        path = os.path.join(self.root, name)
        with open(path, "w", encoding="utf-8", newline="") as fh:
            writer = csv.writer(fh)
            for row in rows:
                writer.writerow(row)
        return path

    def write_log(self, name, lines):
        path = os.path.join(self.queue, name)
        with open(path, "w", encoding="utf-8") as fh:
            for line in lines:
                fh.write(line + "\n")
        return path

    def make_git_repo(self, subject, added_lines):
        repo = os.path.join(self.root, "repo")
        os.makedirs(repo)
        env = dict(os.environ)
        env["GIT_AUTHOR_DATE"] = "2026-12-14T12:00:00Z"
        env["GIT_COMMITTER_DATE"] = "2026-12-14T12:00:00Z"
        subprocess.run(["git", "init", "-b", "master", repo], check=True, capture_output=True, env=env)
        with open(os.path.join(repo, "file.txt"), "w", encoding="utf-8") as fh:
            for _ in range(added_lines):
                fh.write("line\n")
        subprocess.run(["git", "-C", repo, "add", "."], check=True, capture_output=True, env=env)
        subprocess.run(["git", "-C", repo, "-c", "user.email=a@example.invalid", "-c", "user.name=A", "commit", "-m", subject], check=True, capture_output=True, env=env)
        return repo

    def run_cli(self, extra, env_extra=None):
        env = dict(os.environ)
        for key in ("AF_TRANSCRIPTS", "AF_QUEUE", "AF_REPO", "AF_API_LEDGER"):
            env.pop(key, None)
        if env_extra:
            env.update(env_extra)
        cmd = [sys.executable, "-I", SCRIPT, "--since", "2026-12-13",
               "--until", "2026-12-20", "--transcripts", self.transcripts,
               "--queue", self.queue, "--out", self.out] + extra
        return subprocess.run(cmd, env=env, capture_output=True, text=True)

    def rows(self):
        with open(os.path.join(self.out, "job-cost.csv"), newline="",
                  encoding="utf-8") as fh:
            return {r["job"]: r for r in csv.DictReader(fh)}

    def test_direct_call(self):
        self.add_job("dr-x-1221")
        self.write_transcript("a.jsonl", [
            user_line("start"),
            assistant_line("m1", "claude-opus-4", USAGE, ["work on dr-x-1221"]),
        ])
        result = self.run_cli([])
        self.assertEqual(result.returncode, 0, result.stderr)
        row = self.rows()["dr-x-1221"]
        self.assertEqual(row["direct_units"], "60")
        self.assertEqual(row["carried_units"], "0")
        self.assertEqual(row["calls"], "1")

    def test_carried_call_same_turn(self):
        self.add_job("dr-x-1221")
        self.write_transcript("a.jsonl", [
            user_line("start"),
            assistant_line("m1", "claude-opus-4", USAGE, ["work on dr-x-1221"]),
            assistant_line("m2", "claude-opus-4", USAGE, ["follow up"]),
        ])
        result = self.run_cli([])
        self.assertEqual(result.returncode, 0, result.stderr)
        row = self.rows()["dr-x-1221"]
        self.assertEqual(row["direct_units"], "60")
        self.assertEqual(row["carried_units"], "60")
        self.assertEqual(row["calls"], "2")

    def test_new_user_message_ends_turn(self):
        self.add_job("dr-x-1221")
        self.write_transcript("a.jsonl", [
            user_line("start"),
            assistant_line("m1", "claude-opus-4", USAGE, ["work on dr-x-1221"]),
            user_line("next task"),
            assistant_line("m2", "claude-opus-4", USAGE, ["follow up"]),
        ])
        result = self.run_cli([])
        self.assertEqual(result.returncode, 0, result.stderr)
        row = self.rows()["dr-x-1221"]
        self.assertEqual(row["direct_units"], "60")
        self.assertEqual(row["carried_units"], "0")
        self.assertEqual(row["calls"], "1")

    def test_two_jobs_split_evenly(self):
        self.add_job("dr-x-1221")
        self.add_job("dr-y-1222")
        self.write_transcript("a.jsonl", [
            user_line("start"),
            assistant_line("m1", "claude-opus-4", USAGE,
                           ["work on dr-x-1221 and dr-y-1222"]),
        ])
        result = self.run_cli([])
        self.assertEqual(result.returncode, 0, result.stderr)
        rows = self.rows()
        self.assertEqual(rows["dr-x-1221"]["direct_units"], "30")
        self.assertEqual(rows["dr-y-1222"]["direct_units"], "30")
        self.assertEqual(rows["dr-x-1221"]["carried_units"], "0")

    def test_non_claude_model_skipped(self):
        self.add_job("dr-x-1221")
        self.write_transcript("a.jsonl", [
            user_line("start"),
            assistant_line("m1", "gpt-4o", USAGE, ["work on dr-x-1221"]),
        ])
        result = self.run_cli([])
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertNotIn("dr-x-1221", self.rows())

    def test_kN_folding(self):
        self.add_job("dr-x-1221-k2")
        self.write_transcript("a.jsonl", [
            user_line("start"),
            assistant_line("m1", "claude-opus-4", USAGE, ["work on dr-x-1221-k2"]),
        ])
        result = self.run_cli([])
        self.assertEqual(result.returncode, 0, result.stderr)
        rows = self.rows()
        self.assertIn("dr-x-1221", rows)
        self.assertNotIn("dr-x-1221-k2", rows)
        self.assertEqual(rows["dr-x-1221"]["direct_units"], "60")

    def test_pin_name_folding(self):
        self.add_job("dr-x-PIN1-1221")
        self.write_transcript("a.jsonl", [
            user_line("start"),
            assistant_line("m1", "claude-opus-4", USAGE, ["work on dr-x-PIN1-1221"]),
        ])
        result = self.run_cli(["--pin-names", "PIN1"])
        self.assertEqual(result.returncode, 0, result.stderr)
        rows = self.rows()
        self.assertIn("dr-x-1221", rows)
        self.assertNotIn("dr-x-PIN1-1221", rows)
        self.assertEqual(rows["dr-x-1221"]["direct_units"], "60")

    def test_weights_file_replaces_weights(self):
        self.add_job("dr-x-1221")
        self.write_transcript("a.jsonl", [
            user_line("start"),
            assistant_line("m1", "claude-opus-4", USAGE, ["work on dr-x-1221"]),
        ])
        weights_path = os.path.join(self.root, "weights.json")
        with open(weights_path, "w", encoding="utf-8") as fh:
            json.dump({"rates": [1.0, 1.25, 0.1, 5.0],
                       "weights": {"opus": 2.0, "sonnet": 0.6,
                                   "haiku": 0.2, "fable": 1.0}}, fh)
        result = self.run_cli(["--weights", weights_path])
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(self.rows()["dr-x-1221"]["direct_units"], "120")

    def test_missing_transcripts_errors(self):
        self.add_job("dr-x-1221")
        env = dict(os.environ)
        for key in ("AF_TRANSCRIPTS", "AF_QUEUE", "AF_REPO", "AF_API_LEDGER"):
            env.pop(key, None)
        result = subprocess.run(
            [sys.executable, "-I", SCRIPT, "--since", "2026-12-13",
             "--queue", self.queue, "--out", self.out],
            env=env, capture_output=True, text=True)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("transcripts", result.stderr.lower())

    def test_env_fallback(self):
        self.add_job("dr-x-1221")
        self.write_transcript("a.jsonl", [
            user_line("start"),
            assistant_line("m1", "claude-opus-4", USAGE, ["work on dr-x-1221"]),
        ])
        env = dict(os.environ)
        for key in ("AF_TRANSCRIPTS", "AF_QUEUE", "AF_REPO", "AF_API_LEDGER"):
            env.pop(key, None)
        env["AF_TRANSCRIPTS"] = self.transcripts
        env["AF_QUEUE"] = self.queue
        result = subprocess.run(
            [sys.executable, "-I", SCRIPT, "--since", "2026-12-13",
             "--until", "2026-12-20", "--out", self.out],
            env=env, capture_output=True, text=True)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(self.rows()["dr-x-1221"]["direct_units"], "60")

    def test_cache_rates_distinguish_order(self):
        self.add_job("dr-x-1221")
        usage = {"input_tokens": 10, "cache_creation_input_tokens": 4,
                 "cache_read_input_tokens": 10, "output_tokens": 10}
        self.write_transcript("a.jsonl", [
            user_line("start"),
            assistant_line("m1", "claude-opus-4", usage, ["work on dr-x-1221"]),
        ])
        result = self.run_cli([])
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(self.rows()["dr-x-1221"]["direct_units"], "66")

    def test_sonnet_and_haiku_weights(self):
        self.add_job("dr-x-1221")
        self.add_job("dr-y-1222")
        self.write_transcript("a.jsonl", [
            user_line("start"),
            assistant_line("m1", "claude-sonnet-4", USAGE, ["work on dr-x-1221"]),
            assistant_line("m2", "claude-haiku-3", USAGE, ["work on dr-y-1222"]),
        ])
        result = self.run_cli([])
        self.assertEqual(result.returncode, 0, result.stderr)
        rows = self.rows()
        self.assertEqual(rows["dr-x-1221"]["direct_units"], "36")
        self.assertEqual(rows["dr-y-1222"]["direct_units"], "12")

    def test_unknown_claude_weight_one_and_warning_once(self):
        self.add_job("dr-x-1221")
        self.write_transcript("a.jsonl", [
            user_line("start"),
            assistant_line("m1", "claude-unknown-1", USAGE, ["work on dr-x-1221"]),
            assistant_line("m2", "claude-unknown-1", USAGE, ["work on dr-x-1221"]),
        ])
        result = self.run_cli([])
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(self.rows()["dr-x-1221"]["direct_units"], "120")
        self.assertEqual(result.stderr.count("claude-unknown-1"), 1)

    def test_non_claude_local_opus_skipped(self):
        self.add_job("dr-x-1221")
        self.write_transcript("a.jsonl", [
            user_line("start"),
            assistant_line("m1", "local-opus-clone", USAGE, ["work on dr-x-1221"]),
        ])
        result = self.run_cli([])
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertNotIn("dr-x-1221", self.rows())

    def test_malformed_lines_skipped(self):
        self.add_job("dr-x-1221")
        self.write_transcript("a.jsonl", [
            "{bad json",
            '{"type": "user", "message": "hi"}',
            '{"type": "assistant", "timestamp": "2026-12-14T12:00:00Z", "message": {"id": "bad1", "model": "claude-opus-4", "usage": "x", "content": []}}',
            user_line("start"),
            assistant_line("m1", "claude-opus-4", USAGE, ["work on dr-x-1221"]),
        ])
        result = self.run_cli([])
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(self.rows()["dr-x-1221"]["direct_units"], "60")
        self.assertIn("skipped", result.stderr)

    def test_window_boundaries(self):
        self.add_job("dr-x-1221")
        self.write_transcript("a.jsonl", [
            user_line("start"),
            assistant_at("m1", "claude-opus-4", USAGE, ["work on dr-x-1221"], "2026-12-13T00:00:00Z"),
            assistant_at("m2", "claude-opus-4", USAGE, ["work on dr-x-1221"], "2026-12-20T00:00:00Z"),
            assistant_at("m3", "claude-opus-4", USAGE, ["work on dr-x-1221"], "2026-12-12T23:59:59Z"),
        ])
        result = self.run_cli([])
        self.assertEqual(result.returncode, 0, result.stderr)
        row = self.rows()["dr-x-1221"]
        self.assertEqual(row["direct_units"], "60")
        self.assertEqual(row["calls"], "1")

    def test_cross_file_same_id_counts_twice(self):
        self.add_job("dr-x-1221")
        self.write_transcript("a.jsonl", [
            user_line("start"),
            assistant_line("m1", "claude-opus-4", USAGE, ["work on dr-x-1221"]),
        ])
        self.write_transcript("b.jsonl", [
            user_line("start"),
            assistant_line("m1", "claude-opus-4", USAGE, ["work on dr-x-1221"]),
        ])
        result = self.run_cli([])
        self.assertEqual(result.returncode, 0, result.stderr)
        row = self.rows()["dr-x-1221"]
        self.assertEqual(row["direct_units"], "120")
        self.assertEqual(row["calls"], "2")

    def test_duplicate_within_file_counts_once(self):
        self.add_job("dr-x-1221")
        self.write_transcript("a.jsonl", [
            user_line("start"),
            assistant_line("m1", "claude-opus-4", USAGE, ["work on dr-x-1221"]),
            assistant_line("m1", "claude-opus-4", USAGE, ["work on dr-x-1221"]),
        ])
        result = self.run_cli([])
        self.assertEqual(result.returncode, 0, result.stderr)
        row = self.rows()["dr-x-1221"]
        self.assertEqual(row["direct_units"], "60")
        self.assertEqual(row["calls"], "1")

    def test_subagent_first_prompt_sub_column(self):
        self.add_job("dr-x-1221")
        self.add_job("dr-y-1222")
        self.write_transcript("subagents/a.jsonl", [
            user_line("work on dr-x-1221"),
            assistant_line("m1", "claude-opus-4", USAGE, ["follow up"]),
            assistant_line("m2", "claude-opus-4", USAGE, ["work on dr-y-1222"]),
        ])
        result = self.run_cli([])
        self.assertEqual(result.returncode, 0, result.stderr)
        rows = self.rows()
        self.assertEqual(rows["dr-x-1221"]["subagent_units"], "60")
        self.assertEqual(rows["dr-x-1221"]["direct_units"], "0")
        self.assertEqual(rows["dr-y-1222"]["direct_units"], "60")

    def test_user_prompt_does_not_set_carry(self):
        self.add_job("dr-x-1221")
        self.write_transcript("a.jsonl", [
            user_line("work on dr-x-1221"),
            assistant_line("m1", "claude-opus-4", USAGE, ["follow up"]),
        ])
        result = self.run_cli([])
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertNotIn("dr-x-1221", self.rows())

    def test_non_claude_call_does_not_set_carry(self):
        self.add_job("dr-x-1221")
        self.write_transcript("a.jsonl", [
            user_line("start"),
            assistant_line("m1", "gpt-4o", USAGE, ["work on dr-x-1221"]),
            assistant_line("m2", "claude-opus-4", USAGE, ["follow up"]),
        ])
        result = self.run_cli([])
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertNotIn("dr-x-1221", self.rows())

    def test_trailing_punctuation_and_parens_match(self):
        self.add_job("dr-x-1221")
        self.write_transcript("a.jsonl", [
            user_line("start"),
            assistant_line("m1", "claude-opus-4", USAGE, ["(dr-x-1221)."]),
        ])
        result = self.run_cli([])
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(self.rows()["dr-x-1221"]["direct_units"], "60")

    def test_pin_case_sensitive(self):
        self.add_job("dr-x-PIN1-1221")
        self.write_transcript("a.jsonl", [
            user_line("start"),
            assistant_line("m1", "claude-opus-4", USAGE, ["work on dr-x-pin1-1221"]),
        ])
        result = self.run_cli(["--pin-names", "PIN1"])
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertNotIn("dr-x-1221", self.rows())

    def test_api_ledger_window_and_missing(self):
        self.add_job("dr-x-1221")
        self.write_transcript("a.jsonl", [
            user_line("start"),
            assistant_line("m1", "claude-opus-4", USAGE, ["work on dr-x-1221"]),
        ])
        api = self.write_api("api.csv", [
            ["2026-12-14T12:00:00Z", "dr-x-1221", "1.5"],
            ["2026-12-21T12:00:00Z", "dr-x-1221", "9.9"],
        ])
        result = self.run_cli(["--api-ledger", api])
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(self.rows()["dr-x-1221"]["api_usd"], "1.5")
        missing = self.run_cli(["--api-ledger", os.path.join(self.root, "nope.csv")])
        self.assertEqual(missing.returncode, 2)
        self.assertIn("api-ledger", missing.stderr.lower())

    def test_until_before_since_errors(self):
        result = self.run_cli(["--until", "2026-12-12"])
        self.assertEqual(result.returncode, 2)
        self.assertIn("until", result.stderr.lower())

    def test_bad_weights_errors(self):
        path = os.path.join(self.root, "weights.json")
        with open(path, "w", encoding="utf-8") as fh:
            json.dump({"rates": [1.0, 2.0, 3.0], "weights": {"opus": 1.0}}, fh)
        result = self.run_cli(["--weights", path])
        self.assertEqual(result.returncode, 2)
        self.assertIn("weights", result.stderr.lower())

    def test_local_runs_dedup_and_known_only(self):
        self.add_job("dr-x-1221")
        self.write_transcript("a.jsonl", [
            user_line("start"),
            assistant_line("m1", "claude-opus-4", USAGE, ["work on dr-x-1221"]),
        ])
        end_line = "12-14 12:00 end dr-x-1221 rc=0 Outcome: ok (turns: 2, wall: 10s, changes: 1, denied tool calls: 3)"
        self.write_log("fq-run-2026.log", [end_line, end_line,
                                            "12-14 12:00 end dr-z-9999 rc=0 Outcome: ok (turns: 5, wall: 10s, changes: 1, denied tool calls: 7)"])
        result = self.run_cli([])
        self.assertEqual(result.returncode, 0, result.stderr)
        row = self.rows()["dr-x-1221"]
        self.assertEqual(row["local_runs"], "1")
        self.assertEqual(row["local_turns"], "2")
        self.assertEqual(row["denied_calls"], "3")

    def test_untied_calls_count_in_window_total(self):
        self.add_job("dr-x-1221")
        big = dict(USAGE, input_tokens=1000000, output_tokens=0)
        self.write_transcript("a.jsonl", [
            user_line("start"),
            assistant_line("m1", "claude-opus-4", big, ["work on dr-x-1221"]),
            user_line("next"),
            assistant_line("m2", "claude-opus-4", dict(big, input_tokens=3000000), ["other work"]),
        ])
        result = self.run_cli([])
        self.assertEqual(result.returncode, 0, result.stderr)
        with open(os.path.join(self.out, "job-cost.md"), encoding="utf-8") as fh:
            text = fh.read()
        self.assertIn("Claude units in window: 4.0M; tied to a local job directly: 1.0M (25%)", text)

    def test_subagent_units_in_markdown(self):
        self.add_job("dr-x-1221")
        self.write_transcript("subagents/a.jsonl", [
            user_line("work on dr-x-1221"),
            assistant_line("m1", "claude-opus-4", dict(USAGE, input_tokens=2000000, output_tokens=0), ["follow up"]),
        ])
        result = self.run_cli([])
        self.assertEqual(result.returncode, 0, result.stderr)
        with open(os.path.join(self.out, "job-cost.md"), encoding="utf-8") as fh:
            text = fh.read()
        self.assertIn("by a subagent's first prompt: 2.0M (100%)", text)
        self.assertIn("| dr-x-1221 | done | 0.00 | 0.00 | 2.00 | 1 |", text)

    def test_skip_older_files_is_opt_in(self):
        self.add_job("dr-x-1221")
        path = self.write_transcript("a.jsonl", [
            user_line("start"),
            assistant_line("m1", "claude-opus-4", USAGE, ["work on dr-x-1221"]),
        ])
        os.utime(path, (1000000000, 1000000000))
        self.assertEqual(self.run_cli([]).returncode, 0)
        self.assertEqual(self.rows()["dr-x-1221"]["direct_units"], "60")
        self.assertEqual(self.run_cli(["--skip-older-files"]).returncode, 0)
        self.assertNotIn("dr-x-1221", self.rows())

    def test_negative_api_cost_ignored(self):
        self.add_job("dr-x-1221")
        ledger = self.write_api("api.csv", [["2026-12-14T12:00:00Z", "dr-x-1221", "-5"],
                                            ["2026-12-14T12:00:00Z", "dr-x-1221", "2"]])
        result = self.run_cli(["--api-ledger", ledger])
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(self.rows()["dr-x-1221"]["api_usd"], "2.0")

    def test_local_runs_year_from_window(self):
        self.add_job("dr-x-1221")
        line = "12-14 12:00 end dr-x-1221 rc=0 Outcome: ok (turns: 2, wall: 10s, changes: 1, denied tool calls: 3)"
        self.write_log("fq-run-1211e.log", [line, line.replace("12-14", "12-21"), line.replace("12-14", "02-30")])
        result = self.run_cli([])
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(self.rows()["dr-x-1221"]["local_runs"], "1")

    def test_local_runs_ambiguous_year_skipped(self):
        self.add_job("dr-x-1221")
        self.write_log("fq-run-a.log", ["12-14 12:00 end dr-x-1221 rc=0 Outcome: ok (turns: 2, wall: 10s, changes: 1, denied tool calls: 3)"])
        result = self.run_cli(["--since", "2025-12-13"])
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertNotIn("dr-x-1221", self.rows())

    def test_known_jobs_multiple_states(self):
        self.add_job("dr-x-1221", "done")
        self.add_job("dr-x-1221", "failed")
        self.write_transcript("a.jsonl", [
            user_line("start"),
            assistant_line("m1", "claude-opus-4", USAGE, ["work on dr-x-1221"]),
        ])
        result = self.run_cli([])
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(self.rows()["dr-x-1221"]["queue_state"], "done/failed")

    def test_commit_lines_largest_remainder(self):
        self.add_job("dr-x-1221")
        self.add_job("dr-y-1222")
        repo = self.make_git_repo("dr-x-1221 dr-y-1222 work", 3)
        result = self.run_cli(["--repo", repo])
        self.assertEqual(result.returncode, 0, result.stderr)
        rows = self.rows()
        self.assertEqual(rows["dr-x-1221"]["master_commits"], "1")
        self.assertEqual(rows["dr-x-1221"]["master_lines_added"], "2")
        self.assertEqual(rows["dr-y-1222"]["master_lines_added"], "1")

    def test_repo_not_git_errors(self):
        result = self.run_cli(["--repo", self.root])
        self.assertEqual(result.returncode, 2)
        self.assertIn("repo", result.stderr.lower())

    def test_weights_file_rates_change(self):
        self.add_job("dr-x-1221")
        self.write_transcript("a.jsonl", [
            user_line("start"),
            assistant_line("m1", "claude-opus-4", USAGE, ["work on dr-x-1221"]),
        ])
        path = os.path.join(self.root, "weights.json")
        with open(path, "w", encoding="utf-8") as fh:
            json.dump({"rates": [2.0, 0.0, 0.0, 0.0], "weights": {"opus": 1.0}}, fh)
        result = self.run_cli(["--weights", path])
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(self.rows()["dr-x-1221"]["direct_units"], "20")

    def test_utc_conversion_and_naive_timestamp(self):
        self.add_job("dr-x-1221")
        self.write_transcript("a.jsonl", [
            user_line("start"),
            assistant_at("m1", "claude-opus-4", USAGE, ["work on dr-x-1221"], "2026-12-14T21:00:00+09:00"),
            assistant_at("m2", "claude-opus-4", USAGE, ["work on dr-x-1221"], "2026-12-14T12:00:00"),
        ])
        result = self.run_cli([])
        self.assertEqual(result.returncode, 0, result.stderr)
        row = self.rows()["dr-x-1221"]
        self.assertEqual(row["first_utc"], "12-14 12:00")
        self.assertEqual(row["calls"], "2")


if __name__ == "__main__":
    unittest.main()
