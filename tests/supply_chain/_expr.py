"""A small evaluator of `${{ }}` expressions, for tests of a workflow's `if:` and group.

It supports what ci.yml uses (contexts with `.name` and `.*`, strings, `!`, `==`, `!=`, `&&`, `||`,
parentheses, `format`, `contains`, `always`, `cancelled`) and raises on anything else.
`==` on strings ignores case, as GitHub does; a missing context key is null.
"""

# ruff: noqa: TRY003, EM101, EM102
from __future__ import annotations

import re
from typing import Any

_TOKEN = re.compile(r"\s*(?:(\|\||&&|==|!=|[()!,.*])|'((?:[^']|'')*)'|(\d+)|([A-Za-z_][\w-]*))")


class Unsupported(ValueError):  # noqa: N818
    """The expression uses something this evaluator does not implement."""


def _tokens(text: str) -> list[tuple[str, str]]:
    out: list[tuple[str, str]] = []
    pos = 0
    text = text.rstrip()
    while pos < len(text):
        m = _TOKEN.match(text, pos)
        if not m:
            raise Unsupported(f"cannot read {text[pos:]!r}")
        op, string, number, ident = m.groups()
        if op:
            out.append(("op", op))
        elif string is not None:
            out.append(("str", string.replace("''", "'")))
        elif number:
            out.append(("num", number))
        else:
            out.append(("id", ident))
        pos = m.end()
    return out


def _truthy(value: object) -> bool:
    return value not in (None, False, 0, "")


def _text(value: object) -> str:
    if value is None:
        return ""
    if isinstance(value, bool):
        return "true" if value else "false"
    return str(value)


def _equal(a: object, b: object) -> bool:
    if isinstance(a, str) and isinstance(b, str):
        return a.lower() == b.lower()
    if type(a) is not type(b):
        raise Unsupported(f"comparing {a!r} with {b!r}: GitHub coerces the types, this does not")
    return a == b


class _Parser:
    def __init__(self, text: str, context: dict[str, Any]) -> None:
        self.tokens = _tokens(text)
        self.pos = 0
        self.context = context
        self.live = True  # False while parsing the side of `&&` / `||` that is not evaluated

    def peek(self) -> tuple[str, str] | None:
        return self.tokens[self.pos] if self.pos < len(self.tokens) else None

    def take(self, kind: str, value: str | None = None) -> str:
        tok = self.peek()
        if tok is None or tok[0] != kind or (value is not None and tok[1] != value):
            raise Unsupported(f"expected {value or kind}, found {tok}")
        self.pos += 1
        return tok[1]

    def at(self, op: str) -> bool:
        return self.peek() == ("op", op)

    def parse(self) -> object:
        value = self.or_()
        if self.peek() is not None:
            raise Unsupported(f"unexpected {self.peek()}")
        return value

    def or_(self) -> object:
        value = self.and_()
        while self.at("||"):
            self.pos += 1
            was, self.live = self.live, self.live and not _truthy(value)
            right = self.and_()
            self.live = was
            value = value if _truthy(value) else right
        return value

    def and_(self) -> object:
        value = self.cmp()
        while self.at("&&"):
            self.pos += 1
            was, self.live = self.live, self.live and _truthy(value)
            right = self.cmp()
            self.live = was
            value = right if _truthy(value) else value
        return value

    def cmp(self) -> object:
        negated = self.at("!")
        left = self.unary()
        if self.at("==") or self.at("!="):
            if negated:
                raise Unsupported("`!a == b`: write the parentheses")
            op = self.take("op")
            right = self.unary()
            return not self.live or _equal(left, right) == (op == "==")
        return left

    def unary(self) -> object:
        if self.at("!"):
            self.pos += 1
            return not _truthy(self.unary())
        return self.primary()

    def primary(self) -> object:
        kind, value = self.peek() or ("end", "")
        if kind == "op" and value == "(":
            self.pos += 1
            inner = self.or_()
            self.take("op", ")")
            return inner
        if kind in ("str", "num"):
            self.pos += 1
            return value if kind == "str" else int(value)
        if kind != "id":
            raise Unsupported(f"unexpected {(kind, value)}")
        self.pos += 1
        if value in ("true", "false", "null"):
            return {"true": True, "false": False, "null": None}[value]
        if self.at("("):
            self.pos += 1
            args: list[object] = []
            while not self.at(")"):
                args.append(self.or_())
                if self.at(","):
                    self.pos += 1
                elif not self.at(")"):
                    raise Unsupported(f"expected , or ) after an argument, found {self.peek()}")
            self.take("op", ")")
            return self.call(value, args)
        return self.path(value)

    def path(self, head: str) -> object:
        if head not in self.context:
            raise Unsupported(f"context {head}")
        value: object = self.context[head]
        while self.at("."):
            self.pos += 1
            if self.at("*"):
                self.pos += 1
                value = list(value.values()) if isinstance(value, dict) else []
                continue
            name = self.take("id")
            if isinstance(value, list):
                value = [v.get(name) if isinstance(v, dict) else None for v in value]
            else:
                value = value.get(name) if isinstance(value, dict) else None
        return value

    @staticmethod
    def call(name: str, args: list[object]) -> object:
        if name == "always":
            return True
        if name == "cancelled":
            return False
        if name == "format":
            template = str(args[0])
            return re.sub(r"\{(\d+)\}", lambda m: _text(args[int(m.group(1)) + 1]), template)
        if name == "contains":
            haystack, needle = args
            if isinstance(haystack, list):
                return any(_equal(item, needle) for item in haystack)
            return str(needle).lower() in str(haystack).lower()
        raise Unsupported(f"function {name}")


def evaluate(expression: str, context: dict[str, Any]) -> object:
    """The value of one expression (no `${{ }}` around it)."""
    return _Parser(expression, context).parse()


def interpolate(text: str, context: dict[str, Any]) -> str:
    """Replace every `${{ }}` in `text` by its value, as the string GitHub makes."""
    return re.sub(r"\$\{\{(.*?)\}\}", lambda m: _text(evaluate(m.group(1), context)), text)


def condition(text: object, context: dict[str, Any]) -> bool:
    """A job's `if:`: with or without `${{ }}`, a missing `if:` is true."""
    if text is None:
        return True
    body = str(text).strip().removeprefix("${{").removesuffix("}}")
    return _truthy(evaluate(body, context))
