use anyhow::Result;
use serde::{Deserialize, Serialize};
use std::{
    env, fs,
    io::Read,
    path::{Path, PathBuf},
    sync::atomic::{AtomicBool, Ordering},
};

static HARDWARE: AtomicBool = AtomicBool::new(true);

pub fn hardware_enabled() -> bool {
    HARDWARE.load(Ordering::Relaxed) && env::var_os("QVRPLAY_SOFTWARE").is_none()
}

#[derive(Debug, Default, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum Language {
    Pl,
    #[default]
    #[serde(other)]
    En,
}

#[derive(Debug, Default, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum Theme {
    Light,
    #[default]
    #[serde(other)]
    Dark,
}

#[derive(Debug, Default, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum Accent {
    Blue,
    Red,
    Violet,
    Pink,
    Lemon,
    #[default]
    #[serde(other)]
    Green,
}

#[derive(Debug, Default, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum LiveQuality {
    High,
    Sub,
    #[default]
    #[serde(other)]
    Auto,
}

#[derive(Serialize, Deserialize)]
#[serde(default)]
pub struct General {
    pub snapshot_dir: String,
    pub yolo_model: String,
    pub yolo_classes: String,
    pub yolo_confidence: u8,
    pub yolo_hardware: bool,
    pub language: Language,
    pub theme: Theme,
    pub accent: Accent,
    pub keep_streams: bool,
    pub animations: bool,
    pub show_timestamp: bool,
    pub show_bitrate: bool,
    pub live_quality: LiveQuality,
    pub mcp: bool,
    pub mcp_control: bool,
    pub audio: bool,
    pub hardware: bool,
    pub parallel: usize,
}

impl Default for General {
    fn default() -> Self {
        Self {
            snapshot_dir: String::new(),
            yolo_model: String::new(),
            yolo_classes: String::new(),
            yolo_confidence: 40,
            yolo_hardware: false,
            language: Language::En,
            theme: Theme::Dark,
            accent: Accent::Green,
            keep_streams: false,
            animations: true,
            show_timestamp: true,
            show_bitrate: false,
            live_quality: LiveQuality::Auto,
            mcp: false,
            mcp_control: false,
            audio: false,
            hardware: true,
            parallel: 4,
        }
    }
}

impl General {
    fn load(dir: &Path) -> Self {
        fs::File::open(dir.join("settings.json"))
            .ok()
            .and_then(|f| serde_json::from_reader(f.take(65536)).ok())
            .unwrap_or_default()
    }

    pub fn apply(&mut self) {
        self.parallel = self.parallel.clamp(1, 16);
        self.yolo_confidence = self.yolo_confidence.clamp(5, 95);
        HARDWARE.store(self.hardware, Ordering::Relaxed);
    }

    pub fn startup() -> Self {
        let mut settings = config_dir().as_deref().map(Self::load).unwrap_or_default();
        settings.apply();
        settings
    }

    pub fn save(&self) -> Result<()> {
        if let Some(dir) = config_dir() {
            write_json(&dir, "settings.json", self)?;
        }
        Ok(())
    }
}

fn config_dir() -> Option<PathBuf> {
    #[cfg(feature = "smoke")]
    if *crate::demo::ENABLED {
        return env::var_os("QVRPLAY_SMOKE_DIR").map(PathBuf::from);
    }
    if *crate::demo::ENABLED || (cfg!(feature = "smoke") && env::var_os("QVRPLAY_PROBE").is_some())
    {
        return None;
    }
    directory("XDG_CONFIG_HOME", ".config")
}

#[cfg(windows)]
pub fn directory(_variable: &str, _fallback: &str) -> Option<PathBuf> {
    env::var_os("LOCALAPPDATA")
        .map(PathBuf::from)
        .filter(|p| p.is_absolute())
        .map(|p| p.join("qvrplay"))
}

#[cfg(not(windows))]
pub fn directory(variable: &str, fallback: &str) -> Option<PathBuf> {
    let base = env::var_os(variable)
        .map(PathBuf::from)
        .filter(|p| p.is_absolute())
        .or_else(|| {
            env::var_os("HOME")
                .map(PathBuf::from)
                .filter(|p| p.is_absolute())
                .map(|p| p.join(fallback))
        })?;
    Some(base.join("qvrplay"))
}

pub fn create_private_directory(dir: &Path) -> Result<()> {
    let mut builder = fs::DirBuilder::new();
    #[cfg(unix)]
    {
        use std::os::unix::fs::DirBuilderExt;
        builder.mode(0o700);
    }
    builder.recursive(true).create(dir)?;
    Ok(())
}

pub fn write_json(dir: &Path, file: &str, value: &impl Serialize) -> Result<()> {
    create_private_directory(dir)?;
    let mut temp = tempfile::NamedTempFile::new_in(dir)?;
    serde_json::to_writer_pretty(&mut temp, value)?;
    temp.persist(dir.join(file))?;
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn load_defaults_and_saved_settings() {
        let dir = tempfile::tempdir().unwrap();
        let dir = dir.path();
        assert!(General::load(dir).hardware);
        fs::write(dir.join("settings.json"), b"{").unwrap();
        assert_eq!(General::load(dir).parallel, 4);
        fs::write(dir.join("settings.json"), br#"{"parallel":2}"#).unwrap();
        assert_eq!(General::load(dir).language, Language::En);
        assert_eq!(General::load(dir).theme, Theme::Dark);
        assert_eq!(General::load(dir).accent, Accent::Green);
        assert!(!General::load(dir).keep_streams);
        assert!(!General::load(dir).mcp && !General::load(dir).mcp_control);
        assert_eq!(General::load(dir).live_quality, LiveQuality::Auto);
        assert!(General::load(dir).animations);
        assert!(General::load(dir).show_timestamp);
        assert!(!General::load(dir).show_bitrate);
        assert!(General::load(dir).snapshot_dir.is_empty());
        assert!(General::load(dir).yolo_model.is_empty());
        assert_eq!(General::load(dir).yolo_confidence, 40);
        assert!(!General::load(dir).yolo_hardware);
        write_json(
            dir,
            "settings.json",
            &General {
                snapshot_dir: "Zdjęcia".into(),
                yolo_model: "Zwierzęta.onnx".into(),
                yolo_classes: "dog, cat".into(),
                yolo_confidence: 60,
                yolo_hardware: true,
                language: Language::Pl,
                theme: Theme::Light,
                accent: Accent::Violet,
                keep_streams: true,
                animations: false,
                show_timestamp: false,
                show_bitrate: true,
                live_quality: LiveQuality::Sub,
                mcp: true,
                mcp_control: false,
                audio: true,
                hardware: false,
                parallel: 3,
            },
        )
        .unwrap();
        let loaded = General::load(dir);
        assert!(loaded.mcp && !loaded.mcp_control);
        assert!(!loaded.hardware);
        assert_eq!(loaded.parallel, 3);
        assert_eq!(loaded.language, Language::Pl);
        assert_eq!(loaded.theme, Theme::Light);
        assert_eq!(loaded.accent, Accent::Violet);
        assert!(loaded.keep_streams);
        assert!(!loaded.animations);
        assert!(!loaded.show_timestamp);
        assert!(loaded.show_bitrate);
        assert_eq!(loaded.live_quality, LiveQuality::Sub);
        assert!(loaded.audio);
        assert_eq!(loaded.snapshot_dir, "Zdjęcia");
        assert_eq!(loaded.yolo_model, "Zwierzęta.onnx");
        assert_eq!(loaded.yolo_classes, "dog, cat");
        assert_eq!(loaded.yolo_confidence, 60);
        assert!(loaded.yolo_hardware);
    }
}
