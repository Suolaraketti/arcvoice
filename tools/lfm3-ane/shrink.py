"""Chooses small weights for the language model that keep its voice.

The Neural Engine stores a layer as a table of 16, 64 or 256 values for each
few rows, and an index per weight. Rounding every weight to the nearest value
loses too much at 4 bits, so this does what GPTQ does, with tables: it
watches the real inputs of each layer while the model speaks (record.swift),
rounds one column at a time, and moves each rounding error onto columns not
yet rounded, where those inputs make it cancel out. Each layer is tuned on
the output of the already rounded layers before it.

shrink.py <out folder> [--bits 4] [--group 8] [--layers 24] [--plain]
Prints how far the result drifts from the full model on held back sentences.
"""
import argparse, ctypes, os, sys, time
import numpy as np, torch
from convert import CONV, FULL, HERE, Weights, big_layers, layer_types
dev = "mps"
ROUND = ctypes.CDLL(os.path.join(HERE, ".cache/bin/round.dylib")).round_columns
ROUND.argtypes = [ctypes.c_void_p] * 4 + [ctypes.c_int] * 4; ROUND.restype = None
W = Weights(); KIND = layer_types()
T = lambda a: torch.from_numpy(np.array(a, np.float32)).to(dev)

def sequences(path, limit):
    """Everything the model read, as embeddings, one array per sentence."""
    said, openings = [], {}
    for block in open(path).read().split("# ")[1:]:
        head, *rows = block.strip().split("\n")
        rows = [list(map(int, r.split())) for r in rows]; voice = head.split()[1]
        if rows[0] == [124894]:
            second = [i for i, r in enumerate(rows) if r == [124899]][1] + 3
            openings[voice] = rows[:second]; rows = rows[second:]
        said.append((voice, rows))
    words, sounds = W("lfm.model.embed_tokens.weight"), W("codebook_embedding.weight")
    out = []
    for voice, rows in said[:limit]:
        rows = openings[voice] + rows
        x = np.stack([words[r[0]] if len(r) == 1 else sounds[[b * 2017 + c for b, c in enumerate(r)]].sum(0) for r in rows])
        out.append((torch.from_numpy(x.astype(np.float32)), next(i for i, r in enumerate(rows) if len(r) > 1) - 1))
    return out

norm = lambda x, w: w * x * torch.rsqrt(x.pow(2).mean(-1, keepdim=True) + 1e-5)

class Layer:
    """One layer of the published model, whose large matrices can be swapped."""
    def __init__(self, i):
        self.i, self.kind = i, KIND[i]; p = f"lfm.model.layers.{i}."
        self.big = {k: T(w) for k, w in big_layers(W, i, self.kind)}
        self.n = {k: T(W(p + k + ".weight")) for k in ("operator_norm", "post_operator_norm", "ffn_norm", "post_ffn_norm")}
        if self.kind == CONV: self.conv = T(W(p + "conv.conv.weight"))
        else: self.qn, self.kn = (T(W(p + f"self_attn.{k}_norm.weight")) for k in "qk")
    def rope(self, L):
        theta, pairs = (1e6, 32) if self.kind == FULL else (1e4, 64)
        f = 1 / theta ** (torch.arange(64, device=dev) * 2 / 128); f[pairs:] = 0
        a = torch.arange(L, device=dev)[:, None] * f; a = torch.cat([a, a], -1)
        return a.cos(), a.sin()
    def forward(self, x, big, see=lambda n, v: None):
        lin = lambda n, v: (see(n, v), v @ big[n].T)[1]
        L = len(x); y = norm(x, self.n["operator_norm"])
        if self.kind == CONV:
            B, C, X = lin("in", y).chunk(3, -1)
            h = torch.nn.functional.pad((B * X).T[None], (6, 0))
            y = lin("out", C * torch.nn.functional.conv1d(h, self.conv, groups=2048)[0].T)
        else:
            q, k, v, g = lin("qkvg", y).split([2048, 512, 512, 16], -1)
            c, s = self.rope(L)
            def heads(t, n):
                t = norm(t.view(L, -1, 128), n).transpose(0, 1); a, b = t.chunk(2, -1)
                return t * c + torch.cat([-b, a], -1) * s
            q, k = heads(q, self.qn), heads(k, self.kn).repeat_interleave(4, 0)
            v = v.view(L, 4, 128).transpose(0, 1).repeat_interleave(4, 0)
            far = torch.arange(L, device=dev); far = far[:, None] - far[None]
            hide = (far < 0) | ((far >= 256) & (self.kind != FULL))
            a = ((q @ k.transpose(1, 2)) * 128 ** -0.5).masked_fill(hide, float("-inf")).softmax(-1) @ v
            y = lin("o", (a.transpose(0, 1) * g.sigmoid()[..., None]).reshape(L, 2048))
        x = x + norm(y, self.n["post_operator_norm"])
        a, b = lin("w13", norm(x, self.n["ffn_norm"])).chunk(2, -1)
        return x + norm(lin("w2", torch.nn.functional.silu(a) * b), self.n["post_ffn_norm"])

def make_table(w, weight, bits, group):
    """The best values for each group of rows, by weighted k-means."""
    n = 1 << bits; G = w.shape[0] // group
    v, order = w.reshape(G, -1).cpu().sort(1); importance = weight.cpu().repeat(group)[order]
    # With sorted values and running totals, a cluster is just two ends.
    zero = torch.zeros(G, 1, dtype=torch.float64)
    mass = torch.cat([zero, importance.double().cumsum(1)], 1)
    pull = torch.cat([zero, (importance * v).double().cumsum(1)], 1)
    # Start between evenly spread and evenly filled.
    spots = (torch.arange(n) + 0.5) / n
    at = torch.searchsorted(mass, (spots * mass[:, -1:]).contiguous()).clamp(1, v.shape[1]) - 1
    lo, hi = v[:, :1], v[:, -1:]
    table = 0.5 * v.gather(1, at) + 0.5 * (lo + (hi - lo) * spots)
    for _ in range(40):
        ends = torch.searchsorted(v, ((table[:, 1:] + table[:, :-1]) / 2).contiguous())
        ends = torch.cat([torch.zeros(G, 1, dtype=torch.long), ends, torch.full((G, 1), v.shape[1])], 1)
        m, p = mass.gather(1, ends).diff(dim=1), pull.gather(1, ends).diff(dim=1)
        table = torch.where(m > 0, p / m.clamp(min=1e-20), table.double()).float().sort(1).values
    return table.to(dev)

def shrink(w, H, bits, group, plain=False):
    rows, cols = w.shape; w = w.clone()
    diag = H.diagonal().clone(); dead = diag == 0; diag[dead] = diag.mean(); w[:, dead] = 0
    size = (w.pow(2) @ diag / diag.sum()).sqrt()[:, None] + 1e-12
    w = w / size
    table = make_table(w, diag, bits, group)
    if plain:
        cut = ((table[:, 1:] + table[:, :-1]) / 2).repeat_interleave(group, 0).contiguous()
        return torch.searchsorted(cut.cpu(), w.cpu().contiguous()).byte().to(dev), table, size[:, 0]
    A = H.cpu(); A.diagonal().add_(0.01 * diag.mean().cpu()); A[dead.cpu(), dead.cpu()] = diag.mean().cpu()
    U = torch.linalg.cholesky(torch.cholesky_inverse(torch.linalg.cholesky(A)), upper=True).contiguous(); del A
    w, t, index = w.cpu().contiguous(), table.cpu().contiguous(), torch.zeros(rows, cols, dtype=torch.uint8)
    ROUND(w.data_ptr(), U.data_ptr(), t.data_ptr(), index.data_ptr(), rows, cols, t.shape[1], group)
    return index.to(dev), table, size[:, 0]

def unshrink(index, table, size):
    G = table.shape[0]; return table.gather(1, index.view(G, -1).long()).view(index.shape) * size[:, None]

class Depth:
    """The first guess of the depth decoder, to judge drift by what is heard."""
    def __init__(self):
        p = "depthformer.model."
        self.lin, self.bias, self.mask = T(W("depth_linear.weight")), T(W("depth_linear.bias")), T(W("mask_embedding"))
        self.l = [{k: T(W(f"{p}layers.{i}.{k}.weight")) for k in ("operator_norm", "ffn_norm", "feed_forward.w1", "feed_forward.w2", "feed_forward.w3", *(f"self_attn.{n}" for n in ("q_proj", "k_proj", "v_proj", "o_proj", "gate_proj", "q_norm", "k_norm")))} for i in range(3)]
        self.end = T(W(p + "embedding_norm.weight"))
        self.head = [(T(W(f"depth_embeddings.{b}.embedding_norm.weight")), T(W(f"depth_embeddings.{b}.embedding.weight"))) for b in range(12)]
        a = torch.arange(12, device=dev)[:, None] / 1e6 ** (torch.arange(16, device=dev) * 2 / 32); a = torch.cat([a, a], -1); self.c, self.s = a.cos(), a.sin()
    def __call__(self, h):
        x = (h @ self.lin.T + self.bias).view(-1, 12, 1024) + self.mask; N = len(x)
        for l in self.l:
            y = norm(x, l["operator_norm"]); A = lambda n: y @ l[f"self_attn.{n}"].T
            def heads(t, n):
                t = norm(t.view(N, 12, -1, 32), n).transpose(1, 2); a, b = t.chunk(2, -1); return t * self.c + torch.cat([-b, a], -1) * self.s
            q, k = heads(A("q_proj"), l["self_attn.q_norm"]), heads(A("k_proj"), l["self_attn.k_norm"]).repeat_interleave(4, 1)
            v = A("v_proj").view(N, 12, 8, 32).transpose(1, 2).repeat_interleave(4, 1)
            a = ((q @ k.transpose(2, 3)) * 32 ** -0.5).softmax(-1) @ v
            x = x + (a.transpose(1, 2) * A("gate_proj").sigmoid()[..., None]).reshape(N, 12, 1024) @ l["self_attn.o_proj"].T
            y = norm(x, l["ffn_norm"]); x = x + (torch.nn.functional.silu(y @ l["feed_forward.w1"].T) * (y @ l["feed_forward.w3"].T)) @ l["feed_forward.w2"].T
        x = norm(x, self.end)
        return torch.stack([norm(x[:, b], n) @ e.T for b, (n, e) in enumerate(self.head)], 1)

if __name__ == "__main__":
    ap = argparse.ArgumentParser(); ap.add_argument("out"); ap.add_argument("--bits", type=int, default=4); ap.add_argument("--group", type=int, default=8)
    ap.add_argument("--layers", type=int, default=24); ap.add_argument("--plain", action="store_true"); ap.add_argument("--limit", type=int, default=90); ap.add_argument("--held", type=int, default=10)
    args = ap.parse_args(); os.makedirs(args.out, exist_ok=True); torch.set_grad_enabled(False)
    data = sequences(os.path.join(HERE, ".cache/calib/codes.txt"), args.limit); held = args.held
    xs = [d[0].half() for d in data]; true = xs[-held:]
    print(len(xs), "sentences,", sum(map(len, xs)), "positions", flush=True); began = time.time()
    for i in range(args.layers):
        layer = Layer(i); sums = {k: torch.zeros(w.shape[1], w.shape[1], device=dev) for k, w in layer.big.items()}
        def see(n, v): sums[n].addmm_(v.T, v)
        if not args.plain or True:
            for x in xs[:-held]: layer.forward(x.to(dev).float(), layer.big, see)
        new = {}
        for k in list(layer.big):
            r = shrink(layer.big[k], sums.pop(k), args.bits, args.group, args.plain); new[k] = unshrink(*r)
            np.savez(os.path.join(args.out, f"{i}.{k}.npz"), index=r[0].cpu().numpy(), table=r[1].cpu().numpy(), scale=r[2].cpu().numpy())
        true = [layer.forward(x.to(dev).float(), layer.big).cpu() for x in true]
        xs = [layer.forward(x.to(dev).float(), new).cpu() for x in xs]
        off = sum((a - b).pow(2).sum() for a, b in zip(true, xs[-held:])) / sum(a.pow(2).sum() for a in true)
        print(f"layer {i}: drift {off.sqrt():.4f}, largest value {max(x.abs().max() for x in xs):.0f}, {time.time() - began:.0f} s", flush=True)
        del layer, new, sums; torch.mps.empty_cache()
    if args.layers == 24:
        end = T(W("lfm.model.embedding_norm.weight")); depth = Depth(); kl = same = count = 0
        for (_, first), a, b in zip(data[-held:], true, xs[-held:]):
            p, q = (depth(norm(x[first:-1].to(dev).float(), end)).log_softmax(-1) for x in (a, b))
            kl += (p.exp() * (p - q)).sum(-1).mean(-1).sum().item(); same += (p.argmax(-1) == q.argmax(-1)).float().mean(-1).sum().item(); count += len(p)
        print(f"RESULT bits {args.bits} group {args.group} {'plain' if args.plain else 'careful'}: sound code surprise {kl / count:.4f}, same first choice {same / count:.3f}")
