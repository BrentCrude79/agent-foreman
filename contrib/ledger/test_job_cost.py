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
        with open(path, "w", encoding="utf-8") as fh:
            for line in lines:
                fh.write(json.dumps(line) + "\n")
        import datetime
        stamp = datetime.datetime(2026, 12, 14, tzinfo=datetime.timezone.utc).timestamp()
        os.utime(path, (stamp, stamp))
        return path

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


if __name__ == "__main__":
    unittest.main()
