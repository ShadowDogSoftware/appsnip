//! Read-only inventory for one trusted, wired iPhone.

#[cfg(not(test))]
use appsnip_helpers::usb::{MAX_INVENTORY, Phone, ScanFailure::Identity};
use appsnip_helpers::usb::{
    MAX_OUTPUT, Result, ScanFailure,
    ScanFailure::{DifferentPhone, Invalid},
    fingerprint,
};
use base64::{Engine, engine::general_purpose::STANDARD};
use ring::hmac;
use serde_json::json;
use std::io::Read;
#[cfg(not(test))]
use std::{
    io::{self, IsTerminal, Write},
    process::ExitCode,
    time::Duration,
};

const MAX_ICON: usize = 256 * 1024;

// Version, independent scan and keep keys, then the previous scan tag on refresh.
// Neither the serial number nor the UDID leaves this helper.
struct ScanRequest {
    key: hmac::Key,
    keep_key: hmac::Key,
    previous: Option<[u8; 32]>,
}

impl ScanRequest {
    fn read(input: impl Read) -> Result<Self> {
        let mut bytes = Vec::new();
        input
            .take(98)
            .read_to_end(&mut bytes)
            .map_err(|_| Invalid)?;
        if !matches!(bytes.len(), 65 | 97) || bytes[0] != 1 {
            return Err(Invalid);
        }
        let (key, rest) = bytes[1..].split_at(32);
        let (keep_key, tag) = rest.split_at(32);
        Ok(Self {
            key: hmac::Key::new(hmac::HMAC_SHA256, key),
            keep_key: hmac::Key::new(hmac::HMAC_SHA256, keep_key),
            previous: if tag.is_empty() {
                None
            } else {
                Some(tag.try_into().map_err(|_| Invalid)?)
            },
        })
    }

    fn tag(&self, verified_udid: &str) -> Result<hmac::Tag> {
        if let Some(previous) = self.previous {
            hmac::verify(&self.key, verified_udid.as_bytes(), &previous)
                .map_err(|_| DifferentPhone)?;
        }
        Ok(hmac::sign(&self.key, verified_udid.as_bytes()))
    }

    fn keep_tag(&self, verified_udid: &str) -> hmac::Tag {
        hmac::sign(&self.keep_key, verified_udid.as_bytes())
    }
}

#[allow(clippy::too_many_arguments)]
fn encode(
    apps: Vec<serde_json::Value>,
    tag: hmac::Tag,
    keep_tag: hmac::Tag,
    key: &hmac::Key,
    product: &str,
    build: Option<&str>,
    name: Option<&str>,
    os_version: Option<&str>,
) -> Result<Vec<u8>> {
    let inventory = fingerprint(&apps);
    let output = serde_json::to_vec(&json!({
        "appCount":apps.len(), "unmatchedKeeps":0, "apps":apps, "usbTag":STANDARD.encode(tag),
        "keepTag":STANDARD.encode(keep_tag),
        "inventoryTag":STANDARD.encode(hmac::sign(key, &inventory)),
        "phone":{"product":product,"build":build,"name":name,"osVersion":os_version}
    }))
    .map_err(|_| Invalid)?;
    if output.len() > MAX_OUTPUT {
        return Err(Invalid);
    }
    Ok(output)
}

fn icon_target(row: &serde_json::Value) -> Option<&str> {
    if row["applicationType"] != "User" {
        return None;
    }
    row["bundleId"].as_str()
}

fn attach_icon(row: &mut serde_json::Value, png: &[u8], budget: &mut usize) {
    if png.len() <= MAX_ICON && png.starts_with(b"\x89PNG\r\n\x1a\n") {
        let encoded = STANDARD.encode(png);
        if let Some(remaining) = budget.checked_sub(encoded.len() + 16) {
            row["iconPNG"] = encoded.into();
            *budget = remaining;
        }
    }
}

#[cfg(not(test))]
async fn add_icons(
    provider: &impl idevice::provider::IdeviceProvider,
    udid: &str,
    apps: &mut [serde_json::Value],
) -> Result<()> {
    use idevice::{IdeviceService, springboardservices::SpringBoardServicesClient};
    use tokio::time::{Instant, timeout_at};

    // Icons are optional. A timed-out request leaves the stream unsynchronized, so stop
    // using it. The UI distinguishes missing icons from actual device images.
    let deadline = Instant::now() + Duration::from_secs(8);
    let Ok(Ok(mut client)) =
        timeout_at(deadline, SpringBoardServicesClient::connect(provider)).await
    else {
        return Ok(());
    };
    match client.idevice.udid() {
        None => return Ok(()),
        Some(id) if id != udid => return Err(Identity),
        _ => {}
    }
    let mut budget = MAX_OUTPUT - MAX_INVENTORY - 1024;
    for row in apps {
        let Some(id) = icon_target(row) else { continue };
        if Instant::now() >= deadline || budget < 16 {
            break;
        }
        match timeout_at(deadline, client.get_icon_pngdata(id.to_owned())).await {
            Ok(Ok(png)) => attach_icon(row, &png, &mut budget),
            Ok(Err(_)) => continue,
            Err(_) => break,
        }
    }
    Ok(())
}

#[cfg(not(test))]
async fn scan(request: ScanRequest) -> Result<Vec<u8>> {
    let phone = Phone::connect().await?;
    let tag = request.tag(&phone.udid)?;
    let mut apps = phone.inventory().await?;
    add_icons(&phone.provider, &phone.udid, &mut apps).await?;
    phone.recheck().await?;
    let [build, name, os_version] = &phone.hints;
    encode(
        apps,
        tag,
        request.keep_tag(&phone.udid),
        &request.key,
        &phone.product,
        build.as_deref(),
        name.as_deref(),
        os_version.as_deref(),
    )
}

#[cfg(not(test))]
fn main() -> ExitCode {
    if std::env::args_os().skip(1).ne(["--read-only"])
        || io::stdin().is_terminal()
        || io::stdout().is_terminal()
    {
        return ExitCode::FAILURE;
    }
    let Ok(request) = ScanRequest::read(io::stdin().lock()) else {
        return ExitCode::FAILURE;
    };
    let Ok(runtime) = tokio::runtime::Builder::new_current_thread()
        .enable_all()
        .build()
    else {
        return ExitCode::FAILURE;
    };
    match runtime
        .block_on(async { tokio::time::timeout(Duration::from_secs(33), scan(request)).await })
    {
        Ok(Ok(data)) if io::stdout().lock().write_all(&data).is_ok() => ExitCode::SUCCESS,
        Ok(Err(reason)) => ExitCode::from(reason as u8),
        Err(_) => ExitCode::from(ScanFailure::Timeout as u8),
        _ => ExitCode::FAILURE,
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use appsnip_helpers::usb::{
        ScanFailure::{Multiple, NoDevice},
        attributes, normalize, protection_reason, single_usb, verify,
    };
    use idevice::{
        IdeviceError,
        usbmuxd::{Connection, UsbmuxdDevice},
    };
    use plist::Value;

    #[test]
    fn mac_denials_and_unavailable_services_are_not_phone_trust_failures() {
        use ScanFailure::{Discovery, Inventory, MacService, PairingLookup, Recheck, Session};

        for stage in [
            MacService,
            Discovery,
            PairingLookup,
            Session,
            Inventory,
            Recheck,
        ] {
            // Darwin EPERM and EACCES.
            for code in [1, 13] {
                let error = IdeviceError::Socket(std::io::Error::from_raw_os_error(code));
                assert_eq!(stage.at(error) as u8, 16);
            }
            assert_eq!(
                stage.at(IdeviceError::UnexpectedResponse("example.private".into())),
                stage
            );
        }
        let refused = std::io::Error::from(std::io::ErrorKind::ConnectionRefused);
        assert_eq!(MacService.at(IdeviceError::Socket(refused)) as u8, 17);
        assert_eq!(Session.at(IdeviceError::DeviceLocked) as u8, 21);
        assert_eq!(Session.at(IdeviceError::InvalidHostID) as u8, 12);
        assert_eq!(Inventory.at(IdeviceError::Timeout) as u8, 13);
        assert_eq!(Recheck.at(IdeviceError::DeviceNotFound) as u8, 10);
    }

    fn fake(id: &str) -> Value {
        let mut fields = plist::Dictionary::new();
        fields.insert("CFBundleIdentifier".into(), id.into());
        fields.insert("CFBundleDisplayName".into(), "Game".into());
        fields.insert("StaticDiskUsage".into(), 0.into());
        fields.insert("Unrequested".into(), "PRIVATE".into());
        Value::Dictionary(fields)
    }

    mod offline_proxy {
        use super::{attributes, fake, normalize};
        use appsnip_helpers::usb::{MAX_INVENTORY, ScanFailure, browse_inventory};
        use idevice::{Idevice, IdeviceError, installation_proxy::InstallationProxyClient};
        use serde_json::{Value, json};
        use std::time::Duration;
        use tokio::io::{AsyncReadExt, AsyncWriteExt, DuplexStream, duplex};
        use tokio::time::timeout;

        const TARGET: &str = "example.appsnip.disposable";
        const KEEP: &str = "example.appsnip.keep";

        fn page(index: usize, id: &str, status: &str) -> Value {
            json!({
                "Status":status, "CurrentList":[fake(id)], "CurrentIndex":index, "CurrentAmount":1
            })
        }

        fn run(test: impl Future<Output = ()>) {
            tokio::runtime::Builder::new_current_thread()
                .enable_time()
                .build()
                .unwrap()
                .block_on(async { timeout(Duration::from_secs(3), test).await.unwrap() });
        }

        async fn scripted(replies: &[Value]) -> (InstallationProxyClient, DuplexStream) {
            let (stream, mut peer) = duplex(16 * 1024);
            for reply in replies {
                let mut bytes = Vec::new();
                plist::to_writer_binary(&mut bytes, reply).unwrap();
                peer.write_u32(bytes.len().try_into().unwrap())
                    .await
                    .unwrap();
                peer.write_all(&bytes).await.unwrap();
            }
            let device = Idevice::new(Box::new(stream), "fictional");
            (InstallationProxyClient::new(device), peer)
        }

        async fn assert_one_request(mut peer: DuplexStream, expected: Value) {
            let size = peer.read_u32().await.unwrap() as usize;
            let mut bytes = Vec::new();
            peer.read_to_end(&mut bytes).await.unwrap();
            assert_eq!(bytes.len(), size, "expected exactly one request frame");
            assert_eq!(plist::from_bytes::<Value>(&bytes).unwrap(), expected);
        }

        async fn browse(replies: &[Value]) -> Result<Vec<Value>, ScanFailure> {
            let (mut client, mut peer) = scripted(replies).await;
            peer.shutdown().await.unwrap();
            let records = browse_inventory(&mut client.idevice).await;
            drop(client);
            assert_one_request(
                peer,
                json!({"Command":"Browse", "ClientOptions":attributes()}),
            )
            .await;
            records.and_then(|rows| normalize(rows, &[]))
        }

        async fn uninstall(
            replies: &[Value],
            disconnect: bool,
        ) -> Result<Result<(), IdeviceError>, tokio::time::error::Elapsed> {
            let (mut client, mut peer) = scripted(replies).await;
            if disconnect {
                peer.shutdown().await.unwrap();
            }
            let result = timeout(Duration::from_millis(100), client.uninstall(TARGET, None)).await;
            drop(client);
            assert_one_request(
                peer,
                json!({
                    "Command":"Uninstall", "ApplicationIdentifier":TARGET, "ClientOptions":{}
                }),
            )
            .await;
            result
        }

        async fn lookup_reports_absence(reply: Value) -> Result<bool, IdeviceError> {
            let (mut client, mut peer) = scripted(&[reply]).await;
            peer.shutdown().await.unwrap();
            let result = client
                .get_apps(Some("Any"), Some(vec![TARGET.to_owned()]))
                .await;
            drop(client);
            assert_one_request(peer, json!({
                "Command":"Lookup", "ClientOptions":{"ApplicationType":"Any", "BundleIDs":[TARGET]}
            })).await;
            result.map(|apps| apps.is_empty())
        }

        async fn check_readback(
            expected: &[Value],
            pages: &[Value],
            lookup: Value,
        ) -> Result<bool, ScanFailure> {
            let rows = browse(pages).await?;
            let absent = lookup_reports_absence(lookup)
                .await
                .map_err(|e| ScanFailure::Inventory.at(e))?;
            Ok(absent && rows == expected)
        }

        #[test]
        fn completion_requires_independent_readback() {
            run(async {
                let before = browse(&[
                    page(0, TARGET, "BrowsingApplications"),
                    page(1, KEEP, "Complete"),
                ])
                .await
                .unwrap();
                assert_eq!(before.len(), 2);
                assert!(before.iter().all(|app| app["protected"] == true));
                uninstall(
                    &[
                        json!({"Status":"Uninstalling", "PercentComplete":50}),
                        json!({"Status":"Complete"}),
                    ],
                    false,
                )
                .await
                .unwrap()
                .unwrap();
                let expected: Vec<_> = before
                    .into_iter()
                    .filter(|row| row["bundleId"] != TARGET)
                    .collect();
                assert_eq!(expected.len(), 1);
                let after = [page(0, KEEP, "Complete")];
                assert!(
                    check_readback(&expected, &after, json!({"LookupResult":{}}))
                        .await
                        .unwrap()
                );
                let still_present = json!({"LookupResult":{(TARGET):fake(TARGET)}});
                assert!(
                    !check_readback(&expected, &after, still_present)
                        .await
                        .unwrap()
                );
                assert!(
                    check_readback(&expected, &after, json!({"Status":"Complete"}))
                        .await
                        .is_err()
                );
                let changed = [page(0, "example.other", "Complete")];
                assert!(
                    !check_readback(&expected, &changed, json!({"LookupResult":{}}))
                        .await
                        .unwrap()
                );
            });
        }

        #[test]
        fn refusal_disconnect_and_stall_never_complete_or_retry() {
            run(async {
                let refused = uninstall(
                    &[json!({"Error":"DeviceLocked", "Status":"Complete"})],
                    false,
                )
                .await;
                assert!(matches!(refused, Ok(Err(IdeviceError::DeviceLocked))));
                let progress = [json!({"Status":"Uninstalling", "PercentComplete":100})];
                assert!(matches!(
                    uninstall(&progress, true).await,
                    Ok(Err(IdeviceError::Socket(_)))
                ));
                assert!(uninstall(&progress, false).await.is_err());
            });
        }

        #[test]
        fn incomplete_listing_cannot_prove_absence() {
            run(async {
                uninstall(&[json!({"Status":"Complete"})], false)
                    .await
                    .unwrap()
                    .unwrap();
                let pages = [
                    page(0, KEEP, "BrowsingApplications"),
                    json!({"Status":"BrowsingApplications"}),
                ];
                let expected = normalize(vec![fake(KEEP)], &[]).unwrap();
                assert!(
                    check_readback(&expected, &pages, json!({"LookupResult":{}}))
                        .await
                        .is_err()
                );
            });
        }

        #[test]
        fn accepts_separate_completion_only_after_all_declared_rows() {
            run(async {
                let mut first = page(0, KEEP, "BrowsingApplications");
                first["Total"] = json!(2);
                let done = json!({"Status":"Complete"});
                let rows = browse(&[
                    first.clone(),
                    page(1, TARGET, "BrowsingApplications"),
                    done.clone(),
                ])
                .await
                .unwrap();
                assert_eq!(
                    rows,
                    normalize(vec![fake(KEEP), fake(TARGET)], &[]).unwrap()
                );
                assert!(browse(&[first, done]).await.is_err());
            });
        }

        #[test]
        fn rejects_inconsistent_pages_after_valid_rows() {
            run(async {
                let mut first = page(0, KEEP, "BrowsingApplications");
                first["Total"] = json!(2);
                for (key, invalid) in [
                    ("CurrentIndex", json!(0)),
                    ("CurrentIndex", json!(2)),
                    ("CurrentAmount", json!(2)),
                    ("CurrentAmount", json!("1")),
                    ("Total", json!(3)),
                    ("Total", json!(-1)),
                    ("CurrentList", json!(false)),
                    ("ErrorDescription", json!("private")),
                    ("Status", json!("Failed")),
                ] {
                    let mut last = page(1, TARGET, "Complete");
                    last[key] = invalid;
                    assert!(browse(&[first.clone(), last]).await.is_err(), "{key}");
                }
                for key in ["CurrentIndex", "CurrentAmount", "Status"] {
                    let mut last = page(1, TARGET, "Complete");
                    last.as_object_mut().unwrap().remove(key);
                    assert!(browse(&[first.clone(), last]).await.is_err(), "{key}");
                }
                assert!(browse(&[first]).await.is_err());
            });
        }

        #[test]
        fn xml_pages_and_binary_completion_share_the_same_bounds() {
            run(async {
                let (mut client, mut peer) = scripted(&[]).await;
                let mut xml = Vec::new();
                let first = json!({
                    "CurrentList":[fake(KEEP), fake(TARGET)], "CurrentIndex":0, "CurrentAmount":2,
                    "Status":"BrowsingApplications", "Total":2
                });
                plist::to_writer_xml(&mut xml, &first).unwrap();
                let mut done = Vec::new();
                plist::to_writer_binary(&mut done, &json!({"Status":"Complete", "Total":2}))
                    .unwrap();
                for bytes in [xml, done] {
                    peer.write_u32(bytes.len().try_into().unwrap())
                        .await
                        .unwrap();
                    peer.write_all(&bytes).await.unwrap();
                }
                let rows = browse_inventory(&mut client.idevice).await.unwrap();
                assert_eq!(rows, vec![fake(KEEP), fake(TARGET)]);
                let mut excessive = page(0, KEEP, "BrowsingApplications");
                excessive["Total"] = json!(appsnip_helpers::usb::MAX_APPS + 1);
                let (mut client, _peer) = scripted(&[excessive]).await;
                assert_eq!(
                    browse_inventory(&mut client.idevice).await,
                    Err(ScanFailure::Inventory)
                );
            });
        }

        #[test]
        fn rejects_truncated_and_oversized_frames_before_publishing() {
            run(async {
                for size in [0, 16, MAX_INVENTORY as u32 + 1, u32::MAX] {
                    let (mut client, mut peer) =
                        scripted(&[page(0, KEEP, "BrowsingApplications")]).await;
                    peer.write_u32(size).await.unwrap();
                    if size == 16 {
                        peer.write_all(b"partial").await.unwrap();
                        peer.shutdown().await.unwrap();
                    }
                    // Leave oversized frames open: the reader must reject the prefix alone.
                    assert_eq!(
                        browse_inventory(&mut client.idevice).await,
                        Err(ScanFailure::Inventory)
                    );
                }
            });
        }

        #[test]
        fn completion_cannot_override_service_errors_or_empty_inventory() {
            run(async {
                for (error, expected) in [
                    ("DeviceLocked", ScanFailure::Locked),
                    ("InvalidHostID", ScanFailure::Trust),
                    ("private message", ScanFailure::Inventory),
                ] {
                    let mut last = page(0, KEEP, "Complete");
                    last["Error"] = json!(error);
                    assert_eq!(browse(&[last]).await, Err(expected));
                }
                assert_eq!(
                    browse(&[json!({"Status":"Complete"})]).await,
                    Err(ScanFailure::Inventory)
                );
            });
        }
    }

    #[test]
    fn requires_one_unambiguous_physical_usb_identity() {
        let phone = UsbmuxdDevice {
            connection_type: Connection::Usb,
            udid: "ABCD-1234".into(),
            device_id: 1,
        };
        let mut network = phone.clone();
        network.connection_type = Connection::Network("127.0.0.1".parse().unwrap());
        assert_eq!(single_usb(&[network.clone()]).err(), Some(NoDevice));
        assert!(single_usb(&[network, phone.clone()]).is_err());
        assert_eq!(
            single_usb(&[phone.clone(), phone.clone()]).err(),
            Some(Multiple)
        );
        assert!(single_usb(std::slice::from_ref(&phone)).is_ok());
        assert!(verify(&phone, "iPhone", "iPhone99,1", "abcd-1234").is_err());
        assert!(verify(&phone, "iPad", "iPad99,1", &phone.udid).is_err());
        assert!(verify(&phone, "iPhone", "iPhone99,1", &phone.udid).is_ok());
    }

    fn scan_request(session: u8, keeps: u8) -> Vec<u8> {
        let mut bytes = vec![1];
        bytes.extend([session; 32]);
        bytes.extend([keeps; 32]);
        bytes
    }

    #[test]
    fn keeps_are_bound_to_the_phone_not_the_usage_session() {
        let first = ScanRequest::read(&scan_request(1, 3)[..]).unwrap();
        let next = ScanRequest::read(&scan_request(2, 3)[..]).unwrap();
        let other = ScanRequest::read(&scan_request(1, 4)[..]).unwrap();
        let tag = first.keep_tag("ABCD-1234");
        assert_eq!(tag.as_ref(), next.keep_tag("ABCD-1234").as_ref());
        assert_ne!(tag.as_ref(), next.keep_tag("ABCD-5678").as_ref());
        assert_ne!(tag.as_ref(), other.keep_tag("ABCD-1234").as_ref());
    }

    #[test]
    fn refresh_requires_the_same_verified_phone_and_session() {
        let mut request = scan_request(1, 3);
        let tag = ScanRequest::read(&request[..])
            .unwrap()
            .tag("ABCD-1234")
            .unwrap();
        request.extend_from_slice(tag.as_ref());
        let refresh = ScanRequest::read(&request[..]).unwrap();
        assert_eq!(refresh.tag("ABCD-1234").unwrap().as_ref(), tag.as_ref());
        assert_eq!(refresh.tag("ABCD-5678").err(), Some(DifferentPhone));
        let next = ScanRequest::read(&scan_request(2, 3)[..]).unwrap();
        assert_ne!(next.tag("ABCD-1234").unwrap().as_ref(), tag.as_ref());
        request[1] = 2;
        assert_eq!(
            ScanRequest::read(&request[..])
                .unwrap()
                .tag("ABCD-1234")
                .err(),
            Some(DifferentPhone)
        );
        request[0] = 2;
        assert!(ScanRequest::read(&request[..]).is_err());
        for len in [0, 32, 64, 66, 96, 98] {
            assert!(ScanRequest::read(&vec![1u8; len][..]).is_err());
        }
    }

    #[test]
    fn retains_only_allowlisted_evidence_and_protects_every_record() {
        assert!(
            attributes()
                .as_dictionary()
                .unwrap()
                .contains_key("ReturnAttributes")
        );
        let request = ScanRequest::read(&scan_request(7, 8)[..]).unwrap();
        let tag = request.tag("ABCD-1234").unwrap();
        let keep_tag = request.keep_tag("ABCD-1234");
        let data = encode(
            normalize(vec![fake("example.game"), fake("example.bank")], &[]).unwrap(),
            tag,
            keep_tag,
            &request.key,
            "iPhone99,1",
            Some("99A123"),
            Some("Test phone"),
            Some("27.3"),
        )
        .unwrap();
        let body: serde_json::Value = serde_json::from_slice(&data).unwrap();
        assert_eq!(
            body["phone"],
            json!({"product":"iPhone99,1","build":"99A123","name":"Test phone","osVersion":"27.3"})
        );
        assert!(!body.to_string().contains("PRIVATE"));
        assert!(!body.to_string().contains("ABCD-1234"));
        assert_eq!(body["usbTag"], STANDARD.encode(tag));
        assert_eq!(body["keepTag"], STANDARD.encode(keep_tag));
        let rows = body["apps"].as_array().unwrap();
        assert_eq!(
            body["inventoryTag"],
            STANDARD.encode(hmac::sign(&request.key, &fingerprint(rows)))
        );
        for row in body["apps"].as_array().unwrap() {
            assert!(
                row["protected"] == true && row["keepById"] == true && row["reviewRank"].is_null()
            );
            assert_eq!(row["unverifiedStorage"]["staticDiskUsage"], 0);
            assert!(row["unverifiedStorage"]["dynamicDiskUsage"].is_null());
        }
        assert_eq!(body["apps"][0]["bundleId"], "example.bank");
        assert_eq!(body["apps"][0]["reason"], "Sensitive category signal");
        assert_eq!(body["apps"][1]["reason"], "Hard keep by bundle ID");
    }

    #[test]
    fn nonstandard_install_flags_are_optional_and_typed() {
        let options = attributes();
        let fields = options.as_dictionary().unwrap()["ReturnAttributes"]
            .as_array()
            .unwrap();
        for (field, key) in [("IsAppClip", "appClip"), ("IsDemotedApp", "demoted")] {
            assert!(fields.contains(&Value::from(field)));
            let mut row = fake("example.game");
            let missing = normalize(vec![row.clone()], &[]).unwrap();
            assert!(missing[0]["deviceFlags"][key].is_null());
            for flag in [true, false] {
                row.as_dictionary_mut()
                    .unwrap()
                    .insert(field.into(), flag.into());
                let output = normalize(vec![row.clone()], &[]).unwrap();
                assert_eq!(output[0]["deviceFlags"][key], flag);
                assert_eq!(output[0]["protected"], true);
            }
            row.as_dictionary_mut()
                .unwrap()
                .insert(field.into(), "true".into());
            assert!(normalize(vec![row], &[]).is_err());
        }
    }

    #[test]
    fn sensitive_ids_override_generic_labels_and_access_keywords() {
        for id in [
            "net.whatsapp.WhatsApp",
            "com.robinhood.release.Robinhood",
            "com.epic.mychart",
        ] {
            for variant in [id.to_owned(), id.to_ascii_uppercase()] {
                assert_eq!(
                    protection_reason(&variant, Some("User"), Some("Mail")),
                    "Sensitive category signal"
                );
            }
        }
        assert_eq!(
            protection_reason("example.mychart.game", Some("User"), None),
            "Hard keep by bundle ID"
        );
    }

    #[test]
    fn sensitive_fallback_name_cannot_enter_ordinary_review() {
        let mut app = fake("example.game");
        let fields = app.as_dictionary_mut().unwrap();
        fields.remove("CFBundleDisplayName");
        fields.insert("CFBundleName".into(), "Password Vault".into());
        let result = normalize(vec![app], &[]).unwrap();
        assert_eq!(result[0]["reason"], "Sensitive category signal");
    }

    #[test]
    fn classification_only_changes_the_reason_not_protection() {
        for (id, kind, reason) in [
            ("com.apple.example", "User", "System or restricted"),
            ("example.game", "System", "System or restricted"),
            ("example.bank", "Managed", "Work or managed"),
            ("example.game", "Enterprise", "Work or managed"),
            ("example.game", "User", "Sensitive category signal"),
        ] {
            let mut record = fake(id);
            let fields = record.as_dictionary_mut().unwrap();
            fields.insert("ApplicationType".into(), kind.into());
            fields.insert("CFBundleDisplayName".into(), "Pass-key".into());
            let rows = normalize(vec![record], &[]).unwrap();
            let row = &rows[0];
            assert_eq!(row["reason"], reason);
            assert_eq!(row["protected"], true);
            assert_eq!(row["keepById"], true);
            assert_eq!(row.get("reviewRank"), Some(&serde_json::Value::Null));
        }
    }

    #[test]
    fn access_keywords_never_override_stronger_protections() {
        for (id, kind, name, expected) in [
            ("example.mail.vpn", "User", "Sample VPN", "VPN keyword"),
            ("example.inbox", "User", "Sample Mail", "Mail keyword"),
            (
                "example.bank.vpn",
                "User",
                "Sample VPN",
                "Sensitive category signal",
            ),
            (
                "example.vpn",
                "User",
                "Work VPN",
                "Sensitive category signal",
            ),
            ("example.vpn", "Managed", "Sample VPN", "Work or managed"),
            (
                "com.apple.mail",
                "User",
                "Sample Mail",
                "System or restricted",
            ),
        ] {
            let mut record = fake(id);
            let fields = record.as_dictionary_mut().unwrap();
            fields.insert("ApplicationType".into(), kind.into());
            fields.insert("CFBundleDisplayName".into(), name.into());
            let rows = normalize(vec![record], &[]).unwrap();
            assert_eq!(rows[0]["reason"], expected);
            assert_eq!(rows[0]["protected"], true);
            assert_eq!(rows[0]["keepById"], true);
            assert!(rows[0]["reviewRank"].is_null());
        }
    }

    #[test]
    fn unsafe_display_name_can_use_safe_bundle_label_without_changing_policy() {
        let mut record = fake("example.Puzzle");
        let fields = record.as_dictionary_mut().unwrap();
        fields.insert("CFBundleDisplayName".into(), "\u{200f}Puzzle".into());
        fields.insert("CFBundleName".into(), "Puzzle".into());
        let rows = normalize(vec![record.clone()], &[]).unwrap();
        assert!(rows[0]["name"].is_null());
        assert_eq!(rows[0]["bundleName"], "Puzzle");
        assert_eq!(rows[0]["protected"], true);
        assert!(normalize(vec![record], &["Puzzle"]).is_err());
    }

    #[test]
    fn only_user_apps_request_icons_and_images_have_a_bounded_budget() {
        let mut row = json!({"applicationType":"System", "bundleId":"example.game"});
        assert_eq!(icon_target(&row), None);
        row["applicationType"] = "User".into();
        assert_eq!(icon_target(&row), Some("example.game"));
        let mut budget = 64;
        attach_icon(&mut row, b"invalid", &mut budget);
        assert!(row.get("iconPNG").is_none());
        let png = b"\x89PNG\r\n\x1a\nexample";
        attach_icon(&mut row, png, &mut 1);
        assert!(row.get("iconPNG").is_none());
        attach_icon(&mut row, png, &mut budget);
        assert_eq!(row["iconPNG"], STANDARD.encode(png));
        assert!(budget < 64);
    }

    #[test]
    fn rejects_duplicate_invalid_or_sensitive_identities() {
        assert!(normalize(vec![fake("example.App"), fake("example.app")], &[]).is_err());
        assert!(normalize(vec![fake("invalid")], &[]).is_err());
        assert!(normalize(vec![fake("example.SERIAL")], &["serial"]).is_err());
    }
}
