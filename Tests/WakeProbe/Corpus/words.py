"""What is said in the corpus: phrases, commands, near misses, voices. Chosen before any result was seen, except that
"hey prometheus" had been tried in the voices Samantha, Daniel and Moira."""

PHRASES = ["hey prometheus", "hey hermes", "okay firebringer", "hey zorvax"]

COMMANDS = [
    "what's on my calendar today",
    "turn on the kitchen lights",
    "check the logs for errors",
    "send the report to the team",
    "how long is my drive home",
    "read me the last message",
    "start a new chat",
    "remind me to call the clinic at noon",
]

# The voices `say` offers, by identifier. The first six are recordings of people cut up and joined; the Eloquence ones
# are fully synthetic and sound robotic.
VOICES = {
    "Samantha": "com.apple.voice.compact.en-US.Samantha",
    "Daniel": "com.apple.voice.compact.en-GB.Daniel",
    "Moira": "com.apple.voice.compact.en-IE.Moira",
    "Karen": "com.apple.voice.super-compact.en-AU.Karen",
    "Tessa": "com.apple.voice.compact.en-ZA.Tessa",
    "Rishi": "com.apple.voice.compact.en-IN.Rishi",
    "Reed": "com.apple.eloquence.en-US.Reed",
    "Sandy": "com.apple.eloquence.en-US.Sandy",
    "Rocko": "com.apple.eloquence.en-GB.Rocko",
    "Flo": "com.apple.eloquence.en-US.Flo",
}
# Never enrolled, never used to choose a setting.
HELD_OUT = ["Tessa", "Rishi", "Flo"]

# Test clips use the two rates; enrollment uses other takes, so no test clip is its own enrollment.
RATES = [0.42, 0.54]
TAKES = [(0.50, 1.0), (0.50, 0.9), (0.50, 1.12), (0.58, 1.0), (0.38, 1.0)]

NEAR_VOICES = ["Samantha", "Daniel", "Rishi", "Reed"]
NEAR = {
    "hey prometheus": [
        "hey prom", "promethazine", "pro meet us", "hey from the", "prometheus", "hey promise us", "hey professor",
        "okay prometheus", "they promote us", "hey permit us", "hey for me this", "hey pro me", "hey Matthias",
        "hey promethium", "a promise to us", "hey provolone",
    ],
    "hey hermes": [
        "hermes", "hey her", "hey herman", "hey hermit", "hey thermos", "hey her mess", "hey firmness", "hey worms",
        "pay her more", "hey harness", "okay hermes", "hey kermit",
    ],
    "okay firebringer": [
        "okay fire", "okay firefighter", "okay bring her", "firebringer", "okay fine bring her", "okay firestarter",
        "okay wire stringer", "hey firebringer", "okay five bring it", "okay higher finger",
    ],
    "hey zorvax": [
        "zorvax", "hey zorro", "hey vortex", "hey xerox", "hey sore backs", "hey four packs", "hey zora",
        "okay zorvax", "hey door wax", "hey more facts", "hey thorax",
    ],
    "": ["hey siri", "okay google", "hey there", "hey what's up", "alexa"],
}

# What the competing talker reads. No wake phrase and no near miss in it.
TALK = [
    "The ferry leaves from the north dock at a quarter past nine and gets to the island before lunch. If the wind "
    "picks up they switch to the smaller boat, which is slower but handles the swell better. Last week we waited two "
    "hours and in the end we drove around the bay, which took most of the afternoon and a full tank of gas.",
    "She painted the fence green because the hardware store had run out of white. The neighbors said it looked better "
    "that way, and by the end of summer half the street had copied her. Now the mail carrier calls it the green mile "
    "and leaves the packages behind the gate where the dog can't reach them.",
    "Every morning the bakery sells out of rye before seven, so the regulars call ahead and pay in advance. The owner "
    "keeps a list on the wall with names and loaves and little drawings of cats. When the oven broke in March, people "
    "brought soup and stood in line anyway, just to talk and keep the room warm.",
]
TALKERS = ["Karen", "Daniel", "Samantha", "Moira"]

# Ringtones of macOS that play without gaps, for music under speech. The music-only test uses every ringtone.
MUSIC = [
    "Arpeggio-EncoreInfinitum", "Breaking-EncoreInfinitum", "By The Seaside", "Canopy-EncoreInfinitum",
    "Departure-EncoreInfinitum", "Journey-EncoreInfinitum", "Mercury-EncoreInfinitum", "Playtime", "Silk", "Summit",
    "Unfold-EncoreInfinitum", "Uplift",
]
RINGTONES = "/System/Library/PrivateFrameworks/ToneLibrary.framework/Versions/A/Resources/Ringtones"
