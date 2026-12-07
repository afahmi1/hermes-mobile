"""Phone presentation of Hermes model selection warnings."""
import math
import re


def confirmation(result):
    warnings = result.get("warnings") or []
    title = warnings[0].get("title") if len(warnings) == 1 and isinstance(warnings[0], dict) else None
    guard = {"status": "confirmation_required", "title": title or "Model selection warning",
             "message": str(result.get("confirm_message") or "This model needs a confirmation."),
             "token": result.get("confirm"), "warnings": warnings, "scope": result.get("scope", "session"),
             "target_model": result.get("target_model"), "target_provider": result.get("target_provider")}
    if len(warnings) != 1 or not isinstance(warnings[0], dict) or warnings[0].get("kind") != "context_cache":
        return guard
    if guard["target_model"]:
        guard["title"] = "Switch models?"
    # Current gateways expose the measured size in the context warning's own message.
    size = re.search(r"holds ~([0-9]+|[0-9]{1,3}(?:,[0-9]{3})+) tokens of context", str(warnings[0].get("message", "")))
    if size and len(size[1]) <= 26:
        tokens = int(size[1].replace(",", ""))
        guard["context_tokens"] = tokens
        try:
            from agent.models_dev import get_model_info
            info = get_model_info(guard["target_provider"], guard["target_model"], allow_network=False)
            rate = info.cost_input if info else None
            if rate and math.isfinite(rate) and rate > 0:
                guard["estimated_usd"] = tokens * rate / 1_000_000
        except (ImportError, OSError, TypeError, ValueError, AttributeError):
            pass
    return guard


def automatic(guard, mode, limit):
    warnings = guard.get("warnings") or []
    if (not guard.get("token") or guard.get("scope") != "session" or len(warnings) != 1
            or not isinstance(warnings[0], dict) or warnings[0].get("kind") != "context_cache"):
        return False
    if mode == "always":
        return True
    estimate = guard.get("estimated_usd")
    if mode != "smart" or type(limit) not in (float, int) or type(estimate) not in (float, int):
        return False
    try:
        return math.isfinite(limit) and math.isfinite(estimate) and 0 <= estimate < limit
    except OverflowError:
        return False


def notice(guard):
    target = guard.get("target_model") or "the selected model"
    tokens = guard.get("context_tokens")
    estimate = guard.get("estimated_usd")
    detail = f" Re-reading {tokens:,} tokens once" if tokens else ""
    if detail and estimate is not None:
        detail += f", about ${estimate:.2f}"
    return f"Switched to {target}." + (detail + "." if detail else "")
