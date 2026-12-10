use crate::qr_protocol::{Poll, Ticket};
use std::time::Duration;

trait QrClient {
    fn create(&self) -> Result<Ticket, &'static str>;
    fn poll(&self, id: &str) -> Result<Poll, &'static str>;
    fn web_identity(&self, access: &str) -> Result<String, &'static str>;
    fn listener_identity(&self, access: &str) -> Result<String, &'static str>;
    fn device_id(&self) -> &str;
}

impl QrClient for crate::qr_live::LiveQR {
    fn create(&self) -> Result<Ticket, &'static str> {
        self.create()
    }
    fn poll(&self, id: &str) -> Result<Poll, &'static str> {
        self.poll(id)
    }
    fn web_identity(&self, access: &str) -> Result<String, &'static str> {
        self.web_identity(access)
    }
    fn listener_identity(&self, access: &str) -> Result<String, &'static str> {
        self.listener_identity(access)
    }
    fn device_id(&self) -> &str {
        self.device_id()
    }
}

fn drive_login<C, Show, Now, Wait, Commit>(
    client: &C,
    mut show: Show,
    now: Now,
    mut wait: Wait,
    commit: Commit,
) -> Result<(), &'static str>
where
    C: QrClient,
    Show: FnMut(&str) -> Result<(), &'static str>,
    Now: Fn() -> Duration,
    Wait: FnMut(Duration),
    Commit: FnOnce(&[u8]) -> Result<(), &'static str>,
{
    let start = now();
    let ticket = client.create()?;
    let deadline = start
        .checked_add(ticket.ttl.min(Duration::from_secs(120)))
        .ok_or("INVALID_TICKET")?;
    if ticket.id.is_empty()
        || ticket.url.is_empty()
        || ticket.interval.is_zero()
        || now() >= deadline
    {
        return Err("INVALID_TICKET");
    }
    show(&ticket.url)?;
    loop {
        let current = now();
        if current >= deadline {
            return Err("QR_EXPIRED");
        }
        let target = current + ticket.interval.min(deadline - current);
        wait(target - current);
        if now() < target {
            return Err("CLOCK_ERROR");
        }
        if now() >= deadline {
            return Err("QR_EXPIRED");
        }
        match client.poll(&ticket.id)? {
            Poll::Waiting => continue,
            Poll::Expired => return Err("QR_EXPIRED"),
            Poll::Cancelled => return Err("AUTH_CANCELLED"),
            Poll::Used => return Err("QR_ALREADY_USED"),
            Poll::Confirmed { access, refresh } => {
                let web = client.web_identity(&access)?;
                if now() >= deadline {
                    return Err("QR_EXPIRED");
                }
                let listener = client.listener_identity(&access)?;
                if now() >= deadline {
                    return Err("QR_EXPIRED");
                }
                if web.trim().is_empty() || web != listener {
                    return Err("IDENTITY_MISMATCH");
                }
                let payload = serde_json::to_vec(&serde_json::json!({
                    "accessToken": access, "refreshToken": refresh, "deviceId": client.device_id(),
                    "savedAt": chrono::Utc::now().to_rfc3339(),
                }))
                .map_err(|_| "CREDENTIAL_SAVE_FAILED")?;
                commit(&payload)?;
                return Ok(());
            }
        }
    }
}

struct SyntheticClient;
impl QrClient for SyntheticClient {
    fn create(&self) -> Result<Ticket, &'static str> {
        Ok(Ticket {
            id: "synthetic-challenge".into(),
            url: "https://h5.xiaoyuzhoufm.com/oauth?qrcode_id=synthetic-challenge".into(),
            ttl: Duration::from_secs(120),
            interval: Duration::from_secs(1),
        })
    }
    fn poll(&self, id: &str) -> Result<Poll, &'static str> {
        if id != "synthetic-challenge" {
            return Err("STALE_TICKET");
        }
        Ok(Poll::Confirmed {
            access: "synthetic-access".into(),
            refresh: "synthetic-refresh".into(),
        })
    }
    fn web_identity(&self, _: &str) -> Result<String, &'static str> {
        Ok("synthetic-identity".into())
    }
    fn listener_identity(&self, _: &str) -> Result<String, &'static str> {
        Ok("synthetic-identity".into())
    }
    fn device_id(&self) -> &str {
        "synthetic-device"
    }
}

pub fn offline_login() -> Result<(), &'static str> {
    let time = std::cell::Cell::new(Duration::ZERO);
    let mut saved: Option<Vec<u8>> = None;
    drive_login(
        &SyntheticClient,
        |_| Ok(()),
        || time.get(),
        |duration| time.set(time.get() + duration),
        |bytes| {
            saved = Some(bytes.to_vec());
            Ok(())
        },
    )?;
    if saved.is_none() {
        return Err("CREDENTIAL_SAVE_FAILED");
    }
    Ok(())
}

pub fn live_login(replace: bool) -> Result<(), &'static str> {
    use crate::{coordination, credentials::NativeStore, qr_live::LiveQR, terminal};
    use std::time::Instant;
    let directory = coordination::default_directory().map_err(|_| "CREDENTIAL_UNREADABLE")?;
    let store = NativeStore;
    let (revision, exists) =
        coordination::snapshot(&directory, &store).map_err(|_| "CREDENTIAL_UNREADABLE")?;
    if exists && !replace {
        return Err("SESSION_EXISTS");
    }
    let started = Instant::now();
    let client = LiveQR::new().map_err(|_| "NETWORK_ERROR")?;
    drive_login(
        &client,
        terminal::show_qr,
        || started.elapsed(),
        std::thread::sleep,
        |payload| {
            coordination::commit(&directory, &store, revision, replace, payload).map_err(|error| {
                match error {
                    coordination::RefreshError::Stale => "SESSION_CHANGED",
                    coordination::RefreshError::Existing => "SESSION_EXISTS",
                    _ => "CREDENTIAL_SAVE_FAILED",
                }
            })
        },
    )
}

pub fn live_status() -> Result<(bool, bool), &'static str> {
    let directory =
        crate::coordination::default_directory().map_err(|_| "CREDENTIAL_UNREADABLE")?;
    let client = crate::network::ApiClient::new().map_err(|_| "NETWORK_ERROR")?;
    crate::account::status(
        &directory,
        &crate::credentials::NativeStore,
        |operation, headers, body| {
            client
                .send(operation, None, headers, body)
                .map_err(|_| "NETWORK_ERROR")
        },
    )
}

pub fn live_logout() -> Result<bool, &'static str> {
    let directory =
        crate::coordination::default_directory().map_err(|_| "CREDENTIAL_UNREADABLE")?;
    crate::coordination::logout(&directory, &crate::credentials::NativeStore)
        .map_err(|_| "CREDENTIAL_UNREADABLE")
}

#[cfg(test)]
mod tests {
    use super::*;
    struct Mismatch;
    impl QrClient for Mismatch {
        fn create(&self) -> Result<Ticket, &'static str> {
            SyntheticClient.create()
        }
        fn poll(&self, id: &str) -> Result<Poll, &'static str> {
            SyntheticClient.poll(id)
        }
        fn web_identity(&self, access: &str) -> Result<String, &'static str> {
            SyntheticClient.web_identity(access)
        }
        fn listener_identity(&self, _: &str) -> Result<String, &'static str> {
            Ok("other-identity".into())
        }
        fn device_id(&self) -> &str {
            "synthetic-device"
        }
    }
    struct Expiring;
    impl QrClient for Expiring {
        fn create(&self) -> Result<Ticket, &'static str> {
            let mut ticket = SyntheticClient.create()?;
            ticket.ttl = Duration::from_secs(1);
            Ok(ticket)
        }
        fn poll(&self, _: &str) -> Result<Poll, &'static str> {
            panic!("expired ticket must not be polled")
        }
        fn web_identity(&self, _: &str) -> Result<String, &'static str> {
            unreachable!()
        }
        fn listener_identity(&self, _: &str) -> Result<String, &'static str> {
            unreachable!()
        }
        fn device_id(&self) -> &str {
            "synthetic-device"
        }
    }
    #[test]
    fn expired_ticket_never_commits() {
        let time = std::cell::Cell::new(Duration::ZERO);
        let mut committed = false;
        let result = drive_login(
            &Expiring,
            |_| Ok(()),
            || time.get(),
            |d| time.set(time.get() + d),
            |_| {
                committed = true;
                Ok(())
            },
        );
        assert_eq!(result, Err("QR_EXPIRED"));
        assert!(!committed);
    }
    #[test]
    fn identity_mismatch_cannot_commit_a_session() {
        let time = std::cell::Cell::new(Duration::ZERO);
        let mut committed = false;
        let result = drive_login(
            &Mismatch,
            |_| Ok(()),
            || time.get(),
            |d| time.set(time.get() + d),
            |_| {
                committed = true;
                Ok(())
            },
        );
        assert_eq!(result, Err("IDENTITY_MISMATCH"));
        assert!(!committed);
    }
}
