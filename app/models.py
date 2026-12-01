import json
import time
from urllib.error import HTTPError, URLError
from urllib.request import Request, urlopen

NVIDIA_URL = "https://integrate.api.nvidia.com/v1/chat/completions"


class BedrockConversation:
    def __init__(self, client, model, prompt):
        self.client = client
        self.model = model
        self.messages = [{"role": "user", "content": [{"text": prompt}]}]

    def ask(self, tools):
        response = self.client.converse(
            modelId=self.model,
            messages=self.messages,
            inferenceConfig={"maxTokens": 350, "temperature": 0},
            toolConfig={
                "tools": [
                    {"toolSpec": {
                        "name": name,
                        "description": spec["description"],
                        "inputSchema": {"json": spec["parameters"]},
                    }}
                    for name, spec in tools.items()
                ],
                "toolChoice": {"any": {}},
            },
        )
        message = response["output"]["message"]
        self.messages.append(message)
        usage = response.get("usage", {})
        calls = [
            (call["toolUseId"], call["name"], call["input"])
            for block in message["content"]
            if (call := block.get("toolUse"))
        ]
        return calls, usage.get("inputTokens"), usage.get("outputTokens")


class NvidiaConversation:
    def __init__(self, api_key, model, prompt, timeout=180):
        self.api_key = api_key
        self.model = model
        self.timeout = timeout
        self.messages = [{"role": "user", "content": prompt}]

    def ask(self, tools):
        body = {
            "model": self.model,
            "messages": self.messages,
            "temperature": 0,
            # Mistral Large 4 reasons before answering; a small budget truncates the tool call.
            "max_tokens": 1500,
            "tools": [
                {"type": "function", "function": {"name": name, **spec}}
                for name, spec in tools.items()
            ],
            "tool_choice": "required",
        }
        request = Request(
            NVIDIA_URL,
            data=json.dumps(body).encode(),
            headers={
                "Authorization": f"Bearer {self.api_key}",
                "Content-Type": "application/json",
                "Accept": "application/json",
            },
            method="POST",
        )
        for attempt in range(3):
            try:
                with urlopen(request, timeout=self.timeout) as response:
                    payload = json.load(response)
                break
            except HTTPError as error:
                if error.code not in (429, 500, 502, 503, 504) or attempt == 2:
                    raise RuntimeError(f"NVIDIA API {error.code}: {error.read()[:300]!r}") from None
            except (TimeoutError, URLError):
                if attempt == 2:
                    raise
            time.sleep(5 * (attempt + 1))
        message = payload["choices"][0]["message"]
        self.messages.append({k: v for k, v in message.items() if k in ("role", "content", "tool_calls")})
        usage = payload.get("usage", {})
        calls = []
        for call in message.get("tool_calls") or []:
            try:
                arguments = json.loads(call["function"].get("arguments") or "{}")
            except json.JSONDecodeError:
                arguments = {}
            calls.append((call.get("id"), call["function"]["name"], arguments))
        return calls, usage.get("prompt_tokens"), usage.get("completion_tokens")
