//! The engine side of the pronunciation audit (`tools/pronunciation-audit`).
//!
//!   phonon_audit sentences <book.epub|book.pdf>
//!       prints the book's sentences as JSON lines, split as the app splits them.
//!   phonon_audit render <phonon dir> [threads]
//!   phonon_audit kokoro <models dir>
//!       read JSON lines from stdin and render each through the same path the
//!       app uses (`Phonon::synthesize` or `Kokoro::synthesize`):
//!         {"text": "...", "voice": "Juniper", "out": "a.wav",
//!          "seed": 123, "temperature": 0.8, "speed": 1.0, "plain": false}
//!       `seed` and `temperature` are optional and default to the app's;
//!       `plain` skips the respelling table. One
//!       JSON line comes back per request, with the text Phonon was given and
//!       the seed used.
//!   phonon_audit spoken
//!       reads JSON strings, one per line, and prints the text Phonon is given
//!       before and after respelling, and the app's seed for it.
//!   phonon_audit phonemes
//!       reads one word per line and prints the engine's own pronunciation
//!       (CMU dictionary, then the neural model) in misaki's alphabet.

use arcvoice_core::phonon::{self, Take};
use arcvoice_core::{epub, models, pdf, pronounce, speech_text, Kokoro, Phonon, SAMPLE_RATE};
use serde::Deserialize;
use serde_json::json;
use std::io::{BufRead, Write};
use std::path::Path;

#[derive(Deserialize)]
struct Request {
    text: String,
    voice: String,
    out: String,
    seed: Option<u64>,
    temperature: Option<f32>,
    speed: Option<f32>,
    /// Skip the respelling table: the engine as it was before it.
    #[serde(default)]
    plain: bool,
}

fn main() -> anyhow::Result<()> {
    let args: Vec<String> = std::env::args().collect();
    match args.get(1).map(String::as_str) {
        Some("sentences") => {
            let path = &args[2];
            let bytes = std::fs::read(path)?;
            let sentences =
                if path.ends_with(".pdf") { pdf::extract(&bytes)?.sentences } else { epub::extract(&bytes)?.sentences };
            let mut out = std::io::stdout().lock();
            for text in sentences {
                writeln!(out, "{}", json!({ "text": text }))?;
            }
        }
        Some("render") => {
            let threads = args.get(3).and_then(|t| t.parse().ok());
            let mut phonon = Phonon::load(Path::new(&args[2]), threads)?;
            serve(|request| {
                let take = Take { seed: request.seed, temperature: request.temperature, plain: request.plain };
                let samples =
                    phonon.synthesize_take(&request.text, &request.voice, request.speed.unwrap_or(1.0), &take)?;
                let seed = request.seed.unwrap_or_else(|| phonon::app_seed(&request.text));
                let spoken = if request.plain {
                    speech_text::prepare(&request.text)
                } else {
                    phonon::spoken_text(&request.text)
                };
                Ok((samples, spoken, Some(seed)))
            })?;
        }
        Some("spoken") => {
            let mut out = std::io::stdout().lock();
            for line in std::io::stdin().lock().lines() {
                let text: String = serde_json::from_str(&line?)?;
                let prepared = speech_text::prepare(&text);
                writeln!(
                    out,
                    "{}",
                    json!({ "text": text, "prepared": prepared, "spoken": phonon::spoken_text(&text),
                            "seed": phonon::app_seed(&text) })
                )?;
            }
        }
        Some("phonemes") => {
            let mut out = std::io::stdout().lock();
            for word in std::io::stdin().lock().lines() {
                let word = word?;
                writeln!(out, "{}", json!({ "word": word, "phonemes": pronounce::resolve(&word) }))?;
            }
        }
        Some("kokoro") => {
            let dir = Path::new(&args[2]);
            let mut kokoro = Kokoro::load(&models::model_path(dir), &models::voices_path(dir))?;
            serve(|request| {
                let samples = kokoro.synthesize(&request.text, &request.voice, request.speed.unwrap_or(1.0))?;
                Ok((samples, speech_text::prepare(&request.text), None))
            })?;
        }
        _ => {
            eprintln!("usage: phonon_audit sentences <book> | spoken | phonemes | render <phonon dir> [threads] | kokoro <models dir>");
            std::process::exit(2);
        }
    }
    Ok(())
}

type Rendered = (Vec<f32>, String, Option<u64>);

fn serve(mut render: impl FnMut(&Request) -> anyhow::Result<Rendered>) -> anyhow::Result<()> {
    let stdin = std::io::stdin();
    let mut out = std::io::stdout().lock();
    for line in stdin.lock().lines() {
        let line = line?;
        if line.trim().is_empty() {
            continue;
        }
        let request: Request = serde_json::from_str(&line)?;
        let reply = match render(&request) {
            Ok((samples, spoken, seed)) => {
                write_wav(&request.out, &samples)?;
                json!({
                    "out": request.out,
                    "spoken": spoken,
                    "seed": seed,
                    "seconds": samples.len() as f32 / SAMPLE_RATE as f32,
                })
            }
            Err(error) => json!({ "out": request.out, "error": format!("{error:#}") }),
        };
        writeln!(out, "{reply}")?;
        out.flush()?;
    }
    Ok(())
}

fn write_wav(path: &str, samples: &[f32]) -> std::io::Result<()> {
    let data_length = (samples.len() * 2) as u32;
    let mut bytes = Vec::with_capacity(44 + samples.len() * 2);
    bytes.extend(b"RIFF");
    bytes.extend((36 + data_length).to_le_bytes());
    bytes.extend(b"WAVEfmt ");
    bytes.extend(16u32.to_le_bytes());
    bytes.extend(1u16.to_le_bytes());
    bytes.extend(1u16.to_le_bytes());
    bytes.extend(SAMPLE_RATE.to_le_bytes());
    bytes.extend((SAMPLE_RATE * 2).to_le_bytes());
    bytes.extend(2u16.to_le_bytes());
    bytes.extend(16u16.to_le_bytes());
    bytes.extend(b"data");
    bytes.extend(data_length.to_le_bytes());
    for sample in samples {
        bytes.extend(((sample.clamp(-1.0, 1.0) * 32767.0) as i16).to_le_bytes());
    }
    std::fs::write(path, bytes)
}
