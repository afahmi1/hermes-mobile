"""Fixtures for Tests/test_voice_lane.py: an exchange sink that records, and lean replies by kind."""
import threading

import bridge_lane as lane


class RecordingSink(lane.ExchangeSink):
    """Stands in for the next run's real sink: says yes, and keeps every exchange it was given."""

    records = True

    def __init__(self, ok=True):
        self.ok = ok
        self.calls = []
        self.asked = []
        self.lock = threading.Lock()

    def can_record(self, chat, submission_id=None):
        with self.lock:
            self.asked.append(chat)
        return True

    def record(self, chat, submission_id, user_text, reply_text, model):
        with self.lock:
            self.calls.append((chat, submission_id, user_text, reply_text, model))
        return self.ok


FAST = ["Sure, ", "chicken and rice ", "sounds great tonight."]
FAST_TEXT = "Sure, chicken and rice sounds great tonight."
SENTINEL = ["<<AG", "ENT>>"]
EARLY_CLAIM = ["I've checked your calendar. ", "You're free Friday."]
LATE_CLAIM = ["Sure, sounds good to me. ", "I've added it to your calendar."]
