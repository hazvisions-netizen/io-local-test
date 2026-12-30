//! Takes the words of a log line out of the firmware.
//!
//! `coded!(sink; "[PWR] {} mV after {:.1} s", mv, s)` becomes a call of `sink` with where the
//! words are and only the values, printed as the line asks and parted by `\x1f`. The words go to
//! the section `.logtext`, which the linker script keeps in the ELF and out of the image:
//! two bytes of length (little end first), then the pieces between the values, parted by `\x1f`.
//! `tools/log_words.py` makes the table from it, and the relay puts the two together again.

use proc_macro::{Delimiter, Group, Literal, TokenStream, TokenTree};

const PART: char = '\u{1f}';

#[proc_macro]
pub fn coded(input: TokenStream) -> TokenStream {
    match build(input) {
        Ok(out) => out,
        Err(why) => format!("compile_error!({why:?})").parse().unwrap(),
    }
}

fn build(input: TokenStream) -> Result<TokenStream, String> {
    let mut tokens = input.into_iter();
    let mut sink = TokenStream::new();
    loop {
        match tokens.next() {
            Some(TokenTree::Punct(p)) if p.as_char() == ';' => break,
            Some(token) => sink.extend([token]),
            None => return Err("coded!(sink; \"text\", values)".into()),
        }
    }
    let mut first = tokens.next().ok_or("a log line needs its text")?;
    while let TokenTree::Group(group) = &first {
        if group.delimiter() != Delimiter::None {
            break;
        }
        let inner = group.stream().into_iter().next().ok_or("a log line needs its text")?;
        first = inner;
    }
    let TokenTree::Literal(text) = first else {
        return Err("the text of a log line is written out in it; for other text use log_plain!".into());
    };
    let (words, values) = split(&unquote(&text.to_string())?)?;
    if words.len() > u16::MAX as usize {
        return Err("a log line this long is not kept".into());
    }
    let mut kept = (words.len() as u16).to_le_bytes().to_vec();
    kept.extend(words.as_bytes());

    // The values' own text, at the place of the line's text, so `{name}` finds its variable.
    let mut shown = Literal::string(&values);
    shown.set_span(text.span());
    let mut print = TokenStream::from(TokenTree::Literal(shown));
    print.extend(tokens);
    let head: TokenStream = format!(
        "#[unsafe(link_section = \".logtext\")] static WORDS: [u8; {}] = *",
        kept.len()
    )
    .parse()
    .unwrap();
    let mut body = head;
    body.extend([TokenTree::Literal(Literal::byte_string(&kept))]);
    body.extend("; ".parse::<TokenStream>().unwrap());
    body.extend(sink);
    let mut args: TokenStream = "&WORDS, ::core::format_args!".parse().unwrap();
    args.extend([TokenTree::Group(Group::new(Delimiter::Parenthesis, print))]);
    body.extend([TokenTree::Group(Group::new(Delimiter::Parenthesis, args))]);
    Ok(TokenTree::Group(Group::new(Delimiter::Brace, body)).into())
}

/// The words with `\x1f` where a value goes, and the same line with nothing but its values.
fn split(line: &str) -> Result<(String, String), String> {
    if line.contains(PART) {
        return Err("a log line cannot hold \\x1f".into());
    }
    let (mut words, mut values) = (String::new(), String::new());
    let mut rest = line.chars().peekable();
    while let Some(c) = rest.next() {
        match c {
            '{' | '}' if rest.peek() == Some(&c) => {
                rest.next();
                words.push(c);
            }
            '{' => {
                if words.contains(PART) {
                    values.push(PART);
                }
                words.push(PART);
                values.push('{');
                loop {
                    let c = rest.next().ok_or("a { without its }")?;
                    values.push(c);
                    if c == '}' {
                        break;
                    }
                }
            }
            '}' => return Err("a } without its {".into()),
            c => words.push(c),
        }
    }
    Ok((words, values))
}

/// What a string literal of the source stands for.
fn unquote(literal: &str) -> Result<String, String> {
    if let Some(raw) = literal.strip_prefix('r') {
        let raw = raw.trim_matches('#');
        return Ok(raw.strip_prefix('"').and_then(|r| r.strip_suffix('"')).ok_or("not a string")?.into());
    }
    let inside = literal.strip_prefix('"').and_then(|r| r.strip_suffix('"')).ok_or("the text of a log line is a string")?;
    let mut out = String::new();
    let mut rest = inside.chars().peekable();
    while let Some(c) = rest.next() {
        if c != '\\' {
            out.push(c);
            continue;
        }
        match rest.next().ok_or("a \\ at the end")? {
            'n' => out.push('\n'),
            'r' => out.push('\r'),
            't' => out.push('\t'),
            '0' => out.push('\0'),
            c @ ('\\' | '"' | '\'') => out.push(c),
            'x' => {
                let hex: String = rest.by_ref().take(2).collect();
                out.push(u8::from_str_radix(&hex, 16).map_err(|e| e.to_string())? as char);
            }
            'u' => {
                let hex: String = rest.by_ref().skip(1).take_while(|c| *c != '}').filter(|c| *c != '_').collect();
                out.push(u32::from_str_radix(&hex, 16).ok().and_then(char::from_u32).ok_or("not a character")?);
            }
            '\n' => while rest.next_if(|c| c.is_ascii_whitespace()).is_some() {},
            c => return Err(format!("\\{c} is not known here")),
        }
    }
    Ok(out)
}
