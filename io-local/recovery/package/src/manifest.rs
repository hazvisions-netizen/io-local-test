//! `OtaFileInfo.json` and `OtaRuntimeInfo.json`, read strictly: anything unusual is refused. A
//! refusal costs nothing, and a list we read differently from the maker's program could.
use crate::Why;
use crate::md5::from_hex;

#[derive(Clone, Copy, Default, Debug, PartialEq, Eq)]
pub struct Row<'a> {
    pub name: &'a str,
    pub size: u32,
    pub md5: [u8; 16],
    /// 1: an image for the NOR, 2: a sensor library, 3: a file for the NAND.
    pub mode: u32,
    pub address: &'a str,
    pub path: &'a str,
}

enum Value<'a> {
    Text(&'a str),
    Number(u32),
    /// Below zero: only the installer's own notes in the version file could hold one.
    Negative,
}

#[derive(Clone)]
struct Reader<'a> {
    text: &'a [u8],
    at: usize,
}

impl<'a> Reader<'a> {
    fn next(&mut self) -> Option<u8> {
        while self.text.get(self.at).is_some_and(|c| b" \t\r\n".contains(c)) {
            self.at += 1;
        }
        let c = *self.text.get(self.at)?;
        self.at += 1;
        Some(c)
    }

    fn expect(&mut self, c: u8) -> Option<()> {
        (self.next()? == c).then_some(())
    }

    /// Printable ASCII without escapes: no file of the maker needs more.
    fn string(&mut self) -> Option<&'a str> {
        self.expect(b'"')?;
        let start = self.at;
        loop {
            match *self.text.get(self.at)? {
                b'"' => break,
                b'\\' => return None,
                b' '..=b'~' => self.at += 1,
                _ => return None,
            }
        }
        self.at += 1;
        core::str::from_utf8(&self.text[start..self.at - 1]).ok()
    }

    fn value(&mut self) -> Option<Value<'a>> {
        match self.next()? {
            b'"' => {
                self.at -= 1;
                self.string().map(Value::Text)
            }
            first @ b'0'..=b'9' => {
                let mut number = u32::from(first - b'0');
                while let Some(c @ b'0'..=b'9') = self.text.get(self.at) {
                    if number == 0 {
                        return None;
                    }
                    number = number.checked_mul(10)?.checked_add(u32::from(c - b'0'))?;
                    self.at += 1;
                }
                Some(Value::Number(number))
            }
            b'-' if matches!(self.text.get(self.at), Some(b'0'..=b'9')) => match self.value()? {
                Value::Number(_) => Some(Value::Negative),
                _ => None,
            },
            _ => None,
        }
    }

    /// `{"key": value, ...}`, not empty.
    fn object(&mut self, mut each: impl FnMut(&'a str, Value<'a>) -> Option<()>) -> Option<()> {
        self.expect(b'{')?;
        loop {
            let key = self.string_after_space()?;
            self.expect(b':')?;
            let value = self.value()?;
            each(key, value)?;
            match self.next()? {
                b',' => {}
                b'}' => return Some(()),
                _ => return None,
            }
        }
    }

    fn string_after_space(&mut self) -> Option<&'a str> {
        if self.next()? != b'"' {
            return None;
        }
        self.at -= 1;
        self.string()
    }

    fn row(&mut self) -> Option<Row<'a>> {
        let (mut row, mut seen) = (Row::default(), 0u32);
        self.object(|key, value| {
            let bit = match (key, value) {
                ("Name", Value::Text(v)) => {
                    row.name = v;
                    1
                }
                ("Size", Value::Number(v)) => {
                    row.size = v;
                    2
                }
                ("Md5", Value::Text(v)) => {
                    row.md5 = from_hex(v.as_bytes())?;
                    4
                }
                ("BurnMode", Value::Number(v)) => {
                    row.mode = v;
                    8
                }
                ("BurnAddr", Value::Text(v)) => {
                    row.address = v;
                    16
                }
                ("BurnPath", Value::Text(v)) => {
                    row.path = v;
                    32
                }
                _ => return None,
            };
            let new = seen & bit == 0;
            seen |= bit;
            new.then_some(())
        })?;
        (seen == 63).then_some(row)
    }

    fn at_end(&mut self) -> bool {
        self.next().is_none()
    }
}

/// Calls `each` for every row, in order. `Err` for a list that is not exactly as the maker makes it.
pub fn rows<'a>(text: &'a [u8], mut each: impl FnMut(u8, Row<'a>) -> Result<(), Why>) -> Result<u8, Why> {
    let mut reader = Reader { text, at: 0 };
    reader.expect(b'[').ok_or(Why::Manifest)?;
    if reader.clone().next() == Some(b']') {
        return Err(Why::EmptyList);
    }
    let mut count = 0u8;
    loop {
        let row = reader.row().ok_or(Why::Manifest)?;
        each(count, row)?;
        count = count.checked_add(1).ok_or(Why::Manifest)?;
        match reader.next() {
            Some(b',') => {}
            Some(b']') if reader.at_end() => return Ok(count),
            _ => return Err(Why::Manifest),
        }
    }
}

/// The one thing the installer takes from `OtaRuntimeInfo.json`.
pub fn version(text: &[u8]) -> Option<&str> {
    let (mut reader, mut found) = (Reader { text, at: 0 }, None);
    reader.object(|key, value| {
        if let ("OsVersion", Value::Text(v)) = (key, value) {
            if found.is_some() {
                return None;
            }
            found = Some(v);
        }
        Some(())
    })?;
    if reader.at_end() { found } else { None }
}

#[cfg(test)]
mod tests {
    use super::*;

    const ROW: &str = r#"{"Name":"a","Size":10,"Md5":"900150983cd24fb0d6963f7d28e17f72","BurnMode":3,"BurnAddr":"M","BurnPath":"/x"}"#;

    fn count(text: &str) -> Result<u8, Why> {
        rows(text.as_bytes(), |_, _| Ok(()))
    }

    #[test]
    fn reads_rows_in_any_order_and_with_any_space() {
        assert_eq!(count(&format!("[{ROW}]")), Ok(1));
        assert_eq!(count(&format!(" [\n {ROW} ,\t{ROW}\r\n]\n")), Ok(2));
        let turned = r#"[{"BurnPath":"", "Size" : 0, "Name":"n","BurnMode":1,"BurnAddr":"0","Md5":"900150983cd24fb0d6963f7d28e17f72"}]"#;
        rows(turned.as_bytes(), |_, row| {
            assert_eq!((row.name, row.size, row.mode, row.address, row.path), ("n", 0, 1, "0", ""));
            Ok(())
        })
        .unwrap();
    }

    #[test]
    fn refuses_everything_else() {
        assert_eq!(count("[]"), Err(Why::EmptyList));
        assert_eq!(count(" [ \n] "), Err(Why::EmptyList));
        let whole = format!("[{ROW}]");
        for end in 0..whole.len() {
            assert_eq!(count(&whole[..end]), Err(Why::Manifest), "cut at {end}");
        }
        for (from, to) in [
            ("10", "-1"), ("10", "1e3"), ("10", "010"), ("10", "4294967296"), ("10", "\"10\""), ("\"a\"", "\"a\\u0041\""),
            ("\"a\"", "\"\u{e9}\""), ("\"a\"", "null"), ("\"Size\"", "\"size\""), ("\"Size\"", "\"BurnMode\""), ("900150", "90015G"),
            ("900150", "90015"), ("}", ",}"), ("}", ",\"More\":1}"), ("]", ",]"), ("]", "]]"), ("]", "] x"), ("[", "{"), ("d28e", "D28E"),
        ] {
            assert_eq!(count(&whole.replacen(from, to, 1)), Err(Why::Manifest), "{from} -> {to}");
        }
    }

    #[test]
    fn finds_the_version_among_other_things() {
        assert_eq!(version(br#"{"OsVersion": "1.0.8.22"}"#), Some("1.0.8.22"));
        assert_eq!(version(br#" { "Other":3, "Code":-4, "OsVersion":"1.0.8.22" } "#), Some("1.0.8.22"));
        for bad in ["", "{}", "{", r#"{"OsVersion":1}"#, r#"{"OsVersion":"1""#, r#"{"OsVersion":"1","OsVersion":"2"}"#, r#"{"OsVersion":"1"} x"#] {
            assert_eq!(version(bad.as_bytes()), None, "{bad}");
        }
    }
}
