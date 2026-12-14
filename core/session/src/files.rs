use std::collections::BTreeMap;
use std::fs::{self, File, OpenOptions};
use std::io::Write;
use std::path::{Path, PathBuf};

use anyhow::{Context, Result, bail, ensure};
use sra_platform_api::{FileAction, IncomingFile};
use sra_protocol::{AppId, FileTransfer, SessionId};

pub const MAX_FILE_SIZE: u64 = 64 * 1024 * 1024;
pub const MAX_FILE_CHUNK: usize = 512 * 1024;
pub const MAX_CONCURRENT_TRANSFERS: usize = 4;
pub const MAX_FILENAME_BYTES: usize = 255;

pub fn sanitize_filename(raw: &str) -> Result<String> {
    ensure!(!raw.is_empty(), "empty filename");
    ensure!(raw.len() <= MAX_FILENAME_BYTES, "filename too long");
    ensure!(raw != "." && raw != "..", "invalid filename");
    ensure!(!raw.chars().all(|c| c.is_whitespace()), "blank filename");
    ensure!(
        !raw.contains('/')
            && !raw.contains('\\')
            && !raw.contains('\0')
            && !raw.chars().any(|c| c.is_control()),
        "filename contains disallowed characters"
    );
    Ok(raw.to_string())
}

struct PendingTransfer {
    name: String,
    dir: PathBuf,
    path: PathBuf,
    file: File,
    written: u64,
    total_size: u64,
    app: AppId,
    window: Option<u64>,
    drop_x: Option<f64>,
    drop_y: Option<f64>,
    action: FileAction,
}

impl PendingTransfer {
    fn cleanup(self) {
        drop(self.file);
        let _ = fs::remove_file(&self.path);
        let _ = fs::remove_dir(&self.dir);
    }
}

pub(crate) struct FileStaging {
    root: PathBuf,
    in_progress: BTreeMap<u64, PendingTransfer>,
}

impl FileStaging {
    pub(crate) fn new(session: &SessionId) -> Self {
        let hex: String = session
            .value
            .iter()
            .take(16)
            .map(|b| format!("{b:02x}"))
            .collect();
        let dir_name = if hex.is_empty() {
            "session".to_string()
        } else {
            hex
        };
        let root = std::env::temp_dir()
            .join("sra-file-transfers")
            .join(dir_name);
        Self {
            root,
            in_progress: BTreeMap::new(),
        }
    }

    pub(crate) fn accept_chunk(
        &mut self,
        chunk: &FileTransfer,
        resolved_app: AppId,
        action: FileAction,
    ) -> Result<Option<IncomingFile>> {
        let transfer_id = chunk.transfer_id;
        ensure!(transfer_id != 0, "missing transfer_id");
        ensure!(chunk.total_size <= MAX_FILE_SIZE, "file_too_large");
        ensure!(chunk.data.len() <= MAX_FILE_CHUNK, "chunk_too_large");

        if !self.in_progress.contains_key(&transfer_id) {
            ensure!(chunk.offset == 0, "unexpected_chunk_offset");
            ensure!(
                self.in_progress.len() < MAX_CONCURRENT_TRANSFERS,
                "too_many_transfers"
            );
            let name = sanitize_filename(&chunk.name).context("invalid_filename")?;
            let drop_x = validate_coord(chunk.drop_x)?;
            let drop_y = validate_coord(chunk.drop_y)?;
            let dir = self.root.join(transfer_id.to_string());
            create_private_dir(&self.root)?;
            create_private_dir_exclusive(&dir).context("duplicate_transfer_id")?;
            let path = dir.join(&name);
            let file = OpenOptions::new()
                .write(true)
                .create_new(true)
                .open(&path)
                .context("staging_create_failed")?;
            self.in_progress.insert(
                transfer_id,
                PendingTransfer {
                    name,
                    dir,
                    path,
                    file,
                    written: 0,
                    total_size: chunk.total_size,
                    app: resolved_app,
                    window: chunk.window.map(|id| id.value),
                    drop_x,
                    drop_y,
                    action,
                },
            );
        }

        let result = (|| -> Result<bool> {
            let pending = self
                .in_progress
                .get_mut(&transfer_id)
                .context("transfer missing")?;
            ensure!(chunk.offset == pending.written, "unexpected_chunk_offset");
            ensure!(
                chunk.total_size == pending.total_size,
                "total_size_mismatch"
            );
            let next_written = pending
                .written
                .checked_add(chunk.data.len() as u64)
                .context("file_too_large")?;
            ensure!(next_written <= pending.total_size, "file_size_exceeded");
            if !chunk.data.is_empty() {
                pending.file.write_all(&chunk.data)?;
                pending.written = next_written;
            }
            if chunk.complete {
                ensure!(pending.written == pending.total_size, "incomplete_file");
                pending.file.flush()?;
                Ok(true)
            } else {
                Ok(false)
            }
        })();

        match result {
            Ok(true) => {
                let pending = self.in_progress.remove(&transfer_id).unwrap();
                let path = pending.path.to_string_lossy().into_owned();
                drop(pending.file);
                Ok(Some(IncomingFile {
                    transfer_id,
                    name: pending.name,
                    path,
                    app: pending.app,
                    window: pending.window,
                    drop_x: pending.drop_x,
                    drop_y: pending.drop_y,
                    action: pending.action,
                }))
            }
            Ok(false) => Ok(None),
            Err(error) => {
                if let Some(pending) = self.in_progress.remove(&transfer_id) {
                    pending.cleanup();
                }
                Err(error)
            }
        }
    }

    pub(crate) fn in_progress_app(&self, transfer_id: u64) -> Option<&AppId> {
        self.in_progress.get(&transfer_id).map(|p| &p.app)
    }

    pub(crate) fn abort(&mut self, transfer_id: u64) {
        if let Some(pending) = self.in_progress.remove(&transfer_id) {
            pending.cleanup();
        }
    }

    pub(crate) fn remove_completed(&self, path: &str) {
        let path = Path::new(path);
        let _ = fs::remove_file(path);
        if let Some(parent) = path.parent()
            && parent.starts_with(&self.root)
            && parent != self.root
        {
            let _ = fs::remove_dir(parent);
        }
        let _ = fs::remove_dir(&self.root);
    }
}

impl Drop for FileStaging {
    fn drop(&mut self) {
        for (_, pending) in std::mem::take(&mut self.in_progress) {
            pending.cleanup();
        }
        let _ = fs::remove_dir(&self.root);
    }
}

fn validate_coord(value: Option<f64>) -> Result<Option<f64>> {
    match value {
        None => Ok(None),
        Some(v) if v.is_finite() && (0.0..=1.0).contains(&v) => Ok(Some(v)),
        Some(_) => bail!("invalid_drop_coordinates"),
    }
}

fn create_private_dir(path: &Path) -> Result<()> {
    fs::create_dir_all(path)?;
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        fs::set_permissions(path, fs::Permissions::from_mode(0o700))?;
    }
    Ok(())
}

fn create_private_dir_exclusive(path: &Path) -> Result<()> {
    fs::create_dir(path)?;
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        fs::set_permissions(path, fs::Permissions::from_mode(0o700))?;
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn sanitize_filename_rejects_traversal_and_control_chars() {
        assert_eq!(sanitize_filename("report.pdf").unwrap(), "report.pdf");
        assert_eq!(
            sanitize_filename("My Notes 2026.md").unwrap(),
            "My Notes 2026.md"
        );
        assert!(sanitize_filename("").is_err());
        assert!(sanitize_filename("   ").is_err());
        assert!(sanitize_filename(".").is_err());
        assert!(sanitize_filename("..").is_err());
        assert!(sanitize_filename("../secret.txt").is_err());
        assert!(sanitize_filename("a/b.txt").is_err());
        assert!(sanitize_filename("a\\b.txt").is_err());
        assert!(sanitize_filename("bad\0name.txt").is_err());
        assert!(sanitize_filename("bad\nname.txt").is_err());
        assert!(sanitize_filename(&"a".repeat(MAX_FILENAME_BYTES + 1)).is_err());
    }

    #[test]
    fn staging_reassembles_chunks_and_cleans_up_on_error() -> Result<()> {
        let session = SessionId {
            value: sra_security::random::<32>().to_vec(),
        };
        let mut staging = FileStaging::new(&session);
        let app = AppId {
            value: "editor".into(),
        };
        let first = FileTransfer {
            name: "hello.txt".into(),
            offset: 0,
            data: b"hello ".to_vec(),
            complete: false,
            transfer_id: 1,
            total_size: 11,
            app: Some(app.clone()),
            window: None,
            drop_x: None,
            drop_y: None,
            action: sra_protocol::FileTransferAction::OpenWithApp as i32,
        };
        assert!(
            staging
                .accept_chunk(&first, app.clone(), FileAction::OpenWithApp)?
                .is_none()
        );
        let second = FileTransfer {
            offset: 6,
            data: b"world".to_vec(),
            complete: true,
            ..first.clone()
        };
        let incoming = staging
            .accept_chunk(&second, app.clone(), FileAction::OpenWithApp)?
            .expect("completed transfer");
        assert_eq!(incoming.name, "hello.txt");
        assert_eq!(fs::read(&incoming.path)?, b"hello world");
        let _ = fs::remove_file(&incoming.path);

        let bad_first = FileTransfer {
            name: "broken.txt".into(),
            offset: 0,
            data: b"abc".to_vec(),
            complete: false,
            transfer_id: 2,
            total_size: 10,
            app: Some(app.clone()),
            window: None,
            drop_x: None,
            drop_y: None,
            action: sra_protocol::FileTransferAction::OpenWithApp as i32,
        };
        assert!(
            staging
                .accept_chunk(&bad_first, app.clone(), FileAction::OpenWithApp)?
                .is_none()
        );
        let bad_second = FileTransfer {
            offset: 99,
            data: b"x".to_vec(),
            complete: true,
            ..bad_first
        };
        assert!(
            staging
                .accept_chunk(&bad_second, app, FileAction::OpenWithApp)
                .is_err()
        );
        assert!(!staging.root.join("2").join("broken.txt").exists());
        let _ = fs::remove_dir_all(&staging.root);
        Ok(())
    }
}
