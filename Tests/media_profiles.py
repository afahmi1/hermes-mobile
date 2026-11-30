"""Capability profiles for the native-first tests, built exactly as production builds them (bridge_media_plan.build)
from what Hermes would report: the model's catalog modalities, the attachment types this Hermes admits, and whether
video_analyze follows the turn's model. No model is called and no Hermes session is started."""
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent.parent / "Bridge"))
import bridge_media_plan as plan  # noqa: E402

IMAGE_MIMES = ["image/gif", "image/jpeg", "image/png", "image/webp"]           # what this Hermes admits today
FUTURE_MIMES = IMAGE_MIMES + ["application/pdf", "audio/mpeg", "audio/mp4", "video/mp4", "video/quicktime"]  # PR #160119


def profile(model, provider, modalities, mimes=IMAGE_MIMES, video_tool="follows-model", audio_tool=False):
    return plan.build({"source": "hermes", "model": model, "provider": provider, "modalities": modalities,
                       "hermes_mimes": mimes, "hermes_attachment_limit": 10, "video_tool": video_tool,
                       "audio_tool": audio_tool, "hermes_message_bytes": 128 * 1024 * 1024})


GEMINI = profile("gemini-2.5-flash", "gemini", ["text", "image", "audio", "video", "pdf"])
CLAUDE = profile("claude-opus-5-5", "anthropic", ["text", "image", "pdf"])
GPT = profile("gpt-5.5", "openai-codex", ["text", "image", "pdf"])
DEEPSEEK_FLASH = profile("deepseek-v4.1-flash", "deepseek", ["text", "image"])
TEXT_ONLY = profile("deepseek-v4-pro", "deepseek", ["text"])
IMAGE_MODELS = {"claude": CLAUDE, "gpt": GPT, "deepseek-v4.1-flash": DEEPSEEK_FLASH}
# The same models on a Hermes that admits PDF, audio and video attachments (upstream PR #160119).
GEMINI_FUTURE = profile("gemini-2.5-flash", "gemini", ["text", "image", "audio", "video", "pdf"], mimes=FUTURE_MIMES)
CLAUDE_FUTURE = profile("claude-opus-5-5", "anthropic", ["text", "image", "pdf"], mimes=FUTURE_MIMES)
