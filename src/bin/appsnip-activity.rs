//! Aggregate app-focus records supplied by the native reader. No filesystem access.
use appsnip_helpers::valid_bundle;
use serde::Serialize;
use std::collections::{BTreeMap, BTreeSet, HashMap};
use std::ffi::c_ulong;
use std::io::{self, IsTerminal, Read, Seek, SeekFrom, Write};
use std::process::ExitCode;
use std::time::{SystemTime, UNIX_EPOCH};

type Result<T> = std::result::Result<T, &'static str>;
const WINDOW: usize = 30;
const DAY: f64 = 86_400.0;
const INVALID: &str = "invalid or incomplete activity segment";
const NO_MATCH: &str = "no verified inventory focus gains in the window; usage remains unknown";

#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
struct ActivitySummary {
    as_of_utc_day: usize,
    window_days: usize,
    indexed_days: usize,
    matched_days: u32,
    observed_apps: usize,
    unmatched_gains: usize,
    skipped_records: usize,
}

#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
struct Focus {
    days: u32,
    days_ago: u32,
}

fn main() -> ExitCode {
    if std::env::args_os().skip(1).ne(["--summarize-stdin"])
        || io::stdin().is_terminal()
        || io::stdout().is_terminal()
    {
        return ExitCode::FAILURE;
    }
    let Ok(elapsed) = SystemTime::now().duration_since(UNIX_EPOCH) else {
        return ExitCode::FAILURE;
    };
    let now = elapsed.as_secs_f64() - 978_307_200.0;
    match summarize(io::stdin().lock(), now) {
        Ok(summary) => {
            if writeln!(io::stdout().lock(), "{summary}").is_ok() {
                ExitCode::SUCCESS
            } else {
                ExitCode::FAILURE
            }
        }
        Err(NO_MATCH) => ExitCode::from(20),
        Err(_) => ExitCode::FAILURE,
    }
}

// SEGB v2 stores a 16-byte trailer entry per record. Deleted records still
// delimit the next payload, but contribute no activity or coverage.
fn index_days(
    stream: &mut (impl Read + Seek),
    now: f64,
    days: &mut BTreeSet<usize>,
) -> Result<BTreeMap<u32, bool>> {
    const INVALID: &str = "unsupported or malformed activity index";
    let len = stream.seek(SeekFrom::End(0)).map_err(|_| INVALID)?;
    stream.rewind().map_err(|_| INVALID)?;
    let mut header = [0; 32];
    stream.read_exact(&mut header).map_err(|_| INVALID)?;
    let count = u32::from_le_bytes(header[4..8].try_into().unwrap());
    if &header[..4] != b"SEGB" || count > 1_000_000 || 32 + 16 * u64::from(count) > len {
        return Err(INVALID);
    }
    let start = len - 16 * u64::from(count);
    stream.seek(SeekFrom::Start(start)).map_err(|_| INVALID)?;
    let mut offsets = BTreeMap::new();
    for _ in 0..count {
        let mut entry = [0; 16];
        stream.read_exact(&mut entry).map_err(|_| INVALID)?;
        let end = u32::from_le_bytes(entry[..4].try_into().unwrap());
        let state = u32::from_le_bytes(entry[4..8].try_into().unwrap());
        match state {
            0 if end == 0 => continue,
            4 => continue,
            1 | 3 => {}
            _ => return Err(INVALID),
        }
        if end <= 8 || 32 + u64::from(end) > start || offsets.insert(end, state == 1).is_some() {
            return Err(INVALID);
        }
        if state == 3 {
            continue;
        }
        let seconds = f64::from_le_bytes(entry[8..].try_into().unwrap());
        if !seconds.is_finite() || seconds <= 0.0 || seconds > now {
            return Err(INVALID);
        }
        days.insert((seconds / DAY) as usize);
    }
    Ok(offsets)
}

#[link(name = "z")]
unsafe extern "C" {
    fn crc32_z(crc: c_ulong, bytes: *const u8, len: usize) -> c_ulong;
}

fn checksum(bytes: &[u8]) -> u32 {
    // SAFETY: macOS zlib reads exactly the supplied slice during this call.
    unsafe { crc32_z(0, bytes.as_ptr(), bytes.len()) as u32 }
}

fn varint(data: &mut &[u8]) -> Option<u64> {
    let mut value = 0;
    for shift in (0..64).step_by(7) {
        let (&byte, rest) = data.split_first()?;
        *data = rest;
        if shift == 63 && byte > 1 {
            return None;
        }
        value |= u64::from(byte & 127) << shift;
        if byte < 128 {
            return Some(value);
        }
    }
    None
}

// App.InFocus protobuf: field 3 is a focus transition, 4 the event's Apple
// epoch timestamp and 6 the bundle ID. Never substitute the index timestamp.
fn transition(mut data: &[u8]) -> Option<(bool, f64, &str)> {
    let (mut gained, mut time, mut id) = (None, None, None);
    while !data.is_empty() {
        let key = varint(&mut data)?;
        let (field, wire) = (key >> 3, key & 7);
        match (field, wire) {
            (3, 0) if gained.is_none() => {
                gained = Some(match varint(&mut data)? {
                    0 => false,
                    1 => true,
                    _ => return None,
                })
            }
            (4, 1) if time.is_none() => {
                time = Some(f64::from_le_bytes(data.first_chunk::<8>().copied()?));
                data = &data[8..];
            }
            (6, 2) if id.is_none() => {
                let size = usize::try_from(varint(&mut data)?).ok()?;
                let (text, rest) = data.split_at_checked(size)?;
                id = Some(std::str::from_utf8(text).ok().filter(|s| !s.is_empty())?);
                data = rest;
            }
            (0 | 3 | 4 | 6, _) => return None,
            (_, 0) => {
                varint(&mut data)?;
            }
            (_, 1) => data = data.get(8..)?,
            (_, 2) => {
                let size = usize::try_from(varint(&mut data)?).ok()?;
                data = data.get(size..)?;
            }
            (_, 5) => data = data.get(4..)?,
            _ => return None,
        }
    }
    Some((gained?, time?, id?))
}

struct Observations<'a> {
    // One bit per UTC day, not an event history. Only exact inventory keys exist.
    days: HashMap<&'a str, u32>,
    index: BTreeSet<usize>,
    skipped: usize,
    unmatched: usize,
}

impl<'a> Observations<'a> {
    fn new(ids: impl Iterator<Item = &'a str>) -> Self {
        Self {
            days: ids.map(|id| (id, 0)).collect(),
            index: BTreeSet::new(),
            skipped: 0,
            unmatched: 0,
        }
    }

    fn scan(&mut self, file: &mut (impl Read + Seek), now: f64) -> Result<()> {
        let offsets = index_days(file, now, &mut self.index)?;
        let mut start = 0u64;
        for (end, written) in offsets {
            let end = u64::from(end);
            let offset = start;
            start = end.next_multiple_of(4);
            if !written {
                continue;
            }
            let len = end
                .checked_sub(offset)
                .filter(|n| (9..=1_048_576).contains(n))
                .ok_or(INVALID)?;
            file.seek(SeekFrom::Start(32 + offset))
                .map_err(|_| INVALID)?;
            let mut record = vec![0; len as usize];
            file.read_exact(&mut record).map_err(|_| INVALID)?;
            let crc = u32::from_le_bytes(record[..4].try_into().unwrap());
            if checksum(&record[8..]) != crc {
                return Err("activity record checksum mismatch");
            }
            let Some((gained, time, id)) = transition(&record[8..]) else {
                self.skipped += 1;
                continue;
            };
            if !time.is_finite() || time <= 0.0 || time > now {
                self.skipped += 1;
                continue;
            }
            let age = (now / DAY) as usize - (time / DAY) as usize;
            if !gained || age >= WINDOW {
                continue;
            }
            if let Some(days) = self.days.get_mut(id) {
                *days |= 1 << age;
            } else {
                self.unmatched += 1;
            }
        }
        Ok(())
    }

    fn finish(self, now: f64) -> Result<(ActivitySummary, HashMap<&'a str, u32>)> {
        let all = self.days.values().fold(0, |a, b| a | b);
        if all == 0 {
            return Err(NO_MATCH);
        }
        let today = (now / DAY) as usize;
        Ok((
            ActivitySummary {
                as_of_utc_day: today,
                window_days: WINDOW,
                indexed_days: self
                    .index
                    .iter()
                    .filter(|&&day| today - day < WINDOW)
                    .count(),
                matched_days: all.count_ones(),
                observed_apps: self.days.values().filter(|&&days| days != 0).count(),
                unmatched_gains: self.unmatched,
                skipped_records: self.skipped,
            },
            self.days,
        ))
    }
}

// Private pipes only: little-endian length, JSON IDs, then length-prefixed SEGB
// buffers. Return only positional day counts; never echo IDs or timestamps.
fn summarize(mut input: impl Read, now: f64) -> Result<serde_json::Value> {
    fn length(input: &mut impl Read) -> Result<usize> {
        let mut raw = [0u8; 4];
        input.read_exact(&mut raw).map_err(|_| INVALID)?;
        Ok(u32::from_le_bytes(raw) as usize)
    }
    let n = length(&mut input)?;
    if !(1..=2_000_000).contains(&n) {
        return Err(INVALID);
    }
    let mut bytes = vec![0; n];
    input.read_exact(&mut bytes).map_err(|_| INVALID)?;
    let ids: Vec<String> = serde_json::from_slice(&bytes).map_err(|_| INVALID)?;
    if !(1..=5000).contains(&ids.len()) || ids.iter().any(|s| !valid_bundle(s)) {
        return Err(INVALID);
    }
    let mut observations = Observations::new(ids.iter().map(String::as_str));
    if observations.days.len() != ids.len() {
        return Err(INVALID);
    }
    let count = length(&mut input)?;
    if !(1..=128).contains(&count) {
        return Err(INVALID);
    }
    let mut budget = 128usize * 1024 * 1024;
    for _ in 0..count {
        let size = length(&mut input)?;
        if !(32..=32 * 1024 * 1024).contains(&size) {
            return Err(INVALID);
        }
        budget = budget.checked_sub(size).ok_or(INVALID)?;
        let mut segment = vec![0; size];
        input.read_exact(&mut segment).map_err(|_| INVALID)?;
        observations.scan(&mut io::Cursor::new(segment), now)?;
    }
    let (summary, masks) = observations.finish(now)?;
    let focus: Vec<_> = ids
        .iter()
        .map(|id| {
            let mask = masks[id.as_str()];
            (mask != 0).then_some(Focus {
                days: mask.count_ones(),
                days_ago: mask.trailing_zeros(),
            })
        })
        .collect();
    Ok(serde_json::json!({"summary":summary, "focus":focus}))
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::io::Cursor;

    fn record(id: &str, time: f64, gained: bool) -> Vec<u8> {
        let mut bytes = vec![0x10, 1, 0x18, u8::from(gained), 0x21];
        bytes.extend(time.to_le_bytes());
        bytes.extend([0x32, id.len() as u8]);
        bytes.extend(id.bytes());
        bytes
    }

    fn segment(records: Vec<(u32, Vec<u8>)>) -> Vec<u8> {
        let mut bytes = vec![0; 32];
        bytes[..4].copy_from_slice(b"SEGB");
        bytes[4..8].copy_from_slice(&(records.len() as u32).to_le_bytes());
        let mut trailer = vec![];
        for (state, record) in records {
            bytes.extend(checksum(&record).to_le_bytes());
            bytes.extend([0; 4]);
            bytes.extend(record);
            let end = (bytes.len() - 32) as u32;
            bytes.resize(bytes.len().next_multiple_of(4), 0);
            trailer.push((end, state));
        }
        for (end, state) in trailer.into_iter().rev() {
            bytes.extend(end.to_le_bytes());
            bytes.extend(state.to_le_bytes());
            bytes.extend((100.0 * DAY).to_le_bytes());
        }
        bytes
    }

    #[test]
    fn native_pipe_aggregates_only_matching_ids_in_order() {
        let ids = br#"["example.unseen","example.active"]"#;
        let data = segment(vec![
            (1, record("example.active", 99.0 * DAY, true)),
            (1, record("private.unrelated", 98.0 * DAY, true)),
        ]);
        let mut pipe = (ids.len() as u32).to_le_bytes().to_vec();
        pipe.extend(ids);
        pipe.extend(1u32.to_le_bytes());
        pipe.extend((data.len() as u32).to_le_bytes());
        pipe.extend(data);
        let result = summarize(&pipe[..], 100.0 * DAY).unwrap();
        assert_eq!(
            result["focus"],
            serde_json::json!([null,{"days":1,"daysAgo":1}])
        );
        assert_eq!(result["summary"]["unmatchedGains"], 1);
        assert!(!result.to_string().contains("example") && !result.to_string().contains("private"));
        assert!(summarize(&pipe[..pipe.len() - 1], 100.0 * DAY).is_err());
        assert!(summarize(&u32::MAX.to_le_bytes()[..], 100.0 * DAY).is_err());
    }

    #[test]
    fn exact_focus_days_only_without_retaining_unmatched_ids() {
        let mut observations = Observations::new(["example.Game", "example.Other"].into_iter());
        let data = segment(vec![
            (1, record("example.Game", 70.9 * DAY, true)),
            (1, record("example.Game", 71.2 * DAY, true)),
            (3, record("example.Other", 98.0 * DAY, true)),
            (1, record("example.Other", 99.0 * DAY, false)),
            (1, record("example.game", 99.0 * DAY, true)),
            (1, record("example.Game", 99.1 * DAY, true)),
            (1, record("example.Game", 99.5 * DAY, true)),
            (1, record("example.Other", 101.0 * DAY, true)),
            (1, vec![0x32, 127]),
        ]);
        observations
            .scan(&mut Cursor::new(data), 100.0 * DAY)
            .unwrap();
        let (summary, masks) = observations.finish(100.0 * DAY).unwrap();
        assert_eq!(masks.len(), 2);
        assert_eq!(masks["example.Game"], (1 << 29) | (1 << 1));
        assert_eq!(masks["example.Other"], 0);
        assert_eq!(
            (
                summary.observed_apps,
                summary.matched_days,
                summary.unmatched_gains,
                summary.skipped_records
            ),
            (1, 2, 1, 2)
        );
    }

    #[test]
    fn rejects_corrupt_checksums_and_absent_positive_evidence() {
        let mut data = segment(vec![(1, record("example.Game", 100.0 * DAY, false))]);
        let mut observations = Observations::new(["example.Game"].into_iter());
        observations
            .scan(&mut Cursor::new(&data), 100.0 * DAY)
            .unwrap();
        assert_eq!(observations.finish(100.0 * DAY).err(), Some(NO_MATCH));
        data[32] ^= 1;
        let mut observations = Observations::new(["example.Game"].into_iter());
        assert_eq!(
            observations.scan(&mut Cursor::new(data), 100.0 * DAY).err(),
            Some("activity record checksum mismatch")
        );
    }

    #[test]
    fn invalid_event_fields_do_not_count_as_focus() {
        let mut duplicate = record("example.Test", DAY, true);
        duplicate.extend([0x18, 1]);
        assert!(transition(&duplicate).is_none());
        assert!(transition(&[0xff; 12]).is_none());
        assert!(transition(&[0x21, 1]).is_none());
    }

    #[test]
    fn malformed_indexes_never_become_activity_evidence() {
        let data = segment(vec![(1, record("example.Game", 99.0 * DAY, true))]);
        let trailer = data.len() - 16;
        for (offset, bytes) in [
            (0, b"BAD!".as_slice()),
            (4, &u32::MAX.to_le_bytes()),
            (trailer, &u32::MAX.to_le_bytes()),
            (trailer + 4, &99u32.to_le_bytes()),
            (trailer + 8, &f64::NAN.to_le_bytes()),
            (trailer + 8, &(101.0 * DAY).to_le_bytes()),
        ] {
            let mut bad = data.clone();
            bad[offset..offset + bytes.len()].copy_from_slice(bytes);
            let mut observations = Observations::new(["example.Game"].into_iter());
            assert!(
                observations
                    .scan(&mut Cursor::new(bad), 100.0 * DAY)
                    .is_err()
            );
        }
    }
}
