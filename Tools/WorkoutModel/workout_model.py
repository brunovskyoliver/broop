# /// script
# requires-python = "==3.13.*"
# dependencies = ["scikit-learn==1.8.0", "numpy==2.3.5", "scipy==1.16.3", "joblib==1.5.2", "threadpoolctl==3.6.0"]
# ///
"""Train and score a small workout type model against the shipped heuristic.

One command turns database copies plus labels into a feature table, trained models and a comparison:

    cd Tools/WorkoutModel
    uv run --script workout_model.py --db COPY [--db OLDER_COPY] [--labels watch.csv] --out DIR \\
        -- --age 30 --weight 70 --height 170 --tz Europe/Berlin

Everything after `--` goes to Tools/WorkoutBench, which replays the app's own detector and feature
extractor. Pass the profile the app uses. The app keeps about 30 days of motion data, so a label can only
be used while a copy still holds its motion: keep each copy and pass them all.

DIR must be outside the repository. It receives health data. Nothing here feeds the app.
Rules: docs/VALIDATION_PROTOCOL.md. The constants below are fixed in advance, not tuned on the late part.
"""
import argparse
import csv
import json
import subprocess
import sys
from collections import Counter
from pathlib import Path

SEED = 20270101
CLASSES = ["strength", "walk", "run", "cycle", "other"]
NOT_WORKOUT, NOT_SURE = "none", "not sure"
MIN_TRAIN, MIN_TEST = 10, 5
TEST_SHARE = 0.30
SURE = 0.60
MIN_MOTION = 0.5
ORIGIN_RANK = {"confirmed": 0, "device": 1, "manual": 2}
REPO = Path(__file__).resolve().parents[2]


def overlap(a, b):
    return max(0, min(a["end"], b["end"]) - max(a["start"], b["start"]))


def merge_sessions(copies):
    """One row per session across database copies: the one with more minutes of motion wins, then the later copy.

    Minutes, not coverage: a copy taken mid-workout holds a short session that is fully covered.
    """
    def minutes(s):
        return round(s["motionCoverage"] * (s["end"] - s["start"]) / 60)
    rows = [(-minutes(s), -i, s["start"], s) for i, rows in enumerate(copies) for s in rows]
    kept = []
    for *_, s in sorted(rows, key=lambda r: r[:3]):
        if not any(overlap(s, k) for k in kept):
            kept.append(s)
    return sorted(kept, key=lambda s: s["start"])


def merge_labels(labels):
    """Drop a label that repeats a more trusted one. Of two answers by the wearer, the later one wins."""
    kept = []
    for l in sorted(labels, key=lambda l: (ORIGIN_RANK[l["origin"]], -l["answeredAt"], l["start"])):
        if not any(overlap(l, k) >= 0.5 * min(l["end"] - l["start"], k["end"] - k["start"]) for k in kept):
            kept.append(l)
    return sorted(kept, key=lambda l: l["start"])


def join(sessions, labels):
    """Give each label to the session it overlaps most, if it covers at least half of that session.

    Sets `label` on every session: a class, "none", "" (no label) or "ambiguous": claimed by two, touching
    only a label that is not its own, like the walk out of a lift, or sharing a tenth of its time or more
    with a label of another type.
    """
    claims = {}
    for l in labels:
        best = max(sessions, key=lambda s: overlap(s, l), default=None)
        if best and overlap(best, l) >= 0.5 * (best["end"] - best["start"]):
            claims.setdefault(best["start"], []).append(l["type"])
    out = []
    for s in sessions:
        own = claims.get(s["start"], [])
        mixed = own and any(l["type"] != own[0] and overlap(s, l) >= 0.1 * (s["end"] - s["start"]) for l in labels)
        if len(own) == 1 and not mixed:
            label = own[0]
        else:
            label = "ambiguous" if own or any(overlap(s, l) for l in labels) else ""
        out.append({**s, "label": label})
    return out


def time_split(rows):
    """Early and late part. Cut between days, so no day is on both sides."""
    rows = sorted(rows, key=lambda r: r["start"])
    if not rows:
        return [], []
    cut = rows[min(len(rows) - 1, round(len(rows) * (1 - TEST_SHARE)))]["day"]
    if cut == rows[0]["day"]:   # most labels on the first day: the early part is that day, not nothing
        cut = next((r["day"] for r in rows if r["day"] > cut), cut)
    return [r for r in rows if r["day"] < cut], [r for r in rows if r["day"] >= cut]


def reportable(train, test):
    a, b = Counter(r["label"] for r in train), Counter(r["label"] for r in test)
    return [c for c in CLASSES if a[c] >= MIN_TRAIN and b[c] >= MIN_TEST]


def build_models():
    from sklearn.ensemble import GradientBoostingClassifier
    from sklearn.impute import SimpleImputer
    from sklearn.linear_model import LogisticRegression
    from sklearn.pipeline import make_pipeline
    from sklearn.preprocessing import StandardScaler

    def impute():
        return SimpleImputer(strategy="median", add_indicator=True, keep_empty_features=True)

    return {
        "logistic": make_pipeline(impute(), StandardScaler(),
                                  LogisticRegression(C=1.0, class_weight="balanced", max_iter=2000, random_state=SEED)),
        "trees": make_pipeline(impute(), GradientBoostingClassifier(n_estimators=50, max_depth=2, learning_rate=0.1,
                                                                   random_state=SEED)),
    }


def matrix(rows, names):
    """A value the app did not compute is missing, not zero."""
    return [[float(r["features"].get(n, "nan")) for n in names] for r in rows]


def predict(model, rows, names):
    return [model.classes_[p.argmax()] if p.max() >= SURE else NOT_SURE
            for p in model.predict_proba(matrix(rows, names))]


def score_lines(title, rows, predicted, classes):
    """Confusion matrix (rows are the truth), recall per class and the "not sure" rate."""
    cells = Counter(zip((r["label"] for r in rows), predicted))
    columns = classes + sorted({p for p in predicted if p not in classes and p != NOT_SURE}) + [NOT_SURE]
    lines = [f"{title}  n={len(rows)}", "  truth     " + "".join(f"{c:>10}" for c in columns) + "    recall"]
    recalls = []
    for c in classes:
        n = sum(cells[c, p] for p in columns)
        recalls.append(cells[c, c] / n)
        lines.append(f"  {c:<10}" + "".join(f"{cells[c, p]:>10}" for p in columns) + f"    {cells[c, c]}/{n} = {recalls[-1]:.0%}")
    unsure = sum(p == NOT_SURE for p in predicted)
    lines.append(f"  mean recall {sum(recalls) / len(recalls):.0%}, not sure {unsure}/{len(rows)} = {unsure / len(rows):.0%}")
    return lines


def train_and_score(table):
    """(report lines, fitted models). No models when fewer than two classes have enough labels."""
    counts = Counter(r["label"] for r in table)
    thin = sum(r["label"] in CLASSES and r["motionCoverage"] < MIN_MOTION for r in table)
    rows = [r for r in table if r["label"] in CLASSES and r["motionCoverage"] >= MIN_MOTION]
    train, test = time_split(rows)
    classes = reportable(train, test)
    a, b = Counter(r["label"] for r in train), Counter(r["label"] for r in test)
    lines = [f"sessions {len(table)}: unlabelled {counts['']}, ambiguous {counts['ambiguous']}, "
             f"not a workout {counts[NOT_WORKOUT]}, labelled but too little motion {thin}",
             f"split by time: early {len(train)}, late {len(test)}"
             + (f" from {test[0]['day']}" if test else "") + "  (labelled sessions)"]
    for c in CLASSES:
        verdict = "ok" if c in classes else f"NOT REPORTED: too few labels (needs {MIN_TRAIN} early and {MIN_TEST} late)"
        lines.append(f"  {c:<10} early {a[c]:>3}  late {b[c]:>3}  {verdict}")
    if len(classes) < 2:
        return lines + ["", "CANNOT BE MEASURED: fewer than two types have enough labels. No model was trained."], {}

    train = [r for r in train if r["label"] in classes]
    test = [r for r in test if r["label"] in classes]
    names = sorted({n for r in train for n in r["features"]})

    def heuristic(rs):
        return [NOT_SURE if r["heuristic"] == "other" else r["heuristic"] for r in rs]

    lines += ["", *score_lines("HEURISTIC, late part", test, heuristic(test), classes)]
    if "other" in classes:
        lines.append("  (the heuristic answers `other` when it is not sure, so it cannot score on that type)")
    models = {}
    for name, model in build_models().items():
        model.fit(matrix(train, names), [r["label"] for r in train])
        models[name] = {"model": model, "features": names, "classes": classes, "sure": SURE}
        lines += ["", *score_lines(f"{name.upper()}, late part", test, predict(model, test, names), classes),
                  *score_lines(f"{name.upper()}, early part it was trained on (not evidence)", train,
                               predict(model, train, names), classes)]
    return lines, models


def write_table(table, path):
    names = sorted({n for r in table for n in r["features"]})
    with open(path, "w", newline="") as f:
        w = csv.writer(f)
        w.writerow(["day", "start", "end", "label", "heuristic", "confidence", "motionCoverage", *names])
        for r in table:
            w.writerow([r["day"], r["start"], r["end"], r["label"], r["heuristic"], r["confidence"],
                        r["motionCoverage"], *(r["features"].get(n, "") for n in names)])


def replay(db, out, labels, bench_args):
    cmd = ["swift", "run", "-c", "release", "--package-path", str(REPO / "Tools/WorkoutBench"), "workoutbench",
           "--db", str(db), "--training-dir", str(out), *bench_args]
    if labels:
        cmd += ["--labels", str(labels)]
    done = subprocess.run(cmd, capture_output=True, text=True)
    if done.returncode:
        sys.exit(f"workoutbench failed on {db}:\n{done.stderr[-2000:]}")
    return [[json.loads(l) for l in (out / f"{n}.jsonl").read_text().splitlines()] for n in ("sessions", "labels")]


def main():
    argv = sys.argv[1:]
    cut = argv.index("--") if "--" in argv else len(argv)
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--db", type=Path, action="append", required=True, help="database copy; repeat, oldest first")
    ap.add_argument("--labels", type=Path, help="extra labels, one per line: start,end,sport")
    ap.add_argument("--out", type=Path, required=True, help="directory outside the repository")
    a = ap.parse_args(argv[:cut])
    out = a.out.resolve()
    if out == REPO or REPO in out.parents:
        sys.exit("--out must be outside the repository: it receives health data")
    out.mkdir(parents=True, exist_ok=True)

    copies, labels = [], []
    for i, db in enumerate(a.db):
        s, l = replay(db.resolve(), out / f"copy-{i}", a.labels and a.labels.resolve(), argv[cut + 1:])
        copies.append(s)
        labels += l
    table = join(merge_sessions(copies), merge_labels(labels))
    write_table(table, out / "features.csv")
    lines, models = train_and_score(table)
    (out / "report.txt").write_text("\n".join(lines) + "\n")
    print("\n".join(lines))
    (out / "models.joblib").unlink(missing_ok=True)   # never leave an older run's models beside a new report
    if models:
        import joblib
        joblib.dump(models, out / "models.joblib")


if __name__ == "__main__":
    main()
