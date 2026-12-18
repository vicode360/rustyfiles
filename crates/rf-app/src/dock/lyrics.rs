//! Synchronized lyrics for the dock's left island (Windows SMTC music sessions + LRCLIB).
//!
//! Fetches time-synced LRC lyrics on a background thread when the track changes, and ticks at 60 fps only while a line transition
//! or marquee scroll is active (120 ms otherwise; stopped when paused or `Settings::dock_lyrics` is off).

use std::sync::Arc;
use std::time::{Duration, Instant};

use futures::StreamExt as _;
use futures::channel::mpsc::unbounded;
use gpui_kit::*;
use rf_win::lyrics::TrackLyrics;
use rf_win::sysstatus::media::{self, Media, MediaSnapshot, Transport};

use super::host::{self, MonId};

/// Visible text column width (dock units), shared with `left.rs` so marquee math matches the clip box.
pub(crate) const TEXT_W: f32 = 236.0;
const TRANSITION_MS: f32 = 300.0;
const TICK_ANIM: Duration = Duration::from_millis(16);
const TICK_IDLE: Duration = Duration::from_millis(120);

/// Cubic ease-out (`0.0..=1.0`).
pub(crate) fn ease_out_cubic(t: f32) -> f32 {
    let inv = 1.0 - t.clamp(0.0, 1.0);
    1.0 - inv * inv * inv
}

/// Estimates rendered text width in dock units at `font_size` so long lines marquee-scroll instead of clipping.
pub(crate) fn estimate_text_units(s: &str, font_size: f32) -> f32 {
    let w: f32 = s
        .chars()
        .map(|c| match c {
            ' ' | 'i' | 'l' | 'I' | 'j' | 't' | 'f' | 'r' | '1' | '.' | ',' | ':' | ';' | '\'' | '!' | '|' => 0.34,
            'W' | 'M' | 'w' | 'm' | '@' | '%' => 0.84,
            'A'..='Z' => 0.66,
            c if c.is_ascii() => 0.54,
            c if c as u32 >= 0x2E80 => 1.02,
            _ => 0.58,
        })
        .sum();
    w * font_size * 1.06
}

/// Horizontal marquee offset (dock units) for `text_units` inside `box_units` over `duration_ms`.
pub(crate) fn marquee_offset_units(text_units: f32, box_units: f32, elapsed_ms: u64, duration_ms: u64) -> f32 {
    if text_units <= box_units {
        return 0.0;
    }
    let dur = duration_ms.max(1_800) as f32;
    let hold = (dur * 0.14).clamp(350.0, 850.0);
    let t = ((elapsed_ms as f32 - hold) / (dur - 2.0 * hold).max(900.0)).clamp(0.0, 1.0);
    (text_units - box_units + 12.0) * (t * t * (3.0 - 2.0 * t))
}

#[derive(Clone)]
pub(crate) struct LyricsDisplay {
    pub primary: String,
    pub prev_primary: Option<String>,
    pub transition: f32,
    pub scroll_primary: f32,
    pub secondary: String,
    pub scroll_secondary: f32,
    pub playing: bool,
    pub can_previous: bool,
    pub can_toggle: bool,
    pub can_next: bool,
    pub cover: Option<Arc<RenderImage>>,
}

struct Lyrics {
    media: Media,
    snap: MediaSnapshot,
    track_key: Option<(String, String)>,
    fetch_gen: u64,
    lyrics: Option<TrackLyrics>,
    art: Option<(u64, Arc<RenderImage>)>,
    cur_primary: String,
    prev_primary: Option<String>,
    changed_at: Instant,
    last_shown: Option<(String, String, bool, Option<u64>, i32, i32, u8)>,
    _watch_task: Task<()>,
    fetch_task: Option<Task<()>>,
    tick_task: Option<Task<()>>,
}

impl Global for Lyrics {}

pub(crate) fn on_settings(cx: &mut App) {
    let want = cx.try_global::<crate::settings::Settings>().is_some_and(|s| s.dock_lyrics);
    match (want, cx.has_global::<Lyrics>()) {
        (true, false) => start(cx),
        (false, true) => {
            cx.remove_global::<Lyrics>();
            notify_left(cx);
        }
        _ => {}
    }
}

pub(crate) fn current(cx: &App) -> Option<LyricsDisplay> {
    build_display(cx.try_global::<Lyrics>()?, Instant::now())
}

pub(crate) fn send_transport(t: Transport, cx: &App) {
    if let Some(st) = cx.try_global::<Lyrics>() {
        st.media.transport(t);
    }
}

fn start(cx: &mut App) {
    let (tx, mut rx) = unbounded::<MediaSnapshot>();
    let media = media::subscribe_music(move |snap| {
        let _ = tx.unbounded_send(snap.clone());
    });
    let watch_task = cx.spawn(async move |cx| {
        while let Some(snap) = rx.next().await {
            let _ = cx.update(|cx| on_snapshot(snap, cx));
        }
    });
    cx.set_global(Lyrics {
        media,
        snap: MediaSnapshot::default(),
        track_key: None,
        fetch_gen: 0,
        lyrics: None,
        art: None,
        cur_primary: String::new(),
        prev_primary: None,
        changed_at: Instant::now() - Duration::from_secs(1),
        last_shown: None,
        _watch_task: watch_task,
        fetch_task: None,
        tick_task: None,
    });
}

fn on_snapshot(snap: MediaSnapshot, cx: &mut App) {
    if !cx.has_global::<Lyrics>() {
        return;
    }
    let mut fetch_req = None;
    {
        let st = cx.global_mut::<Lyrics>();
        let art_id = snap.session.as_ref().and_then(|s| s.artwork.as_ref()).map(|a| a.id);
        if st.art.as_ref().map(|(id, _)| *id) != art_id {
            st.art = snap.session.as_ref().and_then(|s| s.artwork.as_deref()).and_then(|a| super::control_centre::art_image(a).map(|img| (a.id, img)));
        }
        let new_key = snap.session.as_ref().filter(|s| !s.title.trim().is_empty()).map(|s| (s.title.clone(), s.artist.clone()));
        if new_key != st.track_key {
            st.track_key = new_key.clone();
            st.lyrics = None;
            st.fetch_gen = st.fetch_gen.wrapping_add(1);
            st.fetch_task = None;
            if let Some((title, artist)) = new_key {
                fetch_req = Some((st.fetch_gen, title, artist, snap.timeline.map(|t| t.duration_ms)));
            }
        }
        st.snap = snap;
    }
    if let Some((generation, title, artist, dur)) = fetch_req {
        let task = cx.spawn(async move |cx| {
            let fetched = cx.background_executor().spawn(async move { rf_win::lyrics::fetch(&title, &artist, dur) }).await;
            let _ = cx.update(|cx| {
                if cx.try_global::<Lyrics>().is_some_and(|s| s.fetch_gen == generation) {
                    cx.global_mut::<Lyrics>().lyrics = fetched;
                    sync_and_refresh(cx);
                }
            });
        });
        if cx.has_global::<Lyrics>() {
            cx.global_mut::<Lyrics>().fetch_task = Some(task);
        }
    }
    sync_and_refresh(cx);
}

/// Computes the next frame delay (`None` when no background ticker is needed).
fn next_delay(st: &Lyrics, now: Instant) -> Option<Duration> {
    let transitioning = now.saturating_duration_since(st.changed_at).as_millis() < TRANSITION_MS as u128 + 32;
    let playing = st.snap.session.as_ref().is_some_and(|s| s.playing);
    if transitioning || (playing && estimate_text_units(&st.cur_primary, 12.5) > TEXT_W) {
        return Some(TICK_ANIM);
    }
    (playing && st.snap.timeline.is_some() && st.lyrics.as_ref().is_some_and(|l| !l.lines.is_empty())).then_some(TICK_IDLE)
}

fn sync_and_refresh(cx: &mut App) {
    refresh_if_changed(cx);
    let want = cx.try_global::<Lyrics>().is_some_and(|s| next_delay(s, Instant::now()).is_some());
    let has = cx.try_global::<Lyrics>().is_some_and(|s| s.tick_task.is_some());
    match (want, has) {
        (true, false) => {
            let task = cx.spawn(async move |cx| {
                while let Some(delay) = cx.update(|cx| cx.try_global::<Lyrics>().and_then(|s| next_delay(s, Instant::now()))) {
                    cx.background_executor().timer(delay).await;
                    if !cx.update(|cx| {
                        refresh_if_changed(cx);
                        cx.has_global::<Lyrics>()
                    }) {
                        break;
                    }
                }
                let _ = cx.update(|cx| {
                    if cx.has_global::<Lyrics>() {
                        cx.global_mut::<Lyrics>().tick_task = None;
                    }
                });
            });
            cx.global_mut::<Lyrics>().tick_task = Some(task);
        }
        (false, true) => cx.global_mut::<Lyrics>().tick_task = None,
        _ => {}
    }
}

fn refresh_if_changed(cx: &mut App) {
    if !cx.has_global::<Lyrics>() {
        return;
    }
    let now = Instant::now();
    let changed = {
        let st = cx.global_mut::<Lyrics>();
        let next_p = raw_lines(st, now).map(|(p, ..)| p).unwrap_or_default();
        if next_p != st.cur_primary {
            st.prev_primary = (!st.cur_primary.is_empty() && !next_p.is_empty()).then(|| std::mem::take(&mut st.cur_primary));
            if st.prev_primary.is_some() {
                st.changed_at = now;
            }
            st.cur_primary = next_p;
        }
        let key = build_display(st, now).map(|d| {
            (
                d.primary,
                d.secondary,
                d.playing,
                st.art.as_ref().map(|(id, _)| *id),
                (d.scroll_primary * 2.0).round() as i32,
                (d.scroll_secondary * 2.0).round() as i32,
                (d.transition * 100.0).round() as u8,
            )
        });
        std::mem::replace(&mut st.last_shown, key.clone()) != key
    };
    if changed {
        notify_left(cx);
    }
}

fn notify_left(cx: &mut App) {
    if let Some(left) = host::left_island_on(MonId::HOME, cx) {
        left.update(cx, |v, cx| v.lyrics_changed(cx));
    }
}

/// Returns `(primary, secondary, line_elapsed_ms, line_duration_ms)` for the current playback position.
fn raw_lines(st: &Lyrics, now: Instant) -> Option<(String, String, u64, u64)> {
    let session = st.snap.session.as_ref()?;
    let (title, artist) = (session.title.trim(), session.artist.trim());
    if title.is_empty() {
        return None;
    }
    if let (Some(tl), Some(timeline)) = (st.lyrics.as_ref(), st.snap.timeline) {
        let pos = timeline.position_at(now, session.playing);
        if !tl.lines.is_empty() {
            let idx = tl.lines.partition_point(|l| l.time_ms <= pos);
            let next = tl.lines[idx..].iter().find(|l| !l.text.is_empty()).map(|l| l.text.as_str());
            if idx == 0 {
                return Some((title.into(), next.unwrap_or(artist).into(), pos, tl.lines[0].time_ms.max(2_500)));
            }
            let cur = &tl.lines[idx - 1];
            let end = tl.lines.get(idx).map_or(timeline.duration_ms.max(cur.time_ms + 4_000), |l| l.time_ms);
            let primary = if cur.text.is_empty() { title } else { &cur.text };
            let secondary = match next {
                Some(n) => n.into(),
                None if !artist.is_empty() => format!("{title} · {artist}"),
                None => title.into(),
            };
            return Some((primary.into(), secondary, pos.saturating_sub(cur.time_ms), end.saturating_sub(cur.time_ms).max(1_800)));
        }
        if tl.instrumental {
            let sec = if artist.is_empty() { "♪ Instrumental".into() } else { format!("♪ {artist}") };
            return Some((title.into(), sec, now.saturating_duration_since(st.changed_at).as_millis() as u64 % 8_000, 8_000));
        }
    }
    Some((title.into(), artist.into(), now.saturating_duration_since(st.changed_at).as_millis() as u64 % 8_000, 8_000))
}

fn build_display(st: &Lyrics, now: Instant) -> Option<LyricsDisplay> {
    let s = st.snap.session.as_ref()?;
    let (primary, secondary, elapsed, dur) = raw_lines(st, now)?;
    let raw_t = (now.saturating_duration_since(st.changed_at).as_secs_f32() * 1000.0 / TRANSITION_MS).clamp(0.0, 1.0);
    Some(LyricsDisplay {
        scroll_primary: marquee_offset_units(estimate_text_units(&primary, 12.5), TEXT_W, elapsed, dur),
        scroll_secondary: marquee_offset_units(estimate_text_units(&secondary, 10.5), TEXT_W, elapsed, dur),
        primary,
        prev_primary: (raw_t < 1.0).then(|| st.prev_primary.clone()).flatten(),
        transition: ease_out_cubic(raw_t),
        secondary,
        playing: s.playing,
        can_previous: s.can_previous,
        can_toggle: s.can_toggle,
        can_next: s.can_next,
        cover: st.art.as_ref().map(|(_, img)| img.clone()),
    })
}

#[cfg(test)]
mod tests {
    use super::{TEXT_W, ease_out_cubic, marquee_offset_units};

    #[test]
    fn short_lines_do_not_marquee_and_long_lines_scroll_smoothly() {
        assert_eq!(marquee_offset_units(120.0, TEXT_W, 2_000, 4_000), 0.0);
        let a = marquee_offset_units(360.0, TEXT_W, 100, 4_000);
        let m = marquee_offset_units(360.0, TEXT_W, 2_000, 4_000);
        let z = marquee_offset_units(360.0, TEXT_W, 3_900, 4_000);
        assert!(a == 0.0 && m > 0.0 && m < z && z > 360.0 - TEXT_W);
    }

    #[test]
    fn cubic_ease_out_is_monotonic_from_zero_to_one() {
        assert_eq!((ease_out_cubic(0.0), ease_out_cubic(1.0)), (0.0, 1.0));
        assert!(ease_out_cubic(0.5) > 0.5);
    }
}
