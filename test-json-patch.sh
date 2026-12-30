#!/bin/bash
# RFC 6902 JSON Patch test suite (json-patch/json-patch-tests) through JsonTester -patch.
# Usage: bash ./test-json-patch.sh            (Debug binary)
#        BIN=./build/Release_Linux64/JsonTester/JsonTester bash ./test-json-patch.sh
#
# Runs every enabled record in tests.json and spec_tests.json:
#   - records with "error" must exit 1 (a patch error, not a crash or usage error);
#   - records with "expected" must exit 0 and yield a JSON value equal to "expected"
#     (objects regardless of member order, booleans distinct from integers);
#   - records with neither "error" nor "expected" must exit 0.

BIN="${BIN:-./build/Debug_Linux64/JsonTester/JsonTester}"
SUITES="${SUITES:-tests/suites}"
SUITE_DIR="$SUITES/json-patch-tests"
LOGFILE="test-json-patch.log"

if [ ! -x "$BIN" ]; then
	echo "ERROR: $BIN not found or not executable. Build first with: beefbuild"
	exit 1
fi
if [ ! -f "$SUITE_DIR/tests.json" ] || [ ! -f "$SUITE_DIR/spec_tests.json" ]; then
	echo "ERROR: $SUITE_DIR is missing. Fetch the suites with: bash tests/fetch-suites.sh"
	exit 1
fi

python3 - "$BIN" "$SUITE_DIR" "$LOGFILE" <<'PY'
import json
import os
import subprocess
import sys
import tempfile

bin_path, suite_dir, log_path = sys.argv[1], sys.argv[2], sys.argv[3]

def json_equal(a, b):
	if isinstance(a, bool) or isinstance(b, bool):
		return type(a) is type(b) and a == b
	if isinstance(a, (int, float)) and isinstance(b, (int, float)):
		return a == b
	if type(a) is not type(b):
		return False
	if isinstance(a, list):
		return len(a) == len(b) and all(json_equal(x, y) for x, y in zip(a, b))
	if isinstance(a, dict):
		return a.keys() == b.keys() and all(json_equal(a[k], b[k]) for k in a)
	return a == b

passed = 0
failed = 0
disabled = 0
failures = []

with tempfile.TemporaryDirectory() as tmpdir:
	doc_file = os.path.join(tmpdir, "doc.json")
	patch_file = os.path.join(tmpdir, "patch.json")

	for name in ("spec_tests.json", "tests.json"):
		path = os.path.join(suite_dir, name)
		with open(path, "r", encoding="utf-8") as f:
			cases = json.load(f)

		for idx, case in enumerate(cases):
			if "doc" not in case or "patch" not in case:
				continue
			if case.get("disabled"):
				disabled += 1
				continue

			label = f"{name}[{idx}] ({case.get('comment', '')})"
			with open(doc_file, "w", encoding="utf-8") as f:
				json.dump(case["doc"], f)
			with open(patch_file, "w", encoding="utf-8") as f:
				json.dump(case["patch"], f)

			proc = subprocess.run(
				[bin_path, "-patch", patch_file, doc_file],
				capture_output=True,
				text=True,
				timeout=30,
			)

			if "error" in case:
				if proc.returncode == 1:
					passed += 1
				else:
					failed += 1
					failures.append(
						f"FAIL {label}: expected exit 1 (error: {case['error']!r}), "
						f"got exit {proc.returncode}, stdout={proc.stdout!r}, stderr={proc.stderr!r}"
					)
			else:
				if proc.returncode != 0:
					failed += 1
					failures.append(
						f"FAIL {label}: expected exit 0, got exit {proc.returncode}, stderr={proc.stderr!r}"
					)
				elif "expected" in case:
					try:
						got = json.loads(proc.stdout)
					except Exception as exc:
						failed += 1
						failures.append(f"FAIL {label}: invalid JSON output {proc.stdout!r}: {exc}")
						continue
					if json_equal(got, case["expected"]):
						passed += 1
					else:
						failed += 1
						failures.append(
							f"FAIL {label}: output mismatch\n  expected: {case['expected']!r}\n  got:      {got!r}"
						)
				else:
					passed += 1

with open(log_path, "w", encoding="utf-8") as log:
	for line in failures:
		log.write(line + "\n")

total = passed + failed
print(f"json-patch-tests: {passed}/{total} enabled cases passed ({disabled} disabled skipped)")
if failed:
	print(f"FAIL: {failed} failed (see {log_path})")
	sys.exit(1)
print("PASS")
PY
