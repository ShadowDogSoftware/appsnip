//! Shared USB connection, identity and inventory checks for one trusted, wired iPhone.

use crate::valid_bundle;
use idevice::usbmuxd::{Connection, UsbmuxdAddr, UsbmuxdDevice};
use idevice::{
    IdeviceError, IdeviceService,
    installation_proxy::InstallationProxyClient,
    lockdown::LockdownClient,
    provider::{IdeviceProvider, UsbmuxdProvider},
};
use plist::Value;
use serde_json::json;
use std::collections::{BTreeMap, HashSet};

pub type Result<T> = std::result::Result<T, ScanFailure>;

// Only these statuses cross the process boundary. Provider messages can contain private data.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
#[repr(u8)]
pub enum ScanFailure {
    Invalid = 1,
    NoDevice = 10,
    Identity = 11,
    Trust = 12,
    Timeout = 13,
    Multiple = 14,
    DifferentPhone = 15,
    AccessDenied = 16,
    MacService = 17,
    Discovery = 18,
    Session = 19,
    Inventory = 20,
    Locked = 21,
    Recheck = 22,
    PairingLookup = 23,
    // Removal only. Nothing was sent to the phone.
    Changed = 30,
    Protected = 31,
}

use ScanFailure::{Identity, Invalid, Multiple, NoDevice};

impl ScanFailure {
    pub fn at(self, error: IdeviceError) -> Self {
        match error {
            IdeviceError::Socket(e) if e.kind() == std::io::ErrorKind::PermissionDenied => {
                Self::AccessDenied
            }
            IdeviceError::Socket(e) if e.kind() == std::io::ErrorKind::TimedOut => Self::Timeout,
            IdeviceError::Timeout => Self::Timeout,
            IdeviceError::DeviceLocked => Self::Locked,
            IdeviceError::UnknownErrorType(e) if e.starts_with("PasswordProtected") => Self::Locked,
            IdeviceError::InvalidHostID => Self::Trust,
            IdeviceError::DeviceNotFound => Self::NoDevice,
            _ => self,
        }
    }
}

pub const MAX_APPS: usize = 5000;
pub const MAX_INVENTORY: usize = 8 * 1024 * 1024;
pub const MAX_OUTPUT: usize = 32 * 1024 * 1024;

pub fn single_usb(devices: &[UsbmuxdDevice]) -> Result<&UsbmuxdDevice> {
    let mut wired = devices
        .iter()
        .filter(|d| d.connection_type == Connection::Usb);
    let phone = wired.next().ok_or(NoDevice)?;
    if wired.next().is_some() {
        return Err(Multiple);
    }
    if phone.udid.is_empty()
        || phone.udid.len() > 128
        || !phone
            .udid
            .bytes()
            .all(|b| b.is_ascii_hexdigit() || b == b'-')
        || devices
            .iter()
            .filter(|d| d.device_id == phone.device_id)
            .count()
            != 1
    {
        return Err(Identity);
    }
    Ok(phone)
}

pub fn verify(phone: &UsbmuxdDevice, class: &str, product: &str, identity: &str) -> Result<()> {
    if class != "iPhone" || !product.starts_with("iPhone") || identity != phone.udid {
        return Err(Identity);
    }
    Ok(())
}

pub fn attributes() -> Value {
    let fields = [
        "CFBundleIdentifier",
        "CFBundleDisplayName",
        "CFBundleName",
        "CFBundleShortVersionString",
        "CFBundleVersion",
        "ApplicationType",
        "IsAppClip",
        "IsDemotedApp",
        "StaticDiskUsage",
        "DynamicDiskUsage",
    ];
    let mut opts = plist::Dictionary::new();
    opts.insert("ApplicationType".into(), "Any".into());
    opts.insert(
        "ReturnAttributes".into(),
        Value::Array(fields.map(Value::from).into()),
    );
    Value::Dictionary(opts)
}

// The row-only browse API also returns accumulated rows on a missing CurrentList.
// Keep the page evidence until we have observed the terminal status ourselves.
pub async fn browse_inventory(device: &mut idevice::Idevice) -> Result<Vec<Value>> {
    use ScanFailure::Inventory;

    let mut request = vec![0; 4];
    plist::to_writer_xml(
        &mut request,
        &json!({"Command":"Browse", "ClientOptions":attributes()}),
    )
    .map_err(|_| Inventory)?;
    let size = u32::try_from(request.len() - 4).map_err(|_| Inventory)?;
    request[..4].copy_from_slice(&size.to_be_bytes());
    device
        .send_raw(&request)
        .await
        .map_err(|e| Inventory.at(e))?;

    let mut rows = Vec::new();
    let mut total = None;
    let mut budget = MAX_OUTPUT;
    loop {
        let header = device.read_raw(4).await.map_err(|e| Inventory.at(e))?;
        let size = u32::from_be_bytes(header.try_into().map_err(|_| Inventory)?) as usize;
        if size == 0 || size > MAX_INVENTORY {
            return Err(Inventory);
        }
        budget = budget.checked_sub(size).ok_or(Inventory)?;
        let bytes = device.read_raw(size).await.map_err(|e| Inventory.at(e))?;
        let mut page: plist::Dictionary = plist::from_bytes(&bytes).map_err(|_| Inventory)?;
        if let Some(error) = page.get("Error") {
            return Err(match error.as_string() {
                Some("DeviceLocked") => ScanFailure::Locked,
                Some("InvalidHostID") => ScanFailure::Trust,
                _ => Inventory,
            });
        }
        if page.contains_key("ErrorDescription") || page.contains_key("ErrorString") {
            return Err(Inventory);
        }
        let complete = match page.get("Status").and_then(Value::as_string) {
            Some("BrowsingApplications") => false,
            Some("Complete") => true,
            _ => return Err(Inventory),
        };
        let list = match page.remove("CurrentList") {
            Some(Value::Array(list)) => list,
            None if complete => Vec::new(),
            _ => return Err(Inventory),
        };
        if !complete && list.is_empty() {
            return Err(Inventory);
        }
        for (field, expected) in [("CurrentIndex", rows.len()), ("CurrentAmount", list.len())] {
            if list.is_empty() && !page.contains_key(field) {
                continue;
            }
            if page.get(field).and_then(Value::as_unsigned_integer) != Some(expected as u64) {
                return Err(Inventory);
            }
        }
        if let Some(count) = page.get("Total") {
            let count = count.as_unsigned_integer().ok_or(Inventory)?;
            if count > MAX_APPS as u64 || total.is_some_and(|previous| previous != count) {
                return Err(Inventory);
            }
            total = Some(count);
        }
        let received = rows.len() + list.len();
        if received > MAX_APPS || total.is_some_and(|count| received as u64 > count) {
            return Err(Inventory);
        }
        rows.extend(list);
        if complete {
            if rows.is_empty() || total.is_some_and(|count| count != rows.len() as u64) {
                return Err(Inventory);
            }
            return Ok(rows);
        }
    }
}

pub fn validate_text(s: &str) -> bool {
    !s.trim().is_empty() && s.len() <= 512 && !s.chars().any(|c| {
        c.is_control() || matches!(c, '\u{061c}' | '\u{200b}'..='\u{200f}' | '\u{2028}'..='\u{202e}' | '\u{2066}'..='\u{2069}' | '\u{feff}')
    })
}

// A signal explains a protection; absence of a signal never authorizes removal.
pub fn protection_reason(id: &str, kind: Option<&str>, name: Option<&str>) -> &'static str {
    let id = id.to_ascii_lowercase();
    if id.starts_with("com.apple.") || kind == Some("System") {
        return "System or restricted";
    }
    if matches!(kind, Some("Enterprise" | "Managed")) {
        return "Work or managed";
    }
    if matches!(
        id.as_str(),
        "net.whatsapp.whatsapp" | "com.robinhood.release.robinhood" | "com.epic.mychart"
    ) {
        return "Sensitive category signal";
    }
    let label = format!("{} {}", id, name.unwrap_or_default())
        .to_ascii_lowercase()
        .replace(|c: char| !c.is_ascii_alphanumeric(), "");
    const SENSITIVE: &str = "
        bank banco pay cash credit debit card financ money wallet crypto invest trade trading
        coin chase venmo zelle amex capitalone fidelity schwab revolut wells fargo brokerage
        auth password passkey vault mfa 2fa otp token duomobile okta bitwarden dashlane
        keeper keychain verify 1pass lastpass passcode passmanager agilebits
        work enterprise business office teams slack outlook sso intune corporate companyportal
        health medical pharmacy fitness chat message signal telegram phone communication
        identity government gov security camera accessibility travel airline passport family
        emergency watch companion immigration ticket insurance recovery";
    if SENSITIVE
        .split_ascii_whitespace()
        .any(|term| label.contains(term))
    {
        return "Sensitive category signal";
    }
    // A VPN or mail keyword alone is not evidence of device management.
    if label.contains("vpn") {
        return "VPN keyword";
    }
    if label.contains("mail") {
        return "Mail keyword";
    }
    "Hard keep by bundle ID"
}

pub fn normalize(records: Vec<Value>, private: &[&str]) -> Result<Vec<serde_json::Value>> {
    if records.is_empty() || records.len() > MAX_APPS {
        return Err(Invalid);
    }
    let mut ids = HashSet::new();
    let mut inventory = BTreeMap::new();
    for record in &records {
        let app = record.as_dictionary().ok_or(Invalid)?;
        let string = |key: &str| -> Result<Option<&str>> {
            let value = app
                .get(key)
                .map(|v| v.as_string().ok_or(Invalid))
                .transpose()?;
            if let Some(field) = value {
                let folded = field.to_ascii_lowercase();
                if private
                    .iter()
                    .any(|p| !p.is_empty() && folded.contains(&p.to_ascii_lowercase()))
                {
                    return Err(Invalid);
                }
            }
            Ok(value.filter(|s| validate_text(s)))
        };
        let bytes = |key: &str| {
            app.get(key)
                .map(|v| v.as_unsigned_integer().ok_or(Invalid))
                .transpose()
        };
        let flag = |key: &str| {
            app.get(key)
                .map(|v| v.as_boolean().ok_or(Invalid))
                .transpose()
        };
        let id = string("CFBundleIdentifier")?
            .filter(|s| valid_bundle(s))
            .ok_or(Invalid)?;
        if !ids.insert(id.to_ascii_lowercase()) {
            return Err(Invalid);
        }
        let kind = string("ApplicationType")?;
        let display = string("CFBundleDisplayName")?;
        let bundle_name = string("CFBundleName")?;
        inventory.insert(
            id,
            json!({
                "bundleId": id,
                "name": display,
                "bundleName": bundle_name,
                "version": string("CFBundleShortVersionString")?,
                "build": string("CFBundleVersion")?,
                "applicationType": kind,
                "deviceFlags": {
                    "appClip": flag("IsAppClip")?,
                    "demoted": flag("IsDemotedApp")?,
                },
                "reason": protection_reason(id, kind, display.or(bundle_name)),
                "protected": true,
                "keepById": true,
                "reviewRank": null,
                "unverifiedStorage": {
                    "staticDiskUsage": bytes("StaticDiskUsage")?,
                    "dynamicDiskUsage": bytes("DynamicDiskUsage")?,
                }
            }),
        );
    }
    let apps: Vec<_> = inventory.into_values().collect();
    if serde_json::to_vec(&apps).map_err(|_| Invalid)?.len() > MAX_INVENTORY {
        return Err(Invalid);
    }
    Ok(apps)
}

/// The parts of an installation that must not change between approval and removal.
/// Sizes and icons change on a live phone, so they aren't part of its identity.
pub fn fingerprint(rows: &[serde_json::Value]) -> Vec<u8> {
    let rows: Vec<_> = rows
        .iter()
        .map(|r| {
            [
                &r["bundleId"],
                &r["version"],
                &r["build"],
                &r["applicationType"],
                &r["deviceFlags"],
            ]
        })
        .collect();
    json!(rows).to_string().into_bytes()
}

/// One verified phone. Its identifiers stay inside the helper process.
pub struct Phone {
    socket: UsbmuxdAddr,
    device: UsbmuxdDevice,
    pub provider: UsbmuxdProvider,
    pub product: String,
    pub udid: String,
    serial: String,
    pub hints: [Option<String>; 3],
    pub available: Option<u64>,
}

#[cfg(not(feature = "fake-phone"))]
fn service() -> Result<UsbmuxdAddr> {
    Ok(UsbmuxdAddr::UnixSocket("/var/run/usbmuxd".into()))
}

/// Test builds have no other address, so they can never reach a real iPhone.
#[cfg(feature = "fake-phone")]
fn service() -> Result<UsbmuxdAddr> {
    let path = std::env::var("APPSNIP_FAKE_PHONE").map_err(|_| Invalid)?;
    Ok(UsbmuxdAddr::UnixSocket(path))
}

impl Phone {
    pub async fn connect() -> Result<Self> {
        let socket = service()?;
        let mut mux = socket
            .connect(1)
            .await
            .map_err(|e| ScanFailure::MacService.at(e))?;
        let devices = mux
            .get_devices()
            .await
            .map_err(|e| ScanFailure::Discovery.at(e))?;
        let device = single_usb(&devices)?.clone();
        let provider = device.to_provider(socket.clone(), "AppSnip");
        let pairing = provider
            .get_pairing_file()
            .await
            .map_err(|e| ScanFailure::PairingLookup.at(e))?;
        let mut lock = LockdownClient::connect(&provider)
            .await
            .map_err(|e| ScanFailure::Session.at(e))?;
        lock.start_session(&pairing)
            .await
            .map_err(|e| ScanFailure::Session.at(e))?;
        let mut values = Vec::new();
        for key in [
            "DeviceClass",
            "ProductType",
            "UniqueDeviceID",
            "SerialNumber",
        ] {
            let value = lock
                .get_value(Some(key), None)
                .await
                .map_err(|e| Identity.at(e))?;
            values.push(
                value
                    .into_string()
                    .filter(|s| !s.is_empty())
                    .ok_or(Identity)?,
            );
        }
        verify(&device, &values[0], &values[1], &values[2])?;
        let mut hints = [None, None, None];
        for (hint, key) in hints
            .iter_mut()
            .zip(["BuildVersion", "DeviceName", "ProductVersion"])
        {
            *hint = lock
                .get_value(Some(key), None)
                .await
                .ok()
                .and_then(Value::into_string)
                .filter(|s| {
                    validate_text(s)
                        && !values[2..].iter().any(|private| {
                            s.to_ascii_lowercase()
                                .contains(&private.to_ascii_lowercase())
                        })
                });
        }
        // Optional. Not every iOS version reports it, and a missing value is never zero.
        let available = lock
            .get_value(Some("AmountDataAvailable"), Some("com.apple.disk_usage"))
            .await
            .ok()
            .and_then(|v| v.as_unsigned_integer());
        lock.stop_session()
            .await
            .map_err(|e| ScanFailure::Session.at(e))?;
        let [_, product, udid, serial] = values.try_into().map_err(|_| Identity)?;
        Ok(Self {
            socket,
            device,
            provider,
            product,
            udid,
            serial,
            hints,
            available,
        })
    }

    pub async fn apps_service(&self) -> Result<InstallationProxyClient> {
        let client = InstallationProxyClient::connect(&self.provider)
            .await
            .map_err(|e| ScanFailure::Inventory.at(e))?;
        if client.idevice.udid() != Some(self.udid.as_str()) {
            return Err(Identity);
        }
        Ok(client)
    }

    pub async fn inventory(&self) -> Result<Vec<serde_json::Value>> {
        let mut client = self.apps_service().await?;
        let records = browse_inventory(&mut client.idevice).await?;
        normalize(records, &[&self.udid, &self.serial])
    }

    pub async fn recheck(&self) -> Result<()> {
        let mut mux = self
            .socket
            .connect(2)
            .await
            .map_err(|e| ScanFailure::Recheck.at(e))?;
        let devices = mux
            .get_devices()
            .await
            .map_err(|e| ScanFailure::Recheck.at(e))?;
        let after = single_usb(&devices)?;
        if self.device.udid != after.udid || self.device.device_id != after.device_id {
            return Err(Identity);
        }
        Ok(())
    }
}
