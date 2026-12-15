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
    persistence: Persistence,
}

type SaveTrust = dyn Fn(&str) -> Result<()> + Send + Sync;

enum Persistence {
    Memory,
    File(PathBuf),
    Callback(Box<SaveTrust>),
}

impl Persistence {
    fn save(&self, list: &Allowlist) -> Result<()> {
        match self {
            Self::Memory => Ok(()),
            Self::File(path) => Ok(list.save(path)?),
            Self::Callback(save) => save(&list.encode()),
        }
    }
}

#[derive(Default)]
struct TrustState {
    allowlist: Allowlist,
    epoch: u64,
    revoked_at: HashMap<DeviceId, u64>,
}

impl Default for Trust {
    fn default() -> Self {
        Self::new(Allowlist::default(), Persistence::Memory)
    }
}

impl Trust {
    fn new(allowlist: Allowlist, persistence: Persistence) -> Self {
        Self(Arc::new(TrustStore {
            state: Mutex::new(TrustState {
                allowlist,
                ..TrustState::default()
            }),
            changes: watch::Sender::new(()),
            persistence,
        }))
    }

    pub fn load(path: PathBuf) -> Result<Self> {
        Ok(Self::new(Allowlist::load(&path)?, Persistence::File(path)))
    }

    pub fn with_persistence(
        peers: &str,
        save: impl Fn(&str) -> Result<()> + Send + Sync + 'static,
    ) -> Result<Self> {
        Ok(Self::new(
            Allowlist::decode(peers)?,
            Persistence::Callback(Box::new(save)),
        ))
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
        self.0.persistence.save(&state.allowlist)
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
            if let Err(error) = self.trust.0.persistence.save(&state.allowlist) {
                state.allowlist.revoke(&self.peer);
                return Err(error);
            }
        }
        Ok(())
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use sra_security::Identity;

    #[test]
    fn callback_saves_before_pairing_and_restores_only_persisted_peers() -> Result<()> {
        let saved = Arc::new(Mutex::new(String::new()));
        let snapshot = Arc::clone(&saved);
        let trust = Trust::with_persistence("", move |peers| {
            *snapshot.lock().unwrap() = peers.to_owned();
            Ok(())
        })?;
        let peer = Identity::generate();
        trust
            .attempt(peer.public_key(), trust.epoch())?
            .0
            .finish()?;
        let restored = Trust::with_persistence(&saved.lock().unwrap(), |_| Ok(()))?;
        assert!(restored.knows(&peer.id()));
        trust.revoke(&peer.id())?;
        assert!(saved.lock().unwrap().is_empty());

        let unavailable = Trust::with_persistence("", |_| anyhow::bail!("unavailable"))?;
        assert!(
            unavailable
                .attempt(peer.public_key(), unavailable.epoch())?
                .0
                .finish()
                .is_err()
        );
        assert!(!unavailable.knows(&peer.id()));
        Ok(())
    }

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
