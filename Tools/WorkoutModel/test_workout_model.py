# /// script
# requires-python = "==3.13.*"
# dependencies = ["scikit-learn==1.8.0", "numpy==2.3.5", "scipy==1.16.3", "joblib==1.5.2", "threadpoolctl==3.6.0"]
# ///
"""`uv run --script test_workout_model.py`. Synthetic sessions only: no database and no health data."""
import random
import unittest

import workout_model as m


def span(start, end, **kw):
    return {"start": start, "end": end, **kw}


def session(start, end, motion=1.0, **kw):
    return span(start, end, motionCoverage=motion, **kw)


def label(start, end, type, origin="device", at=0):
    return span(start, end, type=type, origin=origin, answeredAt=at)


def synthetic(per_class, seed=1):
    """Well separated classes, one session a day, so a working pipeline must find them."""
    rng = random.Random(seed)
    centre = {"strength": (0.11, 60.0), "walk": (0.05, 900.0), "run": (0.3, 1500.0)}
    rows, day = [], 0
    for i in range(max(per_class.values())):
        for c, n in per_class.items():
            if i < n:
                day += 1
                f = {"motionVariance": centre[c][0] + rng.gauss(0, 0.005), "gaitStreakSec": centre[c][1] + rng.gauss(0, 20)}
                if i % 3:
                    f["gaitCadencePerSec"] = 1.5   # absent on some rows, as the app omits what it cannot compute
                rows.append(session(day * 86400, day * 86400 + 1800, day=f"{day:05}", label=c, heuristic="walk",
                                    confidence=0.5, features=f))
    return rows


class Joining(unittest.TestCase):
    def labels(self, sessions, labels):
        return [r["label"] for r in m.join(sessions, labels)]

    def test_label_goes_to_its_main_session_and_the_walk_out_is_ambiguous(self):
        s = [session(0, 3000), session(3000, 4000), session(9000, 9900)]
        self.assertEqual(self.labels(s, [label(100, 3200, "strength")]), ["strength", "ambiguous", ""])

    def test_a_label_covering_under_half_the_session_is_not_used(self):
        self.assertEqual(self.labels([session(0, 10000)], [label(0, 4000, "strength")]), ["ambiguous"])

    def test_a_lift_and_a_walk_in_one_session_are_ambiguous(self):
        s = [session(0, 3600)]
        self.assertEqual(self.labels(s, [label(0, 2100, "strength"), label(2100, 3600, "walk")]), ["ambiguous"])
        self.assertEqual(self.labels(s, [label(0, 3400, "strength"), label(3400, 9000, "walk")]), ["strength"])

    def test_a_copy_taken_mid_workout_does_not_win(self):
        early, whole = session(0, 1200, 1.0, tag="early"), session(0, 3600, 0.99, tag="whole")
        self.assertEqual([s["tag"] for s in m.merge_sessions([[early], [whole]])], ["whole"])

    def test_two_labels_on_one_session_are_ambiguous(self):
        self.assertEqual(self.labels([session(0, 2000)], [label(0, 1000, "walk"), label(1000, 2000, "run")]), ["ambiguous"])

    def test_the_wearers_latest_answer_beats_an_earlier_one_and_the_watch(self):
        got = m.merge_labels([label(0, 1000, "walk", "confirmed", at=9), label(0, 1000, "strength"),
                              label(0, 1000, "run", "confirmed", at=5), label(5000, 6000, "run", "manual")])
        self.assertEqual([l["type"] for l in got], ["walk", "run"])

    def test_a_copy_whose_motion_expired_does_not_replace_the_older_copy(self):
        old, new = session(0, 1000, 1.0, tag="old"), session(100, 1000, 0.2, tag="new")
        self.assertEqual([s["tag"] for s in m.merge_sessions([[old], [new]])], ["old"])
        self.assertEqual([s["tag"] for s in m.merge_sessions([[old], [session(0, 1000, 1.0, tag="new")]])], ["new"])


class Scoring(unittest.TestCase):
    def test_split_is_by_time_and_never_cuts_a_day(self):
        rows = [session(i, i + 1, day=f"{i // 4:03}") for i in range(40)]
        train, test = m.time_split(rows)
        self.assertLess(max(r["day"] for r in train), min(r["day"] for r in test))
        self.assertEqual(len(train) + len(test), 40)

    def test_split_keeps_a_crowded_first_day_as_the_early_part(self):
        train, test = m.time_split([session(i, i + 1, day="1" if i < 9 else "2") for i in range(10)])
        self.assertEqual((len(train), len(test)), (9, 1))

    def test_no_model_and_no_score_with_too_few_labels(self):
        lines, models = m.train_and_score(synthetic({"strength": 30, "walk": 4}))
        self.assertEqual(models, {})
        self.assertIn("CANNOT BE MEASURED", lines[-1])
        self.assertFalse(any("recall" in l for l in lines))

    def test_a_thin_class_is_left_out_of_every_score(self):
        lines, models = m.train_and_score(synthetic({"strength": 30, "walk": 30, "run": 4}))
        self.assertEqual(models["trees"]["classes"], ["strength", "walk"])
        self.assertTrue(any(l.startswith("  run") and "NOT REPORTED" in l for l in lines))

    def test_models_find_separable_classes_and_repeat_exactly(self):
        rows = synthetic({"strength": 30, "walk": 30, "run": 30})
        lines, models = m.train_and_score(rows)
        for name in ("logistic", "trees"):
            fitted = models[name]
            _, test = m.time_split(rows)
            self.assertEqual(m.predict(fitted["model"], test, fitted["features"]), [r["label"] for r in test], name)
        self.assertEqual(m.train_and_score(rows)[0], lines)

    def test_not_a_workout_and_thin_motion_are_counted_but_not_trained_on(self):
        rows = synthetic({"strength": 30, "walk": 30})
        rows[0]["label"], rows[1]["motionCoverage"] = m.NOT_WORKOUT, 0.1
        lines, _ = m.train_and_score(rows)
        self.assertIn("not a workout 1, labelled but too little motion 1", lines[0])
        self.assertIn("early 41, late 17", lines[1])

    def test_not_sure_is_its_own_column(self):
        rows = [{"label": "walk"}, {"label": "walk"}]
        text = "\n".join(m.score_lines("T", rows, ["walk", m.NOT_SURE], ["walk"]))
        self.assertIn("1/2 = 50%", text)
        self.assertIn("not sure 1/2", text)


if __name__ == "__main__":
    unittest.main()
