//! Removes one exact app that the owner approved in AppSnip, then checks the result.
//!
//! Sends at most one uninstall request. Prints `sent` just before it, so the app can
//! tell "nothing happened" from "result unknown" even if this process is killed.

#[cfg(not(test))]
use appsnip_helpers::usb::{Phone, ScanFailure};
use appsnip_helpers::usb::{
    Result,
    ScanFailure::{Changed, DifferentPhone, Invalid, Protected, Timeout},
    fingerprint, protection_reason,
};
use appsnip_helpers::valid_bundle;
use base64::{Engine, engine::general_purpose::STANDARD};
use idevice::{IdeviceError, installation_proxy::InstallationProxyClient};
use ring::hmac;
use serde_json::{Value, json};
use std::{io::Read, time::Duration};
#[cfg(not(test))]
use std::{
    io::{self, IsTerminal, Write},
    process::ExitCode,
};
use tokio::time::{sleep, timeout};

/// Kind, scan key, phone tag, approved inventory tag, then the exact bundle ID.
/// Kind 2 means the owner accepted the extra warning for a sensitive, VPN or mail app.
struct Request {
    sensitive: bool,
    key: hmac::Key,
    phone: [u8; 32],
    inventory: [u8; 32],
    target: String,
}

impl Request {
    fn read(input: impl Read) -> Result<Self> {
        let mut bytes = Vec::new();
        input
            .take(97 + 256)
            .read_to_end(&mut bytes)
            .map_err(|_| Invalid)?;
        if bytes.len() <= 97 || !matches!(bytes[0], 1 | 2) {
            return Err(Invalid);
        }
        let target = std::str::from_utf8(&bytes[97..]).map_err(|_| Invalid)?;
        if !valid_bundle(target) {
            return Err(Invalid);
        }
        Ok(Self {
            sensitive: bytes[0] == 2,
            key: hmac::Key::new(hmac::HMAC_SHA256, &bytes[1..33]),
            phone: bytes[33..65].try_into().map_err(|_| Invalid)?,
            inventory: bytes[65..97].try_into().map_err(|_| Invalid)?,
            target: target.to_owned(),
        })
    }

    fn check_phone(&self, udid: &str) -> Result<()> {
        hmac::verify(&self.key, udid.as_bytes(), &self.phone).map_err(|_| DifferentPhone)
    }

    /// The phone must still match the list the owner approved, and the target must
    /// still be a fully installed user app of the kind they approved.
    fn check_target(&self, rows: &[Value]) -> Result<()> {
        hmac::verify(&self.key, &fingerprint(rows), &self.inventory).map_err(|_| Changed)?;
        let app = find(rows, &self.target).ok_or(Changed)?;
        let name = app["name"].as_str().or(app["bundleName"].as_str());
        let kind = app["applicationType"].as_str();
        let allowed = match protection_reason(&self.target, kind, name) {
            "Hard keep by bundle ID" => true,
            "Sensitive category signal" | "VPN keyword" | "Mail keyword" => self.sensitive,
            _ => false,
        };
        if kind != Some("User")
            || app["deviceFlags"]["appClip"] == true
            || app["deviceFlags"]["demoted"] == true
            || !allowed
        {
            return Err(Protected);
        }
        Ok(())
    }
}

fn find<'a>(rows: &'a [Value], id: &str) -> Option<&'a Value> {
    rows.iter().find(|row| row["bundleId"] == id)
}

struct Listing {
    rows: Vec<Value>,
    available: Option<u64>,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
enum Reply {
    Completed,
    Refused,
    Lost,
}

trait Link {
    /// Reconnects, verifies the phone and reads the complete app list.
    async fn listing(&mut self, request: &Request) -> Result<Listing>;
    /// Opens the connection used for the request, without sending anything.
    async fn open(&mut self) -> Result<()>;
    async fn uninstall(&mut self, id: &str) -> Reply;
}

async fn send_uninstall(client: &mut InstallationProxyClient, id: &str, limit: Duration) -> Reply {
    match timeout(limit, client.uninstall(id, None)).await {
        Ok(Ok(())) => Reply::Completed,
        // Only an explicit answer from the phone counts as a refusal.
        Ok(Err(
            IdeviceError::DeviceLocked
            | IdeviceError::GetProhibited
            | IdeviceError::UnknownErrorType(_)
            | IdeviceError::InternalError(_)
            | IdeviceError::MalformedCommand
            | IdeviceError::CanceledByUser
            | IdeviceError::InstallationProxy(_)
            | IdeviceError::ApplicationVerificationFailed(_),
        )) => Reply::Refused,
        _ => Reply::Lost,
    }
}

/// An error means nothing was sent. After `announce`, this always reports what it saw.
async fn remove(
    link: &mut impl Link,
    request: &Request,
    announce: impl FnOnce() -> Result<()>,
) -> Result<Value> {
    let before = timeout(Duration::from_secs(30), async {
        let before = link.listing(request).await?;
        request.check_target(&before.rows)?;
        link.open().await?;
        Ok(before)
    })
    .await
    .map_err(|_| Timeout)??;
    announce()?;
    let reply = link.uninstall(&request.target).await;

    // Reading again is safe. The request itself is never repeated.
    let mut after = None;
    for attempt in 0..4 {
        if attempt > 0 {
            sleep(Duration::from_secs(2)).await;
        }
        if let Ok(Ok(listing)) = timeout(Duration::from_secs(20), link.listing(request)).await {
            let gone = find(&listing.rows, &request.target).is_none();
            after = Some(listing);
            if gone || reply == Reply::Refused {
                break;
            }
        }
    }
    let listed = after
        .as_ref()
        .map(|a| find(&a.rows, &request.target).is_some());
    let others = after.as_ref().map(|a| {
        let rest = |rows: &[Value]| {
            let rows: Vec<_> = rows
                .iter()
                .filter(|r| r["bundleId"] != request.target)
                .cloned()
                .collect();
            fingerprint(&rows)
        };
        rest(&a.rows) == rest(&before.rows)
    });
    Ok(json!({
        "reply": match reply {
            Reply::Completed => "completed",
            Reply::Refused => "refused",
            Reply::Lost => "lost",
        },
        "listed": listed,
        "othersUnchanged": others,
        "inventoryTag": after
            .as_ref()
            .map(|a| STANDARD.encode(hmac::sign(&request.key, &fingerprint(&a.rows)))),
        "availableBefore": before.available,
        "availableAfter": after.and_then(|a| a.available),
    }))
}

#[cfg(not(test))]
#[derive(Default)]
struct Wired {
    phone: Option<Phone>,
    client: Option<InstallationProxyClient>,
}

#[cfg(not(test))]
impl Link for Wired {
    async fn listing(&mut self, request: &Request) -> Result<Listing> {
        self.client = None;
        self.phone = None;
        let phone = Phone::connect().await?;
        request.check_phone(&phone.udid)?;
        let rows = phone.inventory().await?;
        phone.recheck().await?;
        let available = phone.available;
        self.phone = Some(phone);
        Ok(Listing { rows, available })
    }

    async fn open(&mut self) -> Result<()> {
        let phone = self.phone.as_ref().ok_or(ScanFailure::Session)?;
        self.client = Some(phone.apps_service().await?);
        Ok(())
    }

    async fn uninstall(&mut self, id: &str) -> Reply {
        match self.client.as_mut() {
            Some(client) => send_uninstall(client, id, Duration::from_secs(90)).await,
            None => Reply::Lost,
        }
    }
}

#[cfg(not(test))]
fn main() -> ExitCode {
    if std::env::args_os().skip(1).ne(["--approved"])
        || io::stdin().is_terminal()
        || io::stdout().is_terminal()
    {
        return ExitCode::FAILURE;
    }
    let Ok(request) = Request::read(io::stdin().lock()) else {
        return ExitCode::FAILURE;
    };
    let Ok(runtime) = tokio::runtime::Builder::new_current_thread()
        .enable_all()
        .build()
    else {
        return ExitCode::FAILURE;
    };
    let print = |line: &str| {
        let mut out = io::stdout().lock();
        writeln!(out, "{line}").and_then(|()| out.flush())
    };
    let result = runtime.block_on(remove(&mut Wired::default(), &request, || {
        print("sent").map_err(|_| Invalid)
    }));
    match result {
        Ok(report) if print(&report.to_string()).is_ok() => ExitCode::SUCCESS,
        Ok(_) => ExitCode::FAILURE,
        Err(reason) => ExitCode::from(reason as u8),
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use appsnip_helpers::usb::{ScanFailure, normalize};
    use idevice::Idevice;
    use std::collections::VecDeque;
    use tokio::io::{AsyncReadExt, AsyncWriteExt, duplex};

    const TARGET: &str = "example.puzzle";
    const PHONE: &str = "ABCD-1234";

    fn app(id: &str, version: &str, bytes: u64) -> plist::Value {
        plist::to_value(&json!({
            "CFBundleIdentifier":id, "CFBundleDisplayName":"Game", "ApplicationType":"User",
            "CFBundleShortVersionString":version, "CFBundleVersion":"1", "DynamicDiskUsage":bytes
        }))
        .unwrap()
    }

    fn rows(apps: Vec<plist::Value>) -> Vec<Value> {
        normalize(apps, &[]).unwrap()
    }

    fn both() -> Vec<Value> {
        rows(vec![app(TARGET, "1", 10), app("example.trails", "1", 10)])
    }

    fn others() -> Vec<Value> {
        // Sizes move on a live phone and must not look like another app changed.
        rows(vec![app("example.trails", "1", 99)])
    }

    fn request(target: &str, phone: &str, approved: &[Value]) -> Request {
        let key = hmac::Key::new(hmac::HMAC_SHA256, &[7; 32]);
        let mut bytes = vec![1];
        bytes.extend([7; 32]);
        bytes.extend(hmac::sign(&key, phone.as_bytes()).as_ref());
        bytes.extend(hmac::sign(&key, &fingerprint(approved)).as_ref());
        bytes.extend(target.as_bytes());
        Request::read(&bytes[..]).unwrap()
    }

    fn accepted(mut request: Request) -> Request {
        request.sensitive = true;
        request
    }

    struct Fake {
        listings: VecDeque<Result<Vec<Value>>>,
        reply: Reply,
        opens: Result<()>,
        sent: Vec<String>,
    }

    impl Link for Fake {
        async fn listing(&mut self, request: &Request) -> Result<Listing> {
            request.check_phone(PHONE)?;
            let next = if self.listings.len() > 1 {
                self.listings.pop_front().unwrap()
            } else {
                self.listings[0].clone()
            };
            next.map(|rows| Listing {
                rows,
                available: Some(5),
            })
        }
        async fn open(&mut self) -> Result<()> {
            self.opens
        }
        async fn uninstall(&mut self, id: &str) -> Reply {
            self.sent.push(id.to_owned());
            self.reply
        }
    }

    fn fake(listings: Vec<Result<Vec<Value>>>, reply: Reply) -> Fake {
        Fake {
            listings: listings.into(),
            reply,
            opens: Ok(()),
            sent: vec![],
        }
    }

    // Paused time skips the pauses between read-only checks.
    fn run<T>(test: impl Future<Output = T>) -> T {
        tokio::runtime::Builder::new_current_thread()
            .enable_time()
            .start_paused(true)
            .build()
            .unwrap()
            .block_on(test)
    }

    #[test]
    fn nothing_is_sent_unless_the_phone_list_and_target_all_match() {
        let updated = rows(vec![app(TARGET, "2", 10), app("example.trails", "1", 10)]);
        let bank = rows(vec![app("example.bank", "1", 10)]);
        let vpn = rows(vec![app("example.vpn", "1", 10)]);
        let mut system = both();
        system[0]["applicationType"] = "System".into();
        let mut demoted = both();
        demoted[0]["deviceFlags"]["demoted"] = true.into();
        let mut managed = bank.clone();
        managed[0]["applicationType"] = "Managed".into();
        for (ask, live, expected) in [
            (request(TARGET, "OTHER-1", &both()), both(), DifferentPhone),
            (request(TARGET, PHONE, &both()), updated, Changed),
            (request(TARGET, PHONE, &both()), others(), Changed),
            (request("example.Puzzle", PHONE, &both()), both(), Changed),
            (
                request("example.bank", PHONE, &bank),
                bank.clone(),
                Protected,
            ),
            (request("example.vpn", PHONE, &vpn), vpn.clone(), Protected),
            // Accepting the warning never unlocks system, managed or partial installs.
            (
                accepted(request("example.bank", PHONE, &managed)),
                managed.clone(),
                Protected,
            ),
            (
                accepted(request(TARGET, PHONE, &system)),
                system.clone(),
                Protected,
            ),
            (
                accepted(request(TARGET, PHONE, &demoted)),
                demoted.clone(),
                Protected,
            ),
        ] {
            let mut link = fake(vec![Ok(live)], Reply::Completed);
            let result = run(remove(&mut link, &ask, || panic!("must not announce")));
            assert_eq!(result.unwrap_err(), expected);
            assert!(link.sent.is_empty());
        }
        for id in ["example.bank", "example.vpn", "net.whatsapp.WhatsApp"] {
            let live = rows(vec![app(id, "1", 10)]);
            let mut link = fake(vec![Ok(live.clone()), Ok(vec![])], Reply::Completed);
            let ask = accepted(request(id, PHONE, &live));
            assert!(run(remove(&mut link, &ask, || Ok(()))).is_ok());
            assert_eq!(link.sent, [id]);
        }
        let mut link = fake(vec![Ok(both())], Reply::Completed);
        link.opens = Err(ScanFailure::Locked);
        let ask = request(TARGET, PHONE, &both());
        assert_eq!(
            run(remove(&mut link, &ask, || panic!("must not announce"))).unwrap_err(),
            ScanFailure::Locked
        );
        let mut link = fake(vec![Ok(both())], Reply::Completed);
        assert!(run(remove(&mut link, &ask, || Err(Invalid))).is_err());
        assert!(link.sent.is_empty());
    }

    #[test]
    fn reports_what_a_fresh_listing_shows_and_never_sends_twice() {
        let lost = || Err(ScanFailure::Session);
        let changed = rows(vec![app("example.trails", "2", 10)]);
        for (reply, listings, listed, same) in [
            (
                Reply::Completed,
                vec![Ok(others())],
                json!(false),
                json!(true),
            ),
            // iOS can take a moment to update its list, or drop the connection.
            (
                Reply::Completed,
                vec![Ok(both()), lost(), Ok(others())],
                json!(false),
                json!(true),
            ),
            (Reply::Completed, vec![Ok(both())], json!(true), json!(true)),
            (Reply::Refused, vec![Ok(both())], json!(true), json!(true)),
            (
                Reply::Completed,
                vec![Ok(changed)],
                json!(false),
                json!(false),
            ),
            (Reply::Lost, vec![lost()], json!(null), json!(null)),
        ] {
            let mut all = vec![Ok(both())];
            all.extend(listings);
            let mut link = fake(all, reply);
            let mut announced = false;
            let ask = request(TARGET, PHONE, &both());
            let report = run(remove(&mut link, &ask, || {
                announced = true;
                Ok(())
            }))
            .unwrap();
            assert!(announced);
            assert_eq!(link.sent, [TARGET]);
            assert_eq!(report["listed"], listed);
            assert_eq!(report["othersUnchanged"], same);
            assert_eq!(report["availableBefore"], 5);
        }
    }

    #[test]
    fn only_an_explicit_answer_is_a_refusal() {
        run(async {
            for (reply, hang_up, expected) in [
                (json!({"Status":"Complete"}), false, Reply::Completed),
                (json!({"Error":"DeviceLocked"}), false, Reply::Refused),
                (
                    json!({"Error":"APIInternalError", "ErrorDescription":"No"}),
                    false,
                    Reply::Refused,
                ),
                (
                    json!({"Status":"Removing", "PercentComplete":100}),
                    true,
                    Reply::Lost,
                ),
                (
                    json!({"Status":"Removing", "PercentComplete":100}),
                    false,
                    Reply::Lost,
                ),
            ] {
                let (stream, mut peer) = duplex(16 * 1024);
                let mut bytes = Vec::new();
                plist::to_writer_binary(&mut bytes, &reply).unwrap();
                peer.write_u32(bytes.len() as u32).await.unwrap();
                peer.write_all(&bytes).await.unwrap();
                if hang_up {
                    peer.shutdown().await.unwrap();
                }
                let mut client =
                    InstallationProxyClient::new(Idevice::new(Box::new(stream), "fictional"));
                let result = send_uninstall(&mut client, TARGET, Duration::from_secs(1)).await;
                assert_eq!(result, expected, "{reply}");
                drop(client);
                let size = peer.read_u32().await.unwrap() as usize;
                let mut frame = Vec::new();
                peer.read_to_end(&mut frame).await.unwrap();
                assert_eq!(frame.len(), size, "expected exactly one request");
                assert_eq!(
                    plist::from_bytes::<Value>(&frame).unwrap(),
                    json!({"Command":"Uninstall", "ApplicationIdentifier":TARGET, "ClientOptions":{}})
                );
            }
        });
    }

    #[test]
    fn malformed_requests_are_rejected() {
        let mut bytes = vec![1; 97];
        assert!(Request::read(&bytes[..]).is_err());
        bytes.extend(b"example..puzzle");
        assert!(Request::read(&bytes[..]).is_err());
        bytes.truncate(97);
        bytes.extend(TARGET.as_bytes());
        assert!(Request::read(&bytes[..]).is_ok());
        for kind in [0, 3] {
            bytes[0] = kind;
            assert!(Request::read(&bytes[..]).is_err());
        }
    }
}
