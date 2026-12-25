# /// script
# requires-python = ">=3.11"
# dependencies = ["numpy", "scikit-learn", "onnx"]
# ///
"""Trains the small "Axon" head on openWakeWord embeddings and writes models/axon.onnx.

usage: uv run train.py FEATURE_DIR OUTPUT.onnx [VALIDATION.npy]

VALIDATION.npy is openWakeWord's validation_set_features.npy: 10.7 hours of real audio without the
wake word (CC BY-NC-SA 4.0). The first half teaches the model what to ignore; the second half is
kept apart and only used to count false triggers.
"""
import sys
import numpy as np
import onnx
from onnx import TensorProto, helper, numpy_helper
from sklearn.neural_network import MLPClassifier
from sklearn.preprocessing import StandardScaler

src, dst = sys.argv[1:3]
real = np.load(sys.argv[3], mmap_mode="r") if len(sys.argv) > 3 else None
x = np.fromfile(f"{src}/x.f32", np.float32).reshape(-1, 16 * 96)
y = np.fromfile(f"{src}/y.i32", np.int32)
g = np.fromfile(f"{src}/g.i32", np.int32)
held = g % 5 == 0  # whole voices are held out


half = len(real) // 2 if real is not None else 0


def windows(lo, hi):
    return np.lib.stride_tricks.sliding_window_view(real[lo:hi], (16, 96))[:, 0].reshape(-1, 16 * 96)


def fit(mask):
    xs, ys = x[mask], y[mask]
    if half:
        # Every second window: neighbours are nearly identical.
        extra = windows(0, half)[::2]
        xs, ys = np.concatenate([xs, extra]), np.concatenate([ys, np.zeros(len(extra), np.int32)])
    scaler = StandardScaler().fit(xs[::4])
    net = MLPClassifier((128, 32), alpha=1e-3, batch_size=1024, early_stopping=True, n_iter_no_change=4, max_iter=25, random_state=0)
    return scaler, net.fit(scaler.transform(xs), ys)


scaler, net = fit(~held)
p = net.predict_proba(scaler.transform(x[held]))[:, 1]
score = None
if half:
    test = windows(half, len(real))
    score = np.concatenate([net.predict_proba(scaler.transform(test[i:i + 20000]))[:, 1] for i in range(0, len(test), 20000)])
    hours = len(test) * 0.08 / 3600
for t in (0.3, 0.5, 0.7, 0.9):
    line = f"threshold {t}: held-out voices found {np.mean(p[y[held] == 1] > t):.3f}, similar words {np.mean(p[y[held] == 0] > t):.5f}"
    if score is not None:
        at = np.flatnonzero(score > t)
        events = 0 if len(at) == 0 else 1 + np.count_nonzero(np.diff(at) > 25)
        line += f", false triggers per hour of real audio {events / hours:.1f}"
    print(line, flush=True)

scaler, net = fit(np.ones(len(y), bool))
nodes, consts, cur = [], [], "flat"


def const(name, value):
    consts.append(numpy_helper.from_array(np.asarray(value, np.float32), name))
    return name


consts.append(numpy_helper.from_array(np.array([1, 16 * 96], np.int64), "shape"))
nodes.append(helper.make_node("Reshape", ["input", "shape"], ["raw"]))
nodes.append(helper.make_node("Sub", ["raw", const("mean", scaler.mean_)], ["centered"]))
nodes.append(helper.make_node("Div", ["centered", const("scale", scaler.scale_)], ["flat"]))
for i, (w, b) in enumerate(zip(net.coefs_, net.intercepts_)):
    last = i == len(net.coefs_) - 1
    nodes.append(helper.make_node("Gemm", [cur, const(f"w{i}", w), const(f"b{i}", b)], [f"z{i}"]))
    cur = "output" if last else f"a{i}"
    nodes.append(helper.make_node("Sigmoid" if last else "Relu", [f"z{i}"], [cur]))
graph = helper.make_graph(nodes, "axon", [helper.make_tensor_value_info("input", TensorProto.FLOAT, [1, 16, 96])],
                          [helper.make_tensor_value_info("output", TensorProto.FLOAT, [1, 1])], consts)
model = helper.make_model(graph, opset_imports=[helper.make_opsetid("", 13)], ir_version=8)
onnx.checker.check_model(model)
onnx.save(model, dst)
print("wrote", dst)
