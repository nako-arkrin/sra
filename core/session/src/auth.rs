use anyhow::{Context, Result, ensure};
use sra_protocol::{Body, DeviceId, DevicePair};
use sra_security::{Direction, Identity, Nonce, device_id, proof, random, sas, verify};

use crate::{
    Approval, ApprovalRequest, NotPaired, PAIRING_TIMEOUT, PRE_AUTH_TIMEOUT, PairingCode,
    PairingFailure, Trust,
};

pub(crate) enum Pairing {
    Host(Approval),
    Client {
        expected_host: sra_security::DeviceId,
        show_code: Option<PairingCode>,
    },
}

pub(crate) async fn authenticate(
    stream: &mut sra_transport::Stream,
    identity: &Identity,
    trust: &Trust,
    connection: &quinn::Connection,
    pairing: Pairing,
    epoch: u64,
) -> Result<(sra_security::DeviceId, bool)> {
    let is_host = matches!(pairing, Pairing::Host(_));
    let binding = &sra_transport::binding(connection)?;
    let known_only = matches!(
        pairing,
        Pairing::Client {
            show_code: None,
            ..
        }
    );
    let nonce: Nonce = random();
    let key = identity.public_key();
    let (peer_key, peer_nonce, peer_id, attempt, both_trusted, host_approval_only) =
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
                    protocol_version: sra_protocol::VERSION,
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
                !matches!(pairing, Pairing::Client { expected_host, .. } if expected_host != peer_id),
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
            // Reject an old endpoint before presenting a pairing prompt or
            // persisting trust. Version 1 hellos omit this field (zero).
            check_version(&peer)?;

            let direction = if is_host { Direction::Inbound } else { Direction::Outbound };
            let (attempt, trusted) = trust.attempt(peer_key, epoch, direction)?;
            stream
                .tx
                .send(Body::DevicePair(DevicePair {
                    known: Some(trusted),
                    known_only,
                    host_approval_only: true,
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
            if !both_trusted && !state.host_approval_only {
                return Err(PairingFailure::Incompatible.into());
            }
            Ok::<_, anyhow::Error>((
                peer_key, peer_nonce, peer_id, attempt, both_trusted, state.host_approval_only,
            ))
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
            if both_trusted {
                // Already-paired legacy peers still expect the symmetric trust acknowledgement.
                if !host_approval_only {
                    send_approval(stream).await?;
                    receive_approval(stream, PRE_AUTH_TIMEOUT).await?;
                }
                attempt.finish()?;
            } else {
                let code = sas(binding, client, host);
                match pairing {
                    Pairing::Host(approve) => {
                        let approved = tokio::time::timeout(PAIRING_TIMEOUT, approve(ApprovalRequest {
                            peer: peer_id,
                            code,
                            attempt: attempt.clone(),
                        }))
                        .await
                        .map_err(|_| PairingFailure::Expired)?;
                        ensure!(approved, PairingFailure::Declined);
                        attempt.finish()?;
                        send_approval(stream).await?;
                    }
                    Pairing::Client { show_code: Some(show_code), .. } => {
                        show_code(peer_id, code);
                        receive_approval(stream, PAIRING_TIMEOUT).await?;
                        attempt.finish()?;
                    }
                    Pairing::Client { show_code: None, .. } => return Err(NotPaired.into()),
                }
            }
            Ok((peer_id, both_trusted))
        } => result,
    }
}

async fn send_approval(stream: &mut sra_transport::Stream) -> Result<()> {
    stream
        .tx
        .send(Body::DevicePair(DevicePair {
            approved: Some(true),
            ..Default::default()
        }))
        .await
}

async fn receive_approval(
    stream: &mut sra_transport::Stream,
    deadline: std::time::Duration,
) -> Result<()> {
    let Body::DevicePair(peer) = tokio::time::timeout(deadline, stream.rx.receive())
        .await
        .map_err(|_| PairingFailure::Expired)??
    else {
        anyhow::bail!("expected pairing approval")
    };
    ensure!(peer.approved == Some(true), PairingFailure::Declined);
    Ok(())
}

fn check_version(peer: &DevicePair) -> Result<()> {
    if peer.protocol_version != sra_protocol::VERSION {
        return Err(sra_protocol::ProtocolError::Version.into());
    }
    Ok(())
}

#[test]
fn rejects_legacy_hello_before_trust() {
    for version in [0, 1, 2, 3, 4, sra_protocol::VERSION + 1] {
        let hello = DevicePair {
            protocol_version: version,
            ..Default::default()
        };
        let error = check_version(&hello).unwrap_err();
        assert!(matches!(
            error.downcast_ref::<sra_protocol::ProtocolError>(),
            Some(sra_protocol::ProtocolError::Version)
        ));
    }
    assert!(
        check_version(&DevicePair {
            protocol_version: sra_protocol::VERSION,
            ..Default::default()
        })
        .is_ok()
    );
}
