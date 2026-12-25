"""假的模型接口：按固定剧本回话，让真的 Claude Code 在没有账号的机器上跑完 M0 流程。

它只验证工具本身的机制（转后台、等待、结果送回后自动开始下一轮），
不能说明真模型会不会听话，那部分要在用户的 Mac 上测。

  python3 tests/mock_model.py 8199
"""
import json
import re
import sys
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

REVIEW = "mcp__zhupi__request_review"


def decide(body):
    """看完整段对话，决定下一步。返回 (工具名, 参数) 或一段文字。"""
    if not any(t.get("name") == REVIEW for t in body.get("tools", [])):
        return "ok"                        # 起标题之类的辅助请求
    dump = json.dumps(body["messages"], ensure_ascii=False)
    path = re.search(r"path 传绝对路径 (\S+?report\.md)", dump).group(1)
    code = re.search(r"核对码 (M0-\w+)", dump)
    used = [b["name"] for m in body["messages"] if isinstance(m["content"], list)
            for b in m["content"] if b.get("type") == "tool_use"]
    if REVIEW not in used:
        return REVIEW, {"path": path, "note": "请看结论"}
    if not code:
        return "已请你审阅，我等结果。"
    if "Read" not in used:
        return "Read", {"file_path": path}
    if "Edit" not in used:
        return "Edit", {"file_path": path, "old_string": "成本大约会下降",
                        "new_string": "成本下降 23.7%%（核对码 %s）" % code.group(1)}
    if used.count(REVIEW) < 2:
        return REVIEW, {"path": path, "previous_session_id": "m0-first", "replies": [
            {"annotation_id": "a1", "status": "done", "message": "已改成具体数字"}]}
    return "已通过，结束。"


class Handler(BaseHTTPRequestHandler):
    def do_POST(self):
        body = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
        if "count_tokens" in self.path:
            return self.reply("application/json", json.dumps({"input_tokens": 100}))
        step = decide(body)
        print(time.strftime("%H:%M:%S"), step if isinstance(step, str) else step[0], flush=True)
        if isinstance(step, str):
            block = {"type": "text", "text": ""}
            delta = {"type": "text_delta", "text": step}
        else:
            block = {"type": "tool_use", "id": "toolu_%d" % time.time_ns(), "name": step[0], "input": {}}
            delta = {"type": "input_json_delta", "partial_json": json.dumps(step[1], ensure_ascii=False)}
        usage = {"input_tokens": 100, "output_tokens": 10}
        events = [
            {"type": "message_start", "message": {
                "id": "msg_%d" % time.time_ns(), "type": "message", "role": "assistant",
                "model": body["model"], "content": [], "stop_reason": None,
                "stop_sequence": None, "usage": usage}},
            {"type": "content_block_start", "index": 0, "content_block": block},
            {"type": "content_block_delta", "index": 0, "delta": delta},
            {"type": "content_block_stop", "index": 0},
            {"type": "message_delta", "usage": usage, "delta": {
                "stop_reason": "end_turn" if isinstance(step, str) else "tool_use",
                "stop_sequence": None}},
            {"type": "message_stop"},
        ]
        self.reply("text/event-stream", "".join(
            "event: %s\ndata: %s\n\n" % (e["type"], json.dumps(e)) for e in events))

    def do_GET(self):
        self.reply("application/json", "{}")

    do_HEAD = do_GET

    def reply(self, kind, payload):
        data = payload.encode()
        self.send_response(200)
        self.send_header("Content-Type", kind)
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)

    def log_message(self, *_):
        pass


if __name__ == "__main__":
    ThreadingHTTPServer(("127.0.0.1", int(sys.argv[1])), Handler).serve_forever()
