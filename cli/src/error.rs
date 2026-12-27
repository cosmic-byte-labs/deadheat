use std::fmt;
use std::io;
use std::sync::Arc;

use redis::ErrorKind;
use rustls::pki_types::InvalidDnsNameError;
use rustls::{AlertDescription, CertificateError};

/// Everything that can go wrong, worded for a person reading a CI log.
#[derive(Debug)]
pub enum Error {
    /// The command line or the environment is wrong. Exit status 2.
    Usage(String),
    /// The store could not be reached, did not answer or is busy for now.
    /// `start` falls back to the static split, `check` fails. A store that
    /// refuses is `Failed`.
    Store(String),
    /// Anything else, including a check that did not pass.
    Failed(String),
}

impl Error {
    pub fn exit_status(&self) -> u8 {
        match self {
            Error::Usage(_) => 2,
            Error::Store(_) | Error::Failed(_) => 1,
        }
    }
}

impl fmt::Display for Error {
    fn fmt(&self, f: &mut fmt::Formatter) -> fmt::Result {
        match self {
            Error::Usage(message) | Error::Store(message) | Error::Failed(message) => {
                f.write_str(message)
            }
        }
    }
}

impl std::error::Error for Error {}

impl From<lexopt::Error> for Error {
    fn from(error: lexopt::Error) -> Self {
        Error::Usage(error.to_string())
    }
}

impl From<redis::RedisError> for Error {
    fn from(error: redis::RedisError) -> Self {
        if let Some(reason) = tls_failure(&error) {
            return Error::Failed(format!("the TLS connection to the store failed: {reason}"));
        }
        if is_outage(&error) {
            return Error::Store(format!("the connection to the store failed: {error}"));
        }
        let answer = answer(error);
        if is_busy(&answer) {
            return Error::Store(format!("the store is busy for now, it answered: {answer}"));
        }
        Error::Failed(format!(
            "the store answered with an error: {answer}\n  \
             This is a mistake in the setup, not an outage: check the store's URL, password, \
             permissions and role."
        ))
    }
}

/// Whether there was no connection or no answer, as opposed to an answer that
/// is an error.
pub fn is_outage(error: &redis::RedisError) -> bool {
    // The second is a host name without an address.
    matches!(error.kind(), ErrorKind::Io | ErrorKind::InvalidClientConfig)
}

/// Why there can be no TLS connection, when that is what the error says. Unlike a
/// lost connection or silence this is no outage: something was reached that is not
/// the store in the URL, cannot prove that it is, or refuses this program. It must
/// be told apart from an outage first, as the client library calls both `Io`.
pub fn tls_failure(error: &redis::RedisError) -> Option<String> {
    type Inner = Arc<dyn std::error::Error + Send + Sync>;
    let inner: &Inner = std::error::Error::source(error)?.downcast_ref()?;
    let Some(io_error) = inner.downcast_ref::<io::Error>() else {
        // These come before connecting. Others are answers of the store, such as a
        // refused login.
        let unreadable = "the certificates that this machine trusts cannot be read";
        return match inner.downcast_ref() {
            // One of this machine's. The server's is refused in an `io::Error`.
            Some(rustls::Error::InvalidCertificate(reason)) => {
                Some(format!("{unreadable}: {reason}"))
            }
            Some(other) => Some(other.to_string()),
            None if inner.is::<InvalidDnsNameError>() => {
                Some("no certificate can be valid for this host name".to_string())
            }
            None if error.kind() == ErrorKind::Io => Some(format!("{unreadable}: {inner}")),
            None => None,
        };
    };
    // Without a TLS error inside, the network failed.
    Some(match io_error.get_ref()?.downcast_ref()? {
        rustls::Error::InvalidCertificate(CertificateError::UnknownIssuer) => {
            "its certificate is not signed by an authority that this machine trusts".to_string()
        }
        rustls::Error::InvalidCertificate(
            CertificateError::NotValidForName | CertificateError::NotValidForNameContext { .. },
        ) => "its certificate is not valid for this host name".to_string(),
        rustls::Error::InvalidCertificate(reason) => {
            format!("its certificate is refused: {reason}")
        }
        rustls::Error::AlertReceived(AlertDescription::CertificateRequired) => {
            "it asks for a client certificate, which is not supported".to_string()
        }
        rustls::Error::InvalidMessage(_) => "what listens there does not speak TLS".to_string(),
        other => other.to_string(),
    })
}

/// Whether the store said that it cannot serve anyone for now.
fn is_busy(answer: &str) -> bool {
    // A store that cannot serve EXEC puts the reason behind this. When it has
    // refused an earlier command of the transaction, the answer to that one
    // comes first, see `answer`.
    let wrapper = "EXECABORT Transaction discarded because of: ";
    let answer = answer.strip_prefix(wrapper).unwrap_or(answer);
    let code = answer.split(' ').next().unwrap_or_default();
    let codes = ["LOADING", "BUSY", "TRYAGAIN", "MASTERDOWN", "CLUSTERDOWN"];
    // The client library replaces the code of a refused SELECT with ERR. Of
    // these five, only BUSY is an answer to SELECT.
    codes.contains(&code) || answer.contains(" is busy running a ")
}

/// What the store said, without the client library's own wording.
fn answer(error: redis::RedisError) -> String {
    if let (Some(code), Some(detail)) = (error.code(), error.detail()) {
        return format!("{code} {detail}");
    }
    let text = error.to_string();
    // A pipeline or a transaction fails with an error for each command.
    let first = error.into_server_errors();
    match first.as_deref() {
        Some([(_, first), ..]) => format!("{} {}", first.code(), first.details().unwrap_or("")),
        _ => text,
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn blames_the_trusted_certificates_only_for_their_own_errors() {
        let reason = |error: rustls::Error| tls_failure(&error.into()).unwrap();
        let unreadable = "the certificates that this machine trusts cannot be read";
        let certificate = reason(CertificateError::BadEncoding.into());
        assert!(certificate.starts_with(unreadable), "{certificate}");

        let other = rustls::Error::FailedToGetCurrentTime;
        assert_eq!(reason(other.clone()), other.to_string());
    }

    /// What real servers answered to EXEC when the commands before it had been
    /// queued: Redis 7.2.17 and 8.12.2, Valkey 7.2.17 and 8.1.13. The four
    /// agree, except that Valkey 8 calls itself Valkey.
    #[test]
    fn knows_a_busy_store_by_its_answer_to_exec() {
        let script = "is busy running a script. You can only call";
        let discarded = "EXECABORT Transaction discarded because of:";
        for name in ["Redis", "Valkey"] {
            for answer in [
                // During EVAL and FCALL of an endless loop.
                format!("{discarded} BUSY {name} {script} SCRIPT KILL or SHUTDOWN NOSAVE."),
                format!("{discarded} BUSY {name} {script} FUNCTION KILL or SHUTDOWN NOSAVE."),
                // During DEBUG RELOAD.
                format!("{discarded} LOADING {name} is loading the dataset in memory"),
            ] {
                assert!(is_busy(&answer), "{answer}");
            }
        }
        for answer in [
            // A writable replica without its master. A read-only one answers
            // READONLY, below.
            "EXECABORT Transaction discarded because of: MASTERDOWN Link with MASTER is down and \
             replica-serve-stale-data is set to 'no'.",
            // In cluster mode, without the wrapper: another slot or this one
            // has no node, this one is moving.
            "CLUSTERDOWN The cluster is down",
            "CLUSTERDOWN Hash slot not served",
            "TRYAGAIN Multiple keys request during rehashing of slot",
        ] {
            assert!(is_busy(answer), "{answer}");
        }
        for refusal in [
            "READONLY You can't write against a read only replica.",
            "OOM command not allowed when used memory > 'maxmemory'.",
            "NOREPLICAS Not enough good replicas to write.",
        ] {
            let answer = format!("{discarded} {refusal}");
            assert!(!is_busy(&answer), "{answer}");
        }
    }
}
