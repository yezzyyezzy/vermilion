#!/usr/bin/env python3
"""只读。统计批注从送出到回应的各段耗时，不输出批注、回应、文件名或路径。"""
import calendar, collections, glob, json, os, statistics as st, time
H = os.path.expanduser("~")
ROOT = H + "/Library/Application Support/Vermilion/sessions"
DAYS = 4
def ts(s):
    s = s.rstrip("Z"); base, _, frac = s.partition(".")
    return calendar.timegm(time.strptime(base, "%Y-%m-%dT%H:%M:%S")) + (float("0." + frac) if frac else 0)
def load(p):
    try: return json.load(open(p, encoding="utf-8"))
    except Exception: return None
def summ(v):
    return f"n={len(v)} 中位={st.median(v):.0f}s 最长={max(v):.0f}s" if v else "n=0"
sessions, NOW = {}, time.time()
for d in glob.glob(ROOT + "/*/"):
    r, c = load(d + "request.json"), load(d + "comments.json")
    if r and c and c.get("messages") and NOW - ts(r["createdAt"]) < DAYS * 86400:
        sessions[r["sessionId"]] = (r, c, load(d + "replies.json") or {}, load(d + "waiter.json"), os.path.exists(d + "result.json"))

# Claude Code 的对话记录：每次批注返回、每次回应的准确时刻，中间用了哪些工具
rounds = collections.defaultdict(list)
for p in glob.glob(H + "/.claude/projects/**/*.jsonl", recursive=True):
    if NOW - os.path.getmtime(p) > DAYS * 86400: continue
    try: lines = open(p, encoding="utf-8", errors="replace").read().splitlines()
    except OSError: continue
    if not any("reply_and_wait" in l for l in lines): continue
    cur, last = None, None
    for l in lines:
        try: e = json.loads(l)
        except ValueError: continue
        if not e.get("timestamp"): continue
        t, m = ts(e["timestamp"]), e.get("message") or {}
        blocks = m.get("content")
        blocks = blocks if isinstance(blocks, list) else [{"type": "text", "text": str(blocks or "")}]
        for b in blocks:
            if not isinstance(b, dict): continue
            if e.get("type") == "user" or b.get("type") == "tool_result":
                s = json.dumps(b, ensure_ascii=False)
                hit = next((i for i in sessions if i in s), None)
                if hit and "新批注 " in s and "审阅还没结束" in s:
                    n = s.split("新批注 ")[1].split(" ")[0]
                    cur = dict(sid=hit, got=t, n=n, steps=collections.Counter(), reqs=set(), side=bool(e.get("isSidechain")), model=None, gap=0)
                last = t
            elif cur and e.get("type") == "assistant":
                cur["model"] = m.get("model"); cur["reqs"].add(m.get("id"))
                if last: cur["gap"] += max(0, t - last)
                last = t
                if b.get("type") == "tool_use":
                    name = b.get("name", "?")
                    if name.endswith("reply_and_wait"):
                        cur["done"] = t; rounds[cur["sid"]].append(cur); cur = None; break
                    cur["steps"][name.split("__")[-1]] += 1

ALL = collections.defaultdict(list)
for sid, (r, c, rep, w, fin) in sorted(sessions.items(), key=lambda x: x[1][0]["createdAt"]):
    msgs, ans = c["messages"], rep.get("answers", [])
    t0 = ts(msgs[0]["sentAt"])
    print(f"\n== 审阅 {sid[:4]} 工具={r['client']} 建于={r['createdAt']} 文件数={len(r['files'])} 批注={len(msgs)} 回应={len(ans)} 已结束={fin} 等待={ {k: w[k] for k in w if k != 'pid'} if w else None}")
    groups = collections.OrderedDict()
    for a in ans: groups.setdefault(a["at"], []).append(a["seq"])
    print("  回应批次（同一时刻交回的算一批）：", [len(v) for v in groups.values()])
    prev = None
    for m in msgs:
        a = next((x for x in ans if x["reply"]["annotationId"] == m["annotationId"] and x["seq"] >= m["seq"]), None)
        s = ts(m["sentAt"]); total = ts(a["at"]) - s if a else None
        rd = next((x for x in rounds[sid] if a and abs(x["done"] - ts(a["at"])) < 4), None)
        q = max(0, rd["got"] - s) if rd else None
        pos = f"{q:.0f}s" if q is not None else "?"
        print(f"  #{m['seq']:<3} 送出+{s-t0:.0f}s 取走前等={pos} 处理={f'{rd['done']-rd['got']:.0f}s' if rd else '?'} 总计={total}s 送过={rep.get('deliveries', {}).get(str(m['seq']), 0)}次 状态={a['reply']['status'] if a else '未回应'} 追问={m['isFollowUp']}")
        k = r["client"]
        if total is not None: ALL[k + " 总计"].append(total)
        if q is not None: ALL[k + " 取走前等待"].append(q); 
    for x in rounds[sid]:
        d = x["done"] - x["got"]
        print(f"  轮次 +{x['got']-t0:.0f}s 收到{x['n']}条 处理{d:.0f}s 其中模型{x['gap']:.0f}s 模型请求{len(x['reqs'])}次 工具={dict(x['steps'])} {x['model']}{' 子代理' if x['side'] else ''}")
        ALL[r["client"] + " 每轮处理"].append(d); ALL[r["client"] + f" 每轮处理/收到{x['n']}条"].append(d)
print("\n== 汇总")
for k, v in sorted(ALL.items()): print(" ", k, summ(v))
