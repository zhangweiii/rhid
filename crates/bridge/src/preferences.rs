use rhid_core::Preferences;
use std::{
    fs,
    io::{self, Write},
    path::PathBuf,
};

/// Each worker is the single writer for its preferences. Tests without a path are ephemeral.
pub struct Store(pub Option<PathBuf>);

impl Store {
    pub fn read(&self) -> io::Result<Preferences> {
        let Some(path) = &self.0 else {
            return Ok(Preferences::default());
        };
        let bytes = match fs::read(path) {
            Err(e) if e.kind() == io::ErrorKind::NotFound => return Ok(Preferences::default()),
            data => data?,
        };
        let value: Preferences = serde_json::from_slice(&bytes)
            .map_err(|e| io::Error::new(io::ErrorKind::InvalidData, e))?;
        value
            .shortcuts
            .validate()
            .map_err(|reason| io::Error::new(io::ErrorKind::InvalidData, reason))?;
        if !value.devices.values().all(|v| v.valid()) {
            return Err(io::Error::new(io::ErrorKind::InvalidData, "设备设置无效"));
        }
        Ok(value)
    }
    pub fn save(&self, value: &Preferences) -> io::Result<()> {
        let Some(path) = &self.0 else { return Ok(()) };
        let dir = path
            .parent()
            .ok_or_else(|| io::Error::other("缺少配置目录"))?;
        fs::create_dir_all(dir)?;
        // Preserve the exact source before replacing a malformed file. If
        // reading or backing it up fails, leave it untouched and reject save.
        if let Err(e) = self.read() {
            if e.kind() != io::ErrorKind::InvalidData {
                return Err(e);
            }
            let mut backup = tempfile::Builder::new()
                .prefix("settings-invalid-")
                .suffix(".json")
                .tempfile_in(dir)?;
            backup.write_all(&fs::read(path)?)?;
            backup.as_file().sync_all()?;
            backup.keep()?;
        }
        let mut file = tempfile::NamedTempFile::new_in(dir)?;
        serde_json::to_writer_pretty(&mut file, value)?;
        file.as_file().sync_all()?;
        file.persist(path)?;
        Ok(())
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn preserve_invalid_settings_before_replacing() {
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("settings.json");
        let store = Store(Some(path.clone()));
        fs::write(&path, b"{invalid").unwrap();
        assert!(store.read().is_err());
        store.save(&Preferences::default()).unwrap();
        assert!(
            fs::read_dir(dir.path())
                .unwrap()
                .flatten()
                .any(|f| fs::read(f.path()).unwrap() == b"{invalid")
        );
        assert!(store.read().is_ok());
    }
    #[test]
    fn replace_and_reload() {
        let dir = tempfile::tempdir().unwrap();
        let store = Store(Some(dir.path().join("settings.json")));
        let mut prefs = store.read().unwrap();
        store.save(&prefs).unwrap();
        prefs.selected = Some("COM4".into());
        store.save(&prefs).unwrap();
        assert_eq!(store.read().unwrap(), prefs);
    }
}
