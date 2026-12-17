"""Interactive Cue replies carried by the two non-interactive CLI transports."""
import json
import re
from localization import tr
import time


class AwaitingAnswer(Exception):
    """The CLI session is saved and the user can answer at any later time."""


INSTRUCTIONS = tr("\nIf work cannot continue without a user decision, ask a question in Cue. Only then, end your turn "
    "with this JSON object alone (in message if a report schema is required, with report=null). Do not "
    "add Markdown:\n{\"cue_question\":{\"title\":\"Specific question?\",\"context\":\"Why this choice is "
    "needed.\",\"choices\":[{\"label\":\"First option\",\"detail\":\"Effect.\"},{\"label\":\"Second "
    "option\",\"detail\":\"Effect.\"}]}}\nUse the language of the discussion. Provide two to five distinct "
    "choices. Cue adds a free-text answer. For other responses, follow the applicable output-format "
    "instructions. In a consultation, distinguish questions for the other agent from decisions that "
    "belong to the user.\n")


SCHEMA_INSTRUCTIONS = (tr("\nWith the output schema, set cue_question directly to ask a question and leave message empty. "
    "Otherwise set cue_question to null and put the complete formatted response in message."))


MESSAGE_FORMAT = (
    tr("Final text as the user will see it. Before publishing, verify the formatting requirements from the "
        "AGENTS.md and CLAUDE.md supplied with the request, especially the Output Format section. When a "
        "report is required (for example after a decision), end with the prescribed sections in order and in "
        "the requested language. Omit empty sections or the report for a simple answer only as permitted. "
        "Respect the length limit. Leave this text empty when cue_question is set.")
)

MOCKUP_FORMAT = tr("When the user asks to create or revise a UI mockup or prototype, deliver a complete standalone HTML document in mockup_html. "
    "Follow the project's design and use realistic content. Show a static layout for a visual request. For a flow, make the relevant controls, navigation and state changes work. "
    "Embed styles, scripts and assets for offline use. Briefly describe what to view or try in message. Otherwise set mockup_html to null.")


def reply_budget(guides):
    """Recognize the per-message target in the writing guides, in precedence order."""
    for guide in reversed(guides):
        match = re.search(r"(?im)^[ \t]*(?:[-*] )?Aim for under ([0-9][0-9, \u202f]*) characters per message\b([^\n]*)",
                          guide["text"])
        if match:
            target = int(re.sub(r"\D", "", match[1]))
            if target > 1:
                _, marker, condition = match[2].partition("Go beyond only ")
                return target - 1, (marker + condition).strip()
    return None


def output_schema(review=None, *, has_guides=False, budget=None):
    text = {"type":"string"}
    def obj(properties):
        return {"type":"object","properties":properties,"required":list(properties),"additionalProperties":False}
    choice = obj({"label":text,"detail":text})
    question = obj({"title":text,"context":text,"choices":{"type":"array","items":choice}})
    fields = dict(review["properties"]) if review else {"message":text}
    if has_guides and "message" in fields:
        fields["message"] = {**fields["message"], "description": MESSAGE_FORMAT}
    if budget:
        maximum, exception = budget
        short = {"type": "string", "maxLength": maximum,
                 "description": tr("Complete normal response in up to {0} characters, including Markdown and report.").format(maximum)}
        message = short
        if exception:
            extended = obj({"text": text, "reason": text})
            extended["description"] = (
                tr("Exception only if a shorter answer would lose essential information or an explicitly requested "
                    "detail. Specify that detail in reason. File rule: ") + exception)
            message = {"anyOf": [short, extended]}
        fields["message"] = {**message, "description": MESSAGE_FORMAT + tr(" Give the report directly if sufficient. Keep verified results, decisions and relevant limitations. Avoid unrequested code.")}
    if review is None:
        fields["mockup_html"] = {"type": ["string", "null"], "description": MOCKUP_FORMAT}
    return obj(fields | {"cue_question":{"anyOf":[question,{"type":"null"}]}})


def restore_code_backslashes(message, marker):
    """Match Cue's backtick fences without interpreting any existing escapes."""
    lines = message.splitlines(keepends=True)
    width = 0
    for i, line in enumerate(lines):
        trimmed = line.strip()
        ticks = len(trimmed) - len(trimmed.lstrip("`"))
        if not width and ticks >= 3 and "`" not in trimmed[ticks:]:
            width = ticks
            start = i + 1
        elif width and ticks >= width and ticks == len(trimmed):
            for index in range(start, i):
                lines[index] = lines[index].replace(marker, "\\")
            width = 0
    return "".join(lines)


def unpack(output, *, budget=None, backslash=None):
    if output.get("cue_question") is not None:
        return json.dumps({"cue_question":output["cue_question"]}, ensure_ascii=False)
    message = output["message"]
    if budget:
        maximum, exception = budget
        if (isinstance(message, dict) and exception and isinstance(message.get("reason"), str)
                and message["reason"].strip() and isinstance(message.get("text"), str)):
            message = message["text"]
        elif not isinstance(message, str) or len(message.strip()) > maximum:
            raise RuntimeError(tr("Claude exceeded the {0}-character target without justifying an exception.").format(maximum + 1))
    if backslash and backslash in message:
        message = restore_code_backslashes(message, backslash)
    html = output.get("mockup_html")
    if isinstance(html, str) and html.strip():
        # A prototype may itself demonstrate Markdown fences.
        ticks = re.findall(r"(?m)^[ \t]*(`+)[ \t]*\r?$", html)
        fence = "`" * max(3, 1 + max(map(len, ticks), default=0))
        return "\n\n".join(filter(None, (message.strip(), f"{fence}cue-prototype\n{html.strip()}\n{fence}")))
    return message.strip()


def prepare(db):
    db.execute("""CREATE TABLE IF NOT EXISTS chat_turns(turn_id TEXT PRIMARY KEY, parent INTEGER NOT NULL)""")
    db.execute("""CREATE TABLE IF NOT EXISTS chat_questions(
        turn_id TEXT PRIMARY KEY REFERENCES turns(id), parent INTEGER NOT NULL,
        payload TEXT NOT NULL, created REAL NOT NULL, response TEXT, answered REAL)""")
    db.execute("CREATE INDEX IF NOT EXISTS chat_question_parent ON chat_questions(parent,created)")


def parse(text):
    raw = text.strip().removeprefix("```json").removesuffix("```").strip()
    if not raw.startswith("{"):
        return None
    try:
        envelope = json.loads(raw)
    except ValueError:
        return None
    if not isinstance(envelope, dict) or set(envelope) != {"cue_question"}:
        return None

    def valid(value, limit):
        return isinstance(value, str) and 0 < len(value.strip()) <= limit

    q = envelope["cue_question"]
    if (not isinstance(q, dict) or not valid(q.get("title"), 400) or not valid(q.get("context"), 1200)
            or not isinstance(q.get("choices"), list) or not 2 <= len(q["choices"]) <= 5):
        raise ValueError(tr("Invalid question format."))
    for item in q["choices"]:
        if not isinstance(item, dict) or not valid(item.get("label"), 180) or not valid(item.get("detail"), 600):
            raise ValueError(tr("Invalid choice format."))
    if len({item["label"].strip().casefold() for item in q["choices"]}) != len(q["choices"]):
        raise ValueError(tr("Duplicate choices."))
    return q


def latest(db, project, request, parent, agent, *, sessionless=False):
    return db.execute("""SELECT q.turn_id,t.session_id,q.payload,q.response,t.model FROM chat_questions q
          JOIN turns t ON t.id=q.turn_id WHERE t.project=? AND t.request_id=? AND q.parent=? AND t.agent=?
          AND (t.session_id IS NOT NULL OR ?) ORDER BY q.created DESC LIMIT 1""",
          (str(project),request,parent,agent,sessionless)).fetchone()


def respond(db, project, request, turn_id, option, text):
    row = db.execute("""SELECT q.payload FROM chat_questions q JOIN turns t ON t.id=q.turn_id
        WHERE q.turn_id=? AND t.request_id=? AND t.project=? AND q.response IS NULL""",
        (turn_id,request,str(project))).fetchone()
    if not row:
        raise ValueError(tr("This question already has an answer or is unavailable."))
    choices = json.loads(row[0])["choices"]
    if option == "other" and isinstance(text, str) and 0 < len(text.strip()) <= 4000:
        answer = text.strip()
    elif option in {str(i) for i in range(len(choices))}:
        answer = choices[int(option)]["label"]
    else:
        raise ValueError(tr("Pick an option or enter a response of 1 to 4,000 characters."))
    if db.execute("UPDATE chat_questions SET response=?,answered=? WHERE turn_id=? AND response IS NULL",
                  (answer,time.time(),turn_id)).rowcount != 1:
        raise ValueError(tr("This question has already been answered."))
    db.execute("UPDATE turns SET status='completed', updated=? WHERE id=? AND status='blocked'",(time.time(),turn_id))
