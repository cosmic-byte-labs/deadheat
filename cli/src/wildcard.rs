//! Elixir's `Path.wildcard/1`. In static mode the lanes expand the same
//! patterns with that function, so this follows Erlang's `filelib` closely,
//! also where it is odd: a hidden name is found only when it stands in the
//! part of the pattern before the first wildcard.

use std::ffi::{OsStr, OsString};
use std::path::{Path, PathBuf};

use crate::error::Error;

/// How many directories a pattern may lead through. Each way to a directory
/// counts, and where cycles of symbolic links cross there is no end to them.
/// Elixir does not finish there either.
const DIRECTORY_LIMIT: usize = 1_000_000;

/// Everything that matches the pattern, directories included, in no
/// particular order. Relative patterns are looked up in `root` and give
/// relative paths.
pub fn wildcard(root: &Path, pattern: &str) -> Result<Vec<PathBuf>, Error> {
    let mut start = PathBuf::from(if pattern.starts_with('/') { "/" } else { "" });
    let mut parts = Vec::new();
    for text in pattern.split('/').filter(|text| !text.is_empty()) {
        let part = Part::parse(text).map_err(|reason| {
            Error::Usage(format!("the pattern {pattern:?} is not valid: {reason}"))
        })?;
        match part {
            Part::Literal(name) if parts.is_empty() => start.push(name),
            part => parts.push(part),
        }
    }
    let mut search = Search {
        root,
        found: Vec::new(),
        listed: 0,
    };
    search.walk(start, &parts)?;
    Ok(search.found)
}

struct Search<'a> {
    root: &'a Path,
    found: Vec<PathBuf>,
    listed: usize,
}

impl Search<'_> {
    fn walk(&mut self, base: PathBuf, parts: &[Part]) -> Result<(), Error> {
        match parts.split_first() {
            None => self.found.push(base),
            Some((Part::Recursive, rest)) => self.descend(&base, rest)?,
            Some((Part::Literal(name), rest)) if name == ".." => {
                if self.root.join(&base).is_dir() {
                    self.walk(base.join(name), rest)?;
                }
            }
            Some((part, rest)) => {
                for name in self.list(&base)? {
                    if part.matches(&name) {
                        self.walk(base.join(name), rest)?;
                    }
                }
            }
        }
        Ok(())
    }

    /// Looks for the parts after `**` in `base` and everything below it.
    fn descend(&mut self, base: &Path, parts: &[Part]) -> Result<(), Error> {
        for name in self.list(base)? {
            let path = base.join(&name);
            self.descend(&path, parts)?;
            match parts.split_first() {
                None => self.found.push(path),
                Some((part, rest)) if part.matches(&name) => self.walk(path, rest)?,
                Some(_) => {}
            }
        }
        Ok(())
    }

    /// The names in a directory that are not hidden. Anything that is not a
    /// directory has none.
    ///
    /// A single cycle of symbolic links ends here, and for Elixir at the same
    /// path: the system follows only so many links in one path (40 on Linux).
    fn list(&mut self, dir: &Path) -> Result<Vec<OsString>, Error> {
        let dir = self.root.join(dir);
        if !dir.is_dir() {
            return Ok(Vec::new());
        }
        self.listed += 1;
        if self.listed > DIRECTORY_LIMIT {
            return Err(Error::Failed(format!(
                "a pattern leads through more than {DIRECTORY_LIMIT} directories, last {}\n  \
                 Do symbolic links lead back to a directory above them?",
                dir.display()
            )));
        }
        let names = dir.read_dir().and_then(|entries| {
            entries
                .map(|entry| entry.map(|entry| entry.file_name()))
                .collect::<Result<Vec<_>, _>>()
        });
        let mut names =
            names.map_err(|e| Error::Failed(format!("cannot search {}: {e}", dir.display())))?;
        names.retain(|name| !name.as_encoded_bytes().starts_with(b"."));
        Ok(names)
    }
}

/// What stands between two slashes.
enum Part {
    /// `**` on its own.
    Recursive,
    Literal(String),
    /// Matches when one of them does: one for each choice of `{a,b}`.
    Wild(Vec<Vec<Token>>),
}

#[derive(Clone)]
enum Token {
    Char(char),
    /// `?`
    AnyChar,
    /// `*`
    AnyText,
    /// `[a-z_]`
    OneOf(Ranges),
}

type Ranges = Vec<(char, char)>;

/// A character of the pattern, and whether a backslash took away its special
/// meaning.
type Symbol = (char, bool);

impl Part {
    fn parse(text: &str) -> Result<Part, &'static str> {
        if text == "**" {
            return Ok(Part::Recursive);
        }
        let symbols = symbols(text);
        let names = parse_names(&symbols)?;
        if let [name] = names.as_slice()
            && !symbols.contains(&('{', false))
            && let Some(name) = literal(name)
        {
            return Ok(Part::Literal(name));
        }
        Ok(Part::Wild(names))
    }

    fn matches(&self, name: &OsStr) -> bool {
        match self {
            Part::Recursive => true,
            Part::Literal(literal) => name == literal.as_str(),
            Part::Wild(patterns) => {
                // A name that is not UTF-8 matches with a stand-in for what
                // cannot be read.
                let name: Vec<char> = name.to_string_lossy().chars().collect();
                patterns.iter().any(|pattern| matches(pattern, &name))
            }
        }
    }
}

fn symbols(text: &str) -> Vec<Symbol> {
    let mut chars = text.chars();
    let mut symbols = Vec::new();
    while let Some(c) = chars.next() {
        if c == '\\' {
            symbols.extend(chars.next().map(|escaped| (escaped, true)));
        } else {
            symbols.push((c, false));
        }
    }
    symbols
}

fn literal(name: &[Token]) -> Option<String> {
    let chars = name.iter().map(|token| match token {
        Token::Char(c) => Some(*c),
        _ => None,
    });
    chars.collect()
}

fn parse_names(mut symbols: &[Symbol]) -> Result<Vec<Vec<Token>>, &'static str> {
    let mut names = vec![Vec::new()];
    // The names before the open brace, while there is one. `names` then holds
    // the choices, the one being read last.
    let mut before: Option<Vec<Vec<Token>>> = None;

    while let Some((&(c, escaped), rest)) = symbols.split_first() {
        symbols = rest;
        let token = match c {
            _ if escaped => Token::Char(c),
            '?' => Token::AnyChar,
            '*' => Token::AnyText,
            '[' => match parse_set(rest) {
                Some((set, rest)) => {
                    symbols = rest;
                    Token::OneOf(set)
                }
                None => Token::Char(c),
            },
            '{' if before.is_some() => return Err("it has a { inside another {"),
            '{' => {
                before = Some(std::mem::replace(&mut names, vec![Vec::new()]));
                continue;
            }
            ',' if before.is_some() => {
                names.push(Vec::new());
                continue;
            }
            '}' if before.is_some() => {
                let choices = std::mem::take(&mut names);
                for start in before.take().iter().flatten() {
                    names.extend(choices.iter().map(|end| [&start[..], end].concat()));
                }
                continue;
            }
            _ => Token::Char(c),
        };
        // Within braces a token belongs to the last choice only.
        let first = if before.is_some() { names.len() - 1 } else { 0 };
        for name in &mut names[first..] {
            name.push(token.clone());
        }
    }
    if before.is_some() {
        return Err("a { has no } before the next slash or the end");
    }
    Ok(names)
}

/// Reads a set after its `[`. Without a `]` it is not a set.
fn parse_set(mut symbols: &[Symbol]) -> Option<(Ranges, &[Symbol])> {
    let mut set = Vec::new();
    if let [(']', false), rest @ ..] = symbols {
        set.push((']', ']'));
        symbols = rest;
    }
    loop {
        match symbols {
            [(low, false), ('-', false), (high, _), rest @ ..] if low <= high => {
                set.push((*low, *high));
                symbols = rest;
            }
            [(']', false), rest @ ..] => return Some((set, rest)),
            [(c, _), rest @ ..] => {
                set.push((*c, *c));
                symbols = rest;
            }
            [] => return None,
        }
    }
}

fn matches(pattern: &[Token], name: &[char]) -> bool {
    let Some((token, rest)) = pattern.split_first() else {
        return name.is_empty();
    };
    if let Token::AnyText = token {
        return (0..=name.len()).any(|taken| matches(rest, &name[taken..]));
    }
    let Some((c, name)) = name.split_first() else {
        return false;
    };
    let accepted = match token {
        Token::Char(expected) => c == expected,
        Token::AnyChar | Token::AnyText => true,
        Token::OneOf(set) => set.iter().any(|(low, high)| (low..=high).contains(&c)),
    };
    accepted && matches(rest, name)
}
