"""Builds LFM3-Audio's language model for the Neural Engine, our own way.

Written from the published model code (Apache-2.0). Two things differ from
the version we started with:

- It speaks several sentences side by side ("lanes"). The time goes on
  fetching the weights from memory, not on calculating, and one fetch can
  serve every lane. Lanes sit in the last dimension, so each big layer is a
  1x1 convolution over them.
- Weights are stored in 4, 6 or 8 bits, with a table of values for each
  group of rows. shrink.py chooses the values.

convert.py <out.mlpackage> --layers 0 12 --lanes 4 --bits 4 [--weights folder]
Without --weights the values are only good for timing.
"""
import argparse, gc, json, os, struct
import numpy as np

HERE = os.path.dirname(os.path.abspath(__file__))
CONV = "conv"; FULL = "full_attention"; SLIDE = "sliding_attention"
WINDOW = 256

class Weights:
    """The original file, read a tensor at a time."""
    def __init__(self, path=os.path.join(HERE, ".cache/original/model.safetensors"), random=False):
        self.random = np.random.default_rng(1) if random else None
        with open(path, "rb") as f:
            n = struct.unpack("<Q", f.read(8))[0]
            self.index = json.loads(f.read(n))
        self.start, self.path = 8 + n, path
    def __call__(self, name):
        e = self.index[name]; a, b = e["data_offsets"]
        if self.random is not None:
            size = 1 if "norm" in name else 0.02
            return self.random.normal(1 if size == 1 else 0, 0.1 * size if size == 1 else size, e["shape"]).astype(np.float32)
        with open(self.path, "rb") as f:
            f.seek(self.start + a); raw = np.frombuffer(f.read(b - a), "<u2")
        assert e["dtype"] == "BF16", e["dtype"]
        return (raw.astype(np.uint32) << 16).view(np.float32).reshape(e["shape"])

def layer_types():
    return json.load(open(os.path.join(HERE, ".cache/original/config.json")))["lfm"]["layer_types"]

def big_layers(weights, i, kind):
    """The four or so large matrices of one layer, joined where they share an input."""
    p = f"lfm.model.layers.{i}."
    if kind == CONV:
        yield "in", weights(p + "conv.in_proj.weight")
        yield "out", weights(p + "conv.out_proj.weight")
    else:
        a = p + "self_attn."
        yield "qkvg", np.concatenate([weights(a + n + "_proj.weight") for n in ("q", "k", "v", "gate")])
        yield "o", weights(a + "o_proj.weight")
    yield "w13", np.concatenate([weights(p + "feed_forward.w1.weight"), weights(p + "feed_forward.w3.weight")])
    yield "w2", weights(p + "feed_forward.w2.weight")

def quick_table(w, bits, group):
    """Evenly spaced values: right size and right speed, poor sound."""
    n = 1 << bits
    scale = np.abs(w).max(1, keepdims=True) / (n / 2 - 0.5) + 1e-9
    idx = np.clip(np.round(w / scale + (n - 1) / 2), 0, n - 1).astype(np.uint8)
    groups = -(-w.shape[0] // group)
    return idx, np.tile(np.arange(n) - (n - 1) / 2, (groups, 1)).astype(np.float32), scale[:, 0].astype(np.float32)

def blocks(lanes, span):
    """Which lanes share a block of attention memory. A block of 1.5 MB does
    not load on the Neural Engine and one of 1.1 MB does, so stay at 1."""
    each = max(1, min(lanes, (1 << 20) // (4 * span * 128 * 2)))
    return [range(i, min(i + each, lanes)) for i in range(0, lanes, each)]

def cuts(rows, cols, limit):
    """Row ranges that keep each kernel under `limit` MB unpacked. Apple's
    converter splits larger ones itself, and that step sometimes crashes.
    Every cut falls on 8 rows, so a table of values is never shared by two."""
    each = max(8, int(limit * 2 ** 20 / (2 * cols)) // 8 * 8) if limit else rows
    return [(i, min(i + each, rows)) for i in range(0, rows, each)]

def build(args):
    import coremltools as ct
    from coremltools.converters.mil import Builder as mb
    from coremltools.converters.mil.mil import types
    weights = Weights(random=args.random); kinds = layer_types(); n = args.lanes; span = args.span
    a, b = args.layers
    fp = types.fp16
    names = ["x", "cos_g", "sin_g", "mask_g", "slot_g", "cos_s", "sin_s", "mask_s", "slot_s"]
    specs = [mb.TensorSpec((1, 2048, 1, n), fp)] + [mb.TensorSpec((n, 1, 1, 128), fp) for _ in range(2)]
    specs += [mb.TensorSpec((n, 1, 1, span), fp), mb.TensorSpec((n, 1, span, 1), fp)]
    specs += [mb.TensorSpec((n, 1, 1, 128), fp) for _ in range(2)]
    specs += [mb.TensorSpec((n, 1, 1, WINDOW), fp), mb.TensorSpec((n, 1, WINDOW, 1), fp)]
    f16 = lambda v: np.asarray(v, np.float16)

    states = []
    for i in range(a, b):
        if kinds[i] == CONV: states.append((f"c{i}", (n, 1, 6, 2048)))
        else:
            s = span if kinds[i] == FULL else WINDOW
            for j, lanes in enumerate(blocks(n, s)):
                states += [(f"k{i}_{j}", (len(lanes), 4, s, 128)), (f"v{i}_{j}", (len(lanes), 4, s, 128))]

    def big(x, name, i):
        """One large matrix as a 1x1 convolution with a table of values."""
        saved = os.path.join(args.weights, f"{i}.{name}.npz") if args.weights else None
        if saved:
            z = np.load(saved); idx, table, scale = z["index"], z["table"], z["scale"]
        else:
            w = next(w for k, w in big_layers(weights, i, kinds[i]) if k == name)
            idx, table, scale = quick_table(w, args.bits, args.group)
        bits = int(np.log2(table.shape[1]))
        rows, cols = idx.shape
        # Rows are brought to a size half precision holds well; the scale after puts them back.
        group = rows // table.shape[0]; made = []
        assert group <= 8 or not args.piece, "cuts need tables of 8 rows or fewer"
        for lo, hi in cuts(rows, cols, args.piece):
            kernel = mb.constexpr_lut_to_dense(
                indices=idx[lo:hi].reshape(hi - lo, cols, 1, 1).astype({4: types.np_uint4_dtype, 6: types.np_uint6_dtype, 8: np.uint8}[bits]),
                lut=f16(table[lo // group:hi // group]).reshape(-1, 1, 1, 1, 1 << bits, 1))
            made.append(mb.conv(x=x, weight=kernel, pad_type="valid"))
        y = made[0] if len(made) == 1 else mb.concat(values=made, axis=1)
        return mb.mul(x=y, y=f16(scale).reshape(1, rows, 1, 1))

    def norm(x, scale, axis, shape):
        square = mb.mul(x=x, y=x)
        r = mb.rsqrt(x=mb.add(x=mb.reduce_mean(x=square, axes=[axis], keep_dims=True), y=np.float16(1e-5)), epsilon=np.float16(1e-7))
        return mb.mul(x=mb.mul(x=x, y=r), y=f16(scale).reshape(shape))
    chan = lambda x, name: norm(x, weights(name), 1, (1, -1, 1, 1))

    def rotate(x, cos, sin):
        p, q = mb.split(x=x, num_splits=2, axis=-1)
        return mb.add(x=mb.mul(x=x, y=cos), y=mb.mul(x=mb.concat(values=[mb.mul(x=q, y=np.float16(-1)), p], axis=-1), y=sin))

    def program(**v):
        x = v["x"]
        for i in range(a, b):
            p = f"lfm.model.layers.{i}."
            y = chan(x, p + "operator_norm.weight")
            if kinds[i] == CONV:
                # The Neural Engine only takes this memory with its long side last.
                B, C, X = mb.split(x=big(y, "in", i), num_splits=3, axis=1)
                past = mb.read_state(input=v[f"c{i}"])
                new = mb.transpose(x=mb.mul(x=B, y=X), perm=[3, 0, 2, 1])
                recent = mb.concat(values=[mb.slice_by_size(x=past, begin=[0, 0, 1, 0], size=[n, 1, 5, 2048]), new], axis=2)
                mb.coreml_update_state(state=v[f"c{i}"], value=recent)
                # What is written must also be used further on, or the model
                # will not load for the Neural Engine (error -14).
                window = mb.concat(values=[mb.slice_by_size(x=past, begin=[0, 0, 0, 0], size=[n, 1, 1, 2048]), recent], axis=2)
                w = f16(weights(p + "conv.conv.weight")).reshape(2048, 7).T.reshape(1, 1, 7, 2048)
                y = mb.reduce_sum(x=mb.mul(x=window, y=w), axes=[2], keep_dims=True)
                y = big(mb.mul(x=C, y=mb.transpose(x=y, perm=[1, 3, 2, 0])), "out", i)
            else:
                full = kinds[i] == FULL; end = "g" if full else "s"
                q, k, val, gate = mb.split(x=big(y, "qkvg", i), split_sizes=[2048, 512, 512, 16], axis=1)
                heads = lambda t, h: mb.reshape(x=mb.transpose(x=t, perm=[3, 1, 0, 2]), shape=[n, h, -1, 128])
                s = p + "self_attn."
                # A norm per head, then four heads to each key.
                q = norm(heads(q, 16), weights(s + "q_norm.weight"), 3, (1, 1, 1, 128))
                k = norm(heads(k, 4), weights(s + "k_norm.weight"), 3, (1, 1, 1, 128))
                val = heads(val, 4)
                q, k = (rotate(t, v["cos_" + end], v["sin_" + end]) for t in (q, k))
                q = mb.reshape(x=q, shape=[n, 4, 4, 128])
                parts = []
                for j, lanes in enumerate(blocks(n, span if full else WINDOW)):
                    def lane(t):
                        if len(lanes) == n: return t
                        return mb.slice_by_size(x=t, begin=[lanes[0], 0, 0, 0], size=[len(lanes), *t.shape[1:]])
                    slot = lane(v["slot_" + end]); keep = mb.sub(x=np.float16(1), y=slot)
                    stored = []
                    for key, new in (("k", k), ("v", val)):
                        t = mb.add(x=mb.mul(x=mb.read_state(input=v[f"{key}{i}_{j}"]), y=keep), y=mb.mul(x=lane(new), y=slot))
                        mb.coreml_update_state(state=v[f"{key}{i}_{j}"], value=t); stored.append(t)
                    score = mb.matmul(x=mb.mul(x=lane(q), y=np.float16(128 ** -0.5)), y=stored[0], transpose_y=True)
                    parts.append(mb.matmul(x=mb.softmax(x=mb.add(x=score, y=lane(v["mask_" + end])), axis=-1), y=stored[1]))
                y = parts[0] if len(parts) == 1 else mb.concat(values=parts, axis=0)
                y = mb.reshape(x=y, shape=[n, 16, 128, 1])
                gate = mb.reshape(x=mb.transpose(x=gate, perm=[3, 1, 0, 2]), shape=[n, 16, 1, 1])
                y = mb.reshape(x=mb.mul(x=y, y=mb.sigmoid(x=gate)), shape=[n, 2048, 1, 1])
                y = big(mb.transpose(x=y, perm=[2, 1, 3, 0]), "o", i)
            x = mb.add(x=x, y=chan(y, p + "post_operator_norm.weight"))
            m, g = mb.split(x=big(chan(x, p + "ffn_norm.weight"), "w13", i), num_splits=2, axis=1)
            y = big(mb.mul(x=mb.silu(x=m), y=g), "w2", i)
            x = mb.add(x=x, y=chan(y, p + "post_ffn_norm.weight"))
            print("layer", i, flush=True); gc.collect()
        if b == len(kinds): x = chan(x, "lfm.model.embedding_norm.weight")
        return mb.identity(x=x, name="h")

    sig = ", ".join(names + [s for s, _ in states])
    scope = {"program": program}
    exec(f"def entry({sig}): return program({', '.join(f'{k}={k}' for k in sig.split(', '))})", scope)
    prog = mb.program(input_specs=specs + [mb.StateTensorSpec(s, dtype=fp) for _, s in states], opset_version=ct.target.iOS18)(scope["entry"])
    model = ct.convert(prog, minimum_deployment_target=ct.target.iOS18, compute_units=ct.ComputeUnit.CPU_AND_NE,
                       compute_precision=None, skip_model_load=True)
    model.save(args.out)

def build_depth(args):
    """The depth decoder with lanes. It stays in half precision, or 8 bits.

    depth_in: h (1, 2048, 1, lanes) -> din (lanes, 12, 1024)
    depth_pass: slots (lanes, 12, 1024) -> logits (lanes, 12, 2017)"""
    import coremltools as ct
    from coremltools.converters.mil import Builder as mb
    from coremltools.converters.mil.mil import types
    weights = Weights(random=args.random); n = args.lanes; fp = types.fp16
    f16 = lambda v: np.asarray(v, np.float16)

    def big(x, w, bias=None, groups=1):
        if args.bits == 16: return mb.conv(x=x, weight=f16(w)[:, :, None, None], pad_type="valid", groups=groups, **({"bias": f16(bias)} if bias is not None else {}))
        if args.random: idx, table, scale = quick_table(w, 8, args.group); table, scale = table / 128, scale * 128
        else:
            import torch, shrink
            idx, table, scale = (t.cpu().numpy() for t in shrink.shrink(torch.from_numpy(w.copy()).to(shrink.dev), torch.eye(w.shape[1], device=shrink.dev), 8, args.group, plain=True))
        made = []; group = len(idx) // len(table)
        for lo, hi in cuts(*idx.shape, args.piece if groups == 1 else 0):
            k = mb.constexpr_lut_to_dense(indices=idx[lo:hi, :, None, None], lut=f16(table[lo // group:hi // group]).reshape(-1, 1, 1, 1, 256, 1))
            # The bias goes inside: added after the scale, coremltools trips over it.
            made.append(mb.conv(x=x, weight=k, pad_type="valid", groups=groups, **({"bias": f16(bias / scale)[lo:hi]} if bias is not None else {})))
        y = made[0] if len(made) == 1 else mb.concat(values=made, axis=1)
        return mb.mul(x=y, y=f16(scale).reshape(1, -1, 1, 1))

    def norm(x, scale, axis, shape):
        # These values can be large, so they are brought under 1 before squaring.
        top = mb.maximum(x=mb.reduce_max(x=mb.abs(x=x), axes=[axis], keep_dims=True), y=np.float16(1e-2))
        y = mb.real_div(x=x, y=top)
        r = mb.rsqrt(x=mb.add(x=mb.reduce_mean(x=mb.mul(x=y, y=y), axes=[axis], keep_dims=True), y=np.float16(1e-6)), epsilon=np.float16(1e-7))
        return mb.mul(x=mb.mul(x=y, y=r), y=f16(scale).reshape(shape))

    def depth_in(h):
        y = big(h, weights("depth_linear.weight"), weights("depth_linear.bias"))
        return mb.reshape(x=mb.transpose(x=y, perm=[3, 2, 0, 1]), shape=[n, 12, 1024], name="din")

    angle = np.arange(12)[:, None] / 1e6 ** (np.arange(16) * 2 / 32); angle = np.concatenate([angle, angle], -1)[None, None]
    def heads(x, h, scale=None):
        x = mb.transpose(x=mb.reshape(x=x, shape=[h, 32, 12, n]), perm=[3, 0, 2, 1])
        if scale is None: return x
        x = norm(x, scale, 3, (1, 1, 1, 32)); p, q = mb.split(x=x, num_splits=2, axis=-1)
        turned = mb.concat(values=[mb.mul(x=q, y=np.float16(-1)), p], axis=-1)
        return mb.add(x=mb.mul(x=x, y=f16(np.cos(angle))), y=mb.mul(x=turned, y=f16(np.sin(angle))))

    def depth_pass(slots):
        x = mb.transpose(x=mb.expand_dims(x=slots, axes=[0]), perm=[0, 3, 2, 1])   # 1, 1024, 12, lanes
        for i in range(3):
            w = lambda k: weights(f"depthformer.model.layers.{i}.{k}.weight"); c = (1, -1, 1, 1)
            y = norm(x, w("operator_norm"), 1, c)
            j = big(y, np.concatenate([w(f"self_attn.{k}_proj") for k in ("q", "k", "v", "gate")]))
            q, k, v, g = mb.split(x=j, split_sizes=[1024, 256, 256, 32], axis=1)
            q, k, v = heads(q, 32, w("self_attn.q_norm")), heads(k, 8, w("self_attn.k_norm")), heads(v, 8)
            q = mb.reshape(x=q, shape=[n, 8, 48, 32])
            a = mb.softmax(x=mb.matmul(x=mb.mul(x=q, y=np.float16(32 ** -0.5)), y=k, transpose_y=True), axis=-1)
            y = mb.reshape(x=mb.matmul(x=a, y=v), shape=[n, 32, 12, 32])
            g = mb.expand_dims(x=mb.transpose(x=mb.squeeze(x=mb.sigmoid(x=g), axes=[0]), perm=[2, 0, 1]), axes=[3])
            y = mb.reshape(x=mb.transpose(x=mb.mul(x=y, y=g), perm=[1, 3, 2, 0]), shape=[1, 1024, 12, n])
            x = mb.add(x=x, y=big(y, w("self_attn.o_proj")))
            m, g = mb.split(x=big(norm(x, w("ffn_norm"), 1, c), np.concatenate([w("feed_forward.w1"), w("feed_forward.w3")])), num_splits=2, axis=1)
            x = mb.add(x=x, y=big(mb.mul(x=mb.silu(x=m), y=g), w("feed_forward.w2")))
        x = norm(x, weights("depthformer.model.embedding_norm.weight"), 1, (1, -1, 1, 1))
        scale = np.stack([weights(f"depth_embeddings.{b}.embedding_norm.weight") for b in range(12)])
        x = norm(mb.transpose(x=x, perm=[0, 2, 1, 3]), scale, 2, (1, 12, 1024, 1))
        # Each code book has its own answers: one convolution in 12 groups.
        # 2017 codes padded to 2024, so that rows still come in eights.
        table = np.concatenate([np.pad(weights(f"depth_embeddings.{b}.embedding.weight"), ((0, 7), (0, 0))) for b in range(12)])
        x = mb.reshape(x=x, shape=[1, 12288, 1, n])
        if args.answers == "table": y = big(x, table, groups=12)
        elif args.answers == "half": y = mb.conv(x=x, weight=f16(table)[:, :, None, None], pad_type="valid", groups=12)
        elif args.answers == "even":
            size = np.abs(table).max(1) / 127 + 1e-9
            k = mb.constexpr_blockwise_shift_scale(
                data=np.round(table / size[:, None]).astype(np.int8)[:, :, None, None], scale=np.ones((len(size), 1, 1, 1), np.float16) / np.float16(128))
            y = mb.mul(x=mb.conv(x=x, weight=k, pad_type="valid", groups=12), y=f16(size * 128).reshape(1, -1, 1, 1))
        else:
            parts = mb.split(x=x, num_splits=12, axis=1)
            y = mb.concat(values=[big(part, table[b * 2024:(b + 1) * 2024]) for b, part in enumerate(parts)], axis=1)
        y = mb.transpose(x=mb.reshape(x=y, shape=[12, 2024, n]), perm=[2, 0, 1])
        return mb.slice_by_size(x=y, begin=[0, 0, 0], size=[n, 12, 2017], name="logits")

    for name, shape, f in (("in", (1, 2048, 1, n), lambda h: depth_in(h)), ("pass", (n, 12, 1024), lambda slots: depth_pass(slots))):
        prog = mb.program(input_specs=[mb.TensorSpec(shape, fp)], opset_version=ct.target.iOS18)(f)
        out = args.out.replace(".mlpackage", f"-{name}.mlpackage")
        ct.convert(prog, minimum_deployment_target=ct.target.iOS18, compute_units=ct.ComputeUnit.CPU_AND_NE, skip_model_load=True).save(out)

if __name__ == "__main__":
    ap = argparse.ArgumentParser()
    ap.add_argument("out"); ap.add_argument("--layers", type=int, nargs=2, default=[0, 12])
    ap.add_argument("--lanes", type=int, default=1); ap.add_argument("--span", type=int, default=512)
    ap.add_argument("--bits", type=int, default=4); ap.add_argument("--group", type=int, default=8)
    ap.add_argument("--weights"); ap.add_argument("--random", action="store_true", help="for timing only")
    ap.add_argument("--piece", type=float, default=0, help="largest kernel in MB, unpacked; 0 leaves them whole")
    ap.add_argument("--answers", default="apart", choices=["even", "half", "apart", "table"], help="how the depth decoder's last layer is stored; table crashes Apple's converter")
    ap.add_argument("--depth", action="store_true", help="the depth decoder instead; --bits 16 or 8")
    args = ap.parse_args(); (build_depth if args.depth else build)(args)
