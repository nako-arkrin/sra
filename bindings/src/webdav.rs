//! Finder-facing DAV endpoint. Only loopback HTTP is accepted; the remote
//! protocol is a bounded, typed RPC on the already authenticated connection.
use crate::Callbacks;
use anyhow::{Context, Result, ensure};
use quinn::Connection;
use sra_session::drive::{self, Activity, BLOCK, Entry, Op, Request};
use std::{
    collections::HashMap,
    net::Ipv4Addr,
    sync::{Arc, Mutex},
    time::{Duration, Instant},
};
use tokio::{
    io::{AsyncBufReadExt, AsyncReadExt, AsyncWriteExt, BufReader},
    net::{
        TcpListener, TcpStream,
        tcp::{OwnedReadHalf, OwnedWriteHalf},
    },
    sync::watch,
    task::{JoinHandle, JoinSet},
    time::timeout,
};

#[derive(Default)]
pub(super) struct Drive(Option<Server>);
struct Server {
    grant: String,
    link: watch::Sender<Option<Connection>>,
    worker: JoinHandle<()>,
}
impl Drop for Server {
    fn drop(&mut self) {
        self.worker.abort();
    }
}
impl Drive {
    pub fn pause(&self) {
        if let Some(s) = &self.0 {
            s.link.send_replace(None);
        }
    }
    pub async fn follow(&mut self, conn: Option<Connection>, cb: Callbacks, activity: Activity) {
        if conn.is_none() && self.0.take().is_some() {
            cb.event("shared_drive", serde_json::json!({}));
        }
        if let Some(c) = conn {
            c.set_max_concurrent_uni_streams(1u32.into());
            if let Ok(mut rx) = c.accept_uni().await {
                let mut tag = [0; 16];
                while rx.read_exact(&mut tag).await.is_ok() {
                    let grant = hex::encode(tag);
                    if let Some(s) = &self.0
                        && s.grant == grant
                    {
                        s.link.send_replace(Some(c.clone()));
                        continue;
                    }
                    if self.0.take().is_some() {
                        cb.event("shared_drive", serde_json::json!({}));
                    }
                    if tag == [0; 16] {
                        continue;
                    }
                    let Ok(listener) = TcpListener::bind((Ipv4Addr::LOCALHOST, 0)).await else {
                        continue;
                    };
                    let Ok(addr) = listener.local_addr() else {
                        continue;
                    };
                    let prefix = drive::nonce();
                    let url = format!("http://{addr}/{prefix}/");
                    let (link, receiver) = watch::channel(Some(c.clone()));
                    let state = Arc::new(State {
                        authority: addr.to_string(),
                        prefix,
                        grant: grant.clone(),
                        link: receiver,
                        activity: activity.clone(),
                        locks: Mutex::default(),
                        slots: tokio::sync::Semaphore::new(4),
                    });
                    self.0 = Some(Server {
                        grant,
                        link,
                        worker: tokio::spawn(serve(listener, state)),
                    });
                    cb.event("shared_drive", serde_json::json!({"url":url}));
                }
            }
        }
        if self.0.is_some() && conn_is_live(&self.0) {
            // A closed permissions stream must never extend an authorization.
            self.0 = None;
            cb.event("shared_drive", serde_json::json!({}));
        }
        std::future::pending::<()>().await
    }
}
fn conn_is_live(s: &Option<Server>) -> bool {
    s.as_ref().is_some_and(|s| {
        s.link
            .borrow()
            .as_ref()
            .is_some_and(|c| c.close_reason().is_none())
    })
}

type Path = Vec<String>;
type Headers = HashMap<String, String>;
type Reader = BufReader<OwnedReadHalf>;
type Writer = OwnedWriteHalf;
struct State {
    authority: String,
    prefix: String,
    grant: String,
    link: watch::Receiver<Option<Connection>>,
    activity: Activity,
    locks: Mutex<HashMap<Path, (String, Instant)>>,
    slots: tokio::sync::Semaphore,
}
impl State {
    fn parse(&self, raw: &str) -> Option<Path> {
        let mut raw = raw;
        if let Some(rest) = raw.strip_prefix("http://") {
            raw = rest.strip_prefix(&self.authority)?;
        }
        let mut parts = raw.strip_prefix('/')?.trim_end_matches('/').split('/');
        if parts.next()? != self.prefix {
            return None;
        }
        let mut path = Vec::new();
        for word in parts {
            let mut bytes = vec![];
            let mut chars = word.as_bytes().iter().copied();
            while let Some(ch) = chars.next() {
                bytes.push(if ch == b'%' {
                    let a = (chars.next()? as char).to_digit(16)?;
                    let b = (chars.next()? as char).to_digit(16)?;
                    (a * 16 + b) as u8
                } else {
                    ch
                });
            }
            let s = String::from_utf8(bytes).ok()?;
            if s.is_empty()
                || s.starts_with('.')
                || s.contains(['/', '\\', ':'])
                || s.chars().any(char::is_control)
                || path.len() >= 64
            {
                return None;
            }
            path.push(s);
        }
        Some(path)
    }
    fn href(&self, path: &Path, dir: bool) -> String {
        let mut out = format!("/{}", self.prefix);
        for part in path {
            out.push('/');
            for b in part.bytes() {
                if b.is_ascii_alphanumeric() || b"-_.~".contains(&b) {
                    out.push(b as char)
                } else {
                    out.push_str(&format!("%{b:02X}"))
                }
            }
        }
        if dir {
            out.push('/')
        }
        out
    }
    async fn rpc(&self, path: &Path, op: Op, data: &[u8]) -> Result<(u16, Vec<u8>)> {
        let _slot = self.slots.acquire().await?;
        let replayable = matches!(op, Op::Info(_) | Op::Read { .. } | Op::Write { .. });
        let req = Request {
            grant: self.grant.clone(),
            path: path.clone(),
            op,
        };
        let mut rx = self.link.clone();
        timeout(Duration::from_secs(50), async {
            loop {
                let current = rx.borrow_and_update().clone();
                if let Some(c) = current {
                    let result = drive::call(&c, &self.activity, &req, data).await;
                    if result.is_ok() || !replayable || c.close_reason().is_none() {
                        return result;
                    }
                }
                rx.changed().await?;
            }
        })
        .await?
    }
    async fn info(&self, path: &Path, deep: bool) -> Result<(u16, Vec<Entry>)> {
        let (code, data) = self.rpc(path, Op::Info(deep), &[]).await?;
        let rows: Vec<Entry> = if code == 200 {
            serde_json::from_slice(&data)?
        } else {
            vec![]
        };
        ensure!(
            rows.len() <= 8193
                && rows.iter().all(|e| !e.name.is_empty()
                    && !e.name.contains(['/', ':', '\\'])
                    && !e.name.starts_with('.')
                    && e.name.len() <= 255
                    && !e.name.chars().any(char::is_control)
                    && e.version.len() <= 128
                    && e.version
                        .bytes()
                        .all(|b| b.is_ascii_hexdigit() || b == b'-'))
        );
        Ok((code, rows))
    }
    fn authorized_lock(&self, path: &Path, headers: &Headers) -> bool {
        let mut locks = self.locks.lock().unwrap();
        locks.retain(|_, (_, expiry)| *expiry > Instant::now());
        locks.iter().all(|(locked, (token, _))| {
            !(locked.starts_with(path) || path.starts_with(locked))
                || ["if", "lock-token"]
                    .iter()
                    .any(|key| headers.get(*key).is_some_and(|v| v.contains(token)))
        })
    }
}
async fn serve(listener: TcpListener, state: Arc<State>) {
    let mut tasks = JoinSet::new();
    loop {
        tokio::select! {
            accepted=listener.accept(),if tasks.len()<12=>{
                let Ok((socket,addr))=accepted else{break};
                if addr.ip().is_loopback(){
                    tasks.spawn(handle(socket,state.clone()));
                }
            }
            _=tasks.join_next(),if !tasks.is_empty()=>{}
        }
    }
}
async fn line(r: &mut Reader) -> Result<String> {
    let mut data = Vec::new();
    r.take(8192).read_until(b'\n', &mut data).await?;
    ensure!(data.ends_with(b"\r\n"));
    data.truncate(data.len() - 2);
    Ok(String::from_utf8(data)?)
}
async fn headers(r: &mut Reader) -> Result<(String, String, Headers)> {
    let request = line(r).await?;
    let mut it = request.split_ascii_whitespace();
    let method = it.next().context("method")?.to_string();
    let target = it.next().context("path")?.to_string();
    ensure!(matches!(it.next(), Some("HTTP/1.1" | "HTTP/1.0")));
    let mut headers = Headers::new();
    let mut total = 0;
    loop {
        let s = line(r).await?;
        if s.is_empty() {
            break;
        }
        total += s.len();
        ensure!(total <= 32768);
        let (k, v) = s.split_once(':').context("invalid header")?;
        let key = k.to_ascii_lowercase();
        if matches!(
            key.as_str(),
            "content-length" | "host" | "transfer-encoding"
        ) {
            ensure!(!headers.contains_key(&key))
        }
        headers.insert(key, v.trim().into());
    }
    Ok((method, target, headers))
}
fn reason(status: u16) -> &'static str {
    match status {
        200 => "OK",
        201 => "Created",
        204 => "No Content",
        206 => "Partial Content",
        207 => "Multi-Status",
        400 => "Bad Request",
        403 => "Forbidden",
        404 => "Not Found",
        405 => "Method Not Allowed",
        409 => "Conflict",
        412 => "Precondition Failed",
        416 => "Range Not Satisfiable",
        423 => "Locked",
        507 => "Insufficient Storage",
        _ => "Service Unavailable",
    }
}
async fn head(w: &mut Writer, code: u16, len: u64, fields: &str) -> Result<()> {
    #[cfg(test)]
    if std::env::var_os("SRA_TEST_MOUNT").is_some() {
        eprintln!("DAV response {code} len {len}");
    }
    let response = format!(
        "HTTP/1.1 {code} {}\r\nConnection: close\r\nCache-Control: no-store\r\nContent-Length: {len}\r\n{fields}\r\n",
        reason(code)
    );
    w.write_all(response.as_bytes()).await?;
    Ok(())
}
async fn empty(w: &mut Writer, code: u16) -> Result<()> {
    head(w, code, 0, "").await
}
async fn xml(w: &mut Writer, code: u16, fields: &str, text: String) -> Result<()> {
    head(
        w,
        code,
        text.len() as u64,
        &format!("Content-Type: application/xml; charset=utf-8\r\n{fields}"),
    )
    .await?;
    w.write_all(text.as_bytes()).await?;
    Ok(())
}
fn date(sec: i64, iso: bool) -> String {
    let mut tm: libc::tm = unsafe { std::mem::zeroed() };
    let time = sec as libc::time_t;
    unsafe { libc::gmtime_r(&time, &mut tm) };
    if iso {
        return format!(
            "{:04}-{:02}-{:02}T{:02}:{:02}:{:02}Z",
            tm.tm_year + 1900,
            tm.tm_mon + 1,
            tm.tm_mday,
            tm.tm_hour,
            tm.tm_min,
            tm.tm_sec
        );
    }
    let weekday = ["Sun", "Mon", "Tue", "Wed", "Thu", "Fri", "Sat"][tm.tm_wday as usize];
    let month = [
        "Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec",
    ][tm.tm_mon as usize];
    format!(
        "{weekday}, {:02} {month} {} {:02}:{:02}:{:02} GMT",
        tm.tm_mday,
        tm.tm_year + 1900,
        tm.tm_hour,
        tm.tm_min,
        tm.tm_sec
    )
}
fn properties(state: &State, path: &Path, rows: &[Entry]) -> String {
    let mut xml =
        String::from(r#"<?xml version="1.0" encoding="utf-8"?><D:multistatus xmlns:D="DAV:">"#);
    for (i, e) in rows.iter().enumerate() {
        let mut parts = path.clone();
        if i != 0 {
            parts.push(e.name.clone())
        }
        let href = state.href(&parts, e.dir);
        let name = e
            .name
            .replace('&', "&amp;")
            .replace('<', "&lt;")
            .replace('>', "&gt;");
        let kind = if e.dir { "<D:collection/>" } else { "" };
        let lock = if e.writable {
            "<D:lockentry><D:lockscope><D:exclusive/></D:lockscope><D:locktype><D:write/></D:locktype></D:lockentry>"
        } else {
            ""
        };
        let modified = date(e.modified, false);
        let created = date(e.modified, true);
        let size = e.size;
        let version = &e.version;
        xml.push_str(&format!(r#"<D:response><D:href>{href}</D:href><D:propstat><D:prop><D:displayname>{name}</D:displayname><D:resourcetype>{kind}</D:resourcetype><D:getcontentlength>{size}</D:getcontentlength><D:getlastmodified>{modified}</D:getlastmodified><D:creationdate>{created}</D:creationdate><D:getetag>"{version}"</D:getetag><D:supportedlock>{lock}</D:supportedlock><D:lockdiscovery/></D:prop><D:status>HTTP/1.1 200 OK</D:status></D:propstat></D:response>"#));
    }
    xml.push_str("</D:multistatus>");
    xml
}

struct Body {
    remain: u64,
    chunked: bool,
    delimiter: bool,
}
impl Body {
    fn new(h: &Headers) -> Result<Self> {
        let chunked = h.contains_key("transfer-encoding");
        if chunked {
            ensure!(
                !h.contains_key("content-length")
                    && h["transfer-encoding"].eq_ignore_ascii_case("chunked")
            );
        }
        Ok(Self {
            remain: h
                .get("content-length")
                .map(|v| v.parse::<u64>())
                .transpose()?
                .unwrap_or(0),
            chunked,
            delimiter: false,
        })
    }
    async fn block(&mut self, r: &mut Reader) -> Result<Vec<u8>> {
        let mut out = vec![0; BLOCK];
        let mut size = 0;
        while size < BLOCK {
            if self.remain == 0 && self.chunked {
                if self.delimiter {
                    ensure!(line(r).await?.is_empty());
                }
                self.remain = u64::from_str_radix(line(r).await?.split(';').next().unwrap(), 16)?;
                if self.remain == 0 {
                    self.chunked = false;
                    ensure!(line(r).await?.is_empty());
                }
                self.delimiter = true;
            }
            if self.remain == 0 {
                break;
            }
            let n = (BLOCK - size).min(self.remain as usize);
            r.read_exact(&mut out[size..size + n]).await?;
            self.remain -= n as u64;
            size += n;
        }
        out.truncate(size);
        Ok(out)
    }
}
fn range(raw: &str, len: u64) -> Option<(u64, u64)> {
    let (a, b) = raw.strip_prefix("bytes=")?.split_once('-')?;
    let first = if a.is_empty() {
        len.saturating_sub(b.parse().ok()?)
    } else {
        a.parse().ok()?
    };
    let end = if b.is_empty() || a.is_empty() {
        len
    } else {
        len.min(b.parse::<u64>().ok()?.saturating_add(1))
    };
    (first < end).then_some((first, end))
}
async fn put(state: &State, path: &Path, r: &mut Reader, mut body: Body, id: &str) -> Result<u16> {
    let mut offset = 0;
    loop {
        let data = timeout(Duration::from_secs(60), body.block(r)).await??;
        let finish = body.remain == 0 && !body.chunked;
        let (status, _) = state
            .rpc(
                path,
                Op::Write {
                    id: id.into(),
                    offset,
                    finish,
                },
                &data,
            )
            .await?;
        if finish || status != 200 {
            return Ok(status);
        }
        offset += data.len() as u64;
    }
}
async fn handle(socket: TcpStream, state: Arc<State>) -> Result<()> {
    let (read, mut w) = socket.into_split();
    let mut r = BufReader::new(read);
    let (method, target, h) = timeout(Duration::from_secs(8), headers(&mut r)).await??;
    #[cfg(test)]
    if std::env::var_os("SRA_TEST_MOUNT").is_some() {
        eprintln!("DAV {method} {:?} {:?}", state.parse(&target), h.keys());
    }
    if h.get("host") != Some(&state.authority) || h.contains_key("origin") {
        return empty(&mut w, 403).await;
    }
    if method == "OPTIONS" {
        return head(&mut w,200,0,"DAV: 1, 2\r\nAllow: OPTIONS, PROPFIND, HEAD, GET, PUT, DELETE, MKCOL, MOVE, LOCK, UNLOCK\r\nMS-Author-Via: DAV\r\n").await;
    }
    let Some(path) = state.parse(&target) else {
        return empty(&mut w, 404).await;
    };
    let mut body = Body::new(&h)?;
    if h.get("expect")
        .is_some_and(|v| v.eq_ignore_ascii_case("100-continue"))
    {
        w.write_all(b"HTTP/1.1 100 Continue\r\n\r\n").await?;
    }
    if method != "PUT" {
        timeout(Duration::from_secs(10), body.block(&mut r)).await??;
        ensure!(body.remain == 0 && !body.chunked);
    }
    if matches!(
        method.as_str(),
        "PUT" | "MKCOL" | "DELETE" | "MOVE" | "LOCK" | "UNLOCK"
    ) && !state.authorized_lock(&path, &h)
    {
        return empty(&mut w, 423).await;
    }
    match method.as_str() {
        "PROPFIND" => {
            let (code, rows) = state
                .info(&path, h.get("depth").is_none_or(|v| v != "0"))
                .await?;
            if code != 200 {
                return empty(&mut w, code).await;
            }
            xml(&mut w, 207, "", properties(&state, &path, &rows)).await
        }
        "HEAD" | "GET" => {
            let (code, rows) = state.info(&path, false).await?;
            let Some(e) = rows.first() else {
                return empty(&mut w, code).await;
            };
            if e.dir && method == "GET" {
                return empty(&mut w, 405).await;
            }
            let mut fields = format!(
                "ETag: \"{}\"\r\nLast-Modified: {}\r\nAccept-Ranges: bytes\r\nContent-Type: application/octet-stream\r\n",
                e.version,
                date(e.modified, false)
            );
            let (mut offset, end, status) = if let Some(raw) = h.get("range")
                && h.get("if-range")
                    .is_none_or(|v| v.trim_matches('"') == e.version)
            {
                let Some((start, end)) = range(raw, e.size) else {
                    return head(
                        &mut w,
                        416,
                        0,
                        &format!("Content-Range: bytes */{}\r\n", e.size),
                    )
                    .await;
                };
                fields += &format!("Content-Range: bytes {start}-{}/{}\r\n", end - 1, e.size);
                (start, end, 206)
            } else {
                (0, e.size, 200)
            };
            head(&mut w, status, end - offset, &fields).await?;
            if method == "HEAD" {
                return Ok(());
            }
            while offset < end {
                let length = BLOCK.min((end - offset) as usize);
                let (code, bytes) = state
                    .rpc(
                        &path,
                        Op::Read {
                            offset,
                            length,
                            version: e.version.clone(),
                        },
                        &[],
                    )
                    .await?;
                ensure!(code == 200 && bytes.len() == length);
                timeout(Duration::from_secs(30), w.write_all(&bytes)).await??;
                offset += length as u64;
            }
            Ok(())
        }
        "PUT" => {
            if !h.contains_key("content-length") && !body.chunked {
                return empty(&mut w, 400).await;
            }
            if h.contains_key("content-range") {
                return empty(&mut w, 400).await;
            }
            if h.contains_key("if-match") || h.contains_key("if-none-match") {
                let (_, rows) = state.info(&path, false).await?;
                if (h.get("if-none-match").is_some_and(|v| v == "*") && !rows.is_empty())
                    || h.get("if-match").is_some_and(|v| {
                        rows.first()
                            .is_none_or(|e| v != "*" && v.trim_matches('"') != e.version)
                    })
                {
                    return empty(&mut w, 412).await;
                }
            }
            let id = drive::nonce();
            let result = put(&state, &path, &mut r, body, &id).await;
            if !matches!(result, Ok(201 | 204)) {
                let _ = timeout(Duration::from_secs(2), state.rpc(&path, Op::Abort(id), &[])).await;
            }
            empty(&mut w, result.unwrap_or(503)).await
        }
        "MOVE" | "MKCOL" | "DELETE" => {
            let op = match method.as_str() {
                "MOVE" => {
                    let Some(to) = h.get("destination").and_then(|s| state.parse(s)) else {
                        return empty(&mut w, 403).await;
                    };
                    if !state.authorized_lock(&to, &h) {
                        return empty(&mut w, 423).await;
                    }
                    Op::Move {
                        to,
                        overwrite: h.get("overwrite").is_none_or(|v| v != "F"),
                    }
                }
                "MKCOL" => Op::Mkdir,
                _ => Op::Remove,
            };
            let (status, _) = state.rpc(&path, op, &[]).await?;
            empty(&mut w, status).await
        }
        "LOCK" => {
            let (status, rows) = state.info(&path, false).await?;
            if status == 404 {
                let (status, _) = state
                    .rpc(
                        &path,
                        Op::Write {
                            id: drive::nonce(),
                            offset: 0,
                            finish: true,
                        },
                        &[],
                    )
                    .await?;
                if status != 201 {
                    return empty(&mut w, status).await;
                }
            } else if rows.first().is_none_or(|e| !e.writable) {
                return empty(&mut w, 403).await;
            }
            let token = {
                let mut locks = state.locks.lock().unwrap();
                ensure!(locks.len() < 1024);
                let ticket = locks.entry(path).or_insert_with(|| {
                    let u = drive::nonce();
                    (
                        format!(
                            "opaquelocktoken:{}-{}-{}-{}-{}",
                            &u[..8],
                            &u[8..12],
                            &u[12..16],
                            &u[16..20],
                            &u[20..]
                        ),
                        Instant::now(),
                    )
                });
                ticket.1 = Instant::now() + Duration::from_secs(600);
                ticket.0.clone()
            };
            xml(&mut w,if status==404{201}else{200},&format!("Lock-Token: <{token}>\r\n"),
                format!(r#"<?xml version="1.0"?><D:prop xmlns:D="DAV:"><D:lockdiscovery><D:activelock><D:lockscope><D:exclusive/></D:lockscope><D:locktype><D:write/></D:locktype><D:depth>0</D:depth><D:timeout>Second-600</D:timeout><D:locktoken><D:href>{token}</D:href></D:locktoken></D:activelock></D:lockdiscovery></D:prop>"#)).await
        }
        "UNLOCK" => {
            state.locks.lock().unwrap().remove(&path);
            empty(&mut w, 204).await
        }
        _ => empty(&mut w, 405).await,
    }
}
