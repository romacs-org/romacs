//! Frozen frames past 64 MiB: a region crosses on both systems as a sealed
//! memfd does on Linux, while the receiver still copies no region of the
//! wrong size, with holes or past the machine's memory.
use super::{Delivery, FLAG_REGION, Kind, Payload, Peer, Received, packet};
use crate::frozen::Backing;
use std::os::fd::{AsFd, BorrowedFd};
use std::sync::Arc;

const MIB_64: usize = 64 << 20;

/// PAYLOAD sent as a Result by a peer dropped before the frame is read.
fn crossed(payload: &Payload) -> Payload {
    let (receiver, sender) = crate::host::socketpair().unwrap();
    let mut peer = Peer::new(receiver);
    Peer::new(sender).send(Kind::Result, 4, payload, Delivery::Now).unwrap();
    assert!(matches!(peer.receive(&mut |_| unreachable!()).unwrap(), Received::Frame(_)));
    peer.inbox.pop_front().unwrap().payload
}

fn crossed_inline(bytes: Vec<u8>) -> Arc<Vec<u8>> {
    match crossed(&Payload::Frozen(Backing::Inline(Arc::new(bytes)))) {
        Payload::Frozen(Backing::Inline(got)) => got,
        _ => panic!("a frozen region did not arrive as private bytes"),
    }
}

/// What a hand-made region frame of LEN beside FD arrives as.
fn received(len: u64, fd: BorrowedFd<'_>) -> Payload {
    let (receiver, sender) = crate::host::socketpair().unwrap();
    let mut peer = Peer::new(receiver);
    crate::host::send_packet(sender.as_fd(), &packet(Kind::Result, 5, FLAG_REGION, &len.to_le_bytes()), Some(fd), || Ok(false)).unwrap();
    assert!(matches!(peer.receive(&mut |_| unreachable!()).unwrap(), Received::Frame(_)));
    peer.inbox.pop_front().unwrap().payload
}

fn assert_unreadable(payload: &Payload) {
    assert!(matches!(payload, Payload::Unreadable(reason) if reason.contains("unreadable")));
}

/// macOS sends every frozen value inline, so past one packet in a region:
/// none is refused at 64 MiB, and each forwards after its sender is gone.
#[test]
fn frozen_regions_cross_and_forward_past_64_mib() {
    for len in [MIB_64 - 1, MIB_64, MIB_64 + 1] {
        let bytes: Vec<u8> = (0..251).cycle().take(len).collect();
        let first = crossed_inline(bytes.clone());
        assert!(*first == bytes, "{len} bytes changed crossing");
        assert!(*crossed_inline(Vec::clone(&first)) == bytes, "{len} bytes changed forwarding");
    }
}

#[test]
fn a_region_of_another_size_is_unreadable() {
    let region = crate::host::packet_region(&vec![7; 1 << 20]).unwrap();
    for len in [1024, 1 << 19, (1 << 20) + 8] {
        assert_unreadable(&received(len, region.as_fd()));
    }
}

/// A length past physical memory is refused before the region is mapped.
#[test]
fn a_length_past_physical_memory_is_unreadable() {
    let [memory, ..] = crate::host::memory_info().unwrap();
    let region = crate::host::packet_region(&[7; 64]).unwrap();
    assert_unreadable(&received(memory + 8, region.as_fd()));
}

/// A peer that only sized a region claims memory it never wrote.
#[cfg(target_os = "linux")]
#[test]
fn a_sized_but_unwritten_region_is_unreadable() {
    let writer = romacs_record::RegionWriter::create(1 << 30).unwrap();
    assert_unreadable(&received(1 << 30, writer.fd()));
}

/// Linux's immutable fast path stays as it was: past 64 MiB a frozen
/// value is a sealed memfd, sent as one packet and taken as it is.
#[cfg(target_os = "linux")]
#[test]
fn linux_sealed_frames_past_64_mib_are_unchanged() {
    use super::{FLAG_SEALED, WIRE, Wire, wire};
    let bytes: Vec<u8> = (0..253).cycle().take(MIB_64 + 1).collect();
    let backing = Backing::new(bytes.clone()).unwrap();
    assert!(matches!(backing, Backing::Sealed(_)));
    let payload = Payload::Frozen(backing);
    assert!(matches!(wire(Kind::Result, &payload, WIRE).unwrap(), Wire::Packet { flags: FLAG_SEALED, fd: Some(_), .. }));
    let Payload::Frozen(Backing::Sealed(file)) = crossed(&payload) else { panic!("not taken as sealed") };
    assert!(crate::host::read_sealed(&file).unwrap() == bytes);
}
