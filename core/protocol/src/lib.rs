use prost::Message;
use thiserror::Error;

include!(concat!(env!("OUT_DIR"), "/sra.v1.rs"));

pub use envelope::Body;
pub const VERSION: u32 = 1;
pub const MAX_MESSAGE: usize = 48 * 1024 * 1024;
pub const AUDIO_PCM_BYTES: usize = 960;
pub const MAX_AUDIO_DATAGRAM: usize = 1024;

pub fn decode_audio(datagram: &[u8]) -> Option<AudioBlock> {
    if datagram.len() > MAX_AUDIO_DATAGRAM {
        return None;
    }
    let envelope = decode(datagram).ok()?;
    match envelope.body? {
        Body::AudioBlock(block)
            if envelope.sequence == 0
                && block.sequence != 0
                && block.instance.is_some_and(|instance| instance.value != 0)
                && block.pcm.len() == AUDIO_PCM_BYTES =>
        {
            Some(block)
        }
        _ => None,
    }
}

#[derive(Debug, Error)]
pub enum ProtocolError {
    #[error("invalid frame length")]
    Length,
    #[error("empty envelope")]
    Empty,
    #[error("no mutually supported protocol version")]
    Version,
    #[error(transparent)]
    Decode(#[from] prost::DecodeError),
}

pub fn frame_length(prefix: [u8; 4]) -> Result<usize, ProtocolError> {
    let length = u32::from_be_bytes(prefix) as usize;
    if !(1..=MAX_MESSAGE).contains(&length) {
        return Err(ProtocolError::Length);
    }
    Ok(length)
}

pub fn encode(message: &Envelope) -> Result<Vec<u8>, ProtocolError> {
    if message.body.is_none() {
        return Err(ProtocolError::Empty);
    }
    let length = message.encoded_len();
    if length > MAX_MESSAGE {
        return Err(ProtocolError::Length);
    }
    let mut frame = Vec::with_capacity(4 + length);
    frame.extend_from_slice(&(length as u32).to_be_bytes());
    message.encode(&mut frame).expect("Vec grows");
    Ok(frame)
}

pub fn decode(payload: &[u8]) -> Result<Envelope, ProtocolError> {
    if !(1..=MAX_MESSAGE).contains(&payload.len()) {
        return Err(ProtocolError::Length);
    }
    let envelope = Envelope::decode(payload)?;
    if envelope.body.is_none() {
        return Err(ProtocolError::Empty);
    }
    Ok(envelope)
}

pub fn capabilities(values: &[Capability]) -> CapabilitiesExchange {
    CapabilitiesExchange {
        min_version: VERSION,
        max_version: VERSION,
        capabilities: values.iter().map(|value| *value as i32).collect(),
    }
}

pub fn negotiate(
    local: &CapabilitiesExchange,
    peer: &CapabilitiesExchange,
) -> Result<CapabilitiesExchange, ProtocolError> {
    let version = local.max_version.min(peer.max_version);
    if version == 0 || version < local.min_version.max(peer.min_version) {
        return Err(ProtocolError::Version);
    }
    let mut capabilities: Vec<_> = local
        .capabilities
        .iter()
        .copied()
        .filter(|value| {
            peer.capabilities.contains(value)
                && Capability::try_from(*value).is_ok_and(|cap| cap != Capability::Unspecified)
        })
        .collect();
    capabilities.sort_unstable();
    capabilities.dedup();
    Ok(CapabilitiesExchange {
        min_version: version,
        max_version: version,
        capabilities,
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn bounded_pcm_datagram() {
        let mut block = AudioBlock {
            instance: Some(AppInstanceId { value: 42 }),
            sequence: 1,
            pcm: vec![7; AUDIO_PCM_BYTES],
        };
        let frame = |block: &AudioBlock| {
            encode(&Envelope {
                sequence: 0,
                body: Some(Body::AudioBlock(block.clone())),
            })
            .unwrap()
        };
        assert_eq!(decode_audio(&frame(&block)[4..]), Some(block.clone()));
        assert!(decode_audio(&[0; MAX_AUDIO_DATAGRAM + 1]).is_none());
        block.pcm.pop();
        assert!(decode_audio(&frame(&block)[4..]).is_none());
        block.pcm.push(7);
        block.sequence = 0;
        assert!(decode_audio(&frame(&block)[4..]).is_none());
    }

    #[test]
    fn framing_and_negotiation() {
        let local = capabilities(&[Capability::Qoi, Capability::Input]);
        let peer = capabilities(&[Capability::Qoi, Capability::Clipboard]);
        let envelope = Envelope {
            sequence: 1,
            body: Some(Body::CapabilitiesExchange(local.clone())),
        };
        let frame = encode(&envelope).unwrap();
        assert_eq!(
            frame_length(frame[..4].try_into().unwrap()).unwrap(),
            frame.len() - 4
        );
        assert_eq!(decode(&frame[4..]).unwrap(), envelope);
        assert!(frame_length(u32::MAX.to_be_bytes()).is_err());
        assert!(decode(&[8, 1]).is_err());
        assert_eq!(
            negotiate(&local, &peer).unwrap().capabilities,
            vec![Capability::Qoi as i32]
        );
        assert!(
            negotiate(
                &local,
                &CapabilitiesExchange {
                    min_version: 2,
                    max_version: 2,
                    ..peer
                }
            )
            .is_err()
        );
    }
}
