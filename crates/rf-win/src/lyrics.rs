//! Synchronized lyrics for the dock: fetches time-synced LRC lyrics from LRCLIB (https://lrclib.net, no key) for the track playing
//! in Windows' system media session (`sysstatus::media`).
//!
//! PRIVACY. Only the current track's title, artist and duration leave the machine while the dock's lyrics switch is on.
//! [`fetch`] blocks via WinHTTP (`weather::http_get`): call it from a worker thread, never the UI thread.

use serde::Deserialize;

use crate::weather::{http_get, percent_encode};

/// One request's timeout (connect, send, receive).
pub const TIMEOUT_MS: u32 = 8_000;

const LRCLIB_GET: &str = "https://lrclib.net/api/get";
const LRCLIB_SEARCH: &str = "https://lrclib.net/api/search";

/// One time-stamped line from an LRC file.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct LyricLine {
    pub time_ms: u64,
    pub text: String,
}

/// Synced lyrics for one track.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct TrackLyrics {
    pub lines: Vec<LyricLine>,
    pub instrumental: bool,
}

/// The line being sung now and the next non-empty line coming up.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct ActiveLyrics<'a> {
    pub current: &'a str,
    pub next: Option<&'a str>,
}

impl TrackLyrics {
    /// Looks up the active and upcoming lyric lines at `position_ms`. `None` when the track has no synced lines.
    pub fn at(&self, position_ms: u64) -> Option<ActiveLyrics<'_>> {
        if self.lines.is_empty() {
            return None;
        }
        let idx = self.lines.partition_point(|l| l.time_ms <= position_ms);
        let current = if idx == 0 { "" } else { self.lines[idx - 1].text.as_str() };
        let next = self.lines[idx..].iter().find(|l| !l.text.is_empty()).map(|l| l.text.as_str());
        Some(ActiveLyrics { current, next })
    }
}

/// Parses an LRC timestamp interior (`mm:ss`, `mm:ss.xx`, `mm:ss.xxx`, or `mm:ss:xx`) into milliseconds.
fn parse_timestamp(tag: &str) -> Option<u64> {
    let (mins_s, rest) = tag.split_once(':')?;
    let mins: u64 = mins_s.parse().ok()?;
    let (secs_s, frac_ms) = match rest.split_once(['.', ':']) {
        Some((s, f)) if !f.is_empty() && f.bytes().all(|b| b.is_ascii_digit()) => {
            let ms = match f.len() {
                1 => f.parse::<u64>().ok()? * 100,
                2 => f.parse::<u64>().ok()? * 10,
                _ => f[..3].parse::<u64>().ok()?,
            };
            (s, ms)
        }
        Some(_) => return None,
        None => (rest, 0),
    };
    let secs: u64 = secs_s.parse().ok()?;
    Some(mins.saturating_mul(60_000).saturating_add(secs.saturating_mul(1_000)).saturating_add(frac_ms))
}

/// Parses standard LRC synchronized lyrics text into sorted [`LyricLine`] entries (supports multi-timestamp lines and `[offset:ms]`).
pub fn parse_lrc(raw: &str) -> Vec<LyricLine> {
    let mut offset_ms: i64 = 0;
    let mut entries: Vec<(u64, String)> = Vec::new();

    for mut s in raw.lines().map(str::trim).filter(|l| !l.is_empty()) {
        let mut times = Vec::new();
        while let Some(end) = s.strip_prefix('[').and_then(|r| r.find(']')) {
            let inside = &s[1..=end];
            if let Some(ts) = parse_timestamp(inside) {
                times.push(ts);
            } else if let Some((k, v)) = inside.split_once(':')
                && k.trim().eq_ignore_ascii_case("offset")
                && let Ok(off) = v.trim().parse::<i64>()
            {
                offset_ms = off;
            }
            s = &s[end + 2..];
        }
        let text = s.trim();
        for t in times {
            entries.push((t, text.to_string()));
        }
    }

    let mut lines: Vec<LyricLine> = entries
        .into_iter()
        .map(|(t, text)| LyricLine { time_ms: (t as i64 - offset_ms).max(0) as u64, text })
        .collect();
    lines.sort_by_key(|l| l.time_ms);
    lines
}

pub fn get_url(title: &str, artist: &str, duration_ms: Option<u64>) -> String {
    let mut url = format!("{LRCLIB_GET}?track_name={}&artist_name={}", percent_encode(title.trim()), percent_encode(artist.trim()));
    if let Some(ms) = duration_ms.filter(|&d| d > 0) {
        url.push_str(&format!("&duration={}", (ms + 500) / 1000));
    }
    url
}

pub fn search_url(title: &str, artist: &str) -> String {
    let (t, a) = (title.trim(), artist.trim());
    if a.is_empty() {
        format!("{LRCLIB_SEARCH}?q={}", percent_encode(t))
    } else {
        format!("{LRCLIB_SEARCH}?track_name={}&artist_name={}", percent_encode(t), percent_encode(a))
    }
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct LrcLibRecord {
    duration: Option<f64>,
    #[serde(default)]
    instrumental: bool,
    synced_lyrics: Option<String>,
}

fn record_to_lyrics(rec: &LrcLibRecord) -> Option<TrackLyrics> {
    if let Some(synced) = rec.synced_lyrics.as_deref().filter(|s| !s.trim().is_empty()) {
        let lines = parse_lrc(synced);
        if !lines.is_empty() {
            return Some(TrackLyrics { lines, instrumental: false });
        }
    }
    rec.instrumental.then(|| TrackLyrics { lines: Vec::new(), instrumental: true })
}

pub fn parse_get_response(body: &str) -> anyhow::Result<Option<TrackLyrics>> {
    Ok(record_to_lyrics(&serde_json::from_str::<LrcLibRecord>(body)?))
}

/// Parses an LRCLIB `/api/search` JSON array and picks the synced match closest to `duration_ms`.
pub fn parse_search_response(body: &str, duration_ms: Option<u64>) -> anyhow::Result<Option<TrackLyrics>> {
    let list: Vec<LrcLibRecord> = serde_json::from_str(body)?;
    let target_s = duration_ms.filter(|&d| d > 0).map(|d| d as f64 / 1000.0);
    let mut best: Option<(f64, TrackLyrics)> = None;
    let mut instrumental = false;

    for rec in &list {
        let Some(tl) = record_to_lyrics(rec) else { continue };
        if tl.instrumental {
            instrumental = true;
            continue;
        }
        let dist = match (target_s, rec.duration) {
            (Some(t), Some(d)) => (t - d).abs(),
            _ => 0.0,
        };
        if best.as_ref().is_none_or(|(b, _)| dist < *b) {
            best = Some((dist, tl));
        }
    }
    Ok(best.map(|(_, tl)| tl).or_else(|| instrumental.then(|| TrackLyrics { lines: Vec::new(), instrumental: true })))
}

/// Fetches synced lyrics for `(title, artist, duration_ms)` from LRCLIB. Blocks: call from a background thread.
pub fn fetch(title: &str, artist: &str, duration_ms: Option<u64>) -> Option<TrackLyrics> {
    let (title, artist) = (title.trim(), artist.trim());
    if title.is_empty() {
        return None;
    }
    if !artist.is_empty()
        && let Ok(body) = http_get(&get_url(title, artist, duration_ms), TIMEOUT_MS)
        && let Ok(Some(tl)) = parse_get_response(&body)
    {
        return Some(tl);
    }
    http_get(&search_url(title, artist), TIMEOUT_MS).ok().and_then(|b| parse_search_response(&b, duration_ms).ok()).flatten()
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn parses_standard_lrc_timestamps_and_sorts() {
        let raw = "[ti:Test]\n[00:15.50]Second line\n[00:05.10]First line\n[01:02.125]Third line\n[02:00]Fourth line\n";
        assert_eq!(
            parse_lrc(raw),
            vec![
                LyricLine { time_ms: 5_100, text: "First line".into() },
                LyricLine { time_ms: 15_500, text: "Second line".into() },
                LyricLine { time_ms: 62_125, text: "Third line".into() },
                LyricLine { time_ms: 120_000, text: "Fourth line".into() },
            ]
        );
    }

    #[test]
    fn parses_multi_timestamp_lines_and_offset() {
        assert_eq!(
            parse_lrc("[offset:500]\n[00:10.00][01:00.00]Chorus\n"),
            vec![LyricLine { time_ms: 9_500, text: "Chorus".into() }, LyricLine { time_ms: 59_500, text: "Chorus".into() }]
        );
    }

    #[test]
    fn active_line_lookup_handles_intro_middle_and_end() {
        let tl = TrackLyrics {
            lines: vec![
                LyricLine { time_ms: 5_000, text: "Line 1".into() },
                LyricLine { time_ms: 10_000, text: "".into() },
                LyricLine { time_ms: 15_000, text: "Line 2".into() },
            ],
            instrumental: false,
        };
        assert_eq!(tl.at(2_000), Some(ActiveLyrics { current: "", next: Some("Line 1") }));
        assert_eq!(tl.at(5_000), Some(ActiveLyrics { current: "Line 1", next: Some("Line 2") }));
        assert_eq!(tl.at(12_000), Some(ActiveLyrics { current: "", next: Some("Line 2") }));
        assert_eq!(tl.at(20_000), Some(ActiveLyrics { current: "Line 2", next: None }));
    }

    #[test]
    fn search_response_picks_closest_duration_with_synced_lyrics() {
        let json = r#"[
            {"duration": 180.0, "instrumental": false, "syncedLyrics": null},
            {"duration": 240.0, "instrumental": false, "syncedLyrics": "[00:01.00]Far"},
            {"duration": 201.0, "instrumental": false, "syncedLyrics": "[00:01.00]Close"}
        ]"#;
        assert_eq!(parse_search_response(json, Some(200_000)).unwrap().unwrap().lines[0].text, "Close");
    }

    #[test]
    fn instrumental_track_parses_cleanly() {
        let tl = parse_get_response(r#"{"duration": 195.0, "instrumental": true, "syncedLyrics": null}"#).unwrap().unwrap();
        assert!(tl.instrumental && tl.lines.is_empty() && tl.at(5_000).is_none());
    }
}
