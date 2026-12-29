//! Code shared by AppSnip's helper programs.

pub mod usb;

/// Bundle identifiers are letters, digits and hyphens separated by single dots.
pub fn valid_bundle(id: &str) -> bool {
    id.len() <= 255
        && id.contains('.')
        && id.split('.').all(|part| {
            !part.is_empty() && part.bytes().all(|b| b.is_ascii_alphanumeric() || b == b'-')
        })
}
