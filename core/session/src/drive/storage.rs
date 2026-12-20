use super::*;
use std::{
    ffi::{CStr, CString},
    fs::{File, OpenOptions},
    io,
    os::unix::{
        fs::{FileExt, MetadataExt, OpenOptionsExt},
        io::{AsRawFd, FromRawFd},
    },
    sync::atomic::{AtomicBool, Ordering},
};

#[derive(Deserialize)]
struct Folder {
    name: String,
    path: String,
    writable: bool,
}
struct Root {
    dir: File,
    writable: bool,
}
struct Upload {
    parent: File,
    temp: CString,
    file: File,
    path: Vec<String>,
    offset: u64,
    updated: Instant,
    original: Option<String>,
}
impl Drop for Upload {
    fn drop(&mut self) {
        unsafe {
            libc::unlinkat(self.parent.as_raw_fd(), self.temp.as_ptr(), 0);
        }
    }
}
#[derive(Default)]
struct Writes {
    pending: BTreeMap<String, Upload>,
    completed: BTreeMap<String, Instant>,
}
pub(super) struct Grant {
    pub(super) tag: [u8; 16],
    roots: BTreeMap<String, Root>,
    live: AtomicBool,
    writes: Mutex<Writes>,
}
type Reply = io::Result<(u16, Vec<u8>)>;
fn denied() -> io::Error {
    io::ErrorKind::PermissionDenied.into()
}
fn valid(s: &str) -> bool {
    !s.is_empty()
        && s.len() <= 255
        && !s.starts_with('.')
        && !s.contains(['/', '\\', ':'])
        && !s.chars().any(char::is_control)
}
fn name(s: &str) -> io::Result<CString> {
    if !valid(s) {
        return Err(denied());
    }
    CString::new(s).map_err(|_| denied())
}
fn checked(result: i32) -> io::Result<i32> {
    if result < 0 {
        Err(io::Error::last_os_error())
    } else {
        Ok(result)
    }
}
// Resolve each component relative to a pinned directory descriptor. Never
// follow a symlink or serve devices, pipes, sockets or hard-linked files.
fn child(parent: &File, s: &str, dir: bool) -> io::Result<File> {
    let n = name(s)?;
    let flags = libc::O_RDONLY
        | libc::O_NOFOLLOW
        | libc::O_CLOEXEC
        | libc::O_NONBLOCK
        | if dir { libc::O_DIRECTORY } else { 0 };
    let fd = checked(unsafe { libc::openat(parent.as_raw_fd(), n.as_ptr(), flags) })?;
    let f = unsafe { File::from_raw_fd(fd) };
    let m = f.metadata()?;
    if m.dev() != parent.metadata()?.dev() || !(m.is_dir() || (m.is_file() && m.nlink() == 1)) {
        return Err(denied());
    }
    Ok(f)
}
fn entry(f: &File, s: &str, writable: bool) -> io::Result<Entry> {
    let m = f.metadata()?;
    Ok(Entry {
        name: s.into(),
        dir: m.is_dir(),
        size: if m.is_dir() { 0 } else { m.len() },
        modified: m.mtime(),
        version: format!(
            "{:x}-{:x}-{:x}-{:x}-{:x}",
            m.ino(),
            m.len(),
            m.mtime(),
            m.mtime_nsec(),
            m.ctime_nsec()
        ),
        writable,
    })
}
fn existing(parent: &File, s: &str) -> io::Result<Option<Entry>> {
    match child(parent, s, false) {
        Ok(f) => Ok(Some(entry(&f, s, false)?)),
        Err(e) if e.kind() == io::ErrorKind::NotFound => Ok(None),
        Err(e) => Err(e),
    }
}
fn parent(root: &Root, p: &[String]) -> io::Result<File> {
    if p.len() < 2 {
        return Err(denied());
    }
    let mut f = root.dir.try_clone()?;
    for part in &p[1..p.len() - 1] {
        f = child(&f, part, true)?;
    }
    Ok(f)
}
fn list(f: &File, writable: bool, out: &mut Vec<Entry>) -> io::Result<()> {
    // Open a new file description so concurrent PROPFINDs do not share a cursor.
    let fd = checked(unsafe {
        libc::openat(
            f.as_raw_fd(),
            c".".as_ptr(),
            libc::O_DIRECTORY | libc::O_RDONLY | libc::O_CLOEXEC,
        )
    })?;
    let dir = unsafe { libc::fdopendir(fd) };
    if dir.is_null() {
        unsafe { libc::close(fd) };
        return Err(io::Error::last_os_error());
    }
    loop {
        let d = unsafe { libc::readdir(dir) };
        if d.is_null() {
            break;
        }
        let Ok(s) = unsafe { CStr::from_ptr((*d).d_name.as_ptr()) }.to_str() else {
            continue;
        };
        if let Ok(file) = child(f, s, false)
            && let Ok(item) = entry(&file, s, writable)
        {
            out.push(item);
        }
        if out.len() > 8193 {
            break;
        }
    }
    unsafe { libc::closedir(dir) };
    Ok(())
}
fn info(entries: Vec<Entry>) -> Reply {
    if entries.len() > 8193 {
        return Ok((507, vec![]));
    }
    let bytes = serde_json::to_vec(&entries)?;
    if bytes.len() > MAX_LIST {
        return Ok((507, vec![]));
    }
    Ok((200, bytes))
}
impl Grant {
    pub(super) fn open(json: &str) -> Result<Option<Self>> {
        let folders: Vec<Folder> = serde_json::from_str(json)?;
        ensure!(folders.len() <= 16);
        if folders.is_empty() {
            return Ok(None);
        }
        let mut roots = BTreeMap::new();
        for folder in folders {
            ensure!(valid(&folder.name));
            let path = std::path::Path::new(&folder.path);
            ensure!(path.is_absolute() && path.parent().is_some() && path.canonicalize()? == path);
            let dir = OpenOptions::new()
                .read(true)
                .custom_flags(libc::O_DIRECTORY | libc::O_NOFOLLOW)
                .open(path)?;
            ensure!(
                roots
                    .insert(
                        folder.name,
                        Root {
                            dir,
                            writable: folder.writable
                        }
                    )
                    .is_none()
            );
        }
        Ok(Some(Self {
            tag: rand::random(),
            roots,
            live: AtomicBool::new(true),
            writes: Mutex::default(),
        }))
    }
    pub(super) fn active(&self) -> bool {
        self.live.load(Ordering::Acquire)
    }
    pub(super) fn revoke(&self) {
        self.live.store(false, Ordering::Release);
    }
    pub(super) fn cleanup(&self) {
        if let Ok(mut w) = self.writes.try_lock() {
            w.pending
                .retain(|_, u| u.updated.elapsed() < Duration::from_secs(90));
            w.completed
                .retain(|_, t| t.elapsed() < Duration::from_secs(90));
        }
    }
    pub(super) fn handle(&self, r: Request, data: Vec<u8>) -> (u16, Vec<u8>) {
        self.execute(r, data).unwrap_or_else(|e| {
            (
                match e.kind() {
                    io::ErrorKind::NotFound => 404,
                    io::ErrorKind::AlreadyExists | io::ErrorKind::DirectoryNotEmpty => 409,
                    io::ErrorKind::StorageFull => 507,
                    _ => 403,
                },
                vec![],
            )
        })
    }
    fn execute(&self, r: Request, data: Vec<u8>) -> Reply {
        let p = &r.path;
        if !self.active() || p.len() > 64 || !p.iter().all(|s| valid(s)) {
            return Err(denied());
        }
        if p.is_empty() {
            let Op::Info(deep) = r.op else {
                return Err(denied());
            };
            let mut rows = vec![Entry {
                name: "SRA".into(),
                dir: true,
                size: 0,
                modified: 0,
                version: hex::encode(self.tag),
                writable: false,
            }];
            if deep {
                for (key, root) in &self.roots {
                    rows.push(entry(&root.dir, key, root.writable)?);
                }
            }
            return info(rows);
        }
        let root = self.roots.get(&p[0]).ok_or_else(denied)?;
        let last = p.last().unwrap();
        if matches!(r.op, Op::Info(_) | Op::Read { .. }) {
            let f = if p.len() == 1 {
                root.dir.try_clone()?
            } else {
                child(&parent(root, p)?, last, false)?
            };
            let e = entry(&f, last, root.writable)?;
            if let Op::Read {
                offset,
                length,
                version,
            } = r.op
            {
                if e.dir || version != e.version || offset > e.size || length > BLOCK {
                    return Ok((412, vec![]));
                }
                let mut bytes = vec![0; length.min((e.size - offset) as usize)];
                f.read_exact_at(&mut bytes, offset)?;
                if entry(&f, last, false)?.version != version {
                    return Ok((412, vec![]));
                }
                return Ok((200, bytes));
            }
            let deep = matches!(r.op, Op::Info(true)) && e.dir;
            let mut rows = vec![e];
            if deep {
                list(&f, root.writable, &mut rows)?;
            }
            return info(rows);
        }
        if !root.writable || p.len() < 2 {
            return Err(denied());
        }
        let mut writes = self.writes.lock().unwrap();
        if !self.active() {
            return Err(denied());
        }
        let n = name(last)?;
        let parent_dir = parent(root, p)?;
        let fd = parent_dir.as_raw_fd();
        match r.op {
            Op::Mkdir => {
                checked(unsafe { libc::mkdirat(fd, n.as_ptr(), 0o700) })?;
                Ok((201, vec![]))
            }
            Op::Remove => {
                let file = child(&parent_dir, last, false)?;
                let flags = if file.metadata()?.is_dir() {
                    libc::AT_REMOVEDIR
                } else {
                    0
                };
                checked(unsafe { libc::unlinkat(fd, n.as_ptr(), flags) })?;
                Ok((204, vec![]))
            }
            Op::Move { to, overwrite } => {
                if to.len() > 64 || to.first() != p.first() {
                    return Err(denied());
                }
                let dest = parent(root, &to)?;
                let target = to.last().unwrap();
                let dst = name(target)?;
                child(&parent_dir, last, false)?;
                let exists = existing(&dest, target)?.is_some();
                if exists && !overwrite {
                    return Ok((412, vec![]));
                }
                checked(unsafe { libc::renameat(fd, n.as_ptr(), dest.as_raw_fd(), dst.as_ptr()) })?;
                Ok((if exists { 204 } else { 201 }, vec![]))
            }
            Op::Abort(id) => {
                writes.pending.remove(&id);
                Ok((204, vec![]))
            }
            Op::Write { id, offset, finish } => {
                if id.len() != 32 || data.len() > BLOCK || offset > 1 << 40 {
                    return Err(denied());
                }
                if writes.completed.contains_key(&id) {
                    return Ok((204, vec![]));
                }
                if !writes.pending.contains_key(&id) {
                    if offset != 0 || writes.pending.len() >= 4 || writes.completed.len() >= 8192 {
                        return Ok((409, vec![]));
                    }
                    let old = existing(&parent_dir, last)?;
                    if old.as_ref().is_some_and(|e| e.dir) {
                        return Err(denied());
                    }
                    let temp = CString::new(format!(".sra-{}.part", nonce())).unwrap();
                    let raw = checked(unsafe {
                        libc::openat(
                            fd,
                            temp.as_ptr(),
                            libc::O_RDWR
                                | libc::O_CREAT
                                | libc::O_EXCL
                                | libc::O_NOFOLLOW
                                | libc::O_CLOEXEC,
                            0o600 as libc::c_uint,
                        )
                    })?;
                    let file = unsafe { File::from_raw_fd(raw) };
                    writes.pending.insert(
                        id.clone(),
                        Upload {
                            temp,
                            file,
                            parent: parent_dir.try_clone()?,
                            path: p.clone(),
                            offset: 0,
                            updated: Instant::now(),
                            original: old.map(|e| e.version),
                        },
                    );
                }
                let u = writes.pending.get_mut(&id).unwrap();
                if u.path != *p || u.parent.metadata()?.ino() != parent_dir.metadata()?.ino() {
                    return Err(denied());
                }
                if offset != u.offset {
                    if !finish && offset + data.len() as u64 == u.offset {
                        let mut bytes = vec![0; data.len()];
                        u.file.read_exact_at(&mut bytes, offset)?;
                        if bytes == data {
                            return Ok((200, vec![]));
                        }
                    }
                    return Ok((409, vec![]));
                }
                u.file.write_all_at(&data, offset)?;
                u.offset += data.len() as u64;
                u.updated = Instant::now();
                if !finish {
                    return Ok((200, vec![]));
                }
                u.file.sync_all()?;
                if existing(&parent_dir, last)?.map(|e| e.version) != u.original || !self.active() {
                    return Ok((412, vec![]));
                }
                let replaced = u.original.is_some();
                checked(unsafe { libc::renameat(fd, u.temp.as_ptr(), fd, n.as_ptr()) })?;
                writes.pending.remove(&id);
                writes.completed.insert(id, Instant::now());
                Ok((if replaced { 204 } else { 201 }, vec![]))
            }
            _ => Err(denied()),
        }
    }
}
