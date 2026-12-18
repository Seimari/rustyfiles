//! Windows Search (the system index) — what Files and Explorer use for fast name *and content*
//! search with AQS ("kind:picture", "size:>10MB", "datemodified:this week").
//!
//! The query helper of the index turns the user's AQS into SQL (Windows handles the syntax,
//! localized keywords included) and the SQL runs through the index's OLE DB provider. Only used
//! for folders inside the crawl scope, and for folders on a Windows server's share, which are
//! asked of the server's own index ([`search_remote`]): for anything else Windows would fall back
//! to a slow crawl, and our own walker is faster. Blocking: call off the UI thread.

use std::path::{Path, PathBuf};

use rf_core::{Entry, EntryKind};
use windows::Win32::System::Com::{CLSCTX_INPROC_SERVER, CLSCTX_LOCAL_SERVER, CoCreateInstance, CoTaskMemFree};
use windows::Win32::System::Search::{
    CSearchManager, DBACCESSOR_ROWDATA, DBBINDING, DBMEMOWNER_CLIENTOWNED, DBPARAMIO_NOTPARAM, DBPART_LENGTH, DBPART_STATUS,
    DBPART_VALUE, DBSTATUS_S_OK, DBTYPE_FILETIME, DBTYPE_UI4, DBTYPE_UI8, DBTYPE_WSTR, HACCESSOR, IAccessor, ICommandText,
    IDBCreateCommand, IDBCreateSession, IDBInitialize, IRowset, ISearchManager, ISearchQueryHelper,
};
use windows::core::{GUID, Interface, PCWSTR, w};

use crate::search::SearchHit;
/// A hit, by the name the Linux build's stand-in gives it too.
pub use crate::search::SearchHit as Hit;
use crate::shell::ensure_com;
use crate::wide::wide;

const CLSID_COLLATOR_DSO: GUID = GUID::from_u128(0x9e175b8b_f52a_11d8_b9a5_505054503030);
const DBGUID_DEFAULT: GUID = GUID::from_u128(0xc8b521fb_5cf3_11ce_ade5_00aa0044773d);

fn manager() -> windows::core::Result<ISearchManager> {
    unsafe { CoCreateInstance(&CSearchManager, None, CLSCTX_LOCAL_SERVER) }
}

/// Whether `root` is inside the Windows Search crawl scope (and the service answers).
pub fn is_indexed(root: &Path) -> bool {
    ensure_com();
    let r = (|| -> windows::core::Result<bool> {
        unsafe {
            let cat = manager()?.GetCatalog(w!("SystemIndex"))?;
            let scope = cat.GetCrawlScopeManager()?;
            let mut s = root.to_string_lossy().to_string();
            if !s.ends_with('\\') {
                s.push('\\');
            }
            let url = wide(format!("file:///{s}"));
            Ok(scope.IncludedInCrawlScope(PCWSTR(url.as_ptr()))?.as_bool())
        }
    })();
    r.unwrap_or(false)
}

/// A folder on a share of a Windows server, searched through the server's own index.
///
/// WHY: a share is never in this PC's crawl scope, so [`is_indexed`] said no and a search on a network drive walked the whole
/// share over SMB, names only. Explorer asks the server's index instead, through this PC's search service: the catalog named
/// after the server (`FROM "server".SystemIndex`). Without the server's name the same SQL answers 0 rows without asking it.
/// The server only returns what the user may read.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Remote {
    /// The server as the share is connected (`files.example.local`), checked by [`is_server_name`]: its index is the catalog asked.
    host: String,
    /// `server`, `share` and the folders below it, as connected (their letters as given).
    parts: Vec<String>,
    /// The folder as it was opened (`K:\Projects` or the UNC path): hits are shown under it.
    shown: PathBuf,
}

/// The share folder `root` is (a `\\server\share\...` path or a folder on a drive letter connected to a share), when it is one whose
/// server's index can be asked. No network traffic: a drive letter is looked up in this PC's own connections.
pub fn remote_target(root: &Path) -> Option<Remote> {
    let s = root.to_string_lossy();
    if let Some(rest) = s.strip_prefix(r"\\?\UNC\") {
        return remote_from(rest, root.to_path_buf());
    }
    if s.starts_with(r"\\?\") || s.starts_with(r"\\.\") {
        return None;
    }
    if let Some(rest) = s.strip_prefix(r"\\") {
        return remote_from(rest, root.to_path_buf());
    }
    // `K:` or `K:\folder`: the share it is connected to, and the rest of the path below it (`K:folder` is relative to the
    // drive's current folder, not a folder to search)
    let below = s.get(2..)?;
    if !(below.is_empty() || below.starts_with('\\')) {
        return None;
    }
    let connected = crate::netprobe::drive_target(&s)?;
    remote_from(&format!(r"{connected}\{below}"), root.to_path_buf())
}

/// [`Remote`] from `server\share\folders...` (without the leading backslashes). Pure.
fn remote_from(unc: &str, shown: PathBuf) -> Option<Remote> {
    let parts: Vec<String> = unc.split(['\\', '/']).filter(|p| !p.is_empty()).map(str::to_string).collect();
    if parts.len() < 2 || !is_server_name(&parts[0]) || parts.iter().any(|p| p == "." || p == "..") {
        return None;
    }
    Some(Remote { host: parts[0].clone(), parts, shown })
}

/// A plain DNS name (or a NetBIOS-style single label): the catalog's name goes into the SQL between double quotes, so nothing else
/// may pass. Redirectors that are not Windows servers (`wsl$`, `tsclient`, WebDAV's `host@SSL`) and this PC are left out.
fn is_server_name(host: &str) -> bool {
    let low = host.to_ascii_lowercase();
    if matches!(low.as_str(), "localhost" | "wsl.localhost" | "tsclient") || host.len() > 253 {
        return false;
    }
    // (an address is not a name the server's index answers to: its Kerberos ticket is for the name; measured, "the user name or
    // password is incorrect" by address where the name worked)
    if host.parse::<std::net::IpAddr>().is_ok() {
        return false;
    }
    host.split('.').all(|label| {
        !label.is_empty()
            && label.len() <= 63
            && label.bytes().all(|b| b.is_ascii_alphanumeric() || b == b'-')
            && !label.starts_with('-')
            && !label.ends_with('-')
    })
}

impl Remote {
    /// The index's scope for the folder (`file://server/share/folder/`), ready to go between single quotes.
    fn scope_url(&self) -> String {
        format!("file://{}/", self.parts.join("/")).replace('\'', "''")
    }

    /// A hit's path (`\\server\share\folder\a.pdf`, as the index gives it) under the folder as it was opened (`K:\folder\a.pdf`).
    /// None for a path outside the folder, and for the folder itself. The server and share are compared without regard to case, as Windows does. Pure.
    fn shown_path(&self, hit: &Path) -> Option<PathBuf> {
        let s = hit.to_string_lossy();
        let mut got = s.strip_prefix(r"\\")?.split('\\').filter(|p| !p.is_empty());
        for want in &self.parts {
            if got.next()?.to_lowercase() != want.to_lowercase() {
                return None;
            }
        }
        // (only what is below the folder: the folder itself as a hit would show under its parent's name)
        let mut path = self.shown.clone();
        let mut below = false;
        for p in got {
            if p == "." || p == ".." || p.contains(':') {
                return None;
            }
            path.push(p);
            below = true;
        }
        below.then_some(path)
    }
}

/// The index's SQL `sql` (from the query helper, `... FROM "SystemIndex" WHERE ...`) asking the catalog of `host` instead of this
/// PC's. Only the one top-level FROM (outside quotes and parentheses) is changed, so the AQS the helper turned into SQL (localized keywords, `content:`) stays as
/// it is. None when the SQL is not of that shape. Pure.
fn remote_catalog(sql: &str, host: &str) -> Option<String> {
    let mut found = None;
    let (mut single, mut double) = (false, false);
    let mut depth = 0usize;
    let mut prev_word = false;
    for (i, c) in sql.char_indices() {
        match c {
            '\'' if !double => single = !single,
            '"' if !single => double = !double,
            _ if single || double => {}
            '(' => depth += 1,
            ')' => depth = depth.saturating_sub(1),
            _ if depth > 0 => {}
            _ => {
                let at_from = !prev_word && sql.get(i..i + 4).is_some_and(|w| w.eq_ignore_ascii_case("from"));
                if at_from && sql[i + 4..].starts_with(char::is_whitespace) {
                    if found.is_some() {
                        return None;
                    }
                    found = Some(i);
                }
            }
        }
        prev_word = c.is_alphanumeric() || c == '_' || c == '"' || c == '.';
    }
    let from = found?;
    let after = sql[from + 4..].trim_start();
    let catalog = ["\"SystemIndex\"", "SystemIndex"].into_iter().find(|t| after.get(..t.len()).is_some_and(|a| a.eq_ignore_ascii_case(t)))?;
    let rest = &after[catalog.len()..];
    if !rest.is_empty() && !rest.starts_with(char::is_whitespace) {
        return None;
    }
    Some(format!("{}FROM \"{host}\".SystemIndex{rest}", &sql[..from]))
}

/// How long a server whose index failed is not asked again: a search on its share walks meanwhile instead of waiting on the
/// same error (a refused login took 2.3 s to come back).
const REMOTE_FAILED_FOR: std::time::Duration = std::time::Duration::from_secs(60);
static REMOTE_FAILED: std::sync::Mutex<Vec<(String, std::time::Instant)>> = std::sync::Mutex::new(Vec::new());

fn remote_failed_lately(host: &str) -> bool {
    let mut failed = REMOTE_FAILED.lock().unwrap_or_else(|e| e.into_inner());
    failed.retain(|(_, at)| at.elapsed() < REMOTE_FAILED_FOR);
    failed.iter().any(|(h, _)| h.eq_ignore_ascii_case(host))
}

fn remember_remote_failure(host: &str) {
    let mut failed = REMOTE_FAILED.lock().unwrap_or_else(|e| e.into_inner());
    failed.retain(|(h, _)| !h.eq_ignore_ascii_case(host));
    failed.push((host.to_string(), std::time::Instant::now()));
}

/// The SQL for `query` restricted to `root` (and below).
fn sql_for(root: &Path, query: &str, max: usize) -> anyhow::Result<String> {
    let scope = root.to_string_lossy().replace('\'', "''");
    sql_with_scope(&format!("file:{scope}"), query, max)
}

/// The SQL for `query` restricted to the scope URL `scope` (its quotes already doubled).
fn sql_with_scope(scope: &str, query: &str, max: usize) -> anyhow::Result<String> {
    unsafe {
        let helper: ISearchQueryHelper = manager()?.GetCatalog(w!("SystemIndex"))?.GetQueryHelper()?;
        helper.SetQuerySelectColumns(w!("System.ItemUrl,System.Size,System.DateModified,System.DateCreated,System.FileAttributes"))?;
        let restrict = wide(format!("AND SCOPE='{scope}'"));
        helper.SetQueryWhereRestrictions(PCWSTR(restrict.as_ptr()))?;
        helper.SetQueryMaxResults(max.min(i32::MAX as usize) as i32)?;
        let q = wide(canonical_keywords(query));
        let sql = helper.GenerateSQLFromUserQuery(PCWSTR(q.as_ptr()))?;
        let s = sql.to_string()?;
        CoTaskMemFree(Some(sql.0 as *const _));
        Ok(s)
    }
}

/// `query` with `content:` written as the property's canonical name, `System.Search.Contents:`.
///
/// WHY (`content:word` found nothing on a Finnish Windows where `sisältö:word` found the files): the query helper reads property
/// keywords in the language of Windows, so on a Finnish Windows only `sisältö:` is the content keyword and `content:word` went into the SQL as the
/// word "content:word" (`CONTAINS(*,'"content:word*"')`, 0 hits). The canonical name is read in every language: measured on a Finnish
/// Windows 11, `System.Search.Contents:word` gave the same SQL and the same hits as `sisältö:word`. Words in double quotes are left
/// as they are. Pure.
fn canonical_keywords(query: &str) -> String {
    const KEYWORD: &str = "content:";
    let mut out = String::with_capacity(query.len() + 16);
    let mut quoted = false;
    let mut at_start = true;
    let mut rest = query;
    while let Some(c) = rest.chars().next() {
        if !quoted && at_start && rest.get(..KEYWORD.len()).is_some_and(|k| k.eq_ignore_ascii_case(KEYWORD)) {
            out.push_str("System.Search.Contents:");
            rest = &rest[KEYWORD.len()..];
            at_start = false;
            continue;
        }
        if c == '"' {
            quoted = !quoted;
        }
        // (a keyword starts a word: after a space, a bracket or a "-" that starts a word itself, as in "-content:x")
        at_start = c.is_whitespace() || c == '(' || (c == '-' && at_start);
        out.push(c);
        rest = &rest[c.len_utf8()..];
    }
    out
}

// Row buffer layout (one binding per column: value, length, status).
const PATH_CHARS: usize = 1024;
const OFF_PATH: usize = 0;
const OFF_PATH_LEN: usize = PATH_CHARS * 2;
const OFF_PATH_ST: usize = OFF_PATH_LEN + 8;
const OFF_SIZE: usize = OFF_PATH_ST + 8;
const OFF_SIZE_ST: usize = OFF_SIZE + 8;
const OFF_MOD: usize = OFF_SIZE_ST + 8;
const OFF_MOD_ST: usize = OFF_MOD + 8;
const OFF_CRE: usize = OFF_MOD_ST + 8;
const OFF_CRE_ST: usize = OFF_CRE + 8;
const OFF_ATTR: usize = OFF_CRE_ST + 8;
const OFF_ATTR_ST: usize = OFF_ATTR + 4;
const ROW: usize = OFF_ATTR_ST + 4;

fn binding(ordinal: usize, ty: u16, value: usize, len: Option<usize>, status: usize, max: usize) -> DBBINDING {
    DBBINDING {
        iOrdinal: ordinal,
        obValue: value,
        obLength: len.unwrap_or(0),
        obStatus: status,
        dwPart: (DBPART_VALUE.0 | DBPART_STATUS.0 | if len.is_some() { DBPART_LENGTH.0 } else { 0 }) as u32,
        dwMemOwner: DBMEMOWNER_CLIENTOWNED.0 as u32,
        eParamIO: DBPARAMIO_NOTPARAM.0 as u32,
        cbMaxLen: max,
        wType: ty,
        ..Default::default()
    }
}

fn rd<T: Copy>(buf: &[u8], off: usize) -> T {
    unsafe { std::ptr::read_unaligned(buf.as_ptr().add(off) as *const T) }
}

/// The file's real path from the index's `System.ItemUrl` (`file:C:/Users/me/Masaüstü/a.txt`, `file://server/share/a.txt`).
///
/// WHY (issue 1100: an OneDrive file found by search did not open, "C:\Usuarios\..." on a Portuguese Windows).
/// The column read before, `System.ItemPathDisplay`, is the path as Explorer DISPLAYS it: its folder names are the shown ones,
/// so on any Windows not in English a result could not be opened. Seen on this PC too: "C:\Users\ozero\Desktop\..." for
/// a file in `Masaüstü` (2026-12-05); the item URL had the real name. Pure.
fn path_of_item_url(url: &str) -> Option<PathBuf> {
    let rest = url.strip_prefix("file:")?;
    let path = if let Some(local) = rest.strip_prefix("///") {
        local.replace('/', "\\")
    } else if let Some(unc) = rest.strip_prefix("//") {
        format!(r"\\{}", unc.replace('/', "\\"))
    } else {
        rest.replace('/', "\\")
    };
    (!path.is_empty()).then(|| PathBuf::from(path))
}

fn parse_row(buf: &[u8]) -> Option<SearchHit> {
    if rd::<u32>(buf, OFF_PATH_ST) != DBSTATUS_S_OK.0 as u32 {
        return None;
    }
    let bytes = rd::<usize>(buf, OFF_PATH_LEN).min(PATH_CHARS * 2 - 2);
    let units: Vec<u16> = (0..bytes / 2).map(|i| rd::<u16>(buf, OFF_PATH + i * 2)).collect();
    let path = path_of_item_url(&String::from_utf16_lossy(&units))?;
    let ok = |st: usize| rd::<u32>(buf, st) == DBSTATUS_S_OK.0 as u32;
    let ft = |off: usize, st: usize| if ok(st) { rd::<u64>(buf, off) } else { 0 };
    let attrs = if ok(OFF_ATTR_ST) { rd::<u32>(buf, OFF_ATTR) } else { 0x20 };
    let dir = attrs & 0x10 != 0;
    let size = if ok(OFF_SIZE_ST) && !dir { rd::<u64>(buf, OFF_SIZE) } else { 0 };
    let ms = |v: u64| if v == 0 { 0 } else { rf_core::format::filetime_to_unix_ms(v) };
    let name = path.file_name()?.to_string_lossy().into_owned();
    let kind = if dir { EntryKind::Dir } else { EntryKind::File };
    Some(SearchHit { entry: Entry::new(&name, kind, size, ms(ft(OFF_MOD, OFF_MOD_ST)), ms(ft(OFF_CRE, OFF_CRE_ST)), attrs), path })
}

/// Runs `query` (AQS or plain words; names and contents) over `root` and its subfolders
/// through the index. Returns the number of hits.
pub fn search(
    root: &Path,
    query: &str,
    max_results: usize,
    cancelled: &dyn Fn() -> bool,
    on_batch: &mut dyn FnMut(Vec<SearchHit>),
) -> anyhow::Result<usize> {
    ensure_com();
    let sql = sql_for(root, query, max_results)?;
    run(&sql, &|p| Some(p), false, max_results, cancelled, on_batch)
}

/// Runs `query` over a folder on a share through the index of the share's own server (see [`Remote`]): names, contents and AQS,
/// as Explorer's search box does on a network drive. Hits come under the folder as it was opened (`K:\...` stays `K:\...`).
/// Returns the number of hits; an error when the server has no index, can't be reached or refuses this user.
pub fn search_remote(
    remote: &Remote,
    query: &str,
    max_results: usize,
    cancelled: &dyn Fn() -> bool,
    on_batch: &mut dyn FnMut(Vec<SearchHit>),
) -> anyhow::Result<usize> {
    if remote_failed_lately(&remote.host) {
        anyhow::bail!("{}'s index failed less than {} s ago", remote.host, REMOTE_FAILED_FOR.as_secs());
    }
    ensure_com();
    let sql = sql_with_scope(&remote.scope_url(), query, max_results)?;
    let sql = remote_catalog(&sql, &remote.host).ok_or_else(|| anyhow::anyhow!("unexpected SQL from the query helper: {sql}"))?;
    // (the first rows go out at once: a server's index sent its first ones in about 0.2 s and the rest over seconds)
    let r = run(&sql, &|p| remote.shown_path(&p), true, max_results, cancelled, on_batch);
    // (only the server's answer counts against it, not a query the helper could not turn into SQL)
    if r.is_err() {
        remember_remote_failure(&remote.host);
    }
    r
}

/// Runs the index's SQL `sql`, each hit's path through `place` (None leaves the hit out); with `first_at_once` the first rows are
/// handed on without waiting for a full batch. An error from the provider is returned when no hit came before it.
fn run(
    sql: &str,
    place: &dyn Fn(PathBuf) -> Option<PathBuf>,
    first_at_once: bool,
    max_results: usize,
    cancelled: &dyn Fn() -> bool,
    on_batch: &mut dyn FnMut(Vec<SearchHit>),
) -> anyhow::Result<usize> {
    let mut n = 0usize;
    let mut first = first_at_once;
    let mut failed = None;
    unsafe {
        let init: IDBInitialize = CoCreateInstance(&CLSID_COLLATOR_DSO, None, CLSCTX_INPROC_SERVER)?;
        init.Initialize()?;
        let session: IDBCreateCommand = init.cast::<IDBCreateSession>()?.CreateSession(None, &IDBCreateCommand::IID)?.cast()?;
        let cmd: ICommandText = session.CreateCommand(None, &ICommandText::IID)?.cast()?;
        let wsql = wide(sql);
        cmd.SetCommandText(&DBGUID_DEFAULT, PCWSTR(wsql.as_ptr()))?;
        let mut unk: Option<windows::core::IUnknown> = None;
        cmd.Execute(None, &IRowset::IID, None, None, Some(&mut unk))?;
        let rowset: IRowset = unk.ok_or_else(|| anyhow::anyhow!("no rowset"))?.cast()?;
        let accessor: IAccessor = rowset.cast()?;
        let bindings = [
            binding(1, DBTYPE_WSTR.0 as u16, OFF_PATH, Some(OFF_PATH_LEN), OFF_PATH_ST, PATH_CHARS * 2),
            binding(2, DBTYPE_UI8.0 as u16, OFF_SIZE, None, OFF_SIZE_ST, 8),
            binding(3, DBTYPE_FILETIME.0 as u16, OFF_MOD, None, OFF_MOD_ST, 8),
            binding(4, DBTYPE_FILETIME.0 as u16, OFF_CRE, None, OFF_CRE_ST, 8),
            binding(5, DBTYPE_UI4.0 as u16, OFF_ATTR, None, OFF_ATTR_ST, 4),
        ];
        let mut hacc = HACCESSOR::default();
        accessor.CreateAccessor(DBACCESSOR_ROWDATA.0 as u32, bindings.len(), bindings.as_ptr(), ROW, &mut hacc, None)?;
        let mut buf = vec![0u8; ROW];
        const CHUNK: usize = 64;
        let mut hrows = [0usize; CHUNK];
        let mut batch = Vec::new();
        'rows: loop {
            if cancelled() {
                break;
            }
            // the provider fills the array *prghRows points to (the first slot of this slice)
            let mut arg: [*mut usize; CHUNK] = [std::ptr::null_mut(); CHUNK];
            arg[0] = hrows.as_mut_ptr();
            let mut got = 0usize;
            let r = rowset.GetNextRows(0, 0, &mut got, &mut arg);
            if got == 0 {
                // (the end of the rows is a success code; a real error, a server that went away, is not "no hits")
                failed = r.err();
                break;
            }
            for &h in hrows.iter().take(got) {
                buf.fill(0);
                if rowset.GetData(h, hacc, buf.as_mut_ptr() as *mut _).is_ok() {
                    if let Some(mut hit) = parse_row(&buf) {
                        if let Some(path) = place(std::mem::take(&mut hit.path)) {
                            hit.path = path;
                            batch.push(hit);
                            n += 1;
                        }
                    }
                }
            }
            let _ = rowset.ReleaseRows(got, hrows.as_ptr(), std::ptr::null(), std::ptr::null_mut(), std::ptr::null_mut());
            if batch.len() >= 128 || (first && !batch.is_empty()) {
                first = false;
                on_batch(std::mem::take(&mut batch));
            }
            if r.is_err() || n >= max_results {
                break 'rows;
            }
        }
        if !batch.is_empty() {
            on_batch(batch);
        }
        let _ = accessor.ReleaseAccessor(hacc, None);
    }
    match failed {
        Some(e) if n == 0 => Err(e.into()),
        _ => Ok(n),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    /// Issue 1100: the index's item URL gives the real path, local or on a share, with its letters as they are.
    #[test]
    fn an_item_url_is_turned_into_the_real_path() {
        assert_eq!(path_of_item_url("file:C:/Users/ozero/Masaüstü/a b.txt"), Some(PathBuf::from(r"C:\Users\ozero\Masaüstü\a b.txt")));
        assert_eq!(path_of_item_url("file:///C:/Users/x.txt"), Some(PathBuf::from(r"C:\Users\x.txt")));
        assert_eq!(path_of_item_url("file://nas/share/x.txt"), Some(PathBuf::from(r"\\nas\share\x.txt")));
        assert_eq!(path_of_item_url("mapi://something"), None);
        assert_eq!(path_of_item_url("file:"), None);
    }

    fn remote(unc: &str, shown: &str) -> Remote {
        remote_from(unc, PathBuf::from(shown)).unwrap()
    }

    /// A share folder names its server's catalog and scope; a drive letter's folder shows its hits under the letter.
    #[test]
    fn a_share_folder_is_asked_of_its_server() {
        let r = remote(r"files.example.local\Data\Projects\Työ 1", r"K:\Projects\Työ 1");
        assert_eq!(r.host, "files.example.local");
        assert_eq!(r.scope_url(), "file://files.example.local/Data/Projects/Työ 1/");
        assert_eq!(remote(r"nas\it's", r"\\nas\it's").scope_url(), "file://nas/it''s/");
        assert_eq!(remote(r"nas\share\", r"\\nas\share\").scope_url(), "file://nas/share/");
        // a server alone, a made-up redirector, WebDAV, an address, a step up: not asked
        for unc in [r"nas", r"nas\", r"wsl$\Ubuntu", r"tsclient\C", r"host@SSL\DavWWWRoot", r"192.168.1.5\share", r"nas\share\..\x", r"bad name\share", r#"a"b\share"#] {
            assert_eq!(remote_from(unc, PathBuf::from("K:\\")), None, "{unc}");
        }
    }

    /// The server's hits come back under the folder as it was opened; anything outside it is left out.
    #[test]
    fn hits_are_shown_under_the_opened_folder() {
        let r = remote(r"files.example.local\Data\Projects", r"K:\Projects");
        assert_eq!(
            r.shown_path(Path::new(r"\\files.example.local\Data\Projects\14691\a b.pdf")),
            Some(PathBuf::from(r"K:\Projects\14691\a b.pdf"))
        );
        // the server and share in other letters (the index gives the scope's spelling, Windows ignores case)
        assert_eq!(r.shown_path(Path::new(r"\\FILES.example.local\data\projects\x.txt")), Some(PathBuf::from(r"K:\Projects\x.txt")));
        for outside in [r"\\files.example.local\Data\Projects", r"\\files.example.local\Data\Projects\C:x", r"\\files.example.local\Data\Other\x.txt", r"\\files.example.local\Data2\Projects\x", r"\\other\Data\Projects\x", r"C:\x", r"\\files.example.local\Data\Projects\..\x"] {
            assert_eq!(r.shown_path(Path::new(outside)), None, "{outside}");
        }
        let u = remote(r"nas\share", r"\\nas\share");
        assert_eq!(u.shown_path(Path::new(r"\\nas\share\a\b.txt")), Some(PathBuf::from(r"\\nas\share\a\b.txt")));
    }

    /// Only the top-level FROM of the helper's SQL changes; words in quotes stay as typed.
    #[test]
    fn the_sql_asks_the_servers_catalog() {
        let sql = r#"SELECT TOP 200 "System.ItemUrl","System.Size" FROM "SystemIndex" WHERE CONTAINS(*,'"from here"',1035) AND SCOPE='file://nas/share/'"#;
        assert_eq!(
            remote_catalog(sql, "nas.example.local").as_deref(),
            Some(r#"SELECT TOP 200 "System.ItemUrl","System.Size" FROM "nas.example.local".SystemIndex WHERE CONTAINS(*,'"from here"',1035) AND SCOPE='file://nas/share/'"#)
        );
        assert_eq!(
            remote_catalog("select System.ItemUrl from SystemIndex\nwhere SCOPE='file://n/s/'", "n").as_deref(),
            Some("select System.ItemUrl FROM \"n\".SystemIndex\nwhere SCOPE='file://n/s/'")
        );
        // a FROM only inside a string, two at the top level, another catalog, a longer name: not the helper's shape
        assert_eq!(remote_catalog("SELECT x WHERE y='FROM SystemIndex'", "n"), None);
        assert_eq!(remote_catalog("SELECT x FROM SystemIndex UNION SELECT z FROM SystemIndex", "n"), None);
        assert_eq!(remote_catalog("SELECT x FROM Other WHERE y", "n"), None);
        assert_eq!(remote_catalog("SELECT x FROM SystemIndexes WHERE y", "n"), None);
        assert_eq!(remote_catalog(r#"SELECT "System.FROM" FROM "SystemIndex" WHERE y"#, "n").as_deref(), Some(r#"SELECT "System.FROM" FROM "n".SystemIndex WHERE y"#));
        // a quote doubled inside a string, a FROM only in parentheses
        assert_eq!(remote_catalog("SELECT x FROM SystemIndex WHERE y='it''s FROM here'", "n").as_deref(), Some("SELECT x FROM \"n\".SystemIndex WHERE y='it''s FROM here'"));
        assert_eq!(remote_catalog("SELECT x FROM SystemIndex WHERE y IN (SELECT z FROM Other)", "n").as_deref(), Some("SELECT x FROM \"n\".SystemIndex WHERE y IN (SELECT z FROM Other)"));
        assert_eq!(remote_catalog("SELECT (SELECT z FROM SystemIndex) WHERE y", "n"), None);
    }

    /// Manual, against a real share: `$env:RF_REMOTE="K:\"; $env:RF_Q="content:word"`, then
    /// `cargo test -p rf-win wsearch_remote_live -- --ignored --nocapture`
    #[test]
    #[ignore = "asks a server's Windows Search index"]
    fn wsearch_remote_live() {
        let root = PathBuf::from(std::env::var("RF_REMOTE").expect("RF_REMOTE: a folder on a share"));
        let remote = remote_target(&root).expect("not a share folder whose server can be asked");
        let q = std::env::var("RF_Q").unwrap_or_else(|_| "kind:document".into());
        println!("remote={remote:?}");
        ensure_com();
        let sql = sql_with_scope(&remote.scope_url(), &q, 200).unwrap();
        println!("helper sql={sql}");
        println!("remote sql={:?}", remote_catalog(&sql, &remote.host));
        let t = std::time::Instant::now();
        let mut first = None;
        let mut all = Vec::new();
        let n = search_remote(&remote, &q, 200, &|| false, &mut |b| {
            first.get_or_insert(t.elapsed());
            all.extend(b)
        })
        .unwrap();
        println!("hits={n} first={first:?} all={:?}", t.elapsed());
        for h in all.iter().take(5) {
            println!("{} {} {}", h.path.display(), h.entry.size, h.entry.modified_ms);
        }
    }

    /// `content:` reaches the query helper by the canonical name, which it reads in every language (not only English).
    #[test]
    fn content_is_asked_by_its_canonical_name() {
        assert_eq!(canonical_keywords("content:Kardex"), "System.Search.Contents:Kardex");
        assert_eq!(canonical_keywords(r#"CONTENT:"due date" kind:document"#), r#"System.Search.Contents:"due date" kind:document"#);
        assert_eq!(canonical_keywords("report (content:x OR -content:y)"), "report (System.Search.Contents:x OR -System.Search.Contents:y)");
        // not a keyword: inside a word, inside quotes, the localized keyword, nothing
        assert_eq!(canonical_keywords("mycontent:x"), "mycontent:x");
        assert_eq!(canonical_keywords("foo-content:x"), "foo-content:x");
        assert_eq!(canonical_keywords(r#""content:x" sisältö:y"#), r#""content:x" sisältö:y"#);
        assert_eq!(canonical_keywords(""), "");
    }

    /// The real search on this PC finds files whose paths exist: the display path ("Desktop" for "Masaüstü") would not.
    #[test]
    #[ignore = "asks this PC's Windows Search index"]
    fn found_files_exist() {
        let root = PathBuf::from(std::env::var("USERPROFILE").unwrap());
        let mut all = Vec::new();
        search(&root, "*.txt", 30, &|| false, &mut |b| all.extend(b)).unwrap();
        assert!(!all.is_empty());
        for h in &all {
            assert!(h.path.exists(), "{}", h.path.display());
        }
    }

    /// Manual: `cargo test -p rf-win wsearch_live -- --ignored --nocapture` (RF_Q=query)
    #[test]
    #[ignore]
    fn wsearch_live() {
        let root = PathBuf::from(std::env::var("USERPROFILE").unwrap());
        println!("indexed={}", is_indexed(&root));
        let q = std::env::var("RF_Q").unwrap_or_else(|_| "kind:picture".into());
        println!("sql={}", sql_for(&root, &q, 20).unwrap());
        let mut all = Vec::new();
        let n = search(&root, &q, 20, &|| false, &mut |b| all.extend(b)).unwrap();
        println!("hits={n}");
        for h in all.iter().take(5) {
            println!("{} {} {} {:x}", h.path.display(), h.entry.size, h.entry.modified_ms, h.entry.attrs);
        }
    }
}
