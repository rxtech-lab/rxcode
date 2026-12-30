"""Isolated OpenAI-compatible model fixture for exercising the real ACP executable."""
import json
import os
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

class LocalModel(BaseHTTPRequestHandler):
    def do_POST(self):
        request = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
        if "/messages" in self.path or "/responses" in self.path:
            self.send_response(200)
            self.send_header("Content-Type", "text/event-stream")
            self.end_headers()
            def event(kind, **payload):
                body = json.dumps(dict(type=kind, **payload)).encode()
                self.wfile.write(b"event: " + kind.encode() + b"\ndata: " + body + b"\n\n")
            if "/messages" in self.path:
                event("message_start", message=dict(id="msg_123", type="message", role="assistant",
                      model=request.get("model","claude"), content=[], stop_reason=None, usage=dict(input_tokens=4,output_tokens=0)))
                event("content_block_start", index=0, content_block=dict(type="text", text=""))
                event("content_block_delta", index=0, delta=dict(type="text_delta",text="Runtime verified"))
                event("content_block_stop", index=0)
                event("message_delta", delta=dict(stop_reason="end_turn",stop_sequence=None),usage=dict(output_tokens=2))
                event("message_stop")
            else:
                item = dict(id="msg_123",type="message",role="assistant",content=[])
                event("response.created",response=dict(id="resp_123",status="in_progress"))
                event("response.output_item.added",output_index=0,item=item)
                event("response.output_text.delta",output_index=0,item_id=item["id"],content_index=0,delta="Runtime verified")
                item["content"].append(dict(type="output_text",text="Runtime verified"))
                event("response.output_item.done",output_index=0,item=item)
                event("response.completed",response=dict(id="resp_123",status="completed",output=[item]))
            return
        finished = any(m["role"] == "tool" for m in request["messages"])
        tool = next((t for t in request.get("tools", []) if t["function"]["name"] == "write"), None)
        message = {"role": "assistant", "content": "Runtime verified"}
        if tool and not finished:
            args = {"filePath": os.environ.get("RXCODE_PROOF_FILE", "/work/proof/workspaces/demo/proof.txt"), "content": "approved\n"}
            message["tool_calls"] = [{"index":0, "type":"function","id":"edit1",
                                      "function":{"name":"write","arguments":json.dumps(args)}}]
        reason = "tool_calls" if "tool_calls" in message else "stop"
        self.send_response(200)
        streaming = request.get("stream")
        self.send_header("Content-Type", "text/event-stream" if streaming else "application/json")
        self.end_headers()
        def result(delta, finish):
            return json.dumps({"id":"test","object":"chat.completion.chunk" if streaming else "chat.completion",
                "model":"fixture","created":1800000000,"choices":[{"index":0,
                "delta" if streaming else "message":delta,"finish_reason":finish}]}).encode()
        if streaming:
            for frame in (result(message,None), result({},reason), b"[DONE]"):
                self.wfile.write(b"data: " + frame + b"\n\n")
        else:
            self.wfile.write(result(message, reason))

ThreadingHTTPServer(("127.0.0.1", 18889), LocalModel).serve_forever()
