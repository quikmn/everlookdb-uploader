// Sale rates measured by players: how the auctions EverlookDB Auctions' income ledger followed ended (sold, ran out,
// cancelled) are sent to everlookdb.com, which adds up everyone's per auction house and item; the Price Feed
// (shared.rs) brings the result back into the game as SaleRates.lua (`EverlookDB_SaleRates`).
//
// What is sent (POST /api/v1/crowd/sales, JSON, in batches of BATCH): the install token (delog.rs: random, made once on
// this PC; not the account, not a person) and per finished auction only: the auction house ("EU-6946-Alliance": the
// realm the player plays on, which the auction prices are already about), the item, the day it was posted (rounded
// down to the day), how it ended, how many items, how many sold, the posted price per item, the duration (1-3) and,
// for a sale whose time is known, how long it took rounded to 10 minutes. The entry id is a hash with the secret that
// never leaves this PC, so the server can drop a copy without learning anything. No character names or fingerprints,
// buyers, auction IDs, mail, money or exact times, ever.
//
// Only finished auctions with a known posting are sent: sold (its mail seen, or the game's own sale notice a day ago),
// ran out or cancelled. An auction the ledger found later without seeing it posted has no posting time and is left out.
//
// What was sent: per SavedVariables file, the newest finish time of what the server took (`sale_sent` in config.json);
// anything finished from LOOKBACK before it on is sent again (the server counts a copy once), so an auction finished
// late in the ledger's own clock is never missed.

use crate::delog::{find, Key, Lua};
use serde_json::{json, Value};
use sha2::{Digest, Sha256};
use std::collections::BTreeMap;

/// Finished auctions per request.
pub const BATCH: usize = 1000;
/// Sent again from this long before the mark.
pub const LOOKBACK: i64 = 3 * 86_400;
/// Older postings are not sent (the server adds up 30 days).
pub const MAX_AGE: i64 = 32 * 86_400;
/// A sale noticed by the game but whose mail wasn't seen yet counts once it is this old.
const SOLD_SETTLE: i64 = 86_400;
/// Hours of the durations 1, 2, 3 on WoW Forever (Ledger.lua's L.HOURS).
const HOURS: [i64; 3] = [2, 8, 24];
/// The file and global the Price Feed writes.
pub const RATES_FILE: &str = "SaleRates.lua";
const MAX_RATE_ROWS: usize = 40_000;
const MAX_HOUSES: usize = 50;
const SIDES: [&str; 3] = ["Alliance", "Horde", "Neutral"];

/// One finished auction, ready to send.
#[derive(Clone, Debug, PartialEq)]
pub struct Outcome {
    /// the ledger's record id and posting time (only for the entry id; never sent)
    pub rec: i64,
    pub t: i64,
    /// when the ledger last changed it (sent mark)
    pub fin: i64,
    pub house: String,
    pub item: u32,
    pub st: &'static str,
    pub q: u32,
    pub sold: u32,
    pub unit: i64,
    pub dur: u8,
    pub sell: Option<i64>,
}

fn int(v: Option<&Lua>, lo: i64, hi: i64) -> Option<i64> {
    let n = v?.num()?;
    (n.fract() == 0.0 && n >= lo as f64 && n <= hi as f64).then_some(n as i64)
}

/// The region the file's scans were taken in (`["region"] = "EU"`), when they all say the same one.
pub fn region_of(bytes: &[u8]) -> Option<String> {
    let pat = b"[\"region\"] = \"";
    let mut seen: BTreeMap<String, usize> = BTreeMap::new();
    let mut i = 0;
    while let Some(p) = bytes[i..].windows(pat.len()).position(|w| w == pat) {
        let start = i + p + pat.len();
        let end = bytes[start..].iter().take(9).position(|&c| c == b'"').map(|e| start + e);
        if let Some(end) = end {
            let r = &bytes[start..end];
            if (2..=8).contains(&r.len()) && r.iter().all(|c| c.is_ascii_uppercase()) {
                *seen.entry(String::from_utf8_lossy(r).into_owned()).or_default() += 1;
            }
        }
        i = start;
    }
    (seen.len() == 1).then(|| seen.into_keys().next().unwrap())
}

/// Realm name (and its normalized name) -> realm ID, from the addon's `realms = { [id] = { name, norm } }`.
fn realm_ids(bytes: &[u8]) -> BTreeMap<String, i64> {
    let mut out = BTreeMap::new();
    let Some(t) = find(bytes, &crate::delog::AUCTIONS_GLOBALS, "realms") else { return out };
    for (k, v) in t.entries() {
        let Key::Int(id) = k else { continue };
        if !(1..10_000_000).contains(id) {
            continue;
        }
        for f in ["name", "norm"] {
            if let Some(n) = v.get(f).and_then(Lua::str).filter(|n| !n.is_empty() && n.len() <= 64) {
                out.insert(n.to_string(), *id);
            }
        }
    }
    out
}

/// The server's house key of a ledger house ("<realm>-<side>").
fn house_key(h: &str, region: &str, ids: &BTreeMap<String, i64>) -> Option<String> {
    let (realm, side) = h.rsplit_once('-')?;
    if !SIDES.contains(&side) {
        return None;
    }
    let id = ids.get(realm).or_else(|| ids.get(&realm.replace([' ', '-'], "")))?;
    Some(format!("{region}-{id}-{side}"))
}

/// The finished auctions in an EverlookDBAuctions.lua (`ledger.auctions`), at `now`. Records that don't qualify or
/// don't read are skipped.
pub fn parse(bytes: &[u8], now: i64) -> Vec<Outcome> {
    let Some(region) = region_of(bytes) else { return vec![] };
    let Some(ledger) = find(bytes, &crate::delog::AUCTIONS_GLOBALS, "ledger") else { return vec![] };
    let ids = realm_ids(bytes);
    let mut out = vec![];
    for (_, r) in ledger.get("auctions").map(Lua::entries).unwrap_or(&[]) {
        if let Some(o) = outcome(r, &region, &ids, now) {
            out.push(o);
        }
    }
    out
}

fn outcome(r: &Lua, region: &str, ids: &BTreeMap<String, i64>, now: i64) -> Option<Outcome> {
    let st = match r.get("st")?.str()? {
        "sold" => "sold",
        "expired" => "expired",
        "cancelled" => "cancelled",
        _ => return None,
    };
    let time = |k: &str| int(r.get(k), 1_000_000_000, 4_000_000_000);
    // a posting the ledger saw: its time, house, duration and price
    let t = time("t")?;
    if t < now - MAX_AGE || t > now + 3600 {
        return None;
    }
    let house = house_key(r.get("h")?.str()?, region, ids)?;
    let item = int(r.get("item"), 1, 9_999_999)? as u32;
    let q = int(r.get("q"), 1, 10_000)?;
    let dur = int(r.get("dur"), 1, 3)?;
    let unit = int(r.get("unit"), 1, 99_999_999_999).or_else(|| int(r.get("buy"), 1, 999_999_999_999_999).map(|b| b / q).filter(|u| *u >= 1))?;
    let at = time("at").unwrap_or(t);
    let mail = time("mailAt");
    let done = r.get("done").and_then(|_| time("done"));
    let fin = at.max(mail.unwrap_or(0)).max(done.unwrap_or(0));
    if r.get("pending").is_some_and(|p| *p != Lua::Nil && *p != Lua::Bool(false)) {
        return None;
    }
    let sold_q = int(r.get("soldQ"), 0, 10_000).unwrap_or(0).min(q);
    let (sold, sell) = if st == "sold" {
        // the mail says so, or the game's sale notice (not a guess by name) and no word against it for a day
        let guess = r.get("guess").is_some_and(|g| *g == Lua::Bool(true));
        if mail.is_none() && done.is_none() && (guess || at > now - SOLD_SETTLE) {
            return None;
        }
        // a sale of only part of it is not finished
        if sold_q > 0 && sold_q < q {
            return None;
        }
        // the time to sell only when the sale was seen as it happened (within the auction's run)
        let took = at - t;
        let sell = (0..=HOURS[dur as usize - 1] * 3600 + 900).contains(&took).then(|| (took + 300) / 600 * 600);
        (q, sell)
    } else {
        (sold_q, None)
    };
    let rec = int(r.get("id"), 0, i64::MAX / 2).unwrap_or(0);
    Some(Outcome { rec, t, fin, house, item, st, q: q as u32, sold: sold as u32, unit, dur: dur as u8, sell })
}

/// The finished auctions to send: changed since LOOKBACK before `mark`, oldest first.
pub fn pending(list: &[Outcome], mark: i64) -> Vec<Outcome> {
    let mut out: Vec<Outcome> = list.iter().filter(|o| o.fin > mark - LOOKBACK).cloned().collect();
    out.sort_by_key(|o| o.fin);
    out
}

fn hex(b: &[u8]) -> String {
    b.iter().map(|x| format!("{x:02x}")).collect()
}

/// The entry's id: the same auction always gets the same id; without the secret nothing can be had back from it.
pub fn entry_id(secret: &str, o: &Outcome) -> String {
    let s = format!("{secret}|sale|{}|{}|{}|{}|{}", o.rec, o.t, o.item, o.q, o.house);
    hex(&Sha256::digest(s.as_bytes()))[..32].to_string()
}

/// One request's body. Everything in it is listed here.
pub fn body(secret: &str, list: &[Outcome]) -> Value {
    let outcomes: Vec<Value> = list
        .iter()
        .map(|o| {
            json!({ "id": entry_id(secret, o), "house": o.house, "item": o.item, "day": crate::delog::day(o.t), "st": o.st, "q": o.q,
                "sold": o.sold, "unit": o.unit, "dur": o.dur, "sell": o.sell })
        })
        .collect();
    json!({ "v": 1, "install": crate::delog::install_of(secret), "outcomes": outcomes })
}

pub fn url(server: &str) -> String {
    format!("{}/api/v1/crowd/sales", server.trim_end_matches('/'))
}

pub fn send(http: &reqwest::blocking::Client, server: &str, body: &Value) -> crate::delog::Sent {
    crate::delog::send_to(http, &url(server), body)
}

// ---------------------------------------------------------------------------------------------------------------
// The rates, for the Price Feed

fn plain(s: &str, max: usize) -> Option<String> {
    let c: String = s.chars().filter(|c| !c.is_control() && !matches!(c, '|' | '"' | '\\' | '<' | '>')).take(max).collect();
    let c = c.trim().to_string();
    (!c.is_empty()).then_some(c)
}

fn num(x: f64) -> String {
    let s = format!("{x:.2}");
    let s = s.trim_end_matches('0').trim_end_matches('.').to_string();
    if s == "-0" { "0".into() } else { s }
}

/// One item's numbers as the addon reads them: "sold per day,share,seconds,price,n" (an unknown one empty).
fn rate_row(a: &Value) -> Option<String> {
    let a = a.as_array().filter(|a| a.len() == 5)?;
    let day = a[0].as_f64().filter(|x| x.is_finite() && (0.0..1_000_000.0).contains(x))?;
    let share = a[1].as_f64().filter(|x| (0.0..=1.0).contains(x))?;
    let secs = match &a[2] {
        Value::Null => String::new(),
        v => v.as_u64().filter(|s| *s <= 7 * 86_400)?.to_string(),
    };
    let price = match &a[3] {
        Value::Null => String::new(),
        v => v.as_i64().filter(|p| (1..=99_999_999_999).contains(p))?.to_string(),
    };
    let n = a[4].as_u64().filter(|n| (1..1_000_000_000).contains(n))?;
    Some(format!("{},{},{secs},{price},{n}", num(day), num(share)))
}

/// SaleRates.lua from the server's answer (GET /api/v1/crowd/sales): `EverlookDB_SaleRates = { v = 1, updated, days,
/// houses = { ["EU-6946-Alliance"] = { realm, realmID, side, items = { [id] = "perDay,share,secs,price,n" } } } }`.
/// Every value is checked; a bad house or item is left out. None: not an answer we can use.
pub fn rates_lua(v: &Value, mark: &str) -> Option<String> {
    if v["v"].as_u64() != Some(1) {
        return None;
    }
    let updated = v["updated"].as_i64().filter(|t| (0..10_000_000_000).contains(t)).unwrap_or(0);
    let days = v["days"].as_i64().filter(|d| (1..=365).contains(d)).unwrap_or(30);
    let mut s = format!("{mark}: how fast items sell, from the auctions of EverlookDB players, from everlookdb.com.\n");
    s.push_str(&format!("EverlookDB_SaleRates = {{ v = 1, updated = {updated}, days = {days}, houses = {{}} }}\nlocal h, i = EverlookDB_SaleRates.houses\n"));
    let mut rows = 0;
    for house in v["houses"].as_array().into_iter().flatten().take(MAX_HOUSES) {
        let Some(key) = house["key"].as_str().filter(|k| crate::shared::key_ok(k)) else { continue };
        let (Some(realm), Some(side)) = (house["realm"].as_str().and_then(|r| plain(r, 64)), house["side"].as_str().filter(|s| SIDES.contains(s))) else { continue };
        let realm_id = house["realm_id"].as_i64().filter(|i| (1..10_000_000).contains(i)).unwrap_or(0);
        let mut items: Vec<(u32, String)> = house["items"]
            .as_object()
            .into_iter()
            .flatten()
            .filter_map(|(id, a)| Some((id.parse::<u32>().ok().filter(|i| (1..10_000_000).contains(i))?, rate_row(a)?)))
            .collect();
        if items.is_empty() {
            continue;
        }
        items.sort();
        s.push_str(&format!("h[\"{key}\"] = {{ realm = \"{realm}\", realmID = {realm_id}, side = \"{side}\", items = {{}} }}\ni = h[\"{key}\"].items\n"));
        for (id, r) in items {
            if rows >= MAX_RATE_ROWS {
                break;
            }
            rows += 1;
            s.push_str(&format!("i[{id}] = \"{r}\"\n"));
        }
    }
    Some(s)
}

#[cfg(test)]
mod tests {
    use super::*;

    const NOW: i64 = 1_795_400_000;

    fn file(records: &str) -> String {
        format!(
            "EverlookAuctionsDB = {{\n[\"scans\"] = {{\n{{\n[\"region\"] = \"EU\",\n[\"realm\"] = \"CAMWOW EU5 Realm 4 PvP\",\n}},\n{{\n[\"region\"] = \"EU\",\n}},\n}},\n\
             [\"ledger\"] = {{\n[\"auctions\"] = {{\n{records}}},\n[\"money\"] = {{\n{{\n[\"cat\"] = \"player\",\n[\"c\"] = 5,\n}},\n}},\n}},\n\
             [\"realms\"] = {{\n[6946] = {{\n[\"name\"] = \"CAMWOW EU5 Realm 4 PvP\",\n[\"norm\"] = \"CAMWOWEU5Realm4PvP\",\n}},\n}},\n\
             [\"health\"] = {{\n[\"ledger\"] = {{\n[\"errors\"] = 0,\n}},\n}},\n}}\nEverlookDBAuctionsDB = {{\n[\"deLog\"] = {{\n}},\n}}\n"
        )
    }

    fn rec(fields: &str) -> String {
        format!("{{\n[\"ch\"] = \"cba336bb6\",\n[\"h\"] = \"CAMWOW EU5 Realm 4 PvP-Alliance\",\n[\"item\"] = 6367,\n[\"q\"] = 1,\n[\"dur\"] = 2,\n[\"unit\"] = 144899,\n[\"aid\"] = 211507768,\n[\"name\"] = \"Big Iron Fishing Pole\",\n{fields}}},\n")
    }

    #[test]
    fn reads_finished_auctions_and_leaves_the_rest() {
        let t = NOW - 5 * 86_400;
        let records = [
            // 0: sold, mail seen, 6 min after posting
            rec(&format!("[\"id\"] = 4,\n[\"st\"] = \"sold\",\n[\"t\"] = {t},\n[\"at\"] = {},\n[\"mailAt\"] = {},\n[\"done\"] = {},\n", t + 365, t + 3000, t + 3100)),
            // 1: sold, learned at a later login (17 h after an 8 h auction): no time
            rec(&format!("[\"id\"] = 5,\n[\"st\"] = \"sold\",\n[\"t\"] = {t},\n[\"at\"] = {},\n[\"mailAt\"] = {},\n", t + 17 * 3600, t + 17 * 3600)),
            // 2: ran out, 2 of 5 sold before
            rec(&format!("[\"id\"] = 6,\n[\"st\"] = \"expired\",\n[\"t\"] = {t},\n[\"at\"] = {},\n[\"q\"] = 5,\n[\"soldQ\"] = 2,\n", t + 8 * 3600)),
            // 3: cancelled
            rec(&format!("[\"id\"] = 7,\n[\"st\"] = \"cancelled\",\n[\"t\"] = {t},\n[\"at\"] = {},\n", t + 600)),
            // 4: still listed; 5: adopted (no posting seen); 6: sold by a guess, no mail; 7: sold an hour ago, no mail
            rec(&format!("[\"id\"] = 8,\n[\"st\"] = \"listed\",\n[\"t\"] = {t},\n")),
            rec(&format!("[\"id\"] = 9,\n[\"st\"] = \"expired\",\n[\"at\"] = {t},\n")),
            rec(&format!("[\"id\"] = 10,\n[\"st\"] = \"sold\",\n[\"guess\"] = true,\n[\"t\"] = {t},\n[\"at\"] = {},\n", t + 60)),
            rec(&format!("[\"id\"] = 11,\n[\"st\"] = \"sold\",\n[\"t\"] = {},\n[\"at\"] = {},\n", NOW - 7200, NOW - 3600)),
            // 8: sold, no mail, a day old: the game's notice counts; 9: a part sold so far
            rec(&format!("[\"id\"] = 12,\n[\"st\"] = \"sold\",\n[\"t\"] = {t},\n[\"at\"] = {},\n", t + 7200)),
            rec(&format!("[\"id\"] = 13,\n[\"st\"] = \"sold\",\n[\"t\"] = {t},\n[\"at\"] = {},\n[\"mailAt\"] = {},\n[\"q\"] = 5,\n[\"soldQ\"] = 2,\n", t + 60, t + 70)),
            // another house: a realm the file doesn't name an ID for
            rec(&format!("[\"id\"] = 14,\n[\"st\"] = \"cancelled\",\n[\"t\"] = {t},\n[\"at\"] = {t},\n")).replace("CAMWOW EU5 Realm 4 PvP-Alliance", "Elsewhere-Horde"),
            // too old
            rec(&format!("[\"id\"] = 15,\n[\"st\"] = \"cancelled\",\n[\"t\"] = {},\n[\"at\"] = {},\n", NOW - 40 * 86_400, NOW - 40 * 86_400)),
        ]
        .concat();
        let f = file(&records);
        let o = parse(f.as_bytes(), NOW);
        let ids: Vec<i64> = o.iter().map(|o| o.rec).collect();
        assert_eq!(ids, [4, 5, 6, 7, 12]);
        assert_eq!(o[0], Outcome { rec: 4, t, fin: t + 3100, house: "EU-6946-Alliance".into(), item: 6367, st: "sold", q: 1, sold: 1, unit: 144899, dur: 2, sell: Some(600) });
        assert_eq!(o[1].sell, None);
        assert_eq!((o[2].st, o[2].q, o[2].sold, o[2].sell), ("expired", 5, 2, None));
        assert_eq!((o[3].st, o[3].sold), ("cancelled", 0));
        assert_eq!(o[4].sell, Some(7200));
        // a file of two regions, or none: nothing (the house can't be named)
        assert!(parse(f.replacen("[\"region\"] = \"EU\"", "[\"region\"] = \"US\"", 1).as_bytes(), NOW).is_empty());
        assert_eq!(region_of(b"[\"region\"] = \"EU\",\n[\"region\"] = \"US\","), None);
        assert_eq!(region_of(b"[\"region\"] = \"EU\",\n[\"region\"] = \"EU\","), Some("EU".into()));
        assert!(parse(b"EverlookAuctionsDB = {}", NOW).is_empty());
    }

    #[test]
    fn the_body_has_nothing_personal() {
        let t = NOW - 86_400 - 1234;
        let f = file(&rec(&format!("[\"id\"] = 4,\n[\"st\"] = \"sold\",\n[\"t\"] = {t},\n[\"at\"] = {},\n[\"mailAt\"] = {},\n", t + 365, t + 400)));
        let o = parse(f.as_bytes(), NOW);
        let b = body("s3cret", &o);
        let text = b.to_string();
        for never in ["s3cret", "cba336bb6", "211507768", "Big Iron", "CAMWOW", &t.to_string(), &(t + 365).to_string()] {
            assert!(!text.contains(never), "{never} in {text}");
        }
        let x = &b["outcomes"][0];
        let keys: Vec<&String> = x.as_object().unwrap().keys().collect();
        assert_eq!(keys, ["day", "dur", "house", "id", "item", "q", "sell", "sold", "st", "unit"]);
        assert_eq!(x["day"], crate::delog::day(t));
        assert_eq!(x["house"], "EU-6946-Alliance");
        assert_eq!(x["id"].as_str().unwrap(), entry_id("s3cret", &o[0]));
        assert_ne!(entry_id("other", &o[0]), entry_id("s3cret", &o[0]));
        assert_eq!(b["install"].as_str().unwrap().len(), 32);
    }

    #[test]
    fn sends_again_from_a_little_before_the_mark() {
        let at = |fin: i64| Outcome { rec: fin, t: fin, fin, house: "EU-1-Horde".into(), item: 1, st: "sold", q: 1, sold: 1, unit: 1, dur: 1, sell: None };
        let list: Vec<Outcome> = [NOW, NOW - 4 * 86_400, NOW - 86_400].iter().map(|f| at(*f)).collect();
        let p = pending(&list, NOW - 3600);
        assert_eq!(p.iter().map(|o| o.fin).collect::<Vec<_>>(), [NOW - 86_400, NOW]);
        assert_eq!(pending(&list, 0).len(), 3);
    }

    #[test]
    fn the_upload_leaves_the_ledger_out_and_keeps_the_rest() {
        let f = file(&rec("[\"id\"] = 4,\n[\"st\"] = \"cancelled\",\n"));
        let cut = String::from_utf8(crate::delog::without(f.as_bytes(), &crate::delog::AUCTIONS_GLOBALS, "ledger").unwrap()).unwrap();
        assert!(!cut.contains("cba336bb6") && !cut.contains("[\"money\"]"), "{cut}");
        assert!(cut.contains("[\"health\"] = {\n[\"ledger\"] = {"), "a nested ledger stays: {cut}");
        assert!(cut.contains("[\"realms\"]") && cut.contains("[\"scans\"]") && cut.contains("EverlookDBAuctionsDB = {"));
        assert_eq!(cut.replace(",

[", ",
["), f.replacen(&f[f.find("[\"ledger\"] = {\n[\"auctions\"]").unwrap()..f.find("[\"realms\"]").unwrap()], "", 1));
        // still a file that reads
        assert!(find(cut.as_bytes(), &["EverlookAuctionsDB"], "realms").is_some());
        assert!(find(cut.as_bytes(), &["EverlookAuctionsDB"], "ledger").is_none());
        // a file without one is the same file; a broken one is None
        assert_eq!(crate::delog::without(b"EverlookAuctionsDB = {\n[\"x\"] = 1,\n}\n", &crate::delog::AUCTIONS_GLOBALS, "ledger").unwrap(), b"EverlookAuctionsDB = {\n[\"x\"] = 1,\n}\n");
        assert!(crate::delog::without(b"EverlookAuctionsDB = { [\"ledger\"] = { ", &crate::delog::AUCTIONS_GLOBALS, "ledger").is_none());
    }

    /// A real EverlookDBAuctions.lua (EVERLOOK_AUCTIONS_SV=<path>): what it would send, and the upload without the
    /// ledger.
    #[test]
    #[ignore]
    fn reads_a_real_auctions_file() {
        let Ok(path) = std::env::var("EVERLOOK_AUCTIONS_SV") else { return };
        let bytes = std::fs::read(path).unwrap();
        let now = chrono::Utc::now().timestamp();
        let o = parse(&bytes, now);
        let by = |st: &str| o.iter().filter(|x| x.st == st).count();
        eprintln!("{} finished: {} sold ({} timed), {} ran out, {} cancelled", o.len(), by("sold"), o.iter().filter(|x| x.sell.is_some()).count(), by("expired"), by("cancelled"));
        let cut = crate::delog::without(&bytes, &crate::delog::AUCTIONS_GLOBALS, "ledger").unwrap();
        eprintln!("upload {} MB -> {} MB without the ledger", bytes.len() / 1_000_000, cut.len() / 1_000_000);
        assert!(find(&cut, &["EverlookAuctionsDB"], "ledger").is_none());
        assert!(find(&cut, &["EverlookAuctionsDB"], "realms").is_some());
    }

    #[test]
    fn writes_the_rates_as_plain_lua_and_leaves_out_bad_rows() {
        let v = json!({ "v": 1, "updated": 1795280000, "days": 30, "houses": [
            { "key": "EU-6946-Alliance", "region": "EU", "realm": "CAMWOW EU5 Realm 4 PvP", "realm_id": 6946, "side": "Alliance", "items": {
                "2589": [30.0, 0.82, 7200, 120, 11],
                "2590": [0.25, 0.5, null, null, 10],
                "2591": [1.0, 1.5, 60, 1, 10],
                "x": [1.0, 0.5, 60, 1, 10],
                "2592": [1.0, 0.5, 60, 1] } },
            { "key": "EU-1\"]=os.exit()--", "realm": "R", "side": "Horde", "items": { "1": [1, 1, 1, 1, 10] } },
            { "key": "EU-2-Pirates", "realm": "R", "side": "Pirates", "items": { "1": [1, 1, 1, 1, 10] } }
        ] });
        let lua = rates_lua(&v, "-- MARK").unwrap();
        assert!(lua.starts_with("-- MARK: "));
        assert!(lua.contains("EverlookDB_SaleRates = { v = 1, updated = 1795280000, days = 30, houses = {} }\n"));
        assert!(lua.contains("h[\"EU-6946-Alliance\"] = { realm = \"CAMWOW EU5 Realm 4 PvP\", realmID = 6946, side = \"Alliance\", items = {} }\n"), "{lua}");
        assert!(lua.contains("i[2589] = \"30,0.82,7200,120,11\"\n") && lua.contains("i[2590] = \"0.25,0.5,,,10\"\n"), "{lua}");
        for gone in ["2591", "2592", "os.exit", "Pirates", "[x]"] {
            assert!(!lua.contains(gone), "{gone}");
        }
        assert!(rates_lua(&json!({ "v": 2 }), "--").is_none());
        assert_eq!(find(lua.as_bytes(), &["EverlookDB_SaleRates"], "days"), Some(Lua::Num(30.0)));
    }
}
