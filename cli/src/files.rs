//! Finds the run's test files.

use std::collections::BTreeSet;
use std::io::Read;
use std::path::{Component, Path};

use crate::error::Error;
use crate::settings::FileSource;
use crate::wildcard::wildcard;

/// The test files, relative to the current directory, each once, sorted.
/// Never empty: a run that tests nothing must not pass for a run that passed.
pub fn collect(source: &FileSource) -> Result<Vec<String>, Error> {
    let root = std::env::current_dir()
        .map_err(|e| Error::Failed(format!("cannot read the current directory: {e}")))?;
    let files = match source {
        FileSource::Patterns(patterns) => from_patterns(patterns, &root)?,
        FileSource::List(name) => from_list(&read_list(name)?, &root)?,
    };
    if files.is_empty() {
        return Err(Error::Failed(
            "the run has no test files: the file list is empty".to_string(),
        ));
    }
    Ok(files.into_iter().collect())
}

fn from_patterns(patterns: &[String], root: &Path) -> Result<BTreeSet<String>, Error> {
    let mut files = BTreeSet::new();
    for pattern in patterns {
        let mut matched = false;
        for path in wildcard(root, pattern)? {
            if !root.join(&path).is_file() {
                continue;
            }
            let path = path
                .to_str()
                .ok_or_else(|| Error::Failed(format!("the path {path:?} is not valid UTF-8")))?;
            files.insert(normalise(path, root)?);
            matched = true;
        }
        if !matched {
            return Err(Error::Failed(format!(
                "no file matches the pattern {pattern:?} in {}\n  \
                 Is this the project's directory? Patterns are relative to the current directory.",
                root.display()
            )));
        }
    }
    Ok(files)
}

fn read_list(name: &str) -> Result<Vec<u8>, Error> {
    if name == "-" {
        let mut list = Vec::new();
        std::io::stdin().read_to_end(&mut list).map_err(|e| {
            Error::Failed(format!(
                "cannot read the file list from standard input: {e}"
            ))
        })?;
        Ok(list)
    } else {
        std::fs::read(name)
            .map_err(|e| Error::Failed(format!("cannot read the file list {name}: {e}")))
    }
}

/// One path per line, or separated by NUL as `git ls-files -z` prints them.
fn from_list(list: &[u8], root: &Path) -> Result<BTreeSet<String>, Error> {
    let list = list.strip_prefix(b"\xef\xbb\xbf").unwrap_or(list);
    let separator = if list.contains(&0) { 0 } else { b'\n' };
    let mut files = BTreeSet::new();
    for line in list.split(|byte| *byte == separator) {
        let path = std::str::from_utf8(line).map_err(|_| {
            let line = String::from_utf8_lossy(line);
            Error::Failed(format!("{line:?} in the file list is not valid UTF-8"))
        })?;
        // Also takes away the \r of a Windows line end.
        let path = path.trim();
        if path.is_empty() {
            continue;
        }
        let file = normalise(path, root)?;
        if !root.join(&file).is_file() {
            return Err(Error::Failed(format!(
                "{path:?} in the file list is not a file in {}",
                root.display()
            )));
        }
        files.insert(file);
    }
    Ok(files)
}

/// Both halves use paths as hash fields, so one file must have one spelling:
/// relative to `root`, forward slashes, no `.` or `..`.
fn normalise(path: &str, root: &Path) -> Result<String, Error> {
    let outside = || Error::Failed(format!("{path:?} is not a file below {}", root.display()));

    let full = Path::new(path);
    let relative = if full.is_absolute() {
        full.strip_prefix(root).map_err(|_| outside())?
    } else {
        full
    };
    let mut parts = Vec::new();
    for component in relative.components() {
        match component {
            Component::Normal(part) => parts.push(part.to_str().ok_or_else(outside)?),
            Component::CurDir => {}
            Component::ParentDir => {
                parts.pop().ok_or_else(outside)?;
            }
            Component::RootDir | Component::Prefix(_) => return Err(outside()),
        }
    }
    if parts.is_empty() {
        return Err(outside());
    }
    Ok(parts.join("/"))
}

#[cfg(test)]
mod tests {
    use std::ffi::OsStr;
    use std::os::unix::ffi::OsStrExt;
    use std::path::PathBuf;

    use super::*;

    /// A directory with these empty files, removed at the end of the test.
    struct Directory(PathBuf);

    impl Directory {
        fn new(name: &str, files: &[&[u8]]) -> Directory {
            let name = format!("deadheat-files-{name}-{}", std::process::id());
            let root = std::env::temp_dir().join(name);
            for file in files {
                let path = root.join(OsStr::from_bytes(file));
                std::fs::create_dir_all(path.parent().unwrap()).unwrap();
                std::fs::write(path, "").unwrap();
            }
            Directory(root)
        }

        fn matching(&self, pattern: &str) -> Vec<String> {
            let files = from_patterns(&[pattern.to_string()], &self.0);
            files.unwrap().into_iter().collect()
        }

        fn error(&self, pattern: &str) -> String {
            let files = from_patterns(&[pattern.to_string()], &self.0);
            files.unwrap_err().to_string()
        }

        fn listed(&self, list: &[u8]) -> Result<Vec<String>, String> {
            let files = from_list(list, &self.0).map_err(|e| e.to_string())?;
            Ok(files.into_iter().collect())
        }
    }

    impl Drop for Directory {
        fn drop(&mut self) {
            let _ = std::fs::remove_dir_all(&self.0);
        }
    }

    /// The expectations come from running Elixir 1.20.5 on the same tree.
    #[test]
    fn patterns_follow_path_wildcard() {
        let project = Directory::new(
            "wildcard",
            &[
                b"a_test.exs",
                b"b_test.exs",
                b".h_test.exs",
                b"x[1]_test.exs",
                b"{q}_test.exs",
                b"sub/c_test.exs",
                b"sub/deep/d_test.exs",
                b".hid/e_test.exs",
            ],
        );
        std::os::unix::fs::symlink("sub/deep", project.0.join("link")).unwrap();
        for (pattern, expected) in [
            ("{a,b}_test.exs", &["a_test.exs", "b_test.exs"][..]),
            ("{a,b}_{test,x}.exs", &["a_test.exs", "b_test.exs"]),
            ("[ab]_test.exs", &["a_test.exs", "b_test.exs"]),
            ("[b-z]_test.exs", &["b_test.exs"]),
            ("[!a]_test.exs", &["a_test.exs"]),
            ("?_test.exs", &["a_test.exs", "b_test.exs"]),
            ("x[[]1]_test.exs", &["x[1]_test.exs"]),
            ("\\{q}_test.exs", &["{q}_test.exs"]),
            (
                "sub/**/*_test.exs",
                &["sub/c_test.exs", "sub/deep/d_test.exs"],
            ),
            ("sub/**", &["sub/c_test.exs", "sub/deep/d_test.exs"]),
            ("**/d_test.exs", &["link/d_test.exs", "sub/deep/d_test.exs"]),
            ("{sub,link}/*.exs", &["link/d_test.exs", "sub/c_test.exs"]),
            ("*/../a_test.exs", &["a_test.exs"]),
            ("./a_test.exs", &["a_test.exs"]),
            // Hidden names only before the first wildcard.
            (".h_test.exs", &[".h_test.exs"]),
            (".hid/*", &[".hid/e_test.exs"]),
            (".h*", &[]),
            ("*h_test.exs", &[]),
            ("[", &[]),
        ] {
            if expected.is_empty() {
                let error = project.error(pattern);
                assert!(error.contains("no file matches"), "{pattern}: {error}");
            } else {
                assert_eq!(project.matching(pattern), expected, "{pattern}");
            }
        }
        for pattern in ["{a,b", "{sub/c,a}_test.exs", "{a,{b,c}}_test.exs"] {
            let error = project.error(pattern);
            assert!(error.contains("is not valid"), "{pattern}: {error}");
        }
    }

    /// Elixir 1.20.5 finds the same 82 files on Linux.
    #[test]
    fn a_symlink_cycle_is_followed_as_far_as_the_system_does() {
        let project = Directory::new("cycle", &[b"test/a_test.exs", b"test/d/b_test.exs"]);
        std::os::unix::fs::symlink("..", project.0.join("test/d/up")).unwrap();
        let mut expected = Vec::new();
        for name in ["a_test.exs", "d/b_test.exs"] {
            let paths = (0..).map(|times| format!("test/{}{name}", "d/up/".repeat(times)));
            expected.extend(paths.take_while(|path| project.0.join(path).is_file()));
        }
        expected.sort();
        assert!(expected.len() > 2);
        assert_eq!(project.matching("test/**/*_test.exs"), expected);

        // With a second way back the paths double at every link.
        std::os::unix::fs::symlink("..", project.0.join("test/d/up2")).unwrap();
        let error = project.error("test/**/*_test.exs");
        assert!(error.contains("symbolic links"), "{error}");
    }

    #[test]
    fn a_name_that_is_not_utf_8_matters_only_when_it_matches() {
        let project = Directory::new(
            "latin1",
            &[
                b"test/a_test.exs",
                b"test/caf\xe9.txt",
                b"test/caf\xe9/x.txt",
            ],
        );
        assert_eq!(project.matching("test/**/*_test.exs"), ["test/a_test.exs"]);
        let error = project.error("test/*");
        assert_eq!(error, r#"the path "test/caf\xE9.txt" is not valid UTF-8"#);
    }

    #[test]
    fn a_pattern_without_files_is_an_error() {
        let project = Directory::new("none", &[b"test/a_test.exs"]);
        // Matches a directory only.
        let error = project.error("tes?");
        let expected = format!(
            "no file matches the pattern \"tes?\" in {}",
            project.0.display()
        );
        assert!(error.starts_with(&expected), "{error}");
    }

    #[test]
    fn a_list_is_normalised_and_deduplicated() {
        let project = Directory::new("list", &[b"test/a_test.exs", b"test/b_test.exs"]);
        let expected = Ok(vec![
            "test/a_test.exs".to_string(),
            "test/b_test.exs".to_string(),
        ]);
        let absolute = project.0.join("test/b_test.exs");
        let list = format!(
            "\u{feff}./test/b_test.exs\n\n  \r\n test//a_test.exs\t\r\n{}\ntest/x/../a_test.exs",
            absolute.display()
        );
        assert_eq!(project.listed(list.as_bytes()), expected);
        let list = b"test/a_test.exs\0test/b_test.exs\0";
        assert_eq!(project.listed(list), expected);
        assert_eq!(project.listed(b"\n"), Ok(vec![]));
    }

    #[test]
    fn a_listed_path_that_is_not_a_file_is_an_error() {
        let project = Directory::new("missing", &[b"test/a_test.exs"]);
        for path in ["test/gone_test.exs", "test", "test/*_test.exs"] {
            let error = project
                .listed(format!("test/a_test.exs\n{path}\n").as_bytes())
                .unwrap_err();
            let expected = format!("{path:?} in the file list is not a file in ");
            assert!(error.starts_with(&expected), "{error}");
        }
        let error = project.listed(b"test/caf\xe9_test.exs").unwrap_err();
        assert!(error.contains("is not valid UTF-8"), "{error}");
    }

    #[test]
    fn a_path_outside_the_project_is_refused() {
        for path in ["../a_test.exs", "/other/a_test.exs", "test/../..", "."] {
            let error = normalise(path, Path::new("/project")).unwrap_err();
            assert!(error.to_string().contains("not a file below /project"));
        }
    }
}
