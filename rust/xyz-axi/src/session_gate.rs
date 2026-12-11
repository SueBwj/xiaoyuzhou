use std::collections::HashSet;

#[derive(Clone, Copy, Debug, Hash, PartialEq, Eq)]
pub enum Host {
    Claude,
    Codex,
    OpenCode,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum EventKind {
    Startup,
    Other,
}

pub struct Evidence<'a> {
    pub host: Host,
    pub event: EventKind,
    pub session_id: Option<&'a str>,
    pub binding_version: Option<&'a str>,
    pub trusted_installation: bool,
    pub trusted_launch_chain: bool,
    pub trusted_host: bool,
    pub valid_binding: bool,
    pub noninteractive_credentials: bool,
}

fn valid_identifier(value: Option<&str>) -> bool {
    value.is_some_and(|id| !id.is_empty() && id.len() <= 256 && !id.chars().any(char::is_control))
}

#[derive(Default)]
pub struct SessionGate {
    attempted: HashSet<(Host, String, String)>,
}

impl SessionGate {
    pub fn context<T>(
        &mut self,
        evidence: &Evidence<'_>,
        read: impl FnOnce() -> Result<T, ()>,
    ) -> Option<T> {
        if evidence.event != EventKind::Startup
            || !valid_identifier(evidence.session_id)
            || !valid_identifier(evidence.binding_version)
            || !evidence.trusted_installation
            || !evidence.trusted_launch_chain
            || !evidence.trusted_host
            || !evidence.valid_binding
            || !evidence.noninteractive_credentials
        {
            return None;
        }
        let key = (
            evidence.host,
            evidence.session_id?.to_owned(),
            evidence.binding_version?.to_owned(),
        );
        if !self.attempted.insert(key) {
            return None;
        }
        read().ok()
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::cell::Cell;

    #[test]
    fn approved_session_requires_trust_before_read_and_deduplicates() {
        for host in [Host::Claude, Host::Codex, Host::OpenCode] {
            let mut evidence = Evidence {
                host,
                event: EventKind::Startup,
                session_id: Some("synthetic-session-1"),
                binding_version: Some("binding-1"),
                trusted_installation: true,
                trusted_launch_chain: true,
                trusted_host: true,
                valid_binding: true,
                noninteractive_credentials: true,
            };
            let calls = Cell::new(0);
            let read = || {
                calls.set(calls.get() + 1);
                Ok("synthetic context")
            };
            let mut gate = SessionGate::default();
            for reject in 0..10 {
                evidence.trusted_installation = reject != 0;
                evidence.trusted_launch_chain = reject != 1;
                evidence.trusted_host = reject != 2;
                evidence.valid_binding = reject != 3;
                evidence.noninteractive_credentials = reject != 4;
                evidence.session_id = match reject {
                    5 => None,
                    6 => Some(""),
                    7 => Some("bad\nidentifier"),
                    _ => Some("synthetic-session-1"),
                };
                evidence.event = if reject == 8 {
                    EventKind::Other
                } else {
                    EventKind::Startup
                };
                evidence.binding_version = if reject == 9 { None } else { Some("binding-1") };
                assert_eq!(
                    gate.context(&evidence, read),
                    None,
                    "host {host:?}, rejection {reject}"
                );
                assert_eq!(calls.get(), 0, "host {host:?}, rejection {reject}");
            }
            evidence.binding_version = Some("binding-1");
            assert_eq!(gate.context(&evidence, read), Some("synthetic context"));
            assert_eq!(gate.context(&evidence, read), None);
            assert_eq!(calls.get(), 1);
            evidence.binding_version = Some("binding-2");
            assert_eq!(gate.context(&evidence, read), Some("synthetic context"));
            assert_eq!(calls.get(), 2);
            evidence.valid_binding = false;
            assert_eq!(gate.context(&evidence, read), None);
            assert_eq!(calls.get(), 2);
            evidence.valid_binding = true;
            evidence.session_id = Some("synthetic-session-2");
            assert_eq!(
                gate.context(&evidence, || {
                    calls.set(calls.get() + 1);
                    Err::<&str, ()>(())
                }),
                None
            );
            assert_eq!(gate.context(&evidence, read), None);
            assert_eq!(calls.get(), 3);
        }
    }
}
