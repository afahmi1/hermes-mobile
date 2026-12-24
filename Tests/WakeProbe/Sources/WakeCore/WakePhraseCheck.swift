import Foundation

/// What to say about a wake phrase someone typed, before it is accepted. The limits come from the probe
/// (Tests/WakeProbe, report table "False accepts by phrase length"): on read speech, phrases under eight letters fired
/// many times more often than longer ones, whatever the words.
public enum WakePhraseCheck {
    public enum Problem: Sendable, Equatable {
        case empty
        /// The speech model writes numbers as words.
        case hasNumbers
        case tooShort(letters: Int)
        /// Longer than a look can hear.
        case tooLong
        /// Nothing in it but everyday words, which turn up in ordinary talk.
        case tooCommon
    }

    public static let fewestLetters = 8
    public static let mostLetters = 24

    public static func problem(_ typed: String) -> Problem? {
        let words = WakeText.words(typed)
        let letters = words.reduce(0) { $0 + $1.count }
        if letters == 0 { return .empty }
        if words.contains(where: { $0.contains(where: \.isNumber) }) { return .hasNumbers }
        if letters < fewestLetters { return .tooShort(letters: letters) }
        if letters > mostLetters { return .tooLong }
        if words.allSatisfy(everyday.contains) { return .tooCommon }
        return nil
    }

    /// Greetings and the most used words of English, without apostrophes.
    static let everyday = Set("""
        hey hi hello okay ok oh ah so well please thanks yes no yeah not
        the be to of and a in that have i it for on with he as you do at this but his by from they we say her she or an will
        my one all would there their what up out if about who get which go me when make can like time just him know take
        people into year your good some could them see other than then now look only come its over think also back after use
        two how our work first way even new want because any these give day most us is was are were been has had did does
        said went got made more very much many here where why those too down off again before between under never always
        something nothing everything thing things really right left little long great old big next last few same own
        im youre dont cant didnt thats its theres whats lets ill ive wont isnt wasnt
        morning night today tomorrow tonight everybody everyone somebody someone anybody anyone
        """.split(whereSeparator: \.isWhitespace).map(String.init))
}
