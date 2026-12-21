//! DockLyrics owns the media session, lyrics and timing. The Dock only lays out
//! its two text lines, a fixed-size bitmap and controls inside the home island.
//! The add-on uses the existing Dock pipe. No add-on code runs in this process.

use std::cell::Cell;
use std::sync::Arc;
use std::time::{Duration, Instant};

use gpui_kit::prelude::FluentBuilder as _;
use gpui_kit::*;
use rf_win::single_instance;
use rf_win::sysstatus::media::Transport;
use super::host::{self, MonId};

pub(super) const TEXT_W: f32 = 230.;
const TRANSITION_MS: f32 = 260.;

fn ease_out_cubic(t: f32) -> f32 {
    1. - (1. - t.clamp(0., 1.)).powi(3)
}

fn marquee_bounds(duration_ms: u64) -> (f32, f32) {
    let dur = duration_ms.max(1_800) as f32;
    let hold = (dur * 0.14).clamp(350., 850.);
    (hold, dur - hold)
}

fn marquee_offset_units(text: f32, width: f32, elapsed_ms: u64, duration_ms: u64) -> f32 {
    let (start, end) = marquee_bounds(duration_ms);
    let t = ((elapsed_ms as f32 - start) / (end - start)).clamp(0., 1.);
    if text <= width { 0. } else { (text - width + 2.) * t * t * (3. - 2. * t) }
}

// Zero requests the next animation frame. During either hold only the boundary needs a wake-up.
fn marquee_delay(elapsed: u64, duration: u64, looping: bool) -> Option<u64> {
    let (start, end) = marquee_bounds(duration);
    let start = start.ceil() as u64;
    if elapsed >= duration || duration <= start { return None; }
    if elapsed < start { return Some(start - elapsed); }
    if (elapsed as f32) < end { return Some(0); }
    looping.then_some(duration - elapsed)
}

fn shared_line<'de, D: serde::Deserializer<'de>>(d: D) -> Result<SharedString, D::Error> {
    <String as serde::Deserialize>::deserialize(d).map(Into::into)
}

const ART_BYTES: usize = 40 * 40 * 4;

#[derive(serde::Deserialize)]
pub(super) struct Frame {
    #[serde(deserialize_with = "shared_line")]
    primary: SharedString,
    #[serde(deserialize_with = "shared_line")]
    secondary: SharedString,
    pub(super) playing: bool,
    pub(super) can_previous: bool,
    pub(super) can_toggle: bool,
    pub(super) can_next: bool,
    elapsed_ms: u64,
    duration_ms: u64,
    looping: bool,
    // Absent keeps the previous bitmap, an empty buffer clears it.
    art: Option<Vec<u8>>,
}

fn decode(payload: &str) -> Option<Frame> {
    if payload.len() > 48 * 1024 { return None; }
    let f: Frame = serde_json::from_str(payload).ok()?;
    let valid = |s: &str| s.len() <= 2048 && !s.chars().any(char::is_control);
    (!f.primary.trim().is_empty() && valid(&f.primary) && valid(&f.secondary)
        && f.art.as_ref().is_none_or(|a| a.is_empty() || a.len() == ART_BYTES)).then_some(f)
}

struct Connection {
    _timeout: Task<()>,
    lyrics: Option<Lyrics>,
}

impl Global for Connection {}

pub(super) struct Lyrics {
    frame: Frame,
    received: Instant,
    pub(super) cover: Option<Arc<RenderImage>>,
    outgoing: Option<(SharedString, f32, Instant)>,
    widths: Cell<Option<(f32, f32, f32)>>,
    offset: Cell<f32>,
}

pub(super) fn current(cx: &App) -> Option<(&Lyrics, &Frame)> {
    let st = cx.try_global::<Connection>()?.lyrics.as_ref()?;
    Some((st, &st.frame))
}

fn reply(message: &'static str, cx: &App) {
    cx.background_executor().spawn(async move {
        let app = format!("docklyrics-{}", single_instance::session_id());
        single_instance::send_to(&app, message);
    }).detach();
}

pub(super) fn open_settings(cx: &mut App) {
    cx.stop_propagation();
    reply("settings", cx);
}

pub(super) fn send_transport(cmd: Transport, cx: &mut App) {
    cx.stop_propagation();
    let Some((_, f)) = current(cx) else { return };
    match cmd {
        Transport::Previous if f.can_previous => reply("previous", cx),
        Transport::PlayPause if f.can_toggle => reply("toggle", cx),
        Transport::Next if f.can_next => reply("next", cx),
        _ => {}
    }
}

fn clear_lyrics(lyrics: Option<Lyrics>, cx: &mut App) {
    let Some(lyrics) = lyrics else { return };
    if let Some(cover) = lyrics.cover {
        cx.drop_image(cover, None);
    }
    notify_left(cx);
}

fn disconnect(cx: &mut App) {
    if cx.has_global::<Connection>() {
        clear_lyrics(cx.remove_global::<Connection>().lyrics, cx);
    }
}

// An omitted thumbnail reuses its atlas entry. Both a replacement and an explicit clear retire it (#4299).
fn update_cover(previous: Option<Arc<RenderImage>>, art: Option<Vec<u8>>, release: impl FnOnce(Arc<RenderImage>)) -> Option<Arc<RenderImage>> {
    let Some(bytes) = art else { return previous };
    if let Some(cover) = previous {
        release(cover);
    }
    image::RgbaImage::from_raw(40, 40, bytes)
        .map(|buf| Arc::new(RenderImage::new(vec![image::Frame::new(buf)])))
}

fn connected(installed: bool, cx: &mut App) {
    if !installed {
        disconnect(cx);
        reply("uninstalled", cx);
        return;
    }
    // The add-on renews every four seconds. Drop the width too if it crashes.
    let timeout = cx.spawn(async move |cx| {
        cx.background_executor().timer(Duration::from_secs(12)).await;
        cx.update(disconnect);
    });
    if cx.has_global::<Connection>() {
        cx.global_mut::<Connection>()._timeout = timeout;
        reply("ready", cx);
    } else {
        cx.set_global(Connection { _timeout: timeout, lyrics: None });
        reply("refresh", cx);
    }
}

pub(super) fn receive(payload: &str, cx: &mut App) {
    if payload == "hello" {
        cx.spawn(async move |cx| {
            let installed = cx.background_executor().spawn(async {
                crate::addons::program("docklyrics").is_some_and(|p| p.is_file())
            }).await;
            cx.update(|cx| connected(installed, cx));
        }).detach();
        return;
    }
    if !cx.has_global::<Connection>() { return; }
    if payload == "bye" { return disconnect(cx); }
    if payload == "hide" {
        clear_lyrics(cx.global_mut::<Connection>().lyrics.take(), cx);
        return;
    }
    let Some(mut frame) = decode(payload) else { return };
    let now = Instant::now();
    let mut old = cx.global_mut::<Connection>().lyrics.take();
    let previous = old.as_mut().and_then(|l| l.cover.take());
    let cover = update_cover(previous, frame.art.take(), |img| cx.drop_image(img, None));
    // Media state and timing updates leave text measurements valid.
    let widths = old.as_ref().filter(|l| l.frame.primary == frame.primary && l.frame.secondary == frame.secondary)
        .and_then(|l| l.widths.get());
    let outgoing = old.and_then(|l| {
        if l.frame.primary == frame.primary { l.outgoing }
        else { Some((l.frame.primary, l.offset.get(), now)) }
    });
    cx.global_mut::<Connection>().lyrics = Some(Lyrics { frame, cover, received: now, outgoing, widths: Cell::new(widths), offset: Cell::new(0.) });
    notify_left(cx);
}

fn notify_left(cx: &mut App) {
    if let Some(left) = host::left_island_on(MonId::HOME, cx) {
        left.update(cx, |v, cx| v.lyrics_changed(cx));
    }
}

impl Lyrics {
    pub(super) fn column(&self, window: &Window, k: f32, width: f32, fg: Hsla, sub: Hsla) -> (Div, Option<Instant>) {
        let now = Instant::now();
        let playing = self.frame.playing;
        let mut elapsed = self.frame.elapsed_ms;
        let duration = self.frame.duration_ms.max(1);
        if playing {
            elapsed = elapsed.saturating_add(now.saturating_duration_since(self.received).as_millis() as u64);
        }
        if self.frame.looping { elapsed %= duration; }
        let (primary, secondary) = (&self.frame.primary, &self.frame.secondary);
        let primary_style = (13., FontWeight::SEMIBOLD, fg);
        let secondary_style = (11., FontWeight::NORMAL, sub);
        // Hover changes the clip width, not the shaping of either line.
        let (_, w1, w2) = self.widths.get().filter(|(scale, ..)| *scale == k).unwrap_or_else(|| {
            let measure = |text: &str, (size, weight, _): (f32, FontWeight, Hsla)| {
                if text.is_empty() { return 0. }
                let mut style = window.text_style();
                style.font_weight = weight;
                let line = window.text_system().layout_line(text, px(size * k), &[style.to_run(text.len())], None);
                f32::from(line.width) / k
            };
            let widths = (k, measure(primary, primary_style), measure(secondary, secondary_style));
            self.widths.set(Some(widths));
            widths
        });
        let scroll = |w| marquee_offset_units(w, width, elapsed, duration);
        self.offset.set(scroll(w1));
        let t = self.outgoing.as_ref().filter(|_| crate::settings::animations())
            .map_or(1., |(_, _, at)| ease_out_cubic(now.duration_since(*at).as_secs_f32() * 1000. / TRANSITION_MS));
        let delay = if t < 1. { Some(0) } else if playing && w1.max(w2) > width {
            marquee_delay(elapsed, duration, self.frame.looping)
        } else { None };
        let wake = match delay {
            Some(0) => { window.request_animation_frame(); None }
            Some(ms) => now.checked_add(Duration::from_millis(ms)),
            None => None,
        };
        let row = |h: f32| div().relative().w_full().h(px(h * k)).overflow_hidden();
        let line = |text: &SharedString, (size, weight, color): (f32, FontWeight, Hsla), x: f32, y: f32, alpha| {
            div().absolute().left(px(-x * k)).top(px(y * k)).whitespace_nowrap()
                .text_size(px(size * k)).line_height(px((size + 3.) * k)).font_weight(weight)
                .text_color(color).opacity(alpha).child(text.clone())
        };
        let previous = self.outgoing.as_ref().filter(|_| t < 1.)
            .map(|(text, x, _)| line(text, primary_style, *x, -14. * t, 1. - t));
        let column = div().flex().flex_col().w(px(width * k)).flex_shrink_0().overflow_hidden()
            .child(row(16.5).children(previous).child(line(primary, primary_style, self.offset.get(), 12. * (1. - t), t)))
            .when(!secondary.is_empty(), |d| d.child(row(14.).child(line(secondary, secondary_style, scroll(w2), 4. * (1. - t), 0.6 + 0.4 * t))));
        (column, wake)
    }
}

#[cfg(test)]
mod tests {
    use super::{TEXT_W, ease_out_cubic, marquee_offset_units};

    #[test]
    fn marquee_sleeps_only_while_the_offset_is_constant() {
        use super::marquee_delay;
        assert_eq!(marquee_delay(100, 4000, false), Some(460));
        assert_eq!(marquee_delay(560, 4000, false), Some(0));
        assert_eq!(marquee_delay(3439, 4000, false), Some(0));
        assert_eq!(marquee_delay(3440, 4000, false), None);
        assert_eq!(marquee_delay(3440, 4000, true), Some(560));
        assert_eq!(marquee_delay(0, 1, true), None);
        assert_eq!(marquee_delay(850, 850, false), None);
    }

    #[test]
    fn only_replacing_or_clearing_the_cover_releases_its_atlas_entry() {
        use super::{ART_BYTES, Arc, update_cover};
        let first = update_cover(None, Some(vec![1; ART_BYTES]), |_| panic!()).unwrap();
        let same = update_cover(Some(first.clone()), None, |_| panic!()).unwrap();
        assert!(Arc::ptr_eq(&first, &same));
        let mut released = Vec::new();
        let next = update_cover(Some(same), Some(vec![2; ART_BYTES]), |img| released.push(img)).unwrap();
        assert!(!Arc::ptr_eq(&first, &next));
        assert!(update_cover(Some(next.clone()), Some(Vec::new()), |img| released.push(img)).is_none());
        assert_eq!(released.len(), 2);
        assert!(Arc::ptr_eq(&released[0], &first));
        assert!(Arc::ptr_eq(&released[1], &next));
    }

    #[test]
    fn the_addon_can_only_supply_bounded_text_and_raw_thumbnail_pixels() {
        let mut f = serde_json::json!({
            "primary": "First", "secondary": "Next", "playing": true, "can_previous": false,
            "can_toggle": true, "can_next": false, "elapsed_ms": 0, "duration_ms": 3000, "looping": false
        });
        assert!(super::decode(&f.to_string()).is_some());
        f["art"] = serde_json::json!([0, 1]);
        assert!(super::decode(&f.to_string()).is_none());
        f["art"] = serde_json::json!(vec![255u8; super::ART_BYTES]);
        assert!(super::decode(&f.to_string()).is_some());
        f["primary"] = "x".repeat(2049).into();
        assert!(super::decode(&f.to_string()).is_none());
        f["primary"] = "one\ntwo".into();
        assert!(super::decode(&f.to_string()).is_none());
        assert!(super::decode("not a frame").is_none());
    }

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
