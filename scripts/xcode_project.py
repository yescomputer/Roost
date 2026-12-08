"""Read OpenStep project dictionaries without requiring Xcode on the portable runner."""
import json
import re

TOKEN = re.compile(r'\s+|//[^\n]*|/\*[\s\S]*?\*/|"(?:\\.|[^"\\])*"|[{}()=;,]|[^\s{}()=;,"\\]+')


def parse_project(source):
    tokens, position = [], 0
    while position < len(source):
        match = TOKEN.match(source, position)
        if not match:
            raise ValueError('Invalid project token')
        value = match.group()
        position = match.end()
        if not value.isspace() and not value.startswith(('//', '/*')):
            tokens.append(value)
    cursor = 0

    def take(expected=None):
        nonlocal cursor
        if cursor >= len(tokens):
            raise ValueError('Truncated project')
        value = tokens[cursor]
        cursor += 1
        if expected is not None and value != expected:
            raise ValueError('Invalid project punctuation')
        return value

    def word(value):
        if value in '{}()=;,':
            raise ValueError('Expected project value')
        return json.loads(value) if value.startswith('"') else value

    def node():
        value = take()
        if value == '{':
            result = {}
            while cursor < len(tokens) and tokens[cursor] != '}':
                key = word(take())
                if key in result:
                    raise ValueError('Duplicate project key')
                take('=')
                result[key] = node()
                take(';')
            take('}')
            return result
        if value == '(':
            result = []
            while cursor < len(tokens) and tokens[cursor] != ')':
                result.append(node())
                if cursor < len(tokens) and tokens[cursor] != ')':
                    take(',')
            take(')')
            return result
        return word(value)

    result = node()
    if cursor != len(tokens) or not isinstance(result, dict):
        raise ValueError('Invalid project root')
    return result
