"""Cliente do modelo de linguagem.

Usa a API de chat no formato OpenAI, que é suportada por Ollama, vLLM,
llama.cpp server, LM Studio e vários provedores hospedados. Trocar de modelo
ou de servidor é só mudar LLM_BASE_URL / LLM_MODEL.
"""

import logging
import time
import uuid
from dataclasses import dataclass, field
from typing import Protocol

import openai

from app.config import Settings

log = logging.getLogger(__name__)


class LLMUnavailableError(Exception):
    """O modelo não respondeu (timeout, servidor fora do ar, limite de taxa...)."""


@dataclass
class ToolCall:
    id: str
    name: str
    arguments: str

    def to_openai(self) -> dict:
        return {"id": self.id, "type": "function", "function": {"name": self.name, "arguments": self.arguments}}


@dataclass
class AssistantReply:
    content: str | None
    tool_calls: list[ToolCall] = field(default_factory=list)


class LLMClient(Protocol):
    def chat(self, messages: list[dict], tools: list[dict]) -> AssistantReply: ...


class OpenAICompatibleLLM:
    def __init__(self, settings: Settings):
        self.model = settings.llm_model
        self.temperature = settings.llm_temperature
        # O SDK já faz retentativas com backoff exponencial em erros transitórios.
        self.client = openai.OpenAI(
            base_url=settings.llm_base_url,
            api_key=settings.llm_api_key,
            timeout=settings.llm_timeout_s,
            max_retries=settings.llm_max_retries,
        )

    def chat(self, messages: list[dict], tools: list[dict]) -> AssistantReply:
        started = time.perf_counter()
        try:
            response = self.client.chat.completions.create(
                model=self.model,
                messages=messages,
                tools=tools,
                temperature=self.temperature,
            )
        except openai.APIError as exc:
            log.error("llm_error", extra={"ctx": {"model": self.model, "error": str(exc)[:500]}})
            raise LLMUnavailableError(str(exc)) from exc

        message = response.choices[0].message
        usage = response.usage
        log.info(
            "llm_call",
            extra={
                "ctx": {
                    "model": self.model,
                    "latency_ms": round((time.perf_counter() - started) * 1000),
                    "prompt_tokens": usage.prompt_tokens if usage else None,
                    "completion_tokens": usage.completion_tokens if usage else None,
                    "tool_calls": len(message.tool_calls or []),
                }
            },
        )
        return AssistantReply(
            content=message.content,
            tool_calls=[
                ToolCall(id=tc.id or f"call_{uuid.uuid4().hex[:12]}", name=tc.function.name, arguments=tc.function.arguments or "{}")
                for tc in message.tool_calls or []
            ],
        )
