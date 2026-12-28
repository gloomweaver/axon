"""Writes a Qwen3-VL model, such as UI-Venus 1.5 2B, as the two GGUF files that Axon's finder runs.

  hf download inclusionAI/UI-Venus-1.5-2B --local-dir venus
  python3 finder/convert.py venus ~/.axon/finder
  llama-quantize ~/.axon/finder/text-f16.gguf ~/.axon/finder/text.gguf Q4_K_M && rm ~/.axon/finder/text-f16.gguf

Needs numpy. Reads safetensors and JSON only, so nothing from the download is run.
"""
import json, os, struct, sys
import numpy as np

FORMATS = {4: "I", 5: "i", 6: "f", 7: "?"}  # GGUF's number for a kind of value; 8 is text

def value(kind, v):
    if kind != 8: return struct.pack("<" + FORMATS[kind], v)
    b = v.encode(); return struct.pack("<Q", len(b)) + b
def entry(name, kind, v):
    if isinstance(v, list): return value(8, name) + struct.pack("<IIQ", 9, kind, len(v)) + b"".join(value(kind, x) for x in v)
    return value(8, name) + struct.pack("<I", kind) + value(kind, v)

def write(path, entries, tensors):
    info, offset, arrays = b"", 0, []
    for name, a in tensors:
        exact = a.ndim == 1 or name.startswith(("v.position", "v.patch"))
        a = np.ascontiguousarray(a, np.float32 if exact else np.float16)
        info += value(8, name) + struct.pack("<I", a.ndim) + b"".join(struct.pack("<Q", n) for n in a.shape[::-1]) + struct.pack("<IQ", 0 if exact else 1, offset)
        arrays.append(a); offset += (a.nbytes + 31) // 32 * 32
    with open(path, "wb") as f:
        f.write(b"GGUF" + struct.pack("<IQQ", 3, len(tensors), len(entries)) + b"".join(entry(*e) for e in entries) + info)
        f.write(b"\0" * (-f.tell() % 32))
        for a in arrays: f.write(a.tobytes()); f.write(b"\0" * (-a.nbytes % 32))
    print(path, f"{os.path.getsize(path) / 1e9:.1f} GB")

def weights(folder):
    found = {}
    for name in sorted(os.listdir(folder)):
        if not name.endswith(".safetensors"): continue
        raw = np.memmap(f"{folder}/{name}", np.uint8, "r"); n = int(raw[:8].view(np.uint64)[0])
        for k, v in json.loads(bytes(raw[8:8 + n])).items():
            if k != "__metadata__": a, b = v["data_offsets"]; found[k] = (raw[8 + n + a:8 + n + b], v["dtype"], v["shape"])
    def get(k):
        b, kind, shape = found[k]
        if kind == "BF16": return (b.view(np.uint16).astype(np.uint32) << 16).view(np.float32).reshape(shape)
        return b.view({"F16": np.float16, "F32": np.float32}[kind]).reshape(shape)
    return get

def words(folder, size):
    t = json.load(open(f"{folder}/tokenizer.json")); tokens, kinds = [f"[PAD{i}]" for i in range(size)], [5] * size
    for w, i in t["model"]["vocab"].items(): tokens[i], kinds[i] = w, 1
    for w in t["added_tokens"]: tokens[w["id"]], kinds[w["id"]] = w["content"], 3 if w["special"] else 4
    merges = [m if isinstance(m, str) else " ".join(m) for m in t["model"]["merges"]]
    return [("tokenizer.ggml.model", 8, "gpt2"), ("tokenizer.ggml.pre", 8, "qwen2"), ("tokenizer.ggml.tokens", 8, tokens), ("tokenizer.ggml.token_type", 5, kinds), ("tokenizer.ggml.merges", 8, merges)]

def main(folder, out):
    get = weights(folder); config = json.load(open(f"{folder}/config.json")); pre = json.load(open(f"{folder}/preprocessor_config.json")); t, v = config["text_config"], config["vision_config"]
    os.makedirs(out, exist_ok=True); layers, blocks, deep = range(t["num_hidden_layers"]), range(v["depth"]), v["deepstack_visual_indexes"]

    entries = [("general.architecture", 8, "qwen3vl"), ("general.type", 8, "model"), ("general.file_type", 4, 1)] + [(f"qwen3vl.{k}", kind, x) for k, kind, x in [
        ("block_count", 4, t["num_hidden_layers"]), ("context_length", 4, t["max_position_embeddings"]), ("embedding_length", 4, t["hidden_size"]), ("feed_forward_length", 4, t["intermediate_size"]),
        ("attention.head_count", 4, t["num_attention_heads"]), ("attention.head_count_kv", 4, t["num_key_value_heads"]), ("attention.key_length", 4, t["head_dim"]), ("attention.value_length", 4, t["head_dim"]),
        ("attention.layer_norm_rms_epsilon", 6, t["rms_norm_eps"]), ("rope.freq_base", 6, t["rope_theta"]), ("rope.dimension_sections", 4, t["rope_scaling"]["mrope_section"] + [0]), ("n_deepstack_layers", 4, len(deep))]]
    entries += words(folder, t["vocab_size"]) + [("tokenizer.ggml.eos_token_id", 4, t["eos_token_id"]), ("tokenizer.ggml.bos_token_id", 4, t["bos_token_id"]), ("tokenizer.ggml.add_bos_token", 7, False)]
    p = "model.language_model."
    names = {"input_layernorm": "attn_norm", "post_attention_layernorm": "ffn_norm", "mlp.down_proj": "ffn_down", "mlp.gate_proj": "ffn_gate", "mlp.up_proj": "ffn_up", "self_attn.k_norm": "attn_k_norm",
             "self_attn.q_norm": "attn_q_norm", "self_attn.k_proj": "attn_k", "self_attn.q_proj": "attn_q", "self_attn.v_proj": "attn_v", "self_attn.o_proj": "attn_output"}
    tensors = [("token_embd.weight", get(p + "embed_tokens.weight")), ("output_norm.weight", get(p + "norm.weight"))]
    if not config.get("tie_word_embeddings"): tensors.append(("output.weight", get("lm_head.weight")))
    write(f"{out}/text-f16.gguf", entries, tensors + [(f"blk.{i}.{b}.weight", get(f"{p}layers.{i}.{a}.weight")) for i in layers for a, b in names.items()])

    entries = [("general.architecture", 8, "clip"), ("general.type", 8, "mmproj"), ("general.file_type", 4, 1), ("clip.has_vision_encoder", 7, True), ("clip.projector_type", 8, "qwen3vl_merger"), ("clip.use_gelu", 7, True)] + [
        (f"clip.vision.{k}", kind, x) for k, kind, x in [
            ("image_size", 4, int(v["num_position_embeddings"] ** 0.5) * v["patch_size"]), ("patch_size", 4, v["patch_size"]), ("embedding_length", 4, v["hidden_size"]), ("feed_forward_length", 4, v["intermediate_size"]),
            ("block_count", 4, v["depth"]), ("attention.head_count", 4, v["num_heads"]), ("projection_dim", 4, v["out_hidden_size"]), ("attention.layer_norm_epsilon", 6, 1e-6), ("spatial_merge_size", 4, v["spatial_merge_size"]),
            ("image_mean", 6, pre["image_mean"]), ("image_std", 6, pre["image_std"]), ("is_deepstack_layers", 7, [i in deep for i in blocks])]]
    p = "model.visual."; patch = get(p + "patch_embed.proj.weight")
    tensors = [("v.patch_embd.weight", patch[:, :, 0]), ("v.patch_embd.weight.1", patch[:, :, 1]), ("v.patch_embd.bias", get(p + "patch_embed.proj.bias")), ("v.position_embd.weight", get(p + "pos_embed.weight"))]
    names = {f"blocks.{i}.{a}": f"v.blk.{i}.{b}" for i in blocks for a, b in {"attn.qkv": "attn_qkv", "attn.proj": "attn_out", "mlp.linear_fc1": "ffn_up", "mlp.linear_fc2": "ffn_down", "norm1": "ln1", "norm2": "ln2"}.items()}
    names |= {f"deepstack_merger_list.{j}.{a}": f"v.deepstack.{i}.{b}" for j, i in enumerate(deep) for a, b in {"norm": "norm", "linear_fc1": "fc1", "linear_fc2": "fc2"}.items()}
    names |= {"merger.linear_fc1": "mm.0", "merger.linear_fc2": "mm.2", "merger.norm": "v.post_ln"}
    write(f"{out}/eyes.gguf", entries, tensors + [(f"{b}.{e}", get(f"{p}{a}.{e}")) for a, b in names.items() for e in ("weight", "bias")])

if __name__ == "__main__":
    if len(sys.argv) != 3: sys.exit(__doc__)
    main(sys.argv[1], os.path.expanduser(sys.argv[2]))
