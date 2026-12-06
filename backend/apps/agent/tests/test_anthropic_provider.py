"""Anthropic provider against a local stand-in for the Messages and Models API.

These tests run the real Anthropic SDK over HTTP to a stdlib server, so they
cover request shape, authentication, and stream parsing without credentials.
"""

import json
import threading
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

import pytest

from apps.agent.providers import AnthropicProvider, StreamEvent, ToolCall
from apps.agent.views import _fetch_models

API_KEY = "sk-ant-test-key"


def _sse(event_type: str, data: dict) -> bytes:
    return f"event: {event_type}\ndata: {json.dumps(data)}\n\n".encode()


TEXT_AND_TOOL_STREAM = b"".join([
    _sse("message_start", {"type": "message_start", "message": {
        "id": "msg_1", "type": "message", "role": "assistant", "model": "claude-test",
        "content": [], "stop_reason": None, "stop_sequence": None,
        "usage": {"input_tokens": 10, "output_tokens": 1},
    }}),
    _sse("content_block_start", {"type": "content_block_start", "index": 0,
                                 "content_block": {"type": "text", "text": ""}}),
    _sse("content_block_delta", {"type": "content_block_delta", "index": 0,
                                 "delta": {"type": "text_delta", "text": "Looking "}}),
    _sse("content_block_delta", {"type": "content_block_delta", "index": 0,
                                 "delta": {"type": "text_delta", "text": "it up."}}),
    _sse("content_block_stop", {"type": "content_block_stop", "index": 0}),
    _sse("content_block_start", {"type": "content_block_start", "index": 1, "content_block": {
        "type": "tool_use", "id": "toolu_1", "name": "search_items", "input": {}}}),
    _sse("content_block_delta", {"type": "content_block_delta", "index": 1,
                                 "delta": {"type": "input_json_delta", "partial_json": '{"query": '}}),
    _sse("content_block_delta", {"type": "content_block_delta", "index": 1,
                                 "delta": {"type": "input_json_delta", "partial_json": '"pump"}'}}),
    _sse("content_block_stop", {"type": "content_block_stop", "index": 1}),
    _sse("message_delta", {"type": "message_delta",
                           "delta": {"stop_reason": "tool_use", "stop_sequence": None},
                           "usage": {"output_tokens": 12}}),
    _sse("message_stop", {"type": "message_stop"}),
])

MODELS_PAGE = {
    "data": [
        {"type": "model", "id": "claude-b", "display_name": "B", "created_at": "2026-01-01T00:00:00Z"},
        {"type": "model", "id": "claude-a", "display_name": "A", "created_at": "2026-01-01T00:00:00Z"},
    ],
    "has_more": False,
    "first_id": "claude-b",
    "last_id": "claude-a",
}


class FakeAnthropic:
    """Records requests and replies with canned responses."""

    def __init__(self):
        self.requests: list[dict] = []
        self.messages_status = 200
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
                if self.path.startswith("/v1/messages") and fake.messages_status == 200:
                    self._reply(200, "text/event-stream", TEXT_AND_TOOL_STREAM)
                else:
                    error = {"type": "error", "error": {
                        "type": "invalid_request_error", "message": "model: not found"}}
                    self._reply(fake.messages_status, "application/json", json.dumps(error).encode())

            def do_GET(self):
                self._record()
                self._reply(200, "application/json", json.dumps(MODELS_PAGE).encode())

        self.server = ThreadingHTTPServer(("127.0.0.1", 0), Handler)
        self.base_url = f"http://127.0.0.1:{self.server.server_address[1]}"
        self.thread = threading.Thread(target=self.server.serve_forever, daemon=True)

    def assert_authenticated(self, request):
        headers = request["headers"]
        # SDK 2.x sends the key as a bearer token; earlier releases used X-Api-Key.
        assert (
            headers.get("authorization") == f"Bearer {API_KEY}"
            or headers.get("x-api-key") == API_KEY
        )
        assert headers.get("anthropic-version")


@pytest.fixture
def fake_api(monkeypatch):
    for var in ("ANTHROPIC_API_KEY", "ANTHROPIC_AUTH_TOKEN", "ANTHROPIC_BASE_URL", "ANTHROPIC_PROFILE"):
        monkeypatch.delenv(var, raising=False)
    fake = FakeAnthropic()
    fake.thread.start()
    yield fake
    fake.server.shutdown()
    fake.server.server_close()


CONVERSATION = [
    {"role": "system", "content": "You are Verity's assistant."},
    {"role": "user", "content": "Find pumps"},
    {"role": "assistant", "content": "Searching.", "tool_calls": [
        {"id": "toolu_0", "function": {"name": "search_items", "arguments": '{"query": "pump"}'}},
    ]},
    {"role": "tool", "tool_call_id": "toolu_0", "content": "[]"},
]
TOOLS = [{"type": "function", "function": {
    "name": "search_items",
    "description": "Search items",
    "parameters": {"type": "object", "properties": {"query": {"type": "string"}}},
}}]


class TestStreamChat:
    def test_parses_text_and_tool_calls(self, fake_api):
        provider = AnthropicProvider(api_key=API_KEY, base_url=fake_api.base_url)
        events = provider.stream_chat(CONVERSATION, TOOLS, "claude-test")

        assert [e.token for e in events if e.token] == ["Looking ", "it up."]
        tool_events = [e for e in events if e.tool_calls]
        assert len(tool_events) == 1
        assert tool_events[0].tool_calls == [
            ToolCall(id="toolu_1", name="search_items", arguments={"query": "pump"}),
        ]
        assert events[-1] == StreamEvent(done=True)
        assert not any(e.error for e in events)

    def test_sends_converted_request(self, fake_api):
        provider = AnthropicProvider(api_key=API_KEY, base_url=fake_api.base_url)
        provider.stream_chat(CONVERSATION, TOOLS, "claude-test")

        (request,) = fake_api.requests
        assert request["method"] == "POST"
        assert request["path"].startswith("/v1/messages")
        fake_api.assert_authenticated(request)
        body = request["body"]
        assert body["model"] == "claude-test"
        assert body["stream"] is True
        assert body["system"] == "You are Verity's assistant."
        assert [m["role"] for m in body["messages"]] == ["user", "assistant", "user"]
        assert body["messages"][1]["content"] == [
            {"type": "text", "text": "Searching."},
            {"type": "tool_use", "id": "toolu_0", "name": "search_items", "input": {"query": "pump"}},
        ]
        assert body["messages"][2]["content"] == [
            {"type": "tool_result", "tool_use_id": "toolu_0", "content": "[]"},
        ]
        assert body["tools"] == [{
            "name": "search_items",
            "description": "Search items",
            "input_schema": {"type": "object", "properties": {"query": {"type": "string"}}},
        }]
        for removed in ("temperature", "top_p", "top_k"):
            assert removed not in body

    def test_api_error_becomes_error_event(self, fake_api):
        fake_api.messages_status = 400
        provider = AnthropicProvider(api_key=API_KEY, base_url=fake_api.base_url)
        events = provider.stream_chat(CONVERSATION, TOOLS, "claude-test")

        assert len(events) == 1
        assert "not found" in events[0].error
        assert not events[0].done


class TestFetchModels:
    def test_lists_sorted_model_ids(self, fake_api):
        models = _fetch_models("anthropic", API_KEY, fake_api.base_url)

        assert models == ["claude-a", "claude-b"]
        (request,) = fake_api.requests
        assert request["method"] == "GET"
        assert request["path"].startswith("/v1/models")
        assert "limit=100" in request["path"]
        fake_api.assert_authenticated(request)
