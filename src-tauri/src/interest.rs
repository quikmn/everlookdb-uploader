// High interest history: the hourly prices everlookdb.com has for the items you follow in EverlookDB Auctions' High
// interest list, written into the game as Interest.lua in the Price Feed's data addon (`EverlookDB_Interest`), so the
// addon's charts have every hour the site saw, also hours nobody with the addon was online.
//
// What is read: the item IDs of `EverlookAuctionsDB.interest` in every account's EverlookDBAuctions.lua. What is
// asked: GET /api/v1/auctions/house/{key}/history?ids=..&days=35 per house the player uses (item IDs only, nothing
// about the player). Nothing is sent anywhere else.
//
// The file:
//   EverlookDB_Interest = { v = 1, updated = <unix>, houses = { ["EU-6946-Alliance"] = {
//     scans = { own = "t,t,...", api = "t,t,..." },      -- every scan's unix time per source
//     items = { [13510] = { own = "hour,low,p10,med,qty,n;...", api = "..." } } } } }
// Rows are change-only: a row holds until the next one (qty 0: none listed). The addon draws a point per scan.

use crate::delog::{find, Key, Lua};
use serde_json::Value;
use std::collections::BTreeSet;
use std::fmt::Write as _;
use std::path::Path;

pub const FILE: &str = "Interest.lua";
pub const GLOBAL: &str = "EverlookDB_Interest = ";
/// Days of hourly history asked.
pub const DAYS: i64 = 35;
/// Most items per request (the server's limit).
pub const PER_ASK: usize = 100;

/// The followed item IDs in one saved file.
pub fn ids_of(bytes: &[u8]) -> Vec<u32> {
    let Some(t) = find(bytes, &["EverlookAuctionsDB"], "interest") else { return vec![] };
    t.entries()
        .iter()
        .filter_map(|(k, _)| match k {
            Key::Int(i) if *i > 0 && *i < 10_000_000 => Some(*i as u32),
            _ => None,
        })
        .collect()
}

/// Every account's followed items (WTF/Account/*/SavedVariables/EverlookDBAuctions.lua), together.
pub fn collect(forever: &Path) -> Vec<u32> {
    let mut out = BTreeSet::new();
    let accounts = forever.join("WTF").join("Account");
    for e in std::fs::read_dir(accounts).into_iter().flatten().flatten() {
        let f = e.path().join("SavedVariables").join("EverlookDBAuctions.lua");
        if let Ok(bytes) = std::fs::read(&f) {
            out.extend(ids_of(&bytes));
        }
    }
    out.into_iter().collect()
}

fn int(v: &Value) -> Option<i64> {
    v.as_i64().or_else(|| v.as_f64().map(|f| f as i64))
}

/// One house's answer as Lua (the part inside `houses`), or None when it holds nothing.
pub fn house_lua(v: &Value) -> Option<String> {
    let key = v["key"].as_str()?;
    if !key.chars().all(|c| c.is_ascii_alphanumeric() || c == '-') {
        return None;
    }
    let mut s = String::new();
    let _ = write!(s, "  [\"{key}\"] = {{\n    scans = {{");
    for src in ["own", "api"] {
        if let Some(list) = v["scans"][src].as_array() {
            let times: Vec<String> = list.iter().filter_map(int).map(|t| t.to_string()).collect();
            let _ = write!(s, " {src} = \"{}\",", times.join(","));
        }
    }
    s.push_str(" },\n    items = {\n");
    let mut any = false;
    if let Some(items) = v["items"].as_object() {
        for (id, e) in items {
            let Ok(id) = id.parse::<u32>() else { continue };
            let mut parts = vec![];
            for src in ["own", "api"] {
                let Some(rows) = e[src].as_array() else { continue };
                let text: Vec<String> = rows
                    .iter()
                    .filter_map(|r| {
                        let r = r.as_array()?;
                        let f: Vec<String> = (0..6).map(|i| r.get(i).and_then(int).map(|x| x.to_string()).unwrap_or_default()).collect();
                        if f[0].is_empty() {
                            return None;
                        }
                        Some(f.join(","))
                    })
                    .collect();
                if !text.is_empty() {
                    parts.push(format!("{src} = \"{}\"", text.join(";")));
                }
            }
            if !parts.is_empty() {
                any = true;
                let _ = writeln!(s, "      [{id}] = {{ {} }},", parts.join(", "));
            }
        }
    }
    s.push_str("    },\n  },\n");
    any.then_some(s)
}

/// The whole file from each house's answer.
pub fn file_lua(mark: &str, answers: &[Value], now: i64) -> Option<String> {
    let houses: Vec<String> = answers.iter().filter_map(house_lua).collect();
    if houses.is_empty() {
        return None;
    }
    Some(format!("{mark}: the hourly prices of your High interest items, from everlookdb.com.\n{GLOBAL}{{ v = 1, updated = {now}, houses = {{\n{}}} }}\n", houses.concat()))
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    #[test]
    fn reads_the_list_and_writes_the_file() {
        let saved = b"EverlookAuctionsDB = {\n[\"interest\"] = {\n[13510] = {\n[\"name\"] = \"Flask of the Titans\",\n},\n[2589] = {},\n},\n}\n";
        assert_eq!(ids_of(saved), vec![13510, 2589]);
        assert!(ids_of(b"EverlookAuctionsDB = {}\n").is_empty());
        let v = json!({ "key": "EU-6946-Alliance", "scans": { "own": [100, 200], "api": [150] },
            "items": { "13510": { "own": [[1, 500, 510, 520, 3, 2], [2, 480, null, null, 0, 0]], "api": [[1, 490, 495, 500, 4, 2]] }, "2589": {} } });
        let lua = file_lua("-- mark", &[v], 7).unwrap();
        assert!(lua.contains("EverlookDB_Interest = { v = 1, updated = 7, houses"), "{lua}");
        assert!(lua.contains("scans = { own = \"100,200\", api = \"150\", }"), "{lua}");
        assert!(lua.contains("[13510] = { own = \"1,500,510,520,3,2;2,480,,,0,0\", api = \"1,490,495,500,4,2\" }"), "{lua}");
        assert!(!lua.contains("[2589]"), "an item with no rows is left out");
        assert!(file_lua("-- mark", &[json!({ "key": "bad key\"", "items": {} })], 7).is_none());
    }
}
