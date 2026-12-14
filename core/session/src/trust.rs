use std::collections::HashMap;
use std::path::PathBuf;
use std::sync::{Arc, Mutex};

use anyhow::{Context, Result};
use sra_security::{Allowlist, DeviceId, device_id};
use tokio::sync::watch;

use crate::NotPaired;

#[derive(Clone)]
pub struct Trust(Arc<TrustStore>);

struct TrustStore {
    state: Mutex<TrustState>,
    changes: watch::Sender<()>,
    path: Option<PathBuf>,
}

#[derive(Default)]
struct TrustState {
    allowlist: Allowlist,
    epoch: u64,
    revoked_at: HashMap<DeviceId, u64>,
}

impl Default for Trust {
    fn default() -> Self {
        Self::new(Allowlist::default(), None)
    }
}

impl Trust {
    fn new(allowlist: Allowlist, path: Option<PathBuf>) -> Self {
        Self(Arc::new(TrustStore {
            state: Mutex::new(TrustState {
                allowlist,
                ..TrustState::default()
            }),
            changes: watch::Sender::new(()),
            path,
        }))
    }

    pub fn load(path: PathBuf) -> Result<Self> {
        Ok(Self::new(Allowlist::load(&path)?, Some(path)))
    }

    pub fn knows(&self, peer: &DeviceId) -> bool {
        self.0.state.lock().unwrap().allowlist.knows(peer)
    }

    pub fn revoke(&self, peer: &DeviceId) -> Result<()> {
        let mut state = self.0.state.lock().unwrap();
        let epoch = state
            .epoch
            .checked_add(1)
            .context("trust epoch exhausted")?;
        state.epoch = epoch;
        state.revoked_at.insert(*peer, epoch);
        state.allowlist.revoke(peer);
        self.0.changes.send_replace(());
        if let Some(path) = &self.0.path {
            state.allowlist.save(path)?;
        }
        Ok(())
    }

    pub(super) fn epoch(&self) -> u64 {
        self.0.state.lock().unwrap().epoch
    }

    pub(super) fn attempt(&self, key: [u8; 32], epoch: u64) -> Result<(PairingAttempt, bool)> {
        let attempt = PairingAttempt {
            trust: self.clone(),
            peer: device_id(&key),
            key,
            epoch,
        };
        let state = self.0.state.lock().unwrap();
        attempt.check(&state)?;
        Ok((attempt, state.allowlist.contains(&key)))
    }
}

#[derive(Clone)]
pub(super) struct PairingAttempt {
    trust: Trust,
    peer: DeviceId,
    key: [u8; 32],
    epoch: u64,
}

impl PairingAttempt {
    fn check(&self, state: &TrustState) -> Result<()> {
        if state
            .revoked_at
            .get(&self.peer)
            .is_some_and(|&epoch| epoch > self.epoch)
        {
            return Err(NotPaired.into());
        }
        Ok(())
    }

    pub(super) fn is_current(&self) -> bool {
        self.check(&self.trust.0.state.lock().unwrap()).is_ok()
    }

    pub(super) async fn invalidated(&self) {
        let mut changes = self.trust.0.changes.subscribe();
        while self.is_current() {
            if changes.changed().await.is_err() {
                return;
            }
        }
    }

    pub(super) fn finish(&self) -> Result<()> {
        let mut state = self.trust.0.state.lock().unwrap();
        self.check(&state)?;
        if !state.allowlist.contains(&self.key) {
            state.allowlist.approve(self.key);
            if let Some(path) = &self.trust.0.path
                && let Err(error) = state.allowlist.save(path)
            {
                state.allowlist.revoke(&self.peer);
                return Err(error.into());
            }
        }
        Ok(())
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use sra_security::Identity;

    #[tokio::test]
    async fn revoke_cancels_old_attempts_but_allows_a_new_pairing() -> Result<()> {
        let trust = Trust::default();
        let peer = Identity::generate();
        let other = Identity::generate();
        let epoch = trust.epoch();
        let (pending, _) = trust.attempt(peer.public_key(), epoch)?;
        let (approved, _) = trust.attempt(peer.public_key(), epoch)?;
        let (unrelated, _) = trust.attempt(other.public_key(), epoch)?;

        trust.revoke(&peer.id())?;
        assert!(!pending.is_current());
        assert!(approved.finish().unwrap_err().is::<NotPaired>());
        assert!(
            trust
                .attempt(peer.public_key(), epoch)
                .err()
                .unwrap()
                .is::<NotPaired>()
        );
        assert!(!trust.knows(&peer.id()));
        unrelated.finish()?;

        let (fresh, trusted) = trust.attempt(peer.public_key(), trust.epoch())?;
        assert!(!trusted);
        fresh.finish()?;
        assert!(trust.knows(&peer.id()));
        assert!(pending.finish().unwrap_err().is::<NotPaired>());
        Ok(())
    }
}
