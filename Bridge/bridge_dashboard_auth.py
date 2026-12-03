"""Read Hermes dashboard credentials for sign-in and the bridge doctor."""
import base64
import json
import re


def _read(path):
    try:
        return path.read_text()
    except (OSError, UnicodeError):
        return ""


def _scalar(raw):
    raw = raw.strip()
    if raw.startswith("'"):
        match = re.fullmatch(r"'((?:[^']|'')*)'(?:\s+#.*)?", raw)
        return match[1].replace("''", "'") if match else ""
    if raw.startswith('"'):
        try:
            value, end = json.JSONDecoder().raw_decode(raw)
            return value if not raw[end:].strip() or raw[end:].lstrip().startswith("#") else ""
        except ValueError:
            return ""
    if raw.startswith(("#", "&", "*", "!", "|", ">", "{", "[")):
        return ""
    value = re.split(r"\s+#", raw, maxsplit=1)[0].rstrip()
    return "" if value.lower() in ("null", "~") else value


def _fallback(text):
    parents = []
    result = {}
    for line in text.splitlines():
        if not line.strip() or line.lstrip().startswith("#"):
            continue
        indent = len(line) - len(line.lstrip(" "))
        while parents and parents[-1][0] >= indent:
            parents.pop()
        field, colon, raw = line.strip().partition(":")
        if not colon:
            continue
        if [key for _, key in parents] == ["dashboard", "basic_auth"]:
            result[field] = _scalar(raw)
        if not raw.strip() or raw.lstrip().startswith("#"):
            parents.append((indent, field))
    return result


def credentials(home):
    text = _read(home / "config.yaml")
    try:
        import yaml
    except ImportError:
        auth = _fallback(text)
    else:
        try:
            node = yaml.safe_load(text)
        except yaml.YAMLError:
            node = None
        for key in ("dashboard", "basic_auth"):
            node = node.get(key) if isinstance(node, dict) else None
        auth = node if isinstance(node, dict) else {}
    env = {}
    for line in _read(home / ".env").splitlines():
        key, sep, raw = line.strip().removeprefix("export ").partition("=")
        if sep and key.startswith("HERMES_DASHBOARD_BASIC_AUTH_"):
            raw = raw.strip()
            if raw.startswith(('"', "'")):
                value = _scalar(raw)
            else:
                value = re.split(r"\s+#", raw, maxsplit=1)[0].rstrip()
            env[key] = value
    return {key: env.get("HERMES_DASHBOARD_BASIC_AUTH_" + key.upper()) or
            (auth[key] if isinstance(auth.get(key), str) else "")
            for key in ("username", "password", "password_hash")}


def hash_parameters(encoded):
    try:
        scheme, n, r, p, salt, digest = encoded.split("$")
        n, r, p = int(n), int(r), int(p)
        salt, digest = base64.b64decode(salt, validate=True), base64.b64decode(digest, validate=True)
        if (scheme == "scrypt" and 1 < n <= 2 ** 17 and not n & (n - 1)
                and 0 < r <= 16 and 0 < p <= 4 and salt and digest):
            return n, r, p, salt, digest
    except (ValueError, AttributeError, TypeError):
        pass
    return None
