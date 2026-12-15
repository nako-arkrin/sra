use std::io::{self, IoSliceMut};
use std::net::SocketAddr;
use std::pin::Pin;
use std::sync::{Arc, mpsc};
use std::task::{Context, Poll};

use quinn::udp::{RecvMeta, Transmit};
use quinn::{AsyncUdpSocket, UdpPoller};

pub(super) fn track(
    socket: Arc<dyn AsyncUdpSocket>,
) -> (Arc<dyn AsyncUdpSocket>, mpsc::Receiver<()>) {
    let (release, released) = mpsc::channel();
    (
        Arc::new(TrackedSocket {
            socket,
            _release: release,
        }),
        released,
    )
}

#[derive(Debug)]
struct TrackedSocket {
    // The receiver disconnects only after the underlying socket drops.
    socket: Arc<dyn AsyncUdpSocket>,
    _release: mpsc::Sender<()>,
}

#[derive(Debug)]
struct TrackedPoller {
    // A Quinn poller can hold its own reference to the underlying socket.
    poller: Pin<Box<dyn UdpPoller>>,
    _socket: Arc<TrackedSocket>,
}

impl UdpPoller for TrackedPoller {
    fn poll_writable(mut self: Pin<&mut Self>, cx: &mut Context) -> Poll<io::Result<()>> {
        self.poller.as_mut().poll_writable(cx)
    }
}

impl AsyncUdpSocket for TrackedSocket {
    fn create_io_poller(self: Arc<Self>) -> Pin<Box<dyn UdpPoller>> {
        Box::pin(TrackedPoller {
            poller: self.socket.clone().create_io_poller(),
            _socket: self,
        })
    }

    fn try_send(&self, transmit: &Transmit) -> io::Result<()> {
        self.socket.try_send(transmit)
    }

    fn poll_recv(
        &self,
        cx: &mut Context,
        bufs: &mut [IoSliceMut<'_>],
        meta: &mut [RecvMeta],
    ) -> Poll<io::Result<usize>> {
        self.socket.poll_recv(cx, bufs, meta)
    }

    fn local_addr(&self) -> io::Result<SocketAddr> {
        self.socket.local_addr()
    }

    fn max_transmit_segments(&self) -> usize {
        self.socket.max_transmit_segments()
    }

    fn max_receive_segments(&self) -> usize {
        self.socket.max_receive_segments()
    }

    fn may_fragment(&self) -> bool {
        self.socket.may_fragment()
    }
}
