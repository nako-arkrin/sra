use std::collections::{BTreeSet, HashMap};
use std::path::Path;

use ed25519_dalek::pkcs8::EncodePrivateKey;
use ed25519_dalek::{Signature, Signer, SigningKey, VerifyingKey};
use rand::{RngCore, rngs::OsRng};
use sha2::{Digest, Sha256};
use thiserror::Error;

pub type DeviceId = [u8; 32];
pub type Nonce = [u8; 32];

#[derive(Clone, Debug, PartialEq, Eq, serde::Serialize, serde::Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum AppAccessPolicy {
    Open,
    Selected(BTreeSet<String>),
}

impl AppAccessPolicy {
    pub fn allows(&self, id: &str) -> bool {
        match self {
            Self::Open => true,
            Self::Selected(apps) => apps.contains(id),
        }
    }
}

impl Default for AppAccessPolicy {
    fn default() -> Self {
        Self::Selected(BTreeSet::new())
    }
}

#[derive(Clone, Debug, Default, PartialEq, Eq, serde::Serialize, serde::Deserialize)]
#[serde(default)]
pub struct PeerPolicy {
    pub apps: AppAccessPolicy,
    pub allow_existing_windows: bool,
    pub clipboard: bool,
    pub files: bool,
}

pub fn random<const N: usize>() -> [u8; N] {
    let mut value = [0; N];
    OsRng.fill_bytes(&mut value);
    value
}

pub fn device_id(key: &[u8; 32]) -> DeviceId {
    Sha256::digest(key).into()
}

#[derive(Clone)]
pub struct Identity(SigningKey);

impl Identity {
    pub fn generate() -> Self {
        Self(SigningKey::generate(&mut OsRng))
    }

    pub fn from_seed(seed: &[u8; 32]) -> Self {
        Self(SigningKey::from_bytes(seed))
    }

    pub fn seed(&self) -> [u8; 32] {
        self.0.to_bytes()
    }

    pub fn public_key(&self) -> [u8; 32] {
        self.0.verifying_key().to_bytes()
    }

    pub fn id(&self) -> DeviceId {
        device_id(&self.public_key())
    }

    pub fn pkcs8(&self) -> Result<Vec<u8>, SecurityError> {
        self.0
            .to_pkcs8_der()
            .map(|key| key.as_bytes().to_vec())
            .map_err(|_| SecurityError::Key)
    }

    pub fn sign(&self, data: &[u8]) -> [u8; 64] {
        self.0.sign(data).to_bytes()
    }
}

#[derive(Debug, Error)]
pub enum SecurityError {
    #[error("invalid device key")]
    Key,
    #[error("invalid device signature")]
    Signature,
    #[error("unexpected or exhausted message sequence")]
    Sequence,
    #[error("invalid allowlist entry")]
    Allowlist,
    #[error(transparent)]
    Io(#[from] std::io::Error),
}

pub fn verify(key: &[u8; 32], data: &[u8], signature: &[u8; 64]) -> Result<(), SecurityError> {
    VerifyingKey::from_bytes(key)
        .map_err(|_| SecurityError::Key)?
        .verify_strict(data, &Signature::from_bytes(signature))
        .map_err(|_| SecurityError::Signature)
}

pub fn proof(binding: &[u8; 32], nonce: &Nonce, host: bool) -> Vec<u8> {
    [
        b"sra/v1/pair/proof".as_slice(),
        &[u8::from(host)],
        binding,
        nonce,
    ]
    .concat()
}

pub fn commitment(binding: &[u8; 32], key: &[u8; 32], nonce: &Nonce, host: bool) -> [u8; 32] {
    Sha256::digest(
        [
            b"sra/v1/pair/commitment".as_slice(),
            &[u8::from(host)],
            binding,
            key,
            nonce,
        ]
        .concat(),
    )
    .into()
}

pub fn sas(binding: &[u8; 32], client: (&[u8; 32], &Nonce), host: (&[u8; 32], &Nonce)) -> u32 {
    let digest = Sha256::digest(
        [
            b"sra/v1/pair/sas".as_slice(),
            binding,
            client.0,
            client.1,
            host.0,
            host.1,
        ]
        .concat(),
    );
    u32::from_be_bytes(digest[..4].try_into().unwrap()) % 1_000_000
}

#[derive(Clone, Copy)]
pub enum Direction {
    Inbound = 1,
    Outbound = 2,
}

const BOTH_DIRECTIONS: u8 = Direction::Inbound as u8 | Direction::Outbound as u8;

#[derive(Clone, Default)]
pub struct Allowlist {
    peers: HashMap<DeviceId, ([u8; 32], u8)>,
}

impl Allowlist {
    pub fn knows(&self, id: &DeviceId) -> bool {
        self.peers.contains_key(id)
    }

    pub fn approve(&mut self, public_key: [u8; 32]) {
        self.grant(public_key, BOTH_DIRECTIONS);
    }

    pub fn approve_for(&mut self, public_key: [u8; 32], direction: Direction) {
        self.grant(public_key, direction as u8);
    }

    fn grant(&mut self, public_key: [u8; 32], directions: u8) {
        self.peers
            .entry(device_id(&public_key))
            .or_insert((public_key, 0))
            .1 |= directions;
    }

    pub fn knows_for(&self, id: &DeviceId, direction: Direction) -> bool {
        self.peers
            .get(id)
            .is_some_and(|(_, allowed)| allowed & direction as u8 != 0)
    }

    pub fn contains(&self, public_key: &[u8; 32]) -> bool {
        self.peers
            .get(&device_id(public_key))
            .is_some_and(|(key, _)| key == public_key)
    }

    pub fn contains_for(&self, public_key: &[u8; 32], direction: Direction) -> bool {
        self.peers
            .get(&device_id(public_key))
            .is_some_and(|(key, allowed)| key == public_key && allowed & direction as u8 != 0)
    }

    pub fn revoke(&mut self, id: &DeviceId) -> bool {
        self.peers.remove(id).is_some()
    }

    pub fn load(path: &Path) -> Result<Self, SecurityError> {
        Self::load_with_migration(path).map(|(list, _)| list)
    }

    pub fn load_with_migration(path: &Path) -> Result<(Self, bool), SecurityError> {
        let text = match std::fs::read_to_string(path) {
            Ok(text) => text,
            Err(error) if error.kind() == std::io::ErrorKind::NotFound => {
                return Ok((Self::default(), false));
            }
            Err(error) => return Err(error.into()),
        };
        Self::decode_with_migration(&text)
    }

    pub fn decode(text: &str) -> Result<Self, SecurityError> {
        Self::decode_with_migration(text).map(|(list, _)| list)
    }

    pub fn decode_with_migration(text: &str) -> Result<(Self, bool), SecurityError> {
        let mut list = Self::default();
        let mut migrated = false;
        for line in text.lines() {
            let (line, directions) = if let Some(key) = line.strip_prefix("in:") {
                (key, Direction::Inbound as u8)
            } else if let Some(key) = line.strip_prefix("out:") {
                (key, Direction::Outbound as u8)
            } else {
                migrated = true;
                (line, Direction::Outbound as u8)
            };
            let mut key = [0; 32];
            hex::decode_to_slice(line, &mut key).map_err(|_| SecurityError::Allowlist)?;
            VerifyingKey::from_bytes(&key).map_err(|_| SecurityError::Allowlist)?;
            list.grant(key, directions);
        }
        Ok((list, migrated))
    }

    pub fn encode(&self) -> String {
        let mut entries: Vec<_> = self
            .peers
            .values()
            .flat_map(|(key, directions)| {
                [(Direction::Inbound, "in:"), (Direction::Outbound, "out:")]
                    .into_iter()
                    .filter(move |(direction, _)| directions & *direction as u8 != 0)
                    .map(move |(_, prefix)| format!("{prefix}{}", hex::encode(key)))
            })
            .collect();
        entries.sort_unstable();
        entries.into_iter().map(|entry| entry + "\n").collect()
    }

    pub fn save(&self, path: &Path) -> Result<(), SecurityError> {
        use std::io::Write;
        let temp = path.with_extension(format!("{}.tmp", hex::encode(random::<16>())));
        let mut file = std::fs::OpenOptions::new()
            .write(true)
            .create_new(true)
            .open(&temp)?;
        let result = (|| {
            file.write_all(self.encode().as_bytes())?;
            file.sync_all()?;
            std::fs::rename(&temp, path)
        })();
        if result.is_err() {
            let _ = std::fs::remove_file(temp);
        }
        result.map_err(Into::into)
    }
}

#[derive(Default)]
pub struct Sequence(u64);

impl Sequence {
    pub fn advance(&mut self) -> Result<u64, SecurityError> {
        self.0 = self.0.checked_add(1).ok_or(SecurityError::Sequence)?;
        Ok(self.0)
    }

    pub fn accept(&mut self, number: u64) -> Result<(), SecurityError> {
        if self.0.checked_add(1) != Some(number) {
            return Err(SecurityError::Sequence);
        }
        self.0 = number;
        Ok(())
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn identity_proof_is_bound_to_role_and_connection() {
        let identity = Identity::generate();
        let restored = Identity::from_seed(&identity.seed());
        assert_eq!(identity.id(), restored.id());
        let binding = random();
        let nonce = random();
        let transcript = proof(&binding, &nonce, true);
        let signature = identity.sign(&transcript);
        assert!(verify(&restored.public_key(), &transcript, &signature).is_ok());
        assert!(
            verify(
                &restored.public_key(),
                &proof(&binding, &nonce, false),
                &signature
            )
            .is_err()
        );
        assert!(
            verify(
                &restored.public_key(),
                &proof(&random(), &nonce, true),
                &signature
            )
            .is_err()
        );
    }

    #[test]
    fn replay_and_revocation() {
        let mut sequence = Sequence::default();
        assert!(sequence.accept(2).is_err());
        sequence.accept(1).unwrap();
        assert!(sequence.accept(1).is_err());
        let mut allowlist = Allowlist::default();
        let identity = Identity::generate();
        assert!(!allowlist.contains(&identity.public_key()));
        allowlist.approve(identity.public_key());
        assert!(allowlist.contains(&identity.public_key()));
        assert!(allowlist.revoke(&identity.id()));
        assert!(!allowlist.contains(&identity.public_key()));
    }
}
