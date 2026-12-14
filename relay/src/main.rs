use std::collections::HashSet;
use std::net::SocketAddr;

use anyhow::{Context, Result, ensure};
use sra_security::{DeviceId, Identity};

#[tokio::main]
async fn main() -> Result<()> {
    let mut args = std::env::args().skip(1);
    let seed_file = args.next().context(
        "usage: sra-relay SEED_FILE LISTEN_ADDRESS ALLOWED_DEVICE_ID [ALLOWED_DEVICE_ID ...]",
    )?;
    let address: SocketAddr = args.next().context("missing listen address")?.parse()?;
    let allowed: HashSet<DeviceId> = args
        .map(|value| {
            let mut id = [0; 32];
            hex::decode_to_slice(value, &mut id)?;
            Ok::<_, hex::FromHexError>(id)
        })
        .collect::<Result<_, _>>()?;
    ensure!(!allowed.is_empty(), "specify at least one allowed device");
    let seed = std::fs::read(seed_file)?;
    let seed: [u8; 32] = seed
        .try_into()
        .map_err(|_| anyhow::anyhow!("expected a 32-byte relay seed file"))?;
    let identity = Identity::from_seed(&seed);
    let endpoint = sra_transport::listen(address, &identity)?;
    println!(
        "Relay {} listening on {}",
        hex::encode(identity.id()),
        endpoint.local_addr()?
    );
    sra_relay::serve(endpoint, allowed).await;
    Ok(())
}
