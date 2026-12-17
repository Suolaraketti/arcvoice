//! Respellings for the Phonon voices, for ordinary words they say wrong.
//!
//! Phonon reads raw text and learned spelling-to-sound on its own, so a few
//! words come out wrong every time, whatever the seed. Kokoro does not need
//! this: it is given phonemes. Each word here was found by the pronunciation
//! audit (`tools/pronunciation-audit`): wrong in every take with several
//! seeds, then the respelling was rendered in real sentences with several
//! seeds and kept only when Whisper, or a phoneme recogniser for a wrong
//! vowel, heard the intended word in (nearly) all of them.
//!
//! Only the text given to Phonon changes. The screen, the sentence positions
//! and the sentence's seed (taken from the text before respelling) stay as
//! they were, so sentences without these words sound exactly as before.

use regex::{Captures, Regex};
use std::borrow::Cow;
use std::collections::HashMap;
use std::sync::OnceLock;

/// Word (lowercase) and how to spell it for Phonon.
///
/// Heard right in 18 takes (3 sentences, 6 seeds) as written against
/// respelled: indefatigable 9, in-de-fatigable 18. Nothing else in that
/// batch cleared the bar: lichen/lyken 13 against 17, heave/heev 13 against
/// 17 and studious/stoo-dee-us 11 against 16 are too close to tell from
/// chance with 18 takes, and the other words were said right as written in
/// new sentences.
///
/// Two words she and her husband heard said wrong, checked the same way but
/// with a phoneme recogniser, which hears a wrong vowel where Whisper still
/// writes the word (`tools/pronunciation-audit/spot.py`):
/// - icily was "iss-ily" in 18 of 18 takes; eye-sily was right in 18.
///   ("icely" lost a syllable, "ice-ily" was right in 14.)
/// - "Roger that" was "row-ger" with a hard or flapped g in 12 of 12 takes,
///   though the name was right in "Roger opened the door". Rodger was right
///   in 18 of 18, in both uses.
const RESPELLINGS: &[(&str, &str)] =
    &[("indefatigable", "in-de-fatigable"), ("icily", "eye-sily"), ("roger", "Rodger")];

struct Table {
    pattern: Regex,
    spellings: HashMap<String, &'static str>,
}

impl Table {
    fn new(entries: &[(&str, &'static str)]) -> Option<Self> {
        if entries.is_empty() {
            return None;
        }
        let words: Vec<String> = entries.iter().map(|(word, _)| regex::escape(word)).collect();
        // Whole words only: a letter or digit on either side makes it part of
        // another word. An apostrophe ("colonel's") or a hyphen
        // ("lieutenant-colonel") does not.
        let pattern = Regex::new(&format!(r"(?i)(^|[^\p{{L}}\p{{N}}])({})($|[^\p{{L}}\p{{N}}])", words.join("|")))
            .expect("respelling pattern is valid");
        let spellings = entries.iter().map(|(word, spelling)| (word.to_lowercase(), *spelling)).collect();
        Some(Self { pattern, spellings })
    }

    fn apply<'a>(&self, text: &'a str) -> Cow<'a, str> {
        if !self.pattern.is_match(text) {
            return Cow::Borrowed(text);
        }
        // Neighbouring matches share the character between them, so repeat
        // until nothing changes ("chaos, chaos" needs two passes).
        let mut out = text.to_string();
        loop {
            let next = self
                .pattern
                .replace_all(&out, |caps: &Captures| {
                    let spelling = self.spellings.get(&caps[2].to_lowercase()).copied().unwrap_or_default();
                    format!("{}{}{}", &caps[1], with_case(&caps[2], spelling), &caps[3])
                })
                .into_owned();
            if next == out {
                return Cow::Owned(out);
            }
            out = next;
        }
    }
}

fn table() -> Option<&'static Table> {
    static TABLE: OnceLock<Option<Table>> = OnceLock::new();
    TABLE.get_or_init(|| Table::new(RESPELLINGS)).as_ref()
}

/// The text with every listed word respelled, keeping its capitals.
pub fn respell(text: &str) -> Cow<'_, str> {
    match table() {
        Some(table) => table.apply(text),
        None => Cow::Borrowed(text),
    }
}

/// True when `respell` changes the text: the only sentences whose Phonon
/// audio differs from before the table, so prepared audio can be redone for
/// just these.
pub fn changes(text: &str) -> bool {
    matches!(respell(text), Cow::Owned(_))
}

/// "Chaos" -> "Kay-oss", "CHAOS" -> "KAY-OSS", "chaos" -> "kay-oss".
fn with_case(original: &str, spelling: &str) -> String {
    let letters: Vec<char> = original.chars().filter(|c| c.is_alphabetic()).collect();
    if letters.len() > 1 && letters.iter().all(|c| c.is_uppercase()) {
        return spelling.to_uppercase();
    }
    if original.chars().next().is_some_and(char::is_uppercase) {
        let mut chars = spelling.chars();
        return chars.next().map(|c| c.to_uppercase().collect::<String>() + chars.as_str()).unwrap_or_default();
    }
    spelling.to_string()
}

#[cfg(test)]
mod tests {
    use super::*;

    fn sample() -> Table {
        Table::new(&[("colonel", "kernel"), ("chaos", "kay-oss")]).unwrap()
    }

    #[test]
    fn whole_words_with_their_capitals() {
        let table = sample();
        assert_eq!(table.apply("The colonel rode."), "The kernel rode.");
        assert_eq!(table.apply("Colonel Brandon smiled."), "Kernel Brandon smiled.");
        assert_eq!(table.apply("\u{201C}CHAOS!\u{201D} she cried."), "\u{201C}KAY-OSS!\u{201D} she cried.");
        assert_eq!(table.apply("chaos, chaos, chaos"), "kay-oss, kay-oss, kay-oss");
        assert_eq!(table.apply("The colonel\u{2019}s horse."), "The kernel\u{2019}s horse.");
        assert_eq!(table.apply("The colonel's horse."), "The kernel's horse.");
    }

    #[test]
    fn leaves_other_words_alone() {
        let table = sample();
        for text in ["The colonels rode.", "Chaotic weather.", "colonel2", "Xchaos", ""] {
            assert_eq!(table.apply(text), text, "{text}");
        }
        assert_eq!(table.apply("A lieutenant-colonel."), "A lieutenant-kernel.");
        assert!(matches!(table.apply("Nothing to change here."), Cow::Borrowed(_)));
    }

    #[test]
    fn the_shipped_table_is_well_formed() {
        for (word, spelling) in RESPELLINGS {
            assert_eq!(*word, word.to_lowercase(), "keys are lowercase");
            assert!(!spelling.is_empty() && spelling != word);
            assert!(changes(word), "{word}");
            // Respelling is applied once: the result is not itself respelled.
            let once = respell(word).into_owned();
            assert_eq!(respell(&once), once, "{word}");
        }
        assert!(!changes("She read the letter twice before she let herself believe it."));
    }
}
