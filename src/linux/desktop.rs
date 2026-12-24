//! Which desktop this session runs, for tools that need its own interface.

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Desktop {
    Hyprland,
    Sway,
    Kde,
    Gnome,
    /// Another Wayland compositor.
    Wayland,
    X11,
}

pub fn current() -> Desktop {
    detect(|name| std::env::var(name).ok().filter(|v| !v.is_empty()))
}
fn detect(var: impl Fn(&str) -> Option<String>) -> Desktop {
    if var("WAYLAND_DISPLAY").is_none() {
        return Desktop::X11;
    }
    let names = var("XDG_CURRENT_DESKTOP")
        .unwrap_or_default()
        .to_lowercase();
    let named = |name| names.split(':').any(|n| n == name);
    // The sockets are proof; the names can be inherited or changed.
    if var("HYPRLAND_INSTANCE_SIGNATURE").is_some() {
        Desktop::Hyprland
    } else if var("SWAYSOCK").is_some() {
        Desktop::Sway
    } else if named("kde") || var("KDE_FULL_SESSION").is_some() {
        Desktop::Kde
    } else if named("gnome") || named("ubuntu") {
        Desktop::Gnome
    } else {
        Desktop::Wayland
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn detects_the_desktop() {
        for (vars, want) in [
            (
                &[("DISPLAY", ":0"), ("XDG_CURRENT_DESKTOP", "KDE")][..],
                Desktop::X11,
            ),
            (
                &[
                    ("WAYLAND_DISPLAY", "wayland-1"),
                    ("HYPRLAND_INSTANCE_SIGNATURE", "x"),
                ],
                Desktop::Hyprland,
            ),
            (
                &[("WAYLAND_DISPLAY", "wayland-1"), ("SWAYSOCK", "/run/s")],
                Desktop::Sway,
            ),
            (
                &[
                    ("WAYLAND_DISPLAY", "wayland-0"),
                    ("XDG_CURRENT_DESKTOP", "KDE"),
                ],
                Desktop::Kde,
            ),
            (
                &[
                    ("WAYLAND_DISPLAY", "wayland-0"),
                    ("XDG_CURRENT_DESKTOP", "ubuntu:GNOME"),
                ],
                Desktop::Gnome,
            ),
            (
                &[
                    ("WAYLAND_DISPLAY", "wayland-0"),
                    ("XDG_CURRENT_DESKTOP", "niri"),
                ],
                Desktop::Wayland,
            ),
        ] {
            let get = |n: &str| vars.iter().find(|v| v.0 == n).map(|v| v.1.to_owned());
            assert_eq!(detect(get), want, "{vars:?}");
        }
    }
}
