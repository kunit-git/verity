"""OpenAI provider against a local stand-in for the Chat Completions and Models API.

These tests run the real OpenAI SDK over HTTP to a stdlib server, so they cover
request shape, authentication, and stream parsing without credentials.
"""

import json
import threading
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

import pytest

from apps.agent.providers import OpenAIProvider, StreamEvent, ToolCall
from apps.agent.views import _fetch_models

API_KEY = "sk-test-key"


def _chunk(delta: dict, finish_reason=None) -> bytes:
    data = {
        "id": "chatcmpl-1", "object": "chat.completion.chunk", "created": 1, "model": "gpt-test",
        "choices": [{"index": 0, "delta": delta, "finish_reason": finish_reason}],
    }
    return f"data: {json.dumps(data)}\n\n".encode()


TEXT_AND_TOOL_STREAM = b"".join([
    _chunk({"role": "assistant", "content": "Looking "}),
    _chunk({"content": "it up."}),
    _chunk({"tool_calls": [{"index": 0, "id": "call_1", "type": "function",
                            "function": {"name": "search_items", "arguments": ""}}]}),
    _chunk({"tool_calls": [{"index": 0, "function": {"arguments": '{"query": '}}]}),
    _chunk({"tool_calls": [{"index": 1, "id": "call_2", "type": "function",
                            "function": {"name": "get_item", "arguments": '{"id": 7}'}}]}),
    _chunk({"tool_calls": [{"index": 0, "function": {"arguments": '"pump"}'}}]}),
    _chunk({}, finish_reason="tool_calls"),
    b"data: [DONE]\n\n",
])

MODELS_PAGE = {
    "object": "list",
    "data": [
        {"id": "gpt-b", "object": "model", "created": 1, "owned_by": "test"},
        {"id": "gpt-a", "object": "model", "created": 1, "owned_by": "test"},
    ],
}


class FakeOpenAI:
    """Records requests and replies with canned responses."""

    def __init__(self):
        self.requests: list[dict] = []
        self.chat_status = 200
        fake = self

        class Handler(BaseHTTPRequestHandler):
            def log_message(self, *args):
                pass

            def _record(self, body=None):
                fake.requests.append({
                    "method": self.command,
                    "path": self.path,
                    "headers": {k.lower(): v for k, v in self.headers.items()},
                    "body": body,
                })

            def _reply(self, status, content_type, payload: bytes):
                self.send_response(status)
                self.send_header("Content-Type", content_type)
                self.send_header("Content-Length", str(len(payload)))
                self.end_headers()
                self.wfile.write(payload)

            def do_POST(self):
                length = int(self.headers.get("Content-Length", 0))
                self._record(json.loads(self.rfile.read(length) or b"{}"))
                if fake.chat_status == 200:
                    self._reply(200, "text/event-stream", TEXT_AND_TOOL_STREAM)
                else:
                    error = {"error": {"message": "The model does not exist", "type": "invalid_request_error"}}
                    self._reply(fake.chat_status, "application/json", json.dumps(error).encode())

            def do_GET(self):
                self._record()
                self._reply(200, "application/json", json.dumps(MODELS_PAGE).encode())

        self.server = ThreadingHTTPServer(("127.0.0.1", 0), Handler)
        self.base_url = f"http://127.0.0.1:{self.server.server_address[1]}/v1"
        self.thread = threading.Thread(target=self.server.serve_forever, daemon=True)


@pytest.fixture
def fake_api(monkeypatch):
    for var in ("OPENAI_API_KEY", "OPENAI_BASE_URL", "OPENAI_ORG_ID", "OPENAI_PROJECT_ID"):
        monkeypatch.delenv(var, raising=False)
    fake = FakeOpenAI()
    fake.thread.start()
    yield fake
    fake.server.shutdown()
    fake.server.server_close()


CONVERSATION = [
    {"role": "system", "content": "You are Verity's assistant."},
    {"role": "user", "content": "Find pumps"},
]
TOOLS = [{"type": "function", "function": {
    "name": "search_items",
    "description": "Search items",
    "parameters": {"type": "object", "properties": {"query": {"type": "string"}}},
}}]


class TestStreamChat:
    def test_parses_text_and_interleaved_tool_calls(self, fake_api):
        provider = OpenAIProvider(api_key=API_KEY, base_url=fake_api.base_url)
        events = provider.stream_chat(CONVERSATION, TOOLS, "gpt-test")

        assert [e.token for e in events if e.token] == ["Looking ", "it up."]
        tool_events = [e for e in events if e.tool_calls]
        assert len(tool_events) == 1
        assert tool_events[0].tool_calls == [
            ToolCall(id="call_1", name="search_items", arguments={"query": "pump"}),
            ToolCall(id="call_2", name="get_item", arguments={"id": 7}),
        ]
        assert events[-1] == StreamEvent(done=True)
        assert not any(e.error for e in events)

    def test_sends_request(self, fake_api):
        provider = OpenAIProvider(api_key=API_KEY, base_url=fake_api.base_url)
        provider.stream_chat(CONVERSATION, TOOLS, "gpt-test")

        (request,) = fake_api.requests
        assert request["method"] == "POST"
        assert request["path"] == "/v1/chat/completions"
        assert request["headers"]["authorization"] == f"Bearer {API_KEY}"
        body = request["body"]
        assert body["model"] == "gpt-test"
        assert body["stream"] is True
        assert body["messages"] == CONVERSATION
        assert body["tools"] == TOOLS

    def test_omits_tools_when_none(self, fake_api):
        provider = OpenAIProvider(api_key=API_KEY, base_url=fake_api.base_url)
        provider.stream_chat(CONVERSATION, [], "gpt-test")

        assert "tools" not in fake_api.requests[0]["body"]

    def test_api_error_becomes_error_event(self, fake_api):
        fake_api.chat_status = 404
        provider = OpenAIProvider(api_key=API_KEY, base_url=fake_api.base_url)
        events = provider.stream_chat(CONVERSATION, TOOLS, "gpt-test")

        assert len(events) == 1
        assert "does not exist" in events[0].error
        assert not events[0].done


class TestFetchModels:
    def test_lists_sorted_model_ids(self, fake_api):
        models = _fetch_models("openai", API_KEY, fake_api.base_url)

        assert models == ["gpt-a", "gpt-b"]
        (request,) = fake_api.requests
        assert request["method"] == "GET"
        assert request["path"] == "/v1/models"
        assert request["headers"]["authorization"] == f"Bearer {API_KEY}"
