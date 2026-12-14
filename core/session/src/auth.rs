use anyhow::{Context, Result, ensure};
use sra_protocol::{Body, DeviceId, DevicePair};
use sra_security::{Identity, Nonce, device_id, proof, random, sas, verify};

use crate::{Approval, ApprovalRequest, NotPaired, PAIRING_TIMEOUT, PRE_AUTH_TIMEOUT, Trust};

pub(crate) async fn authenticate(
    stream: &mut sra_transport::Stream,
    identity: &Identity,
    trust: &Trust,
    expected_host: Option<sra_security::DeviceId>,
    connection: &quinn::Connection,
    approve: Option<Approval>,
    epoch: u64,
) -> Result<(sra_security::DeviceId, bool)> {
    let is_host = expected_host.is_none();
    let binding = &sra_transport::binding(connection)?;
    let known_only = approve.is_none();
    let nonce: Nonce = random();
    let key = identity.public_key();
    let (peer_key, peer_nonce, peer_id, attempt, both_trusted) =
        tokio::time::timeout(PRE_AUTH_TIMEOUT, async {
            let commitment = sra_security::commitment(binding, &key, &nonce, is_host);
            stream
                .tx
                .send(Body::DevicePair(DevicePair {
                    commitment: commitment.to_vec(),
                    ..Default::default()
                }))
                .await?;
            let Body::DevicePair(peer_commit) = stream.rx.receive().await? else {
                anyhow::bail!("expected pairing commitment")
            };
            ensure!(
                peer_commit.commitment.len() == 32,
                "invalid pairing commitment"
            );

            stream
                .tx
                .send(Body::DevicePair(DevicePair {
                    device: Some(DeviceId {
                        value: identity.id().to_vec(),
                    }),
                    public_key: key.to_vec(),
                    nonce: nonce.to_vec(),
                    signature: identity.sign(&proof(binding, &nonce, is_host)).to_vec(),
                    ..Default::default()
                }))
                .await?;
            let Body::DevicePair(peer) = stream.rx.receive().await? else {
                anyhow::bail!("expected device identity")
            };
            let peer_key = peer
                .public_key
                .as_slice()
                .try_into()
                .context("invalid public key length")?;
            let peer_nonce = peer
                .nonce
                .as_slice()
                .try_into()
                .context("invalid nonce length")?;
            let peer_id = device_id(&peer_key);
            ensure!(
                peer.device.as_ref().is_some_and(|id| id.value == peer_id),
                "identity mismatch"
            );
            ensure!(
                expected_host.is_none_or(|expected| expected == peer_id),
                "wrong host identity"
            );
            ensure!(
                sra_security::commitment(binding, &peer_key, &peer_nonce, !is_host).as_slice()
                    == peer_commit.commitment,
                "pairing commitment mismatch"
            );
            verify(
                &peer_key,
                &proof(binding, &peer_nonce, !is_host),
                &peer.signature.as_slice().try_into()?,
            )?;
            ensure!(peer_id != identity.id(), "cannot connect to own identity");

            let (attempt, trusted) = trust.attempt(peer_key, epoch)?;
            stream
                .tx
                .send(Body::DevicePair(DevicePair {
                    known: Some(trusted),
                    known_only,
                    ..Default::default()
                }))
                .await?;
            let Body::DevicePair(state) = stream.rx.receive().await? else {
                anyhow::bail!("expected peer trust state")
            };
            let both_trusted = trusted && state.known.context("missing peer trust state")?;
            if !both_trusted && (known_only || state.known_only) {
                return Err(NotPaired.into());
            }
            Ok::<_, anyhow::Error>((peer_key, peer_nonce, peer_id, attempt, both_trusted))
        })
        .await
        .context("device identity exchange timed out")??;
    let (client, host) = if is_host {
        ((&peer_key, &peer_nonce), (&key, &nonce))
    } else {
        ((&key, &nonce), (&peer_key, &peer_nonce))
    };
    tokio::select! {
        biased;
        _ = attempt.invalidated() => Err(NotPaired.into()),
        error = connection.closed() => Err(error.into()),
        result = async {
            let approved = if both_trusted {
                true
            } else if let Some(approve) = approve {
                approve(ApprovalRequest {
                    peer: peer_id,
                    code: sas(binding, client, host),
                    attempt: attempt.clone(),
                })
                .await
            } else {
                return Err(NotPaired.into());
            };
            ensure!(attempt.is_current(), NotPaired);
            stream
                .tx
                .send(Body::DevicePair(DevicePair {
                    approved: Some(approved),
                    ..Default::default()
                }))
                .await?;
            ensure!(approved, "pairing was not approved");
            let approval_timeout = if both_trusted {
                PRE_AUTH_TIMEOUT
            } else {
                PAIRING_TIMEOUT
            };
            let Body::DevicePair(peer) =
                tokio::time::timeout(approval_timeout, stream.rx.receive()).await??
            else {
                anyhow::bail!("expected pairing approval")
            };
            ensure!(peer.approved == Some(true), "pairing was not approved");
            attempt.finish()?;
            Ok((peer_id, both_trusted))
        } => result,
    }
}
