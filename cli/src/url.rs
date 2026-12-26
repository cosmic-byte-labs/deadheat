//! The store's URL: `redis://[[user]:password@]host[:port][/database]`, or
//! `rediss://` for a connection with TLS. `valkey://` and `valkeys://` mean the same.

use std::net::Ipv6Addr;

const SPECIAL: &str = "the store URL is not valid: special characters in the user name and \
                       password must be percent-encoded, for example %2F for /";

/// Accepts what the lanes accept (`lib/deadheat/store/url.ex`), so that no run
/// is planned that no lane can join. The client library alone accepts more:
/// unix sockets, other protocol versions, characters that must be encoded.
///
/// No message repeats the URL, which may hold a password.
pub fn connection_info(url: &str) -> Result<redis::ConnectionInfo, String> {
    let (scheme, rest) = url.split_once("://").unwrap_or_default();
    match scheme.to_ascii_lowercase().as_str() {
        "redis" | "valkey" | "rediss" | "valkeys" => {}
        "unix" | "redis+unix" | "valkey+unix" => {
            return problem("the lanes cannot use a unix socket; use a redis:// URL");
        }
        _ => {
            return problem(
                "the store URL must start with redis:// or rediss://, as in redis://host:6379",
            );
        }
    }

    let (rest, fragment) = rest.split_once('#').unwrap_or((rest, ""));
    let (rest, query) = rest.split_once('?').unwrap_or((rest, ""));
    let (server, path) = rest.split_at(rest.find('/').unwrap_or(rest.len()));
    let (login, server) = server.split_once('@').unwrap_or(("", server));
    // Also catches a password cut short by its own "/", "?" or "#": the "@"
    // after it is then in one of the last three.
    let encoded = allowed(login, ":") && [path, query, fragment].iter().all(|t| allowed(t, ":/?"));
    if !encoded {
        return problem(SPECIAL);
    }

    let (host, port) = if let Some(server) = server.strip_prefix('[') {
        match server.split_once(']') {
            Some((host, port)) if host.parse::<Ipv6Addr>().is_ok() => (host, port),
            _ => return problem("the store URL is not valid: the IPv6 address is wrong"),
        }
    } else {
        let (host, port) = server.split_at(server.find(':').unwrap_or(server.len()));
        if !allowed(host, "") {
            return problem(SPECIAL);
        }
        (host, port)
    };
    if host.is_empty() {
        return problem("the store URL is not valid: the host is missing");
    }
    if !is_port(port) {
        return problem("the store URL is not valid: the port must be between 1 and 65535");
    }
    // The client library takes "//" for no database and reads "/./2" as "/2".
    let database = path.trim_matches('/');
    let is_database = database.parse::<i64>().is_ok_and(|number| number >= 0);
    if !is_database && !matches!(path, "" | "/") {
        return problem("the store URL is not valid: the database must be a number");
    }

    // Without what follows the path, where the client library reads "protocol",
    // and "#insecure" as leave to accept any certificate.
    let url = url.split(['?', '#']).next().unwrap_or_default();
    url.parse().map_err(|error: redis::RedisError| {
        // The library adds its own name for the kind of error.
        let text = error.to_string();
        let reason = text.split(" - ").next().unwrap_or_default();
        format!("the store URL is not valid: {reason}")
    })
}

fn problem<T>(message: &str) -> Result<T, String> {
    Err(message.to_string())
}

/// Whether the text has only characters that a URL may have in every part, and
/// the given ones.
fn allowed(text: &str, more: &str) -> bool {
    text.chars()
        .all(|c| c.is_ascii_alphanumeric() || "-._~!$&'()*+,;=%".contains(c) || more.contains(c))
}

/// Whether the text is empty, or a colon and maybe a port.
fn is_port(text: &str) -> bool {
    let Some(port) = text.strip_prefix(':') else {
        return text.is_empty();
    };
    let digits = port.len() <= 5 && port.bytes().all(|b| b.is_ascii_digit());
    port.is_empty() || digits && port.parse::<u16>().is_ok_and(|port| port > 0)
}

#[cfg(test)]
mod tests {
    use redis::ConnectionAddr;

    use super::*;

    const VECTORS: &str = include_str!(concat!(
        env!("CARGO_MANIFEST_DIR"),
        "/../test/fixtures/store_urls.txt"
    ));

    /// The lanes' parser is held to the same file, by
    /// `test/deadheat/store/url_test.exs`.
    #[test]
    fn agrees_with_the_shared_vectors() {
        let vectors = VECTORS.lines().zip(1..);
        let vectors = vectors.filter(|(line, _)| !line.is_empty() && !line.starts_with('#'));
        let results: Vec<_> = vectors
            .map(|(line, number)| check(line).map_err(|e| format!("line {number}: {line}\n  {e}")))
            .collect();
        assert!(!results.is_empty(), "store_urls.txt has no vectors");
        let failures: Vec<_> = results.into_iter().filter_map(Result::err).collect();
        assert!(
            failures.is_empty(),
            "store_urls.txt:\n{}",
            failures.join("\n")
        );
    }

    /// Checks one line of the file, whose header explains the format.
    fn check(line: &str) -> Result<(), String> {
        let malformed = || "the line is malformed".to_string();
        let (kind, rest) = line.split_once(" | ").ok_or_else(malformed)?;
        let count = match kind {
            "accept" => 7,
            "refuse" => 1,
            _ => return Err(malformed()),
        };
        let fields: Option<Vec<_>> = rest.splitn(count, " | ").map(unescape).collect();
        let fields = fields.ok_or_else(malformed)?;
        if fields.len() != count || fields.contains(&String::new()) || line != line.trim() {
            return Err(malformed());
        }

        let result = connection_info(&fields[count - 1]);
        let [security, host, port, database, user, password, _] = &fields[..] else {
            return match result {
                Ok(info) => Err(format!("accepted, as {:?}", info.addr())),
                Err(_) => Ok(()),
            };
        };
        let port = port.parse().map_err(|_| malformed())?;
        let database: i64 = database.parse().map_err(|_| malformed())?;
        let login = [user, password].map(|text| Some(text.as_str()).filter(|text| *text != "-"));

        let info = result.map_err(|message| format!("refused: {message}"))?;
        let settings = info.redis_settings();
        let actual = (
            info.addr(),
            settings.db(),
            [settings.username(), settings.password()],
        );
        let address = match security.as_str() {
            "plain" => ConnectionAddr::Tcp(host.clone(), port),
            "tls" => with_tls(host, port),
            _ => return Err(malformed()),
        };
        let expected = (&address, database, login);
        if actual == expected {
            Ok(())
        } else {
            Err(format!("expected {expected:?}\n  but got  {actual:?}"))
        }
    }

    fn with_tls(host: &str, port: u16) -> ConnectionAddr {
        ConnectionAddr::TcpTls {
            host: host.to_string(),
            port,
            insecure: false,
            tls_params: None,
        }
    }

    /// Reads each `\xHH` as the ASCII character with that code.
    fn unescape(text: &str) -> Option<String> {
        let mut parts = text.split('\\');
        let mut result = parts.next()?.to_string();
        for part in parts {
            let (code, rest) = part.strip_prefix('x')?.split_at_checked(2)?;
            let digits = code.bytes().all(|b| b.is_ascii_hexdigit());
            let code = u8::from_str_radix(code, 16).ok()?;
            if !digits || !code.is_ascii() {
                return None;
            }
            result.push(char::from(code));
            result.push_str(rest);
        }
        Some(result)
    }

    /// The shared vectors say what the lanes read. This also checks the protocol.
    #[test]
    fn reads_what_the_lanes_read() {
        type Login<'a> = (Option<&'a str>, Option<&'a str>);
        let none: Login = (None, None);
        for (url, host, port, database, login) in [
            ("redis://cache", "cache", 6379, 0, none),
            ("valkey://cache:1/2", "cache", 1, 2, none),
            ("REDIS://Cache/", "Cache", 6379, 0, none),
            ("redis://cache:/2/", "cache", 6379, 2, none),
            ("redis://my_store:06379//2", "my_store", 6379, 2, none),
            ("redis://:p%40ss@h", "h", 6379, 0, (None, Some("p@ss"))),
            ("redis://:100%@h", "h", 6379, 0, (None, Some("100%"))),
            ("redis://:a+b@h", "h", 6379, 0, (None, Some("a+b"))),
            (
                "redis://m%65:p:w@h/3",
                "h",
                6379,
                3,
                (Some("me"), Some("p:w")),
            ),
            // Without a password there is no login.
            ("redis://me@h", "h", 6379, 0, (Some("me"), None)),
            ("redis://me:@h", "h", 6379, 0, (Some("me"), None)),
            ("redis://[::1]", "::1", 6379, 0, none),
            ("redis://:pw@[::1]:1/2", "::1", 1, 2, (None, Some("pw"))),
            ("redis://h/2?protocol=resp3#x", "h", 6379, 2, none),
            ("redis://h?protocol=9", "h", 6379, 0, none),
        ] {
            let info = connection_info(url).unwrap();
            let address = ConnectionAddr::Tcp(host.to_string(), port);
            let settings = info.redis_settings();
            assert_eq!(info.addr(), &address, "{url}");
            assert_eq!(settings.db(), database, "{url}");
            assert_eq!((settings.username(), settings.password()), login, "{url}");
            assert_eq!(settings.protocol(), redis::ProtocolVersion::RESP2, "{url}");
        }
    }

    #[test]
    fn says_what_is_wrong_without_repeating_the_url() {
        let (scheme, host) = ("must start with redis://", "the host is missing");
        let (port, database) = ("the port must be", "the database must be a number");
        for (url, expected) in [
            ("rediss://:secret@", host),
            ("valkeys://:secret@h:secret", port),
            ("rediss://:se#cret@h", "percent-encoded"),
            ("redis+tls://:secret@h", scheme),
            ("unix:///run/secret.sock", "cannot use a unix socket"),
            ("redis+unix:///run/secret.sock", "cannot use a unix socket"),
            ("valkey+unix:///run/secret.sock", "cannot use a unix socket"),
            ("http://:secret@h", scheme),
            ("secret", scheme),
            ("secret:6379", scheme),
            ("redis:secret", scheme),
            ("redis://", host),
            ("redis:///2", host),
            ("redis://:secret@", host),
            ("redis://:6379", host),
            ("redis://:secret@h:0", port),
            ("redis://:secret@h:70000", port),
            ("redis://:secret@h:+1", port),
            ("redis://:secret@h:secret", port),
            ("redis://:secret@[::1]secret", port),
            ("redis://:secret@[secret]", "the IPv6 address"),
            ("redis://:secret@[::1%25eth0]", "the IPv6 address"),
            ("redis://:secret@h/secret", database),
            ("redis://:secret@h/-1", database),
            ("redis://:secret@h/2/3", database),
            ("redis://:secret@h//", database),
            ("redis://:secret@h/./2", database),
            ("redis://:se#cret@h", "percent-encoded"),
            ("redis://secret:12/cret@h", "percent-encoded"),
            ("redis://secret:12#cret@h", "percent-encoded"),
            ("redis://secret:12?cret@h", "percent-encoded"),
            ("redis://:secret@secret@h", "percent-encoded"),
            ("redis://:secret secret@h", "percent-encoded"),
            ("redis://:sécret@h", "percent-encoded"),
            ("redis://:secret@h{x}", "percent-encoded"),
            ("redis://:secret@[::1", "the IPv6 address"),
            // The client library refuses these. The lanes must too.
            ("redis://:secret%ff@h", "Password is not valid UTF-8"),
            ("redis://secret%ff@h", "Username is not valid UTF-8"),
            ("redis://:secret@0.0.0.0", "wildcard address"),
            ("redis://:secret@[::]", "wildcard address"),
            ("redis://:secret@[0:0::0]", "wildcard address"),
        ] {
            let message = connection_info(url).unwrap_err();
            assert!(message.contains(expected), "{url}: {message}");
            assert!(!message.contains("cret"), "{message}");
        }
    }
}
