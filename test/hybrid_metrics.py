"""Read JSON lines from hybrid_quality.rb and optional hybrid_minilm.py on stdin."""
import json
import math
import sys
from pathlib import Path

labels = [row.split("\t")[:2] for row in Path(__file__).with_name("rc_corpus.tsv" if "--rc" in sys.argv else "hybrid_corpus.tsv").read_text().splitlines()]
groups = ["all", "ru", "en", "el", "name", "typo", "para", "cross"]
print("| Режим | " + " | ".join(groups) + " |")
print("|---|" + "---:|" * len(groups))
for line in sys.stdin:
    run = json.loads(line)
    assert len(run["ranks"]) == len(labels) == 36
    cells = []
    for group in groups:
        ranks = [r for pair, r in zip(labels, run["ranks"]) if group == "all" or group in pair]
        assert all(r is None or 1 <= r <= 10 for r in ranks)
        recall = sum(bool(r) for r in ranks) / len(ranks)
        ndcg = sum(1 / math.log2(r + 1) for r in ranks if r) / len(ranks)
        cells.append(f"{recall:.3f} / {ndcg:.3f}")
    print("| " + run["mode"] + " | " + " | ".join(cells) + " |")
