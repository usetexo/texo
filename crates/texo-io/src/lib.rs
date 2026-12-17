//! Bounded async IO shared by ctx transport implementations.

pub mod root_lease;

/// Coalesce frames already queued without waiting for another frame or a timer.
/// Flush each ready batch, keeping sparse responses and keyboard input immediate.
pub async fn write_queued<W: tokio::io::AsyncWrite + Unpin>(
    output: W,
    mut frames: tokio::sync::mpsc::Receiver<Vec<u8>>,
) -> std::io::Result<()> {
    use tokio::io::{AsyncWriteExt, BufWriter};
    let mut output = BufWriter::with_capacity(128 * 1024, output);
    while let Some(first) = frames.recv().await {
        let mut bytes = first.len();
        output.write_all(&first).await?;
        for _ in 1..16 {
            if bytes >= 256 * 1024 {
                break;
            }
            let Ok(frame) = frames.try_recv() else { break };
            bytes += frame.len();
            output.write_all(&frame).await?;
        }
        output.flush().await?;
    }
    output.flush().await
}

#[cfg(test)]
mod io_tests {
    use super::*;
    use texo_proto::stdio::{T_DATA_OUT, encode};
    use std::{
        pin::Pin,
        task::{Context, Poll},
        time::Duration,
    };
    use tokio::io::{AsyncReadExt, AsyncWrite};

    #[derive(Default)]
    struct CountWrites {
        bytes: Vec<u8>,
        calls: usize,
    }
    impl AsyncWrite for CountWrites {
        fn poll_write(
            mut self: Pin<&mut Self>,
            _: &mut Context<'_>,
            bytes: &[u8],
        ) -> Poll<std::io::Result<usize>> {
            self.calls += 1;
            self.bytes.extend_from_slice(bytes);
            Poll::Ready(Ok(bytes.len()))
        }
        fn poll_flush(self: Pin<&mut Self>, _: &mut Context<'_>) -> Poll<std::io::Result<()>> {
            Poll::Ready(Ok(()))
        }
        fn poll_shutdown(self: Pin<&mut Self>, _: &mut Context<'_>) -> Poll<std::io::Result<()>> {
            Poll::Ready(Ok(()))
        }
    }

    #[tokio::test]
    async fn ready_batches_reduce_writes_and_preserve_all_frame_bytes() {
        let (tx, rx) = tokio::sync::mpsc::channel(128);
        let mut expected = Vec::new();
        for i in 0..128 {
            let frame = encode(i, T_DATA_OUT, &vec![i as u8; 32 * 1024]);
            expected.extend_from_slice(&frame);
            tx.send(frame).await.unwrap();
        }
        drop(tx);
        let mut sink = CountWrites::default();
        write_queued(&mut sink, rx).await.unwrap();
        assert_eq!(sink.bytes, expected);
        assert!(
            sink.calls <= 64,
            "{} writes for 128 ready frames",
            sink.calls
        );
        eprintln!(
            "queued transfer: {} bytes, 128 frames -> {} underlying writes",
            expected.len(),
            sink.calls
        );
    }

    #[tokio::test]
    async fn sparse_input_is_flushed_without_waiting_for_a_next_frame() {
        let (tx, rx) = tokio::sync::mpsc::channel(8);
        let (output, mut input) = tokio::io::duplex(16);
        let task = tokio::spawn(write_queued(output, rx));
        tx.send(b"key".to_vec()).await.unwrap();
        let mut key = [0; 3];
        tokio::time::timeout(Duration::from_secs(1), input.read_exact(&mut key))
            .await
            .unwrap()
            .unwrap();
        assert_eq!(&key, b"key");
        drop(tx);
        task.await.unwrap().unwrap();
    }

    #[tokio::test]
    async fn fragmented_backpressured_writes_and_broken_readers_are_handled() {
        let (tx, rx) = tokio::sync::mpsc::channel(8);
        let expected: Vec<u8> = (0..1024 * 1024).map(|i| (i % 251) as u8).collect();
        for chunk in expected.chunks(128 * 1024) {
            tx.send(chunk.to_vec()).await.unwrap();
        }
        drop(tx);
        let (output, mut input) = tokio::io::duplex(127);
        let writer = tokio::spawn(write_queued(output, rx));
        let mut got = Vec::new();
        input.read_to_end(&mut got).await.unwrap();
        writer.await.unwrap().unwrap();
        assert_eq!(got, expected);
        let (tx, rx) = tokio::sync::mpsc::channel(1);
        let (output, input) = tokio::io::duplex(1);
        drop(input);
        tx.send(vec![1]).await.unwrap();
        drop(tx);
        assert!(write_queued(output, rx).await.is_err());
    }
}
