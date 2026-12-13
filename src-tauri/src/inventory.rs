// Your characters on all your WoW accounts, for the EverlookDB Inventory addon. The game only lets an addon read its
// own WoW account's saved data, so someone with two accounts on one Battle.net (both often online at once) sees only
// half of what they own. The app can read both: every WTF/Account/<account>/SavedVariables/EverlookDBInventory.lua
// (`EverlookInventoryDB`: `account`, a random name the addon made for that account, `chars` and `guilds`), and
// writes them into the installed addon as Accounts.lua (`EverlookInventoryAccounts`), which the game reads at login
// and /reload. Every account goes in, the one playing too: the addon leaves out the part whose `id` is its own
// `account` (and any character it has itself), so one file serves both accounts.
//
// When: a check every CHECK_EVERY looks at the saved files' size and time (the game writes them at /reload and
// logout) and at Accounts.lua; a changed saved file, or an Accounts.lua that isn't what the app wrote (an addon update
// or install-addons.ps1 brought back the empty copy), means it is written again. Written only when its content changed,
// to a temp file renamed over the old one. A saved file the game is still writing (or a broken one) doesn't take the
// account away: its last good read is kept.
//
// What is written: only Interface/AddOns/EverlookDBInventory/Accounts.lua, only when that addon is installed, nothing
// else in the game folder. Every value is checked first: item maps of whole numbers, names without quotes, escape
// bars or control characters, a cap on how much per character. Nothing here leaves the PC.

use crate::config;
use crate::delog::{self, Key, Lua};
use std::collections::BTreeMap;
use std::path::{Path, PathBuf};
use std::time::{Duration, SystemTime, UNIX_EPOCH};

pub const FOLDER: &str = "EverlookDBInventory";
pub const FILE: &str = "Accounts.lua";
const SAVED: &str = "EverlookDBInventory.lua";
const GLOBAL: &str = "EverlookInventoryDB";
const MARK: &str = "-- Written by the EverlookDB App (do not edit)";
/// How often the saved files are looked at.
pub const CHECK_EVERY: Duration = Duration::from_secs(15);
const MAX_ACCOUNTS: usize = 16;
const MAX_CHARS: usize = 200;
const MAX_GUILDS: usize = 50;
const MAX_ITEMS: usize = 5_000;
const MAX_LIST: usize = 500;
const MAX_TABS: usize = 16;
const MAX_COUNT: i64 = 1_000_000_000;
const MAX_MONEY: i64 = 99_999_999_999;

pub type Items = BTreeMap<i64, i64>;

#[derive(Clone, Debug, PartialEq, Default)]
pub struct Incoming {
    pub t: i64,
    pub from: Option<String>,
    pub subj: Option<String>,
    pub items: Items,
    pub money: Option<i64>,
}

#[derive(Clone, Debug, PartialEq, Default)]
pub struct Listed {
    pub id: i64,
    pub q: i64,
    pub ends: Option<i64>,
}

/// One character as its account saved it, checked.
#[derive(Clone, Debug, PartialEq, Default)]
pub struct Char {
    pub key: String,
    pub name: String,
    pub realm: Option<String>,
    pub realm_id: Option<i64>,
    pub faction: Option<String>,
    pub class: Option<String>,
    pub guild: Option<String>,
    /// name, value: at, money, moneyAt, bagsAt, bankAt, mailAt, mailMoney, listedAt
    pub times: Vec<(&'static str, i64)>,
    pub bags: Items,
    pub bank: Items,
    pub reagents: Items,
    pub mail: Items,
    pub worn: Items,
    pub incoming: Vec<Incoming>,
    pub listed: Vec<Listed>,
}

impl Char {
    pub fn at(&self) -> i64 {
        self.times.iter().find(|(k, _)| *k == "at").map_or(0, |(_, v)| *v)
    }
}

#[derive(Clone, Debug, PartialEq, Default)]
pub struct Guild {
    pub key: String,
    pub name: String,
    pub realm: Option<String>,
    pub realm_id: Option<i64>,
    pub faction: Option<String>,
    pub at: i64,
    pub tabs: BTreeMap<i64, Items>,
}

#[derive(Clone, Debug, PartialEq, Default)]
pub struct Account {
    /// the addon's name for this account (`EverlookInventoryDB.account`); None before the addon saved once
    pub id: Option<String>,
    /// the account's folder name (WTF/Account/<name>)
    pub name: String,
    /// when the account last saved (the file's time, unix seconds)
    pub saved: i64,
    pub chars: Vec<Char>,
    pub guilds: Vec<Guild>,
}

// ---------------------------------------------------------------------------------------------------------------
// Reading

/// Printable text for a Lua string: no control characters, WoW escape bars, quotes or backslashes.
fn clean(s: &str, max: usize) -> String {
    s.chars().filter(|c| !c.is_control() && !matches!(c, '|' | '"' | '\\')).take(max).collect::<String>().trim().to_string()
}

fn text(v: Option<&Lua>, max: usize) -> Option<String> {
    let s = clean(v?.str()?, max);
    (!s.is_empty()).then_some(s)
}

fn int(v: Option<&Lua>, lo: i64, hi: i64) -> Option<i64> {
    let n = v?.num()?;
    (n.is_finite() && n.fract() == 0.0 && n >= lo as f64 && n <= hi as f64).then_some(n as i64)
}

fn key_int(k: &Key) -> Option<i64> {
    match k {
        Key::Int(i) => Some(*i),
        Key::Str(s) => s.parse().ok(),
    }
}

/// `{ [item] = n }`: whole numbers above 0 only, at most MAX_ITEMS.
fn items(v: Option<&Lua>) -> Items {
    let mut out = Items::new();
    for (k, n) in v.map(|v| v.entries()).unwrap_or(&[]) {
        if out.len() >= MAX_ITEMS {
            break;
        }
        let (Some(id), Some(n)) = (key_int(k), int(Some(n), 1, MAX_COUNT)) else { continue };
        if (1..10_000_000).contains(&id) {
            *out.entry(id).or_default() += n;
        }
    }
    out
}

fn key_ok(key: &str) -> bool {
    !key.is_empty() && key.len() <= 80 && !key.chars().any(|c| c.is_control() || matches!(c, '|' | '"' | '\\'))
}

fn faction(v: Option<&Lua>) -> Option<String> {
    text(v, 16).filter(|f| f == "Alliance" || f == "Horde")
}

fn char_of(key: &str, v: &Lua) -> Option<Char> {
    if !key_ok(key) {
        return None;
    }
    let name = text(v.get("name"), 48)?;
    let mut c = Char {
        key: key.to_string(),
        name,
        realm: text(v.get("realm"), 64),
        realm_id: int(v.get("realmID"), 1, 10_000_000),
        faction: faction(v.get("faction")),
        class: text(v.get("class"), 24).filter(|c| c.chars().all(|x| x.is_ascii_alphabetic())),
        guild: text(v.get("guild"), 80).filter(|g| key_ok(g)),
        bags: items(v.get("bags")),
        bank: items(v.get("bank")),
        reagents: items(v.get("reagents")),
        mail: items(v.get("mail")),
        worn: items(v.get("worn")),
        ..Default::default()
    };
    for k in ["at", "moneyAt", "bagsAt", "bankAt", "mailAt", "listedAt"] {
        if let Some(t) = int(v.get(k), 0, 4_000_000_000) {
            c.times.push((k, t));
        }
    }
    for k in ["money", "mailMoney"] {
        if let Some(m) = int(v.get(k), 0, MAX_MONEY) {
            c.times.push((k, m));
        }
    }
    for (_, e) in v.get("incoming").map(|v| v.entries()).unwrap_or(&[]).iter().take(MAX_LIST) {
        let Some(t) = int(e.get("t"), 0, 4_000_000_000) else { continue };
        let it = items(e.get("items"));
        let money = int(e.get("money"), 1, MAX_MONEY);
        if it.is_empty() && money.is_none() {
            continue;
        }
        c.incoming.push(Incoming { t, from: text(e.get("from"), 48), subj: text(e.get("subj"), 80), items: it, money });
    }
    for (_, a) in v.get("listed").map(|v| v.entries()).unwrap_or(&[]).iter().take(MAX_LIST) {
        let Some(id) = int(a.get("id"), 1, 10_000_000) else { continue };
        let q = int(a.get("q"), 1, MAX_COUNT).unwrap_or(1);
        c.listed.push(Listed { id, q, ends: int(a.get("ends"), 0, 4_000_000_000) });
    }
    Some(c)
}

fn guild_of(key: &str, v: &Lua) -> Option<Guild> {
    if !key_ok(key) {
        return None;
    }
    let mut g = Guild {
        key: key.to_string(),
        name: text(v.get("name"), 48)?,
        realm: text(v.get("realm"), 64),
        realm_id: int(v.get("realmID"), 1, 10_000_000),
        faction: faction(v.get("faction")),
        at: int(v.get("at"), 0, 4_000_000_000).unwrap_or(0),
        tabs: BTreeMap::new(),
    };
    for (k, tab) in v.get("tabs").map(|v| v.entries()).unwrap_or(&[]).iter().take(MAX_TABS) {
        let Some(t) = key_int(k).filter(|t| (1..=64).contains(t)) else { continue };
        let it = items(Some(tab));
        if !it.is_empty() {
            g.tabs.insert(t, it);
        }
    }
    Some(g)
}

fn str_key(k: &Key) -> Option<&str> {
    if let Key::Str(s) = k { Some(s) } else { None }
}

/// One account's saved file (`EverlookInventoryDB`), checked: None when it holds no such table.
pub fn read_account(bytes: &[u8], name: &str, saved: i64) -> Option<Account> {
    let chars = delog::find(bytes, &[GLOBAL], "chars")?;
    let id = delog::find(bytes, &[GLOBAL], "account")
        .and_then(|v| v.str().map(str::to_string))
        .filter(|s| !s.is_empty() && s.len() <= 40 && s.chars().all(|c| c.is_ascii_alphanumeric() || c == '-'));
    let mut a = Account { id, name: clean(name, 64), saved, ..Default::default() };
    for (k, v) in chars.entries() {
        if a.chars.len() >= MAX_CHARS {
            break;
        }
        if let Some(c) = str_key(k).and_then(|k| char_of(k, v)) {
            a.chars.push(c);
        }
    }
    if let Some(guilds) = delog::find(bytes, &[GLOBAL], "guilds") {
        for (k, v) in guilds.entries() {
            if a.guilds.len() >= MAX_GUILDS {
                break;
            }
            if let Some(g) = str_key(k).and_then(|k| guild_of(k, v)) {
                a.guilds.push(g);
            }
        }
    }
    a.chars.sort_by(|x, y| x.key.cmp(&y.key));
    a.chars.dedup_by(|x, y| x.key == y.key);
    a.guilds.sort_by(|x, y| x.key.cmp(&y.key));
    a.guilds.dedup_by(|x, y| x.key == y.key);
    Some(a)
}

/// Every account's saved file under `_forever_`: (folder name, path).
pub fn saved_files(forever: &Path) -> Vec<(String, PathBuf)> {
    let mut out: Vec<(String, PathBuf)> = std::fs::read_dir(forever.join("WTF").join("Account"))
        .into_iter()
        .flatten()
        .flatten()
        .filter(|e| e.path().is_dir())
        .map(|e| (e.file_name().to_string_lossy().into_owned(), e.path().join("SavedVariables").join(SAVED)))
        .filter(|(_, p)| p.is_file())
        .collect();
    out.sort();
    out.truncate(MAX_ACCOUNTS);
    out
}

fn unix(t: SystemTime) -> i64 {
    t.duration_since(UNIX_EPOCH).map_or(0, |d| d.as_secs() as i64)
}

/// The size and time of every saved file: when it moves, the game saved one.
pub fn fingerprint(forever: &Path) -> Vec<(String, u64, i64)> {
    saved_files(forever)
        .into_iter()
        .map(|(n, p)| {
            let m = std::fs::metadata(&p).ok();
            (n, m.as_ref().map_or(0, |m| m.len()), m.and_then(|m| m.modified().ok()).map_or(0, unix))
        })
        .collect()
}

/// Every account with the addon's saved data. `last_good`: an account whose file can't be read right now (the game
/// is writing it) keeps its last good read, which this keeps up to date.
pub fn accounts(forever: &Path, last_good: &mut BTreeMap<String, Account>) -> Vec<Account> {
    let mut out = vec![];
    for (name, path) in saved_files(forever) {
        let saved = std::fs::metadata(&path).and_then(|m| m.modified()).map_or(0, unix);
        let read = std::fs::read(&path).ok().and_then(|b| read_account(&b, &name, saved));
        match read {
            Some(a) => {
                last_good.insert(name, a.clone());
                out.push(a);
            }
            None => {
                if let Some(a) = last_good.get(&name) {
                    out.push(a.clone());
                }
            }
        }
    }
    out
}

/// A character saved by two accounts (moved from one to the other): only the newer copy stays. Guilds the same.
pub fn merge(mut accounts: Vec<Account>) -> Vec<Account> {
    let mut best: BTreeMap<String, (usize, i64)> = BTreeMap::new();
    for (i, a) in accounts.iter().enumerate() {
        for c in &a.chars {
            let at = c.at().max(0);
            if best.get(&c.key).map_or(true, |(_, b)| at > *b) {
                best.insert(c.key.clone(), (i, at));
            }
        }
    }
    for (i, a) in accounts.iter_mut().enumerate() {
        a.chars.retain(|c| best.get(&c.key).is_some_and(|(j, _)| *j == i));
    }
    accounts.sort_by(|x, y| x.name.cmp(&y.name));
    accounts
}

// ---------------------------------------------------------------------------------------------------------------
// Writing

fn lua_str(s: &str) -> String {
    format!("\"{}\"", clean(s, 200))
}

fn push_items(s: &mut String, name: &str, it: &Items) {
    if it.is_empty() {
        return;
    }
    s.push_str(&format!(" {name} = {{"));
    for (id, n) in it {
        s.push_str(&format!(" [{id}] = {n},"));
    }
    s.push_str(" },");
}

fn push_opt_str(s: &mut String, name: &str, v: &Option<String>) {
    if let Some(v) = v {
        s.push_str(&format!(" {name} = {},", lua_str(v)));
    }
}

fn char_lua(c: &Char) -> String {
    let mut s = format!("    [{}] = {{ name = {},", lua_str(&c.key), lua_str(&c.name));
    push_opt_str(&mut s, "realm", &c.realm);
    if let Some(id) = c.realm_id {
        s.push_str(&format!(" realmID = {id},"));
    }
    push_opt_str(&mut s, "faction", &c.faction);
    push_opt_str(&mut s, "class", &c.class);
    push_opt_str(&mut s, "guild", &c.guild);
    for (k, v) in &c.times {
        s.push_str(&format!(" {k} = {v},"));
    }
    push_items(&mut s, "bags", &c.bags);
    push_items(&mut s, "bank", &c.bank);
    push_items(&mut s, "reagents", &c.reagents);
    push_items(&mut s, "mail", &c.mail);
    push_items(&mut s, "worn", &c.worn);
    if !c.incoming.is_empty() {
        s.push_str(" incoming = {");
        for e in &c.incoming {
            s.push_str(&format!(" {{ t = {},", e.t));
            push_opt_str(&mut s, "from", &e.from);
            push_opt_str(&mut s, "subj", &e.subj);
            push_items(&mut s, "items", &e.items);
            if let Some(m) = e.money {
                s.push_str(&format!(" money = {m},"));
            }
            s.push_str(" },");
        }
        s.push_str(" },");
    }
    if !c.listed.is_empty() {
        s.push_str(" listed = {");
        for a in &c.listed {
            s.push_str(&format!(" {{ id = {}, q = {}", a.id, a.q));
            if let Some(e) = a.ends {
                s.push_str(&format!(", ends = {e}"));
            }
            s.push_str(" },");
        }
        s.push_str(" },");
    }
    s.push_str(" },\n");
    s
}

fn guild_lua(g: &Guild) -> String {
    let mut s = format!("    [{}] = {{ name = {},", lua_str(&g.key), lua_str(&g.name));
    push_opt_str(&mut s, "realm", &g.realm);
    if let Some(id) = g.realm_id {
        s.push_str(&format!(" realmID = {id},"));
    }
    push_opt_str(&mut s, "faction", &g.faction);
    s.push_str(&format!(" at = {}, tabs = {{", g.at));
    for (t, it) in &g.tabs {
        s.push_str(&format!(" [{t}] = {{"));
        for (id, n) in it {
            s.push_str(&format!(" [{id}] = {n},"));
        }
        s.push_str(" },");
    }
    s.push_str(" } },\n");
    s
}

/// Accounts.lua. `written` is the newest account's save time, so the same data always makes the same file.
pub fn accounts_lua(accounts: &[Account]) -> String {
    let written = accounts.iter().map(|a| a.saved).max().unwrap_or(0);
    let mut s = format!(
        "{MARK}\n-- Your characters on every WoW account on this PC, as each last saved (at /reload or logout). EverlookDB\n\
         -- Inventory reads it at login and /reload and leaves out its own account.\n\
         EverlookInventoryAccounts = {{ version = 1, written = {written}, accounts = {{\n"
    );
    for a in accounts {
        s.push_str("  {");
        if let Some(id) = &a.id {
            s.push_str(&format!(" id = {},", lua_str(id)));
        }
        s.push_str(&format!(" name = {}, saved = {}, chars = {{\n", lua_str(&a.name), a.saved));
        for c in &a.chars {
            s.push_str(&char_lua(c));
        }
        s.push_str("  }, guilds = {\n");
        for g in &a.guilds {
            s.push_str(&guild_lua(g));
        }
        s.push_str("  } },\n");
    }
    s.push_str("} }\n");
    s
}

/// The empty Accounts.lua, as the addon ships it (the tests put it back as an update would).
#[cfg(test)]
pub fn stub_lua() -> String {
    format!(
        "{MARK}\n-- Your characters on your other WoW accounts. This copy is empty: the EverlookDB App fills it each time one of your\n\
         -- accounts logs out or reloads, and the game reads it at login and /reload.\n\
         EverlookInventoryAccounts = {{ version = 1, written = 0, accounts = {{}} }}\n"
    )
}

/// The installed addon's folder, when it is installed (its .toc is there).
pub fn addon_dir(forever: &Path) -> Option<PathBuf> {
    let dir = forever.join("Interface").join("AddOns").join(FOLDER);
    dir.join(format!("{FOLDER}.toc")).is_file().then_some(dir)
}


// ---------------------------------------------------------------------------------------------------------------
// The thread

/// What the last check saw and wrote.
#[derive(Default)]
pub struct Syncer {
    seen: Option<Vec<(String, u64, i64)>>,
    wrote: Option<String>,
    last_good: BTreeMap<String, Account>,
}

impl Syncer {
    /// One check: reads and writes only when a saved file moved, or Accounts.lua isn't what was last written.
    /// Returns whether Accounts.lua was written.
    pub fn check(&mut self, forever: &Path) -> bool {
        let Some(dir) = addon_dir(forever) else {
            self.wrote = None;
            return false;
        };
        let print = fingerprint(forever);
        let on_disk = std::fs::read_to_string(dir.join(FILE)).ok();
        if self.seen.as_ref() == Some(&print) && self.wrote.is_some() && on_disk == self.wrote {
            return false;
        }
        let list = merge(accounts(forever, &mut self.last_good));
        let content = accounts_lua(&list);
        self.seen = Some(print);
        match crate::shared::put(&dir, FILE, &content) {
            Ok(changed) => {
                if changed {
                    let n: usize = list.iter().map(|a| a.chars.len()).sum();
                    config::log(&format!("inventory: wrote {FILE} ({} accounts, {n} characters)", list.len()));
                }
                self.wrote = Some(content);
                changed
            }
            Err(e) => {
                config::log(&format!("inventory: can't write {FILE}: {e}"));
                self.wrote = None;
                false
            }
        }
    }
}

/// The inventory thread: a check every CHECK_EVERY for the `_forever_` folder `cfg` names.
pub fn run(cfg: impl Fn() -> Option<PathBuf>) {
    let mut s = Syncer::default();
    loop {
        if let Some(forever) = cfg() {
            s.check(&forever);
        }
        std::thread::sleep(CHECK_EVERY);
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    const DEKIS: &str = r#"
EverlookInventoryDB = {
["account"] = "a3f9c2-5d1e07",
["settings"] = {
["tooltip"] = true,
},
["chars"] = {
["Isa-6946"] = {
["name"] = "Isa",
["realmID"] = 6946,
["faction"] = "Alliance",
["class"] = "PRIEST",
["at"] = 1800000000,
["money"] = 315581,
["bags"] = {
[2589] = 20,
[2592] = -4,
[0] = 3,
["x"] = 1,
},
["bank"] = {
[14047] = 40,
},
["incoming"] = {
{
["t"] = 1799999000,
["from"] = "Bulbasaur",
["subj"] = "cloth \"for\" |cffff0000you",
["items"] = {
[2589] = 12,
},
},
{
["t"] = 5,
},
},
["listed"] = {
{
["id"] = 14047,
["q"] = 20,
["ends"] = 1800003600,
},
"junk",
},
["guild"] = "Dusk-6946",
},
["Bad\"Key-1"] = {
["name"] = "Bad",
},
["Noname-6946"] = {
["bags"] = {
[1] = 1,
},
},
},
["guilds"] = {
["Dusk-6946"] = {
["name"] = "Dusk",
["realmID"] = 6946,
["at"] = 1799990000,
["tabs"] = {
[1] = {
[2589] = 30,
},
[99] = {
[1] = 1,
},
},
},
},
}
"#;

    fn tmp(name: &str) -> PathBuf {
        let d = std::env::temp_dir().join(format!("everlook-inventory-test-{name}-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&d);
        std::fs::create_dir_all(&d).unwrap();
        d
    }

    #[test]
    fn reads_and_checks_an_accounts_saved_file() {
        let a = read_account(DEKIS.as_bytes(), "DEKIS", 1_800_000_100).unwrap();
        assert_eq!(a.id.as_deref(), Some("a3f9c2-5d1e07"));
        assert_eq!(a.name, "DEKIS");
        assert_eq!(a.chars.len(), 1, "a key with a quote and a record without a name are left out");
        let isa = &a.chars[0];
        assert_eq!(isa.key, "Isa-6946");
        assert_eq!(isa.realm_id, Some(6946));
        assert_eq!(isa.class.as_deref(), Some("PRIEST"));
        assert_eq!(isa.at(), 1_800_000_000);
        assert_eq!(isa.bags, Items::from([(2589, 20)]), "negative counts, item 0 and text keys are dropped");
        assert_eq!(isa.bank, Items::from([(14047, 40)]));
        assert_eq!(isa.incoming.len(), 1, "an entry with nothing in it is dropped");
        assert_eq!(isa.incoming[0].subj.as_deref(), Some("cloth for cffff0000you"), "no quotes or escape bars");
        assert_eq!(isa.listed, vec![Listed { id: 14047, q: 20, ends: Some(1_800_003_600) }]);
        assert_eq!(isa.guild.as_deref(), Some("Dusk-6946"));
        assert_eq!(a.guilds.len(), 1);
        assert_eq!(a.guilds[0].tabs.len(), 1, "tab 99 isn't a tab");
        assert!(read_account(b"OtherAddonDB = { [\"chars\"] = {} }", "X", 0).is_none(), "no table of ours");
        assert!(read_account(b"EverlookInventoryDB = { [\"chars\"] = { [\"A-1\"] = { [\"name\"] = ", "X", 0).is_none(), "cut short");
    }

    #[test]
    fn a_character_in_two_accounts_keeps_the_newer_copy() {
        let mk = |name: &str, at: i64, bags: i64| Account {
            name: name.into(),
            chars: vec![Char { key: "Isa-6946".into(), name: "Isa".into(), times: vec![("at", at)], bags: Items::from([(2589, bags)]), ..Default::default() }],
            ..Default::default()
        };
        let mut other = mk("B", 0, 0);
        other.chars[0].key = "Bulbasaur-6946".into();
        let m = merge(vec![mk("Z", 100, 1), mk("A", 200, 2), other]);
        assert_eq!(m.iter().map(|a| a.name.as_str()).collect::<Vec<_>>(), vec!["A", "B", "Z"], "by name");
        assert_eq!(m[0].chars.len(), 1, "the newer copy stays");
        assert_eq!(m[0].chars[0].bags[&2589], 2);
        assert!(m[2].chars.is_empty(), "the older copy goes");
        assert_eq!(m[1].chars.len(), 1, "another character is untouched");
    }

    #[test]
    fn accounts_lua_reads_back_the_same() {
        let a = read_account(DEKIS.as_bytes(), "DEKIS", 1_800_000_100).unwrap();
        let b = Account { id: None, name: "100389696#1".into(), saved: 1_800_000_200, ..Default::default() };
        let text = accounts_lua(&[a.clone(), b]);
        assert!(text.starts_with(MARK));
        assert!(text.contains("written = 1800000200"), "the newest save");
        let back = delog::find(text.as_bytes(), &["EverlookInventoryAccounts"], "accounts").expect("valid Lua the reader takes");
        let list = back.entries();
        assert_eq!(list.len(), 2);
        let first = &list[0].1;
        assert_eq!(first.get("id").and_then(|v| v.str()), Some("a3f9c2-5d1e07"));
        assert_eq!(first.get("name").and_then(|v| v.str()), Some("DEKIS"));
        let chars = first.get("chars").unwrap();
        let isa = chars.get("Isa-6946").expect("Isa");
        assert_eq!(char_of("Isa-6946", isa).unwrap(), a.chars[0], "every checked field round-trips");
        let g = first.get("guilds").unwrap().get("Dusk-6946").unwrap();
        assert_eq!(guild_of("Dusk-6946", g).unwrap(), a.guilds[0]);
        assert!(list[1].1.get("id").is_none(), "an account the addon hasn't named yet has no id");
        assert!(stub_lua().contains("written = 0"));
    }

    #[test]
    fn writes_only_into_the_installed_addon_and_puts_it_back_after_an_update() {
        let root = tmp("sync");
        let acc = |n: &str| root.join("WTF").join("Account").join(n).join("SavedVariables");
        std::fs::create_dir_all(acc("DEKIS")).unwrap();
        std::fs::create_dir_all(acc("100389696#1")).unwrap();
        std::fs::write(acc("DEKIS").join(SAVED), DEKIS).unwrap();
        std::fs::write(
            acc("100389696#1").join(SAVED),
            "EverlookInventoryDB = {\n[\"account\"] = \"b00000-000001\",\n[\"chars\"] = {\n[\"Bulbasaur-6946\"] = {\n[\"name\"] = \"Bulbasaur\",\n[\"class\"] = \"DRUID\",\n[\"bags\"] = {\n[2589] = 5,\n},\n},\n},\n}\n",
        )
        .unwrap();
        let mut s = Syncer::default();
        assert!(!s.check(&root), "the addon isn't installed: nothing is written");
        assert!(!root.join("Interface").exists(), "and no folder is made");
        let dir = root.join("Interface").join("AddOns").join(FOLDER);
        std::fs::create_dir_all(&dir).unwrap();
        std::fs::write(dir.join(format!("{FOLDER}.toc")), "## Interface: 16001\n").unwrap();
        std::fs::write(dir.join(FILE), stub_lua()).unwrap();
        assert!(s.check(&root), "written over the shipped copy");
        let text = std::fs::read_to_string(dir.join(FILE)).unwrap();
        assert!(text.contains("\"Isa-6946\"") && text.contains("\"Bulbasaur-6946\""), "both accounts");
        assert!(text.contains("name = \"100389696#1\"") && text.contains("name = \"DEKIS\""));
        assert!(!s.check(&root), "nothing moved: nothing written");
        // an update brings back the empty copy: written again at the next check
        std::fs::write(dir.join(FILE), stub_lua()).unwrap();
        assert!(s.check(&root), "put back");
        // the game is writing one account's file (cut short): its last good read stays
        std::fs::write(acc("DEKIS").join(SAVED), "EverlookInventoryDB = {\n[\"chars\"] = {\n[\"Isa-6946\"] = {\n").unwrap();
        s.check(&root);
        let text = std::fs::read_to_string(dir.join(FILE)).unwrap();
        assert!(text.contains("\"Isa-6946\""), "Isa stays while her account's file can't be read");
        // a new save of the other account is picked up
        std::fs::write(
            acc("100389696#1").join(SAVED),
            "EverlookInventoryDB = {\n[\"account\"] = \"b00000-000001\",\n[\"chars\"] = {\n[\"Bulbasaur-6946\"] = {\n[\"name\"] = \"Bulbasaur\",\n[\"bags\"] = {\n[2589] = 77,\n},\n},\n},\n}\n  ",
        )
        .unwrap();
        assert!(s.check(&root), "a saved file moved");
        assert!(std::fs::read_to_string(dir.join(FILE)).unwrap().contains("[2589] = 77"));
        let only: Vec<_> = std::fs::read_dir(&dir).unwrap().flatten().map(|e| e.file_name().to_string_lossy().into_owned()).collect();
        assert_eq!(only.len(), 2, "only the .toc and Accounts.lua: no temp files left: {only:?}");
        let _ = std::fs::remove_dir_all(&root);
    }
}
