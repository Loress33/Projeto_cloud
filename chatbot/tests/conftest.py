import os
import tempfile

# Precisa vir antes de importar o app: o engine é criado na importação.
_db_file = os.path.join(tempfile.mkdtemp(), "test.db")
os.environ["DATABASE_URL"] = f"sqlite:///{_db_file}"
os.environ["SEED_ON_STARTUP"] = "false"

import pytest  # noqa: E402

from app.db import Base, SessionLocal, engine, init_db  # noqa: E402
from app.llm import AssistantReply, ToolCall  # noqa: E402
from app.seed import seed_catalog  # noqa: E402


@pytest.fixture
def db():
    Base.metadata.drop_all(engine)
    init_db()
    seed_catalog()
    with SessionLocal() as session:
        yield session


class ScriptedLLM:
    """LLM falso que devolve respostas pré-definidas, na ordem."""

    def __init__(self, replies: list[AssistantReply]):
        self.replies = list(replies)
        self.calls: list[list[dict]] = []

    def chat(self, messages, tools):
        self.calls.append(list(messages))
        if not self.replies:
            raise AssertionError("LLM chamado mais vezes do que o esperado")
        return self.replies.pop(0)


def tool_call(name: str, arguments: str, call_id: str = "call_1") -> AssistantReply:
    return AssistantReply(content=None, tool_calls=[ToolCall(id=call_id, name=name, arguments=arguments)])


def text(content: str) -> AssistantReply:
    return AssistantReply(content=content)
