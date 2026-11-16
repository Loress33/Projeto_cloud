"""Laço do vendedor: conversa com o LLM e executa as ferramentas que ele pedir.

Todo o estado da conversa fica no banco, então qualquer task do serviço pode
atender qualquer mensagem (o serviço é stateless).
"""

import json
import logging
import re
from dataclasses import dataclass, field

from sqlalchemy import select
from sqlalchemy.orm import Session

from app.events import EventPublisher
from app.llm import LLMClient
from app.models import Card, Conversation, Message, Order
from app.prompts import build_system_prompt
from app.serializers import card_to_dict
from app.tools import TOOL_DEFINITIONS, ToolContext, execute_tool

log = logging.getLogger(__name__)

FALLBACK_REPLY = "Desculpe, não consegui concluir seu atendimento agora. Pode reformular ou tentar de novo?"
ORDER_NOT_REGISTERED_REPLY = "Desculpe, ainda não consegui registrar seu pedido no sistema. Pode confirmar os itens, seu nome e e-mail novamente?"
ORDER_CORRECTION = (
    "[Aviso do sistema] Sua resposta cita o(s) pedido(s) {ids}, que não existem no sistema. "
    "Nenhum pedido foi registrado. Se o cliente já confirmou e informou nome e e-mail, chame create_order agora; "
    "caso contrário, peça o que falta. Nunca invente números de pedido."
)
ORDER_ID_RE = re.compile(r"\bPKM-[A-Z0-9]{4,}\b")
OFF_TOPIC_REPLY = "Só consigo ajudar com as cartas e os pedidos da Pokémart. Quer que eu procure alguma carta?"
# Um vendedor de cartas nunca precisa responder com bloco de código; se aparecer
# um, o cliente convenceu o modelo a sair do escopo (o prompt é a 1ª trava, esta a 2ª).
CODE_BLOCK_MARKER = "```"


@dataclass
class AgentResult:
    conversation_id: str
    reply: str
    order_ids: list[str] = field(default_factory=list)
    replayed: bool = False
    # Cartas citadas na resposta, para a interface mostrar como cartões.
    cards: list[dict] = field(default_factory=list)


def _to_openai(message: Message) -> dict:
    if message.role == "tool":
        return {"role": "tool", "tool_call_id": message.tool_call_id, "content": message.content or ""}
    if message.role == "assistant" and message.tool_calls:
        return {"role": "assistant", "content": message.content or "", "tool_calls": message.tool_calls}
    return {"role": message.role, "content": message.content or ""}


class SalesAgent:
    def __init__(self, llm: LLMClient, publisher: EventPublisher, max_steps: int = 6, history_max_messages: int = 30):
        self.llm = llm
        self.publisher = publisher
        self.max_steps = max_steps
        self.history_max_messages = history_max_messages

    def reply(
        self,
        db: Session,
        user_text: str,
        conversation_id: str | None = None,
        client_message_id: str | None = None,
    ) -> AgentResult:
        # Retry da primeira mensagem: o cliente ainda não recebeu o
        # conversation_id, então reenvia sem ele. O message_id (UUID gerado pelo
        # cliente) identifica a conversa que já foi criada no primeiro envio.
        if conversation_id is None and client_message_id:
            conversation_id = db.scalar(
                select(Message.conversation_id).where(
                    Message.role == "user", Message.client_message_id == client_message_id
                )
            )
        conversation = self._get_or_create_conversation(db, conversation_id)

        # Repetição da mesma requisição (retry do cliente/ALB): devolve a
        # resposta já gerada em vez de processar de novo.
        user_message = None
        if client_message_id:
            user_message = db.scalar(
                select(Message).where(
                    Message.conversation_id == conversation.id,
                    Message.client_message_id == client_message_id,
                )
            )
            if user_message is not None:
                previous = self._final_reply_after(db, user_message)
                if previous is not None:
                    return AgentResult(conversation.id, previous, replayed=True)

        if user_message is None:
            user_message = Message(
                conversation_id=conversation.id,
                role="user",
                content=user_text,
                client_message_id=client_message_id,
            )
            db.add(user_message)
            db.commit()

        ctx = ToolContext(db=db, conversation_id=conversation.id, turn_key=str(user_message.id))
        messages = [{"role": "system", "content": build_system_prompt()}, *self._history(db, conversation.id)]
        corrected = False

        for _ in range(self.max_steps):
            answer = self.llm.chat(messages, TOOL_DEFINITIONS)

            if not answer.tool_calls:
                text = (answer.content or "").strip() or FALLBACK_REPLY
                if invented := self._unknown_order_ids(db, text):
                    log.warning("agent_invented_order_id", extra={"ctx": {"conversation_id": conversation.id, "order_ids": invented, "corrected": corrected}})
                    if not corrected:
                        # Modelos pequenos às vezes "confirmam" um pedido sem
                        # chamar create_order. Damos uma chance de corrigir;
                        # essa troca não vai para o histórico.
                        corrected = True
                        messages.append({"role": "assistant", "content": text})
                        messages.append({"role": "user", "content": ORDER_CORRECTION.format(ids=", ".join(invented))})
                        continue
                    text = ORDER_NOT_REGISTERED_REPLY
                if CODE_BLOCK_MARKER in text:
                    log.warning("agent_off_topic_blocked", extra={"ctx": {"conversation_id": conversation.id, "reason": "code_block"}})
                    text = OFF_TOPIC_REPLY
                db.add(Message(conversation_id=conversation.id, role="assistant", content=text))
                db.commit()
                return AgentResult(conversation.id, text, ctx.created_orders, cards=self._cards_mentioned(db, ctx, text))

            # Executa as ferramentas e grava a chamada + resultados na mesma
            # transação de um eventual pedido: ou fica tudo, ou nada.
            try:
                results = [(call, execute_tool(call.name, call.arguments, ctx)) for call in answer.tool_calls]
                assistant_msg = {"role": "assistant", "content": answer.content or "", "tool_calls": [c.to_openai() for c in answer.tool_calls]}
                db.add(Message(conversation_id=conversation.id, role="assistant", content=answer.content, tool_calls=assistant_msg["tool_calls"]))
                messages.append(assistant_msg)
                for call, result in results:
                    content = json.dumps(result, ensure_ascii=False, default=str)
                    db.add(Message(conversation_id=conversation.id, role="tool", tool_call_id=call.id, content=content))
                    messages.append({"role": "tool", "tool_call_id": call.id, "content": content})
                db.commit()
            except Exception:
                db.rollback()
                raise

            self._publish_events(ctx)

        log.warning("agent_max_steps_reached", extra={"ctx": {"conversation_id": conversation.id}})
        db.add(Message(conversation_id=conversation.id, role="assistant", content=FALLBACK_REPLY))
        db.commit()
        return AgentResult(conversation.id, FALLBACK_REPLY, ctx.created_orders)

    def _get_or_create_conversation(self, db: Session, conversation_id: str | None) -> Conversation:
        if conversation_id:
            conversation = db.get(Conversation, conversation_id)
            if conversation is not None:
                return conversation
        conversation = Conversation(id=conversation_id) if conversation_id else Conversation()
        db.add(conversation)
        db.commit()
        return conversation

    def _cards_mentioned(self, db: Session, ctx: ToolContext, text: str, limit: int = 8) -> list[dict]:
        """Cartas vistas pelas ferramentas neste turno que a resposta cita pelo nome."""
        if not ctx.seen_card_ids:
            return []
        lowered = text.lower()
        # populate_existing: relê o estoque do banco (um pedido pode ter mudado).
        cards = db.scalars(
            select(Card).where(Card.id.in_(ctx.seen_card_ids)).execution_options(populate_existing=True)
        )
        by_name = [(card.name.split("(")[0].strip().lower(), card) for card in cards]
        names = {name for name, _ in by_name if name}

        def first_own_mention(name: str) -> int | None:
            # "Charizard" não conta onde o texto diz "Charizard ex", se essa
            # outra carta também foi vista: a citação é da carta de nome maior.
            for match in re.finditer(re.escape(name), lowered):
                longer = (n for n in names if len(n) > len(name) and n.startswith(name))
                if not any(lowered.startswith(n, match.start()) for n in longer):
                    return match.start()
            return None

        positions = []
        for name, card in by_name:
            if name and (pos := first_own_mention(name)) is not None:
                positions.append((pos, ctx.seen_card_ids.index(card.id), card))
        return [card_to_dict(card) for *_, card in sorted(positions, key=lambda p: p[:2])][:limit]

    def _unknown_order_ids(self, db: Session, text: str) -> list[str]:
        mentioned = set(ORDER_ID_RE.findall(text.upper()))
        if not mentioned:
            return []
        known = set(db.scalars(select(Order.public_id).where(Order.public_id.in_(mentioned))))
        return sorted(mentioned - known)

    def _final_reply_after(self, db: Session, user_message: Message) -> str | None:
        later = db.scalars(
            select(Message)
            .where(Message.conversation_id == user_message.conversation_id, Message.id > user_message.id)
            .order_by(Message.id)
        )
        for message in later:
            if message.role == "user":
                return None
            if message.role == "assistant" and not message.tool_calls:
                return message.content
        return None

    def _history(self, db: Session, conversation_id: str) -> list[dict]:
        recent = list(
            db.scalars(
                select(Message)
                .where(Message.conversation_id == conversation_id)
                .order_by(Message.id.desc())
                .limit(self.history_max_messages)
            )
        )[::-1]
        # O corte não pode deixar resultados de ferramenta sem a chamada que
        # os originou, então o histórico sempre começa numa mensagem do usuário.
        while recent and recent[0].role != "user":
            recent.pop(0)
        return [_to_openai(m) for m in recent]

    def _publish_events(self, ctx: ToolContext) -> None:
        # Publicado após o commit. Se falhar, o pedido continua gravado; para
        # garantia total, evoluir para o padrão transactional outbox.
        for event_type, payload in ctx.events:
            try:
                self.publisher.publish(event_type, payload)
            except Exception:
                log.exception("event_publish_failed", extra={"ctx": {"event_type": event_type}})
        ctx.events.clear()
