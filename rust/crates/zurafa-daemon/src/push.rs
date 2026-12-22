//! Phones that asked for agent notifications. The iOS app registers its APNs token here; the Mac
//! app reads the list and sends each notification through the push relay.
#[cfg(unix)]
use std::os::unix::fs::OpenOptionsExt;
#[cfg(windows)]
use crate::win::Mode;
use serde::{Deserialize, Serialize};
use std::{fs, io::Write, path::PathBuf, time::{Duration, Instant}};

#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
pub struct Device {
    /// APNs device token, hex.
    pub token: String,
    /// Development builds get pushes through Apple's sandbox.
    #[serde(default)]
    pub sandbox: bool,
    #[serde(default)]
    pub name: String,
    /// ActivityKit push-to-start token, hex.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub start_token: Option<String>,
    /// Push token of the phone's running Live Activity, hex; registering "" clears it.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub activity_token: Option<String>,
}

const MAX_DEVICES: usize = 32;
/// How long a `ui.present` from the iPhone app holds pushes back: its 30 s heartbeat plus slack.
const PRESENT: Duration = Duration::from_secs(45);

pub struct Devices {
    path: PathBuf,
    list: Vec<Device>,
    /// When the iPhone app last said it is open. One per daemon: an open phone silences the others too.
    present: Option<Instant>,
}

impl Devices {
    pub fn load() -> Self {
        Self::at(crate::data_dir().join("push-devices.json"))
    }

    fn at(path: PathBuf) -> Self {
        // A missing or broken file only means no phone gets notified until it registers again.
        let list = fs::read(&path).ok().and_then(|b| serde_json::from_slice(&b).ok()).unwrap_or_default();
        Self { path, list, present: None }
    }

    pub fn list(&self) -> Vec<Device> {
        self.list.clone()
    }

    /// Registers a phone, or updates one with the same token: fields in `fields` overwrite, absent ones are kept.
    pub fn register(&mut self, fields: serde_json::Value) -> Result<(), String> {
        let mut merged = fields["token"]
            .as_str()
            .and_then(|t| self.list.iter().find(|d| d.token == t))
            .map(|d| serde_json::to_value(d).unwrap())
            .unwrap_or_else(|| serde_json::json!({}));
        for (k, v) in fields.as_object().ok_or("invalid push device")? {
            merged[k] = v.clone();
        }
        let mut device: Device = serde_json::from_value(merged).map_err(|e| e.to_string())?;
        let hex = |t: &str| t.len() >= 32 && t.len() <= 200 && t.bytes().all(|b| b.is_ascii_hexdigit());
        if !hex(&device.token)
            || device.start_token.as_deref().is_some_and(|t| !hex(t))
            || device.activity_token.as_deref().is_some_and(|t| !t.is_empty() && !hex(t))
        {
            return Err("invalid push token".into());
        }
        if device.activity_token.as_deref() == Some("") {
            device.activity_token = None;
        }
        // One entry per phone: a reinstall gets a new token under the same name.
        self.list.retain(|d| d.token != device.token && (device.name.is_empty() || d.name != device.name));
        self.list.push(device);
        if self.list.len() > MAX_DEVICES {
            self.list.remove(0); // the phone that registered longest ago
        }
        self.save()
    }

    /// The iPhone app is open (`away` false, every 30 s) or just left the foreground (`away` true).
    pub fn present(&mut self, away: bool) {
        self.present = (!away).then(Instant::now);
    }

    /// The iPhone app is open now: the Mac app sends it no notifications.
    pub fn phone_open(&self) -> bool {
        self.present.is_some_and(|t| t.elapsed() < PRESENT)
    }

    pub fn unregister(&mut self, token: &str) -> Result<(), String> {
        self.list.retain(|d| d.token != token);
        self.save()
    }

    fn save(&self) -> Result<(), String> {
        if let Some(dir) = self.path.parent() {
            fs::create_dir_all(dir).map_err(|e| e.to_string())?;
        }
        let tmp = self.path.with_extension("json.tmp");
        // Whoever knows a token can push to that phone. A leftover temp file would keep its old mode.
        let _ = fs::remove_file(&tmp);
        let mut file = fs::OpenOptions::new().write(true).create_new(true).mode(0o600).open(&tmp).map_err(|e| e.to_string())?;
        file.write_all(&serde_json::to_vec_pretty(&self.list).map_err(|e| e.to_string())?).map_err(|e| e.to_string())?;
        fs::rename(tmp, &self.path).map_err(|e| e.to_string())
    }
}

#[cfg(all(test, unix))]
mod tests {
    use super::*;

    #[test]
    fn registers_once_per_phone_and_persists() {
        let path = std::env::temp_dir().join(format!("zurafa-push-{}.json", std::process::id()));
        let device = |token: &str| Device { token: token.into(), sandbox: true, name: "iPhone".into(), start_token: None, activity_token: None };
        let json = |token: &str| serde_json::to_value(device(token)).unwrap();
        let mut devices = Devices::at(path.clone());
        devices.register(json(&"a".repeat(64))).unwrap();
        devices.register(json(&"b".repeat(64))).unwrap();
        assert_eq!(Devices::at(path.clone()).list(), vec![device(&"b".repeat(64))]);
        use std::os::unix::fs::PermissionsExt;
        assert_eq!(fs::metadata(&path).unwrap().permissions().mode() & 0o777, 0o600);
        for i in 0..40 {
            devices.register(serde_json::json!({"token": format!("{i:064x}"), "name": format!("phone {i}")})).unwrap();
        }
        assert_eq!((devices.list().len(), devices.list()[0].name.as_str()), (MAX_DEVICES, "phone 8"));
        devices.list = vec![device(&"b".repeat(64))];
        assert!(devices.register(json("not-hex")).is_err());
        devices.unregister(&"b".repeat(64)).unwrap();
        assert!(Devices::at(path.clone()).list().is_empty());
        let _ = fs::remove_file(path);
    }

    #[test]
    fn open_phone_holds_pushes_for_45_s_until_it_leaves() {
        let mut devices = Devices::at(std::env::temp_dir().join("zurafa-push-present-unused.json"));
        assert!(!devices.phone_open(), "never heard from: push");
        devices.present(false);
        assert!(devices.phone_open());
        devices.present(true);
        assert!(!devices.phone_open(), "left the app: push at once");
        devices.present = Instant::now().checked_sub(Duration::from_secs(46));
        assert!(!devices.phone_open(), "no heartbeat for 45 s (crash, lost connection): push again");
    }

    #[test]
    fn merges_live_activity_tokens() {
        let path = std::env::temp_dir().join(format!("zurafa-push-merge-{}.json", std::process::id()));
        let (token, start, activity) = ("a".repeat(64), "c".repeat(64), "d".repeat(64));
        let mut devices = Devices::at(path.clone());
        devices.register(serde_json::json!({"token": token, "sandbox": true, "name": "iPhone", "start_token": start})).unwrap();
        devices.register(serde_json::json!({"token": token, "activity_token": activity})).unwrap();
        let full = Device { token: token.clone(), sandbox: true, name: "iPhone".into(), start_token: Some(start.clone()), activity_token: Some(activity) };
        assert_eq!(Devices::at(path.clone()).list(), vec![full.clone()]);
        devices.register(serde_json::json!({"token": token, "activity_token": ""})).unwrap();
        assert_eq!(devices.list(), vec![Device { activity_token: None, ..full.clone() }]);
        assert!(devices.register(serde_json::json!({"token": token, "start_token": "zz"})).is_err());
        assert!(devices.register(serde_json::json!({"token": token, "start_token": ""})).is_err());
        assert!(devices.register(serde_json::json!({"token": token, "activity_token": "not-hex"})).is_err());
        assert_eq!(devices.list(), vec![Device { activity_token: None, ..full }]);
        let _ = fs::remove_file(path);
    }
}
