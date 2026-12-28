mod listen_socket;

use std::net::{SocketAddr, UdpSocket};
use std::sync::Arc;
use std::sync::mpsc;
use std::time::Duration;

use anyhow::{Context, Result, anyhow, ensure};
use quinn::crypto::rustls::{QuicClientConfig, QuicServerConfig};
use quinn::{Connection, Endpoint, RecvStream, SendStream, TransportConfig};
use rustls::client::danger::{HandshakeSignatureValid, ServerCertVerified, ServerCertVerifier};
use rustls::pki_types::{CertificateDer, PrivatePkcs8KeyDer, ServerName, UnixTime};
use rustls::{DigitallySignedStruct, SignatureScheme};
use sra_protocol::{Body, Envelope};
use sra_security::{DeviceId, Identity, Sequence, device_id};
use x509_parser::prelude::parse_x509_certificate;

const ALPN: &[u8] = b"sra/1";
const SERVER_NAME: &str = "sra.local";

#[derive(Debug)]
struct PinnedServer(DeviceId);

impl ServerCertVerifier for PinnedServer {
    fn verify_server_cert(
        &self,
        cert: &CertificateDer<'_>,
        intermediates: &[CertificateDer<'_>],
        _: &ServerName<'_>,
        _: &[u8],
        now: UnixTime,
    ) -> Result<ServerCertVerified, rustls::Error> {
        let invalid = || rustls::Error::InvalidCertificate(rustls::CertificateError::BadEncoding);
        let (rest, certificate) = parse_x509_certificate(cert.as_ref()).map_err(|_| invalid())?;
        let key = certificate.public_key();
        let public_key: &[u8; 32] = key
            .subject_public_key
            .data
            .as_ref()
            .try_into()
            .map_err(|_| invalid())?;
        if !rest.is_empty()
            || !intermediates.is_empty()
            || key.algorithm.algorithm.to_id_string() != "1.3.101.112"
        {
            return Err(invalid());
        }
        if device_id(public_key) != self.0 {
            return Err(rustls::Error::InvalidCertificate(
                rustls::CertificateError::ApplicationVerificationFailure,
            ));
        }
        let time = x509_parser::time::ASN1Time::from_timestamp(
            now.as_secs().try_into().map_err(|_| invalid())?,
        )
        .map_err(|_| invalid())?;
        if !certificate.validity().is_valid_at(time) {
            return Err(rustls::Error::InvalidCertificate(
                rustls::CertificateError::Expired,
            ));
        }
        Ok(ServerCertVerified::assertion())
    }

    fn verify_tls12_signature(
        &self,
        _: &[u8],
        _: &CertificateDer<'_>,
        _: &DigitallySignedStruct,
    ) -> Result<HandshakeSignatureValid, rustls::Error> {
        Err(rustls::Error::General("TLS 1.3 required".into()))
    }

    fn verify_tls13_signature(
        &self,
        message: &[u8],
        cert: &CertificateDer<'_>,
        signature: &DigitallySignedStruct,
    ) -> Result<HandshakeSignatureValid, rustls::Error> {
        rustls::crypto::verify_tls13_signature(
            message,
            cert,
            signature,
            &rustls::crypto::aws_lc_rs::default_provider().signature_verification_algorithms,
        )
    }

    fn supported_verify_schemes(&self) -> Vec<SignatureScheme> {
        vec![SignatureScheme::ED25519]
    }
}

// Interactive connections must release the single host slot promptly after
// an abrupt network loss. Keep the long-lived outer relay registration separate.
fn session_transport() -> Arc<TransportConfig> {
    transport(Duration::from_millis(2800), Duration::from_millis(650))
}

fn transport(idle: Duration, keep_alive: Duration) -> Arc<TransportConfig> {
    let mut config = TransportConfig::default();
    config
        .congestion_controller_factory(Arc::new(quinn::congestion::BbrConfig::default()))
        .max_concurrent_bidi_streams(5u32.into())
        .max_concurrent_uni_streams(0u32.into())
        .datagram_receive_buffer_size(Some(1024 * 1024))
        // Ten 1079-byte video shards plus Quinn bookkeeping leave room
        // for a short Opus burst before the next full shard can be queued.
        .datagram_send_buffer_size(12_000)
        .stream_receive_window((8u32 * 1024 * 1024).into())
        .max_idle_timeout(Some(idle.try_into().unwrap()))
        .keep_alive_interval(Some(keep_alive));
    Arc::new(config)
}

pub fn listen(address: SocketAddr, identity: &Identity) -> Result<Endpoint> {
    Ok(Endpoint::server(
        server_config(
            identity,
            transport(Duration::from_secs(60), Duration::from_secs(15)),
        )?,
        address,
    )?)
}

pub fn listen_with_release(
    address: SocketAddr,
    identity: &Identity,
) -> Result<(Endpoint, mpsc::Receiver<()>)> {
    let config = server_config(identity, session_transport())?;
    let runtime = quinn::default_runtime().context("no async runtime found")?;
    let socket = runtime.wrap_udp_socket(UdpSocket::bind(address)?)?;
    let (socket, released) = listen_socket::track(socket);
    let endpoint =
        Endpoint::new_with_abstract_socket(Default::default(), Some(config), socket, runtime)?;
    Ok((endpoint, released))
}

fn server_config(
    identity: &Identity,
    config_transport: Arc<TransportConfig>,
) -> Result<quinn::ServerConfig> {
    let der = PrivatePkcs8KeyDer::from(identity.pkcs8()?);
    let key = rcgen::KeyPair::from_pkcs8_der_and_sign_algo(&der, &rcgen::PKCS_ED25519)?;
    let cert = rcgen::CertificateParams::new(vec![SERVER_NAME.into()])?.self_signed(&key)?;
    let mut tls = rustls::ServerConfig::builder_with_provider(Arc::new(
        rustls::crypto::aws_lc_rs::default_provider(),
    ))
    .with_protocol_versions(&[&rustls::version::TLS13])?
    .with_no_client_auth()
    .with_single_cert(vec![cert.der().clone()], der.into())?;
    tls.alpn_protocols = vec![ALPN.to_vec()];
    let mut config = quinn::ServerConfig::with_crypto(Arc::new(QuicServerConfig::try_from(tls)?));
    config.transport_config(config_transport);
    Ok(config)
}

pub fn client(address: SocketAddr) -> Result<Endpoint> {
    Ok(Endpoint::client(address)?)
}

pub async fn connect(
    endpoint: &Endpoint,
    address: SocketAddr,
    host: DeviceId,
) -> Result<Connection> {
    connect_with_transport(
        endpoint,
        address,
        host,
        transport(Duration::from_secs(60), Duration::from_secs(15)),
    )
    .await
}

pub async fn connect_session(
    endpoint: &Endpoint,
    address: SocketAddr,
    host: DeviceId,
) -> Result<Connection> {
    connect_with_transport(endpoint, address, host, session_transport()).await
}

async fn connect_with_transport(
    endpoint: &Endpoint,
    address: SocketAddr,
    host: DeviceId,
    config_transport: Arc<TransportConfig>,
) -> Result<Connection> {
    let mut tls = rustls::ClientConfig::builder_with_provider(Arc::new(
        rustls::crypto::aws_lc_rs::default_provider(),
    ))
    .with_protocol_versions(&[&rustls::version::TLS13])?
    .dangerous()
    .with_custom_certificate_verifier(Arc::new(PinnedServer(host)))
    .with_no_client_auth();
    tls.alpn_protocols = vec![ALPN.to_vec()];
    let mut config = quinn::ClientConfig::new(Arc::new(QuicClientConfig::try_from(tls)?));
    config.transport_config(config_transport);
    Ok(endpoint.connect_with(config, address, SERVER_NAME)?.await?)
}

pub fn binding(connection: &Connection) -> Result<[u8; 32]> {
    let mut bytes = [0; 32];
    connection
        .export_keying_material(&mut bytes, b"EXPORTER-sra-v1", b"")
        .map_err(|_| anyhow!("could not derive TLS channel binding"))?;
    Ok(bytes)
}

#[repr(u8)]
#[derive(Clone, Copy)]
pub enum Channel {
    Control = 0,
    Input = 1,
    Graphics = 2,
    Clipboard = 3,
    File = 4,
}

const CHANNELS: [Channel; 5] = [
    Channel::Control,
    Channel::Input,
    Channel::Graphics,
    Channel::Clipboard,
    Channel::File,
];

pub struct Sender {
    stream: SendStream,
    sequence: Sequence,
}

impl Sender {
    /// A FIN is retransmitted until acknowledged. Keep the UDP bridge alive
    /// during this bounded wait, even when the peer is already unreachable.
    pub async fn finish_control(&mut self) {
        if self.stream.finish().is_ok() {
            let _ = tokio::time::timeout(Duration::from_millis(400), self.stream.stopped()).await;
        }
    }

    pub async fn send(&mut self, body: Body) -> Result<()> {
        self.send_paced(body, Duration::ZERO).await.map(|_| ())
    }

    /// Keep one framed message and sequence number across writes. Use absolute
    /// deadlines so QUIC blocking time replaces, rather than adds to, a gap.
    pub async fn send_paced(&mut self, body: Body, span: Duration) -> Result<Duration> {
        let envelope = Envelope {
            sequence: self.sequence.advance()?,
            body: Some(body),
        };
        let bytes = sra_protocol::encode(&envelope)?;
        if span.is_zero() || bytes.len() < 16 * 1024 {
            self.stream.write_all(&bytes).await?;
            return Ok(Duration::ZERO);
        }
        let batches = bytes.len().div_ceil(16 * 1024).clamp(2, 4);
        let start = tokio::time::Instant::now();
        let mut slept = Duration::ZERO;
        for (i, chunk) in bytes.chunks(bytes.len().div_ceil(batches)).enumerate() {
            let target = start + span * (i as u32) / (batches as u32 - 1);
            let now = tokio::time::Instant::now();
            if target > now {
                tokio::time::sleep_until(target).await;
                slept += now.elapsed();
            }
            self.stream.write_all(chunk).await?;
        }
        Ok(slept)
    }
}

pub struct Receiver {
    stream: RecvStream,
    sequence: Sequence,
    prefix: [u8; 4],
    prefix_read: usize,
    payload: Vec<u8>,
    payload_read: usize,
    limit: usize,
}

impl Receiver {
    // A partially received frame remains buffered if select! cancels the read.
    pub async fn receive(&mut self) -> Result<Body> {
        while self.prefix_read < 4 {
            self.prefix_read += self
                .stream
                .read(&mut self.prefix[self.prefix_read..])
                .await?
                .context("stream ended while reading frame header")?;
        }
        if self.payload.is_empty() {
            let length = sra_protocol::frame_length(self.prefix)?;
            ensure!(length <= self.limit, "frame exceeded channel limit");
            self.payload.resize(length, 0);
        }
        while self.payload_read < self.payload.len() {
            self.payload_read += self
                .stream
                .read(&mut self.payload[self.payload_read..])
                .await?
                .context("stream ended while reading frame payload")?;
        }
        let envelope = sra_protocol::decode(&self.payload)?;
        self.sequence.accept(envelope.sequence)?;
        self.prefix_read = 0;
        self.payload_read = 0;
        self.payload.clear();
        Ok(envelope.body.unwrap())
    }
}

pub struct Stream {
    pub tx: Sender,
    pub rx: Receiver,
}

impl Stream {
    fn new(tx: SendStream, rx: RecvStream, channel: Channel, host: bool) -> Result<Self> {
        let (priority, limit) = match channel {
            Channel::Input => (30, 64 * 1024),
            Channel::Control => (20, 8 * 1024 * 1024),
            Channel::Clipboard => (10, 2 * 1024 * 1024),
            Channel::Graphics if host => (0, 0),
            Channel::Graphics => (0, sra_protocol::MAX_MESSAGE),
            Channel::File => (-10, 2 * 1024 * 1024),
        };
        tx.set_priority(priority)?;
        Ok(Self {
            tx: Sender {
                stream: tx,
                sequence: Sequence::default(),
            },
            rx: Receiver {
                stream: rx,
                sequence: Sequence::default(),
                prefix: [0; 4],
                prefix_read: 0,
                payload: Vec::new(),
                payload_read: 0,
                limit,
            },
        })
    }
}

pub struct Channels {
    pub control: Stream,
    pub input: Stream,
    pub graphics: Stream,
    pub clipboard: Stream,
    pub file: Stream,
}

impl Channels {
    pub async fn establish(connection: &Connection, host: bool) -> Result<Self> {
        let mut streams = [None, None, None, None, None];
        for channel in CHANNELS {
            if host {
                let (tx, mut rx) = connection.accept_bi().await?;
                let mut tag = [0];
                rx.read_exact(&mut tag).await?;
                let index = tag[0] as usize;
                ensure!(
                    index < CHANNELS.len() && streams[index].is_none(),
                    "invalid or duplicate channel"
                );
                streams[index] = Some(Stream::new(tx, rx, CHANNELS[index], true)?);
            } else {
                let (mut tx, rx) = connection.open_bi().await?;
                tx.write_all(&[channel as u8]).await?;
                streams[channel as usize] = Some(Stream::new(tx, rx, channel, false)?);
            }
        }
        let [
            Some(control),
            Some(input),
            Some(graphics),
            Some(clipboard),
            Some(file),
        ] = streams
        else {
            unreachable!("all channels established")
        };
        Ok(Self {
            control,
            input,
            graphics,
            clipboard,
            file,
        })
    }
}
