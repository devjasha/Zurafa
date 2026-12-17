use serde::Deserialize;
use std::io::{Error, ErrorKind, Result};
use tokio::io::{AsyncRead, AsyncReadExt, AsyncWrite, AsyncWriteExt};

pub const MAX_FRAME: usize = 16 * 1024 * 1024;
/// Long enough for a phone to send a big image over a slow link.
const BODY_TIME: std::time::Duration = std::time::Duration::from_secs(300);

/// Client-to-daemon messages. Requests carry an id, fire-and-forget ones do not.
#[derive(Deserialize)]
#[serde(tag = "type", rename_all = "snake_case")]
pub enum Msg {
    Hello {
        id: u64,
        protocol: u32,
    },
    Ping {
        id: u64,
    },
    /// A page this pane previewed, with the files it uses, for a remote tab to show (see `preview.rs`).
    #[serde(rename = "preview.bundle")]
    PreviewBundle {
        id: u64,
        session: String,
        block: String,
        path: String,
    },
    Spawn {
        id: u64,
        cols: u16,
        rows: u16,
        cwd: Option<String>,
        command: Option<Vec<String>>,
        #[serde(default)]
        raw: bool,
    },
    /// Output after byte offset `since` (from an `output` event's `end`), for catching up after a reconnect.
    Attach {
        id: u64,
        terminal: String,
        #[serde(default)]
        since: u64,
    },
    Kill {
        id: u64,
        terminal: String,
    },
    Input {
        terminal: String,
        data: String,
    },
    /// Only the terminal's size owner changes the PTY; anyone else's size is kept for later.
    Resize {
        terminal: String,
        cols: u16,
        rows: u16,
    },
    /// Makes this connection the size owner, e.g. when the pane gets focus on its device.
    Claim {
        terminal: String,
        cols: Option<u16>,
        rows: Option<u16>,
    },
    /// This connection stopped showing the terminal, so its size no longer counts.
    Release {
        terminal: String,
    },
    /// Answers the pane's permission prompt `prompt`, whose menu the app showed (`options_hash`),
    /// with `key`: a digit, "yes" or "no". Replies `ok` when it typed, `stale` when the pane no
    /// longer shows that menu.
    #[serde(rename = "permission.answer")]
    PermissionAnswer {
        id: u64,
        terminal: String,
        prompt: String,
        options_hash: String,
        key: String,
    },
}

pub async fn read_frame<R: AsyncRead + Unpin>(r: &mut R) -> Result<Vec<u8>> {
    let len = r.read_u32().await? as usize;
    if len > MAX_FRAME {
        return Err(Error::new(ErrorKind::InvalidData, "frame too large"));
    }
    // Grows as bytes arrive, so a length alone reserves nothing; the wait for the next frame stays unbounded.
    let mut body = Vec::new();
    tokio::time::timeout(BODY_TIME, r.take(len as u64).read_to_end(&mut body)).await??;
    if body.len() < len {
        return Err(ErrorKind::UnexpectedEof.into());
    }
    Ok(body)
}

pub async fn write_frame<W: AsyncWrite + Unpin>(w: &mut W, body: &[u8]) -> Result<()> {
    if body.len() > MAX_FRAME {
        return Err(Error::new(ErrorKind::InvalidData, "frame too large"));
    }
    // One write: two would cross the phone's proxy as two TLS records and two packets.
    let mut frame = Vec::with_capacity(4 + body.len());
    frame.extend_from_slice(&(body.len() as u32).to_be_bytes());
    frame.extend_from_slice(body);
    w.write_all(&frame).await
}

#[cfg(test)]
mod tests {
    use super::*;

    #[tokio::test]
    async fn round_trip() {
        let mut wire = Vec::new();
        write_frame(&mut wire, br#"{"type":"ping","id":1}"#)
            .await
            .unwrap();
        write_frame(&mut wire, b"").await.unwrap();
        assert_eq!(&wire[..4], &[0, 0, 0, 22]);
        let mut r = &wire[..];
        assert_eq!(
            read_frame(&mut r).await.unwrap(),
            br#"{"type":"ping","id":1}"#
        );
        assert_eq!(read_frame(&mut r).await.unwrap(), b"");
        assert!(read_frame(&mut r).await.is_err());
    }

    #[tokio::test]
    async fn rejects_a_frame_cut_short() {
        let mut wire = 10u32.to_be_bytes().to_vec();
        wire.extend_from_slice(b"short");
        let err = read_frame(&mut &wire[..]).await.unwrap_err();
        assert_eq!(err.kind(), ErrorKind::UnexpectedEof);
    }

    #[tokio::test(start_paused = true)]
    async fn gives_up_on_a_frame_that_never_arrives() {
        let (mut client, mut server) = tokio::io::duplex(64);
        client.write_all(&10u32.to_be_bytes()).await.unwrap();
        let err = read_frame(&mut server).await.unwrap_err();
        assert_eq!(err.kind(), ErrorKind::TimedOut);
    }

    #[tokio::test]
    async fn rejects_oversize() {
        let wire = (MAX_FRAME as u32 + 1).to_be_bytes();
        let err = read_frame(&mut &wire[..]).await.unwrap_err();
        assert_eq!(err.kind(), ErrorKind::InvalidData);
    }
}
