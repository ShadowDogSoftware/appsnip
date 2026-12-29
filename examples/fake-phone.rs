//! A pretend iPhone for end-to-end tests. Never part of the app.
//!
//! Speaks the same protocol as the Mac's USB service and a real iPhone: device list, pairing
//! record, encrypted sessions, app list, icons and uninstall. The tests decide how it behaves
//! and read back what it was asked, one JSON object per line.

use plist::{Dictionary, Value};
use rustls::pki_types::{CertificateDer, PrivateKeyDer, pem::PemObject};
use rustls::{ServerConfig, ServerConnection, StreamOwned};
use serde::Deserialize;
use serde_json::json;
use std::collections::HashMap;
use std::io::{self, BufRead, Read, Result, Write};
use std::os::unix::net::{UnixListener, UnixStream};
use std::sync::{Arc, Condvar, Mutex};

const LOCKDOWN: u16 = 62078;
const APPS: u16 = 50001;
const ICONS: u16 = 50002;

#[derive(Clone, Default, Deserialize)]
#[serde(rename_all = "camelCase", default)]
struct App {
    id: String,
    name: Option<String>,
    version: Option<String>,
    build: Option<String>,
    kind: String,
    app_bytes: Option<u64>,
    data_bytes: Option<u64>,
    app_clip: bool,
}

#[derive(Clone, Default, Deserialize)]
#[serde(rename_all = "camelCase", default)]
struct Phone {
    /// One per connected phone. Empty means unplugged.
    udids: Vec<String>,
    name: String,
    locked: bool,
    trusted: bool,
    /// Apps per page of the app list.
    page: usize,
    /// Drop the connection after listing this many apps.
    truncate: Option<usize>,
    available: u64,
    apps: Vec<App>,
    /// What to do when asked to delete an app. By default it is deleted.
    deletions: HashMap<String, String>,
}

#[derive(Default)]
struct State {
    phone: Phone,
    log: Vec<String>,
    released: bool,
}

struct World {
    state: Mutex<State>,
    changed: Condvar,
    tls: Arc<ServerConfig>,
    pairing: Vec<u8>,
}

trait Wire: Read + Write + Send {}
impl<T: Read + Write + Send> Wire for T {}

fn lost<T>() -> Result<T> {
    Err(io::Error::other("connection lost"))
}

fn plist(value: serde_json::Value) -> Value {
    plist::to_value(&value).unwrap()
}

fn data(key: &str, bytes: &[u8]) -> Value {
    let mut dictionary = Dictionary::new();
    dictionary.insert(key.into(), Value::Data(bytes.to_vec()));
    Value::Dictionary(dictionary)
}

fn xml(value: &Value) -> Vec<u8> {
    let mut bytes = Vec::new();
    plist::to_writer_xml(&mut bytes, value).unwrap();
    bytes
}

fn read_body(wire: &mut (impl Read + ?Sized), size: usize) -> Result<Dictionary> {
    if size > 1 << 20 {
        return lost();
    }
    let mut body = vec![0; size];
    wire.read_exact(&mut body)?;
    match plist::from_bytes::<Value>(&body) {
        Ok(Value::Dictionary(message)) => Ok(message),
        _ => lost(),
    }
}

fn read_mux(wire: &mut UnixStream) -> Result<(u32, Dictionary)> {
    let mut head = [0; 16];
    wire.read_exact(&mut head)?;
    let word = |at: usize| u32::from_le_bytes(head[at..at + 4].try_into().unwrap());
    let body = read_body(wire, (word(0) as usize).saturating_sub(16))?;
    Ok((word(12), body))
}

fn write_mux(wire: &mut UnixStream, tag: u32, value: &Value) -> Result<()> {
    let body = xml(value);
    let mut packet = Vec::new();
    for word in [body.len() as u32 + 16, 1, 8, tag] {
        packet.extend(word.to_le_bytes());
    }
    packet.extend(body);
    wire.write_all(&packet)
}

fn read_frame(wire: &mut dyn Wire) -> Result<Dictionary> {
    let mut size = [0; 4];
    wire.read_exact(&mut size)?;
    read_body(wire, u32::from_be_bytes(size) as usize)
}

fn write_frame(wire: &mut dyn Wire, value: &Value) -> Result<()> {
    let body = xml(value);
    wire.write_all(&(body.len() as u32).to_be_bytes())?;
    wire.write_all(&body)?;
    wire.flush()
}

fn text<'a>(message: &'a Dictionary, key: &str) -> &'a str {
    message.get(key).and_then(Value::as_string).unwrap_or("")
}

impl World {
    fn phone(&self) -> Phone {
        self.state.lock().unwrap().phone.clone()
    }

    fn log(&self, line: String) {
        self.state.lock().unwrap().log.push(line);
    }

    fn encrypt(&self, stream: UnixStream) -> Result<Box<dyn Wire>> {
        let session = ServerConnection::new(self.tls.clone()).map_err(io::Error::other)?;
        Ok(Box::new(StreamOwned::new(session, stream)))
    }

    /// The Mac's USB service: list phones, hand out the pairing record or open a port.
    fn mux(&self, mut stream: UnixStream) -> Result<()> {
        loop {
            let (tag, message) = read_mux(&mut stream)?;
            let phone = self.phone();
            let reply = match text(&message, "MessageType") {
                "ListDevices" => {
                    let devices: Vec<_> = (1..)
                        .zip(&phone.udids)
                        .map(|(id, udid)| {
                            json!({"DeviceID":id, "MessageType":"Attached", "Properties":
                                {"ConnectionType":"USB", "DeviceID":id, "SerialNumber":udid}})
                        })
                        .collect();
                    plist(json!({"DeviceList":devices}))
                }
                "ReadPairRecord" => data("PairRecordData", &self.pairing),
                "Connect" => {
                    let port = message
                        .get("PortNumber")
                        .and_then(Value::as_unsigned_integer);
                    let port = u16::from_be(port.unwrap_or(0) as u16);
                    let status = if phone.udids.is_empty() { 2 } else { 0 };
                    write_mux(
                        &mut stream,
                        tag,
                        &plist(json!({"MessageType":"Result", "Number":status})),
                    )?;
                    return match (status, port) {
                        (0, LOCKDOWN) => self.lockdown(stream),
                        (0, APPS) => self.apps(&mut *self.encrypt(stream)?),
                        (0, ICONS) => self.icons(&mut *self.encrypt(stream)?),
                        _ => lost(),
                    };
                }
                _ => plist(json!({"MessageType":"Result", "Number":1})),
            };
            write_mux(&mut stream, tag, &reply)?;
        }
    }

    fn lockdown(&self, stream: UnixStream) -> Result<()> {
        let mut plain = Some(stream.try_clone()?);
        let mut wire: Box<dyn Wire> = Box::new(stream);
        loop {
            let message = read_frame(&mut *wire)?;
            let phone = self.phone();
            let secure = plain.is_none();
            let reply = match text(&message, "Request") {
                "StartSession" if phone.locked => json!({"Error":"PasswordProtected"}),
                "StartSession" if !phone.trusted => json!({"Error":"InvalidHostID"}),
                "StartSession" => {
                    let Some(stream) = plain.take() else {
                        return lost();
                    };
                    let reply = json!({"EnableSessionSSL":true, "SessionID":"session"});
                    write_frame(&mut *wire, &plist(reply))?;
                    wire = self.encrypt(stream)?;
                    continue;
                }
                "GetValue" if text(&message, "Key") == "ProductVersion" => json!({"Value":"27.3"}),
                // Private values need an encrypted session, as on a real phone.
                "GetValue" if secure => match text(&message, "Key") {
                    "DeviceClass" => json!({"Value":"iPhone"}),
                    "ProductType" => json!({"Value":"iPhone17,1"}),
                    "UniqueDeviceID" => json!({"Value":phone.udids.first()}),
                    "SerialNumber" => json!({"Value":"FAKESERIAL1"}),
                    "BuildVersion" => json!({"Value":"27D1"}),
                    "DeviceName" => json!({"Value":phone.name}),
                    "AmountDataAvailable" => json!({"Value":phone.available}),
                    _ => json!({"Error":"MissingValue"}),
                },
                "StartService" if secure => match text(&message, "Service") {
                    "com.apple.mobile.installation_proxy" => {
                        json!({"Port":APPS, "EnableServiceSSL":true})
                    }
                    "com.apple.springboardservices" => {
                        json!({"Port":ICONS, "EnableServiceSSL":true})
                    }
                    _ => json!({"Error":"InvalidService"}),
                },
                "StopSession" => json!({"Request":"StopSession"}),
                _ => json!({"Error":"InvalidRequest"}),
            };
            write_frame(&mut *wire, &plist(reply))?;
        }
    }

    fn icons(&self, wire: &mut dyn Wire) -> Result<()> {
        loop {
            let message = read_frame(wire)?;
            let reply = if text(&message, "command") == "getIconPNGData" {
                data("pngData", include_bytes!("fake-icon.png"))
            } else {
                plist(json!({"Error":"InvalidRequest"}))
            };
            write_frame(wire, &reply)?;
        }
    }

    fn apps(&self, wire: &mut dyn Wire) -> Result<()> {
        loop {
            let message = read_frame(wire)?;
            match text(&message, "Command") {
                "Browse" => self.browse(wire)?,
                "Uninstall" => self.uninstall(wire, text(&message, "ApplicationIdentifier"))?,
                other => {
                    self.log(format!("unexpected {other}"));
                    return lost();
                }
            }
        }
    }

    fn browse(&self, wire: &mut dyn Wire) -> Result<()> {
        self.log("browse".into());
        let phone = self.phone();
        let mut sent = 0;
        for page in phone.apps.chunks(phone.page.max(1)) {
            if phone.truncate.is_some_and(|limit| sent >= limit) {
                return lost();
            }
            let list: Vec<_> = page.iter().map(row).collect();
            let reply = json!({"Status":"BrowsingApplications", "CurrentIndex":sent,
                "CurrentAmount":page.len(), "Total":phone.apps.len(), "CurrentList":list});
            write_frame(wire, &plist(reply))?;
            sent += page.len();
        }
        write_frame(wire, &plist(json!({"Status":"Complete"})))
    }

    fn uninstall(&self, wire: &mut dyn Wire, id: &str) -> Result<()> {
        self.log(format!("uninstall {id}"));
        let action = self.phone().deletions.get(id).cloned().unwrap_or_default();
        if action == "wait" {
            let state = self.state.lock().unwrap();
            drop(
                self.changed
                    .wait_while(state, |state| !state.released)
                    .unwrap(),
            );
        }
        if action == "refuse" {
            let reply = json!({"Error":"APIInternalError", "ErrorDescription":"Not allowed"});
            return write_frame(wire, &plist(reply));
        }
        if action != "ignore" {
            let phone = &mut self.state.lock().unwrap().phone;
            if let Some(index) = phone.apps.iter().position(|app| app.id == id) {
                let app = phone.apps.remove(index);
                phone.available += app.app_bytes.unwrap_or(0) + app.data_bytes.unwrap_or(0);
            }
            match action.as_str() {
                "update-another" => phone.apps[0].version = Some("99".into()),
                // Both lose the reply after the app is gone.
                "unplug" => {
                    phone.udids.clear();
                    return lost();
                }
                "hang-up" => return lost(),
                _ => {}
            }
        }
        let progress = json!({"Status":"RemovingApplication", "PercentComplete":60});
        write_frame(wire, &plist(progress))?;
        write_frame(wire, &plist(json!({"Status":"Complete"})))
    }
}

fn row(app: &App) -> serde_json::Value {
    let mut row = json!({
        "CFBundleIdentifier":app.id, "CFBundleDisplayName":app.name,
        "CFBundleShortVersionString":app.version, "CFBundleVersion":app.build,
        "ApplicationType":app.kind, "StaticDiskUsage":app.app_bytes,
        "DynamicDiskUsage":app.data_bytes, "IsAppClip":app.app_clip,
    });
    // iOS leaves out what it doesn't know.
    row.as_object_mut()
        .unwrap()
        .retain(|_, value| !value.is_null());
    row
}

/// Usage: fake-phone <socket> <certificate.pem> <key.pem>
fn main() {
    let args: Vec<_> = std::env::args().skip(1).collect();
    let [socket, certificate, key] = &args[..] else {
        panic!("Usage: fake-phone <socket> <certificate.pem> <key.pem>");
    };
    let certificate = std::fs::read(certificate).unwrap();
    let key = std::fs::read(key).unwrap();
    // The library behind the real helpers uses this provider too.
    #[allow(deprecated)]
    let tls = ServerConfig::builder_with_provider(rustls::crypto::ring::default_provider().into())
        .with_safe_default_protocol_versions()
        .unwrap()
        .with_no_client_auth()
        .with_single_cert(
            vec![CertificateDer::from_pem_slice(&certificate).unwrap()],
            PrivateKeyDer::from_pem_slice(&key).unwrap(),
        )
        .unwrap();
    // One throwaway certificate plays the phone, the Mac and the authority that signed both.
    let mut pairing = Dictionary::new();
    for name in ["DeviceCertificate", "HostCertificate", "RootCertificate"] {
        pairing.insert(name.into(), Value::Data(certificate.clone()));
    }
    for name in ["HostPrivateKey", "RootPrivateKey"] {
        pairing.insert(name.into(), Value::Data(key.clone()));
    }
    for name in ["SystemBUID", "HostID", "WiFiMACAddress"] {
        pairing.insert(name.into(), "FAKE".into());
    }
    let world = Arc::new(World {
        state: Mutex::default(),
        changed: Condvar::new(),
        tls: tls.into(),
        pairing: xml(&Value::Dictionary(pairing)),
    });
    let listener = UnixListener::bind(socket).unwrap();
    let server = world.clone();
    std::thread::spawn(move || {
        for stream in listener.incoming().flatten() {
            let world = server.clone();
            // An error is only a dropped connection.
            std::thread::spawn(move || world.mux(stream).err());
        }
    });
    println!("{}", json!({"ready":true}));
    for line in io::stdin().lock().lines().map_while(|line| line.ok()) {
        let mut command: serde_json::Value = serde_json::from_str(&line).unwrap();
        let mut state = world.state.lock().unwrap();
        if let Some(phone) = command.get_mut("phone") {
            state.phone = serde_json::from_value(phone.take()).unwrap();
            state.released = false;
        }
        if command.get("release").is_some() {
            state.released = true;
            world.changed.notify_all();
        }
        let apps: Vec<_> = state.phone.apps.iter().map(|app| &app.id).collect();
        println!("{}", json!({"log":state.log, "apps":apps}));
    }
}
