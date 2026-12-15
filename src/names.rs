//! Member names in the encodings that came before UTF-8. 7zz reads a name as UTF-8 and
//! keeps each byte that is not as a character from U+EF80 to U+EFFF. On macOS it prints
//! and takes those characters. On Linux it prints and takes the bytes themselves. Here a
//! name always holds the characters, so the bytes can be read back and decoded with the
//! encoding the user names.

use std::{borrow::Cow, ffi::OsString, sync::OnceLock};

use crate::error::{Error, Result};

/// The upper half of CP437, the encoding of DOS and of ZIP itself, which encoding_rs
/// leaves out.
const CP437: &str = "ÇüéâäàåçêëèïîìÄÅÉæÆôöòûùÿÖÜ¢£¥₧ƒáíóúñÑªº¿⌐¬½¼¡«»░▒▓│┤╡╢╖╕╣║╗╝╜╛┐└┴┬├─┼╞╟╚╔╩╦╠═╬╧╨╤╥╙╘╒╓╫╪┘┌█▄▌▐▀αßΓπΣσµτΦΘΩδ∞φε∩≡±≥≤⌠⌡÷≈°∙·√ⁿ²■\u{a0}";

enum Decoder {
    Cp437,
    Other(&'static encoding_rs::Encoding),
}

static CHOSEN: OnceLock<(String, Decoder)> = OnceLock::new();

/// Sets the encoding of legacy names for this process, by a label such as `shift_jis`.
pub fn choose(label: &str) -> Result<()> {
    let decoder = if label.eq_ignore_ascii_case("cp437") {
        Decoder::Cp437
    } else {
        let encoding = encoding_rs::Encoding::for_label(label.as_bytes());
        Decoder::Other(encoding.ok_or_else(|| Error::new("request", "Unknown name encoding"))?)
    };
    let _ = CHOSEN.set((label.to_ascii_lowercase(), decoder));
    Ok(())
}

/// The label of the chosen encoding, which a kept listing is good for.
pub fn label() -> Option<&'static str> {
    CHOSEN.get().map(|(label, _)| label.as_str())
}

fn escaped(character: char) -> bool {
    ('\u{ef80}'..='\u{efff}').contains(&character)
}

/// The bytes that an archive stores for `name`.
fn stored(name: &str) -> Vec<u8> {
    let mut bytes = Vec::with_capacity(name.len());
    for character in name.chars() {
        if escaped(character) {
            bytes.push((u32::from(character) - 0xef00) as u8);
        } else {
            bytes.extend_from_slice(character.encode_utf8(&mut [0; 4]).as_bytes());
        }
    }
    bytes
}

/// What 7zz printed, as text in which a byte that is not UTF-8 is its character.
pub fn printed(output: &[u8]) -> Cow<'_, str> {
    if let Ok(text) = std::str::from_utf8(output) {
        return Cow::Borrowed(text);
    }
    let mut text = String::with_capacity(output.len());
    for chunk in output.utf8_chunks() {
        text.push_str(chunk.valid());
        for &byte in chunk.invalid() {
            text.push(char::from_u32(0xef00 + u32::from(byte)).expect("a private use character"));
        }
    }
    Cow::Owned(text)
}

/// A member name, or a switch that ends in one, as an argument for 7zz.
pub fn argument(name: &str) -> OsString {
    #[cfg(target_os = "linux")]
    if name.chars().any(escaped) {
        return std::os::unix::ffi::OsStringExt::from_vec(stored(name));
    }
    name.into()
}

/// A link's target as its member stores it, read like a name.
pub fn target(stored: &[u8]) -> String {
    let text = printed(stored);
    decode(&text).unwrap_or_else(|| text.into_owned())
}

/// `name` as the chosen encoding reads its bytes, if 7zz could not read them all as UTF-8
/// and the encoding can.
pub fn decode(name: &str) -> Option<String> {
    let (_, decoder) = CHOSEN.get()?;
    if !name.chars().any(escaped) {
        return None;
    }
    let bytes = stored(name);
    match decoder {
        Decoder::Cp437 => {
            let upper: Vec<char> = CP437.chars().collect();
            let read = |byte: u8| match byte.checked_sub(0x80) {
                Some(index) => upper[usize::from(index)],
                None => char::from(byte),
            };
            Some(bytes.into_iter().map(read).collect())
        }
        Decoder::Other(encoding) => encoding
            .decode_without_bom_handling_and_without_replacement(&bytes)
            .map(Cow::into_owned),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn reads_back_the_bytes_that_are_not_utf8() {
        // The table has one character for each byte from 0x80 up.
        assert_eq!(CP437.chars().count(), 128);
        // Nothing is chosen yet, so names stay as they are.
        let table = printed(b"\x88\xea\x97\x97\x95\x5c.txt").into_owned();
        assert_eq!(
            table.chars().count(),
            8,
            "three bytes, one character, a backslash, .txt"
        );
        assert_eq!(printed(b"plain.txt"), "plain.txt");
        // Linux takes the bytes back; macOS takes the characters.
        let argument = argument(&format!("-i!{table}"));
        if cfg!(target_os = "linux") {
            assert_eq!(
                argument.as_encoded_bytes(),
                b"-i!\x88\xea\x97\x97\x95\x5c.txt"
            );
        } else {
            assert_eq!(argument.to_str(), Some(format!("-i!{table}").as_str()));
        }
        assert_eq!(decode(&table), None);
        assert_eq!(choose("no-such-encoding").unwrap_err().kind, "request");
        choose("Shift_JIS").unwrap();
        assert_eq!(label(), Some("shift_jis"));
        // The middle bytes are valid UTF-8, which 7zz prints as one character, and the last
        // character ends in the byte of a backslash.
        assert_eq!(decode(&table).as_deref(), Some("一覧表.txt"));
        let folder = printed(b"\x83\x74\x83\x48\x83\x8b\x83\x5f/\x83\x5c\x81\x5b\x83\x58.txt");
        assert_eq!(decode(&folder).as_deref(), Some("フォルダ/ソース.txt"));
        // A name without such bytes, or with bytes the encoding cannot read, stays.
        assert_eq!(decode("plain.txt"), None);
        assert_eq!(decode(&printed(b"\x81.txt")), None);
    }
}
