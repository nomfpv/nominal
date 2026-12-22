//! The window for the API keys. The same on Windows, Linux and macOS.
#![cfg_attr(windows, windows_subsystem = "windows")]

mod check;

use eframe::egui::{self, Align, Color32, CornerRadius, FontFamily, FontId, Layout, Margin, RichText, Sense, Stroke, Vec2, vec2};
use nominal_keys::{KEYS, Key, Source};
use std::process::{Command, Stdio};
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::mpsc::{Receiver, Sender, channel};

// The colours of the theme (maki/themes/nominal.toml)
const BG: Color32 = Color32::from_rgb(25, 25, 25);
const CARD: Color32 = Color32::from_rgb(32, 32, 32);
const FIELD: Color32 = Color32::from_rgb(19, 19, 19);
const LINE: Color32 = Color32::from_rgb(58, 58, 58);
const BUTTON: Color32 = Color32::from_rgb(52, 52, 52);
const TEXT: Color32 = Color32::from_rgb(226, 226, 226);
const DIM: Color32 = Color32::from_rgb(160, 160, 160);
const LINK: Color32 = Color32::from_rgb(140, 188, 245);
const GREEN: Color32 = Color32::from_rgb(166, 209, 137);
const ACCENT: Color32 = Color32::from_rgb(255, 138, 71);
const RED: Color32 = Color32::from_rgb(255, 123, 123);

/// Set when the user's own fonts are there. Those may be pixel fonts, which are only sharp at the size they were drawn for.
static OWN_FONTS: AtomicBool = AtomicBool::new(false);
const OWN_SIZE: f32 = 13.0;

fn size(normal: f32) -> f32 {
    if OWN_FONTS.load(Ordering::Relaxed) { OWN_SIZE } else { normal }
}

/// Headings and buttons
fn head(normal: f32) -> FontId {
    FontId::new(size(normal), FontFamily::Name("head".into()))
}

struct Row {
    key: &'static Key,
    source: Option<Source>,
    input: String,
    show: bool,
    testing: bool,
    /// Second click on "Remove" within the row's lifetime does it
    confirm: bool,
    note: Option<(Color32, String)>,
}

struct App {
    rows: Vec<Row>,
    send: Sender<(usize, Result<String, String>)>,
    receive: Receiver<(usize, Result<String, String>)>,
    footer: Option<String>,
    /// Opened by `nominal`, which goes on in its terminal when this window closes
    waits: bool,
}

impl App {
    fn new(cc: &eframe::CreationContext<'_>) -> Self {
        style(&cc.egui_ctx);
        let (send, receive) = channel();
        let rows = KEYS
            .iter()
            .map(|key| Row {
                key,
                source: nominal_keys::get(key).map(|k| k.1),
                input: String::new(),
                show: false,
                testing: false,
                confirm: false,
                note: None,
            })
            .collect();
        Self { rows, send, receive, footer: None, waits: std::env::var_os("NOMINAL_SETUP_WAITS").is_some() }
    }

    fn save(&mut self, i: usize, ctx: &egui::Context) {
        let row = &mut self.rows[i];
        let value = row.input.trim().to_owned();
        if let Err(e) = nominal_keys::check(row.key, &value) {
            row.note = Some((RED, e.into()));
            return;
        }
        match nominal_keys::set(row.key, &value) {
            Ok(()) => {
                row.input.clear();
                row.show = false;
                row.source = Some(Source::Stored);
                row.note = Some((GREEN, "Saved.".into()));
                self.test(i, ctx);
            }
            Err(e) => row.note = Some((RED, format!("Could not save it: {e}"))),
        }
    }

    /// Asks the provider whether it takes the stored key
    fn test(&mut self, i: usize, ctx: &egui::Context) {
        let row = &mut self.rows[i];
        let Some((value, _)) = nominal_keys::get(row.key) else { return };
        if !check::possible(row.key.id) {
            return;
        }
        row.testing = true;
        let (id, send, ctx) = (row.key.id, self.send.clone(), ctx.clone());
        std::thread::spawn(move || {
            let _ = send.send((i, check::run(id, value.trim())));
            ctx.request_repaint();
        });
    }

    fn remove(&mut self, i: usize) {
        let row = &mut self.rows[i];
        row.confirm = false;
        row.note = Some(match nominal_keys::remove(row.key) {
            Ok(()) => {
                row.source = nominal_keys::get(row.key).map(|k| k.1);
                match row.source {
                    Some(_) => (ACCENT, format!("Removed here, but it is still set as an environment variable ({}).", row.key.var)),
                    None => (DIM, "Removed.".into()),
                }
            }
            Err(e) => (RED, format!("Could not remove it: {e}")),
        });
    }

    fn row(&mut self, i: usize, ui: &mut egui::Ui) {
        let (mut save, mut test, mut remove) = (false, false, false);
        let row = &mut self.rows[i];
        let frame = egui::Frame::new().fill(CARD).corner_radius(4).stroke(Stroke::new(1.0, LINE)).inner_margin(Margin::symmetric(16, 9));
        let card = frame.show(ui, |ui| {
            ui.set_width(ui.available_width());
            ui.horizontal(|ui| {
                ui.label(RichText::new(row.key.label).font(head(16.0)).color(TEXT));
                pill(ui, row.source);
                ui.with_layout(Layout::right_to_left(Align::Center), |ui| {
                    let link = ui.add(egui::Label::new(RichText::new("Get a key").color(LINK)).sense(Sense::click()));
                    if link.on_hover_cursor(egui::CursorIcon::PointingHand).on_hover_text(row.key.url).clicked() {
                        ui.ctx().open_url(egui::OpenUrl::new_tab(row.key.url));
                    }
                });
            });
            ui.label(RichText::new(row.key.hint).color(DIM));
            ui.add_space(6.0);
            // From the right, so the field takes what the buttons leave
            ui.allocate_ui_with_layout(vec2(ui.available_width(), 31.0), Layout::right_to_left(Align::Center), |ui| {
                let typed = !row.input.trim().is_empty();
                if row.source == Some(Source::Stored) && ui.add(button(if row.confirm { "Sure?" } else { "Remove" }, false)).clicked() {
                    remove = row.confirm;
                    row.confirm = true;
                }
                if row.source.is_some() && check::possible(row.key.id) {
                    test = ui.add_enabled(!row.testing, button("Test", false)).clicked();
                }
                save = ui.add_enabled(typed, button("Save", true)).clicked();
                if ui.add_enabled(typed, button(if row.show { "Hide" } else { "Show" }, false)).clicked() {
                    row.show = !row.show;
                }
                let hint = if row.source.is_some() { "Paste a new key to replace it" } else { "Paste the key here" };
                let field = egui::TextEdit::singleline(&mut row.input)
                    .password(!row.show)
                    .hint_text(RichText::new(hint).color(DIM.gamma_multiply(0.7)))
                    .margin(Margin::symmetric(10, 7))
                    .desired_width(ui.available_width());
                let field = ui.add(field);
                if field.changed() {
                    row.note = None;
                }
                save |= typed && field.lost_focus() && ui.input(|i| i.key_pressed(egui::Key::Enter));
            });
            if row.testing {
                ui.horizontal(|ui| {
                    ui.add(egui::Spinner::new().size(13.0).color(ACCENT));
                    ui.label(RichText::new("Asking the provider …").color(DIM));
                });
            } else if let Some((color, text)) = &row.note {
                ui.label(RichText::new(text).color(*color));
            }
        });
        // A bar on the left edge of every card with a key
        if row.source.is_some() {
            let r = card.response.rect;
            let bar = egui::Rect::from_min_size(r.left_top() + vec2(0.0, 12.0), vec2(3.0, r.height() - 24.0));
            ui.painter().rect_filled(bar, 2.0, GREEN);
        }
        let ctx = ui.ctx().clone();
        if save {
            self.save(i, &ctx);
        } else if test {
            self.test(i, &ctx);
        } else if remove {
            self.remove(i);
        }
    }
}

impl eframe::App for App {
    fn clear_color(&self, _: &egui::Visuals) -> [f32; 4] {
        BG.to_normalized_gamma_f32()
    }

    fn ui(&mut self, ui: &mut egui::Ui, _: &mut eframe::Frame) {
        while let Ok((i, result)) = self.receive.try_recv() {
            let row = &mut self.rows[i];
            row.testing = false;
            row.note = Some(match result {
                Ok(t) => (GREEN, t),
                Err(t) => (RED, t),
            });
        }
        let ready = self.rows.iter().any(|r| r.source.is_some() && r.key.id != "claude-token");
        egui::Panel::bottom("footer").frame(egui::Frame::new().fill(BG).inner_margin(Margin::symmetric(24, 14))).show(ui, |ui| {
            ui.horizontal(|ui| {
                let place = if cfg!(windows) {
                    "Stored encrypted. Only your Windows account can read them."
                } else {
                    "Stored in ~/.config/nominal/env, readable only by you."
                };
                ui.label(RichText::new(self.footer.as_deref().unwrap_or(place)).color(DIM));
                ui.with_layout(Layout::right_to_left(Align::Center), |ui| {
                    if ui
                        .add_enabled(ready, button(if self.waits { "Start" } else { "Open Nominal" }, true).min_size(vec2(130.0, 34.0)))
                        .clicked()
                    {
                        match if self.waits { Ok(()) } else { open_nominal() } {
                            Ok(()) => ui.ctx().send_viewport_cmd(egui::ViewportCommand::Close),
                            Err(e) => self.footer = Some(e),
                        }
                    }
                });
            });
        });
        egui::CentralPanel::default()
            .frame(egui::Frame::new().fill(BG).inner_margin(Margin { left: 24, right: 24, top: 18, bottom: 0 }))
            .show(ui, |ui| {
                logo(ui);
                ui.add_space(10.0);
                ui.label(
                    RichText::new("One key is enough. You can switch between all of them inside Nominal with /model.")
                        .size(size(14.0))
                        .color(DIM),
                );
                ui.add_space(10.0);
                egui::ScrollArea::vertical().auto_shrink(false).show(ui, |ui| {
                    ui.spacing_mut().item_spacing.y = 6.0;
                    for i in 0..self.rows.len() {
                        self.row(i, ui);
                    }
                });
            });
    }
}

fn button(text: &str, main: bool) -> egui::Button<'_> {
    let (fill, color) = if main { (ACCENT, BG) } else { (BUTTON, TEXT) };
    egui::Button::new(RichText::new(text).font(head(13.5)).color(color)).fill(fill).corner_radius(3).min_size(vec2(58.0, 31.0))
}

fn pill(ui: &mut egui::Ui, source: Option<Source>) {
    let (color, text) = match source {
        Some(Source::Stored) => (GREEN, "stored"),
        Some(Source::Env) => (ACCENT, "from environment"),
        None => (DIM, "not set"),
    };
    egui::Frame::new().fill(color.gamma_multiply(0.14)).corner_radius(3).inner_margin(Margin::symmetric(8, 2)).show(ui, |ui| {
        ui.label(RichText::new(text).size(size(12.0)).color(color));
    });
}

/// The wordmark of the terminal, drawn as squares: white, with the orange dot on its i
fn logo(ui: &mut egui::Ui) {
    const PX: f32 = 3.0;
    let art: Vec<Vec<char>> = include_str!("../../../desktop/banner.txt").lines().map(|l| l.chars().collect()).collect();
    let width = art.iter().map(Vec::len).max().unwrap_or(0) as f32;
    let (area, _) = ui.allocate_exact_size(vec2(width * PX, art.len() as f32 * 2.0 * PX), Sense::hover());
    let last = art.first().map_or(0, Vec::len);
    for (row, line) in art.iter().enumerate() {
        for (col, c) in line.iter().enumerate() {
            let (top, rows) = match c {
                '█' => (0.0, 2.0),
                '▀' => (0.0, 1.0),
                '▄' => (1.0, 1.0),
                _ => continue,
            };
            let at = area.min + vec2(col as f32 * PX, (row as f32 * 2.0 + top) * PX);
            // In the first row there are only the dot and the l
            let color = if row == 0 && col + 2 < last { ACCENT } else { Color32::WHITE };
            ui.painter().rect_filled(egui::Rect::from_min_size(at, vec2(PX, rows * PX)), 0.0, color);
        }
    }
}

/// The built-in font, or your own: body.ttf and head.ttf in the folder "fonts" next to the programs' folder
fn fonts(ctx: &egui::Context) {
    let mut fonts = egui::FontDefinitions::default();
    let own = std::env::current_exe().ok().and_then(|p| Some(p.parent()?.parent()?.join("fonts")));
    let mut use_own = |file: &str, families: &[FontFamily]| {
        let Some(data) = own.as_ref().and_then(|d| std::fs::read(d.join(file)).ok()) else { return };
        OWN_FONTS.store(true, Ordering::Relaxed);
        fonts.font_data.insert(file.into(), std::sync::Arc::new(egui::FontData::from_owned(data)));
        for family in families {
            fonts.families.entry(family.clone()).or_default().insert(0, file.into());
        }
    };
    use_own("body.ttf", &[FontFamily::Proportional, FontFamily::Monospace]);
    let name = FontFamily::Name("head".into());
    use_own("head.ttf", std::slice::from_ref(&name));
    let rest = fonts.families.get(&FontFamily::Proportional).cloned().unwrap_or_default();
    fonts.families.entry(name).or_default().extend(rest);
    ctx.set_fonts(fonts);
}

fn style(ctx: &egui::Context) {
    fonts(ctx);
    ctx.set_theme(egui::Theme::Dark);
    ctx.all_styles_mut(|s| {
        s.spacing.item_spacing = vec2(8.0, 4.0);
        s.spacing.button_padding = vec2(10.0, 5.0);
        for font in s.text_styles.values_mut() {
            font.size = size(font.size.max(13.5));
        }
        let v = &mut s.visuals;
        v.panel_fill = BG;
        v.text_edit_bg_color = Some(FIELD);
        v.selection.bg_fill = ACCENT.gamma_multiply(0.45);
        v.selection.stroke = Stroke::new(1.0, ACCENT);
        v.widgets.inactive.bg_stroke = Stroke::new(1.0, LINE);
        v.widgets.hovered.bg_stroke = Stroke::new(1.0, ACCENT);
        v.widgets.active.bg_stroke = Stroke::new(1.0, ACCENT);
        for w in [&mut v.widgets.inactive, &mut v.widgets.hovered, &mut v.widgets.active] {
            w.corner_radius = CornerRadius::same(3);
            w.expansion = 0.0;
        }
    });
}

/// The launcher is next to this program
fn open_nominal() -> Result<(), String> {
    let me = std::env::current_exe().and_then(|p| p.canonicalize()).map_err(|e| e.to_string())?;
    let mut cmd = Command::new(me.with_file_name(format!("nominal{}", std::env::consts::EXE_SUFFIX)));
    cmd.arg("pop").stdin(Stdio::null()).stdout(Stdio::null()).stderr(Stdio::null());
    if let Some(home) = std::env::home_dir() {
        cmd.arg(home);
    }
    check::no_window(&mut cmd);
    match cmd.status() {
        Ok(s) if s.success() => Ok(()),
        Ok(_) => Err("Could not open the terminal. Run: nominal doctor".into()),
        Err(e) => Err(format!("Could not start nominal: {e}")),
    }
}

fn main() -> eframe::Result {
    let icon = eframe::icon_data::from_png_bytes(include_bytes!("../../../desktop/nominal.png")).unwrap_or_default();
    let size: Vec2 = vec2(720.0, 820.0);
    let options = eframe::NativeOptions {
        viewport: egui::ViewportBuilder::default()
            .with_title("Nominal Setup")
            .with_app_id("nominal-setup")
            .with_inner_size(size)
            .with_min_inner_size(vec2(560.0, 420.0))
            .with_clamp_size_to_monitor_size(true)
            .with_icon(icon),
        centered: true,
        ..Default::default()
    };
    let result = eframe::run_native("nominal-setup", options, Box::new(|cc| Ok(Box::new(App::new(cc)))));
    if let Err(e) = &result {
        // Without a console nobody would see it
        let _ = std::fs::write(std::env::temp_dir().join("nominal-setup.log"), e.to_string());
    }
    result
}

#[cfg(test)]
mod tests {
    use super::*;
    use egui_kittest::{
        Harness,
        kittest::{NodeT, Queryable},
    };

    const VIBE: usize = 0;
    const CLAUDE: usize = 4;

    fn window() -> Harness<'static, App> {
        Harness::builder().with_size(vec2(720.0, 900.0)).build_eframe(|cc| App::new(cc))
    }
    /// The button with this text in the row of a key; rows without it don't count
    fn click(w: &mut Harness<App>, text: &str, nth: usize) {
        w.get_all_by_label(text).nth(nth).unwrap().click();
        w.run_steps(3);
    }
    fn paste(w: &mut Harness<App>, row: usize, text: &str) {
        use egui::accesskit::Role::{PasswordInput, TextInput};
        let mut fields: Vec<_> = w.query_all_by_role(TextInput).chain(w.query_all_by_role(PasswordInput)).collect();
        fields.sort_by(|a, b| a.rect().top().total_cmp(&b.rect().top()));
        fields[row].focus();
        fields[row].type_text(text);
        w.run_steps(3);
    }
    fn note(w: &mut Harness<App>, row: usize) -> String {
        for _ in 0..100 {
            w.run_steps(1);
            if !w.state().rows[row].testing {
                break;
            }
            std::thread::sleep(std::time::Duration::from_millis(20));
        }
        w.state().rows[row].note.as_ref().map(|n| n.1.clone()).unwrap_or_default()
    }
    fn stored(row: usize) -> Option<String> {
        nominal_keys::get(&KEYS[row]).map(|k| k.0)
    }

    #[test]
    fn save_test_remove_start() {
        let place = std::env::temp_dir().join(format!("nominal-setup-test-{}", std::process::id()));
        // SAFETY: no other test here reads the environment.
        unsafe {
            for k in &KEYS {
                std::env::remove_var(k.var);
            }
            std::env::remove_var("MISTRAL_API_KEY");
            std::env::set_var("NOMINAL_KEY_STORE", &place);
            std::env::set_var("NOMINAL_SETUP_WAITS", "1");
        }
        let mut w = window();
        assert!(w.get_by_label("Start").accesskit_node().is_disabled(), "no key, no start");

        paste(&mut w, VIBE, "good-key");
        click(&mut w, "Save", VIBE);
        assert_eq!(stored(VIBE).as_deref(), Some("good-key"));
        assert!(note(&mut w, VIBE).contains("works"));
        assert!(w.state().rows[VIBE].input.is_empty(), "the key doesn't stay on the screen");

        paste(&mut w, CLAUDE, "not-a-claude-key");
        click(&mut w, "Save", CLAUDE);
        assert!(note(&mut w, CLAUDE).contains("start with sk-ant-"));
        assert_eq!(stored(CLAUDE), None);

        paste(&mut w, VIBE, "refused-key");
        click(&mut w, "Save", VIBE);
        assert!(note(&mut w, VIBE).contains("does not accept"));
        w.state_mut().rows[VIBE].note = None;
        click(&mut w, "Test", 0);
        assert!(note(&mut w, VIBE).contains("does not accept"));

        // A new window finds the stored key
        let mut w = window();
        assert!(w.state().rows[VIBE].source == Some(Source::Stored));
        click(&mut w, "Start", 0);
        let closed = w.output().viewport_output.values().any(|v| v.commands.contains(&egui::ViewportCommand::Close));
        assert!(closed || w.state().footer.is_none());

        click(&mut w, "Remove", 0);
        assert!(stored(VIBE).is_some(), "the first click only asks");
        click(&mut w, "Sure?", 0);
        assert_eq!(stored(VIBE), None);
        assert_eq!(note(&mut w, VIBE), "Removed.");
        let _ = if place.is_dir() { std::fs::remove_dir_all(&place) } else { std::fs::remove_file(&place) };
    }
}
