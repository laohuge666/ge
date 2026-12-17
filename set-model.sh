#!/usr/bin/env bash
# 一键切换 Hermes 默认模型（跨 custom_providers）
#
#   bash set-model.sh                          # 列出所有可用 provider 与模型
#   bash set-model.sh nvidia/stepfun-ai/step-5-preview
#   bash set-model.sh freepi/deepseek-v4.1-flash
#
# 做的事：找到对应 custom_providers 条目 → 改写顶层 model 块（default/provider/base_url/
# api_key/context_length）→ 备份 → 校验读回 → 提示重启。
# 幂等：同样的目标再跑一次结果相同。
set -euo pipefail
TS=$(date +%Y%m%d_%H%M%S)
HERMES_HOME="${HERMES_HOME:-$HOME/.hermes}"
CFG="$HERMES_HOME/config.yaml"
[ -f "$CFG" ] || { echo "找不到 $CFG"; exit 1; }

MODE=list
TARGET=""
if [ $# -ge 1 ]; then
  case "$1" in
    --list|-l) MODE=list;;
    *) MODE=set; TARGET="$1";;
  esac
fi

python3 - "$CFG" "$MODE" "$TARGET" "$TS" <<'PYEOF'
import re, sys, shutil, os

cfg_path, mode, target, ts = sys.argv[1], sys.argv[2], sys.argv[3], sys.argv[4]
raw = open(cfg_path, encoding="utf-8").read()
lines = raw.split("\n")

def indent_of(l):
    return len(l) - len(l.lstrip())

def block_end(start):
    """返回 start 之后该块的结束行号（不含）"""
    base = indent_of(lines[start])
    j = start + 1
    while j < len(lines):
        l = lines[j]
        if l.strip() and not l.startswith(" " * (base + 1)) and indent_of(l) <= base:
            return j
        if l.strip() and indent_of(l) == base and re.match(r"^\S", l):
            return j
        j += 1
    return len(lines)

# ---- 解析 custom_providers ----
cp_start = next((i for i, l in enumerate(lines) if l.rstrip() == "custom_providers:"), None)
providers = []
if cp_start is not None:
    cp_end = block_end(cp_start)
    i = cp_start + 1
    cur = None
    while i < cp_end:
        l = lines[i]
        m = re.match(r"^\s*-\s+name:\s*(\S+)\s*$", l)
        if m:
            if cur:
                providers.append(cur)
            cur = {"name": m.group(1), "base_url": "", "key_env": "", "models": [], "model": ""}
            i += 1
            continue
        if cur is not None:
            mb = re.match(r"^\s+base_url:\s*(\S+)\s*$", l)
            mk = re.match(r"^\s+key_env:\s*(\S+)\s*$", l)
            mm = re.match(r"^\s+model:\s*(\S+)\s*$", l)
            if mb: cur["base_url"] = mb.group(1)
            if mk: cur["key_env"] = mk.group(1)
            if mm: cur["model"] = mm.group(1)
            if re.match(r"^\s+models:\s*$", l):
                j = i + 1
                while j < cp_end and (not lines[j].strip() or indent_of(lines[j]) > indent_of(l)):
                    mm2 = re.match(r"^\s{6,}([^\s#][^:]*):", lines[j])
                    if mm2:
                        cur["models"].append(mm2.group(1).strip())
                    j += 1
                i = j
                continue
        i += 1
    if cur:
        providers.append(cur)

if mode == "list":
    print("可用 provider / 模型：")
    for p in providers:
        print(f"\n  [{p['name']}]  base_url={p['base_url']}  key_env={p['key_env']}")
        for m in p["models"]:
            print(f"      {p['name']}/{m}")
        print(f"      → 切它: bash set-model.sh {p['name']}/<上面的模型名>")
        if p["name"] in ("workbuddy", "nvidia"):
            print("      ★ 接活率相对高的候选：workbuddy/cn:hy4flash-free、"
                  "workbuddy/global:deepseek-v4.1-flash、nvidia/stepfun-ai/step-5-preview")
    sys.exit(0)

# ---- set 模式 ----
if "/" not in target:
    print("用法: bash set-model.sh <provider>/<model-id>")
    print("先跑 bash set-model.sh --list 看清单")
    sys.exit(1)
prov_name, model_id = target.split("/", 1)
prov = next((p for p in providers if p["name"] == prov_name), None)
if not prov:
    print(f"config.yaml 里没有 provider: {prov_name}")
    print("已配置的 provider: " + ", ".join(p["name"] for p in providers))
    sys.exit(1)

# 模型 id 归一：允许用户写 "nvidia/nemotron-x"（provider 前缀重复）或直接写模型 id
full_id = None
for cand in (model_id, f"{prov_name}/{model_id}"):
    if cand in prov["models"] or prov["model"] == cand:
        full_id = cand
        break
if full_id is None:
    # models 的 key 可能自带 provider 前缀（nvidia/nvidia/xxx），做一次后缀匹配
    for cand in (model_id, f"{prov_name}/{model_id}"):
        for m in prov["models"]:
            if m == cand or m.endswith("/" + cand.split("/")[-1]) and m.split("/")[-1] == cand.split("/")[-1]:
                full_id = m
                break
        if full_id:
            break
if full_id is None:
    print(f"provider {prov_name} 里没有模型: {model_id}")
    print("该 provider 的模型: " + ", ".join(prov["models"]))
    sys.exit(1)

if not prov["base_url"]:
    print(f"provider {prov_name} 缺 base_url，无法自动切换")
    sys.exit(1)
if not prov["key_env"]:
    print(f"provider {prov_name} 缺 key_env，无法自动切换")
    print("注意：key_env 必须指向 .env 里的变量，且变量名要符合 Hermes 约定 "
          "HERMES_CUSTOM_<HOST>_API_KEY；custom_providers 条目里写明文 api_key 会让"
          "所有 provider 的 key 解析崩掉（全部报 'custom rejected your API key'）。")
    sys.exit(1)

bak = f"{cfg_path}.bak.setmodel.{ts}"
shutil.copy2(cfg_path, bak)

# ---- 改写顶层 model 块 ----
mi = next((i for i, l in enumerate(lines) if l.rstrip() == "model:"), None)
# 保留原有的 context_length —— 动态 context-file 上限 = context_length*4*0.06，
# 写死 200000 会让全量 SOUL（58k 字符）被截掉尾部三分之一，契约后半段直接失效。
ctx = "200000"
if mi is not None:
    mj0 = block_end(mi)
    for l in lines[mi:mj0]:
        mc = re.match(r"^\s+context_length:\s*(\d+)\s*$", l)
        if mc:
            ctx = mc.group(1)
            break
ctx = os.environ.get("SET_MODEL_CONTEXT", ctx)
if mi is None:
    lines += ["", "model:", f"  default: {full_id}", "  provider: custom",
              f"  base_url: {prov['base_url']}", f"  api_key: ${{{prov['key_env']}}}",
              f"  context_length: {ctx}"]
else:
    mj = block_end(mi)
    new_block = ["model:", f"  default: {full_id}", "  provider: custom",
                 f"  base_url: {prov['base_url']}", f"  api_key: ${{{prov['key_env']}}}",
                 f"  context_length: {ctx}"]
    lines[mi:mj] = new_block

open(cfg_path, "w", encoding="utf-8").write("\n".join(lines))

# ---- 校验读回 ----
chk = open(cfg_path, encoding="utf-8").read()
ok = (f"default: {full_id}" in chk) and (f"base_url: {prov['base_url']}" in chk)
if not ok:
    shutil.copy2(bak, cfg_path)
    print("校验失败，已回滚")
    sys.exit(1)
print(f"OK  默认模型 -> {full_id}")
print(f"    provider={prov_name}  base_url={prov['base_url']}")
print(f"    api_key=${{{prov['key_env']}}}  (需在 .env 里有这个变量)")
print(f"    备份: {bak}")
# 显式 context_file_max_chars：不再靠 context_length 推算，保证 SOUL 全量进上下文
want = max(120000, int(os.environ.get("SET_MODEL_MAXCTX", "120000")))
if "context_file_max_chars:" not in open(cfg_path, encoding="utf-8").read():
    txt = open(cfg_path, encoding="utf-8").read().split("\n")
    ins = next((i for i, l in enumerate(txt) if l.rstrip() == "model:"), None)
    if ins is not None:
        txt[ins:ins] = [f"context_file_max_chars: {want}"]
        open(cfg_path, "w", encoding="utf-8").write("\n".join(txt))
        print(f"    已写 context_file_max_chars: {want}（保证 SOUL 不被截断）")

print("重启网关后生效。")
PYEOF
