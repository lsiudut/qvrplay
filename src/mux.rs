// libavformat operates synchronously on these callbacks. Rust retains ownership
// of the stream and the destination, including the private temporary file.
use anyhow::{Result, ensure};
use std::ffi::c_void;
use std::io::{Cursor, Read, Seek, SeekFrom, Write};

unsafe extern "C" {
    fn remux_video(io: *mut c_void, hevc: bool, fps: i32, transport: bool) -> i32;
}

trait Output: Write + Seek {}
impl<T: Write + Seek> Output for T {}

struct Io<'a> {
    next: &'a mut dyn FnMut() -> Result<Option<Vec<u8>>>,
    chunk: Cursor<Vec<u8>>,
    output: &'a mut dyn Output,
    error: Option<anyhow::Error>,
    eof: bool,
}

impl Io<'_> {
    fn read(&mut self, buf: &mut [u8]) -> Result<usize> {
        loop {
            let n = self.chunk.read(buf)?;
            if n > 0 || self.eof {
                return Ok(n);
            }
            match (self.next)()? {
                Some(bytes) => self.chunk = Cursor::new(bytes),
                None => self.eof = true,
            }
        }
    }

    // Preserve the original recorder or filesystem error across the C ABI.
    fn attempt<T: From<i8>>(&mut self, op: impl FnOnce(&mut Self) -> Result<T>) -> T {
        if self.error.is_some() {
            return T::from(-1);
        }
        op(self).unwrap_or_else(|e| {
            self.error = Some(e);
            T::from(-1)
        })
    }
}

// SAFETY: remux_video borrows the Io until it returns, never calls back
// concurrently, and provides a valid buffer for the duration of each call.
#[unsafe(no_mangle)]
unsafe extern "C" fn mux_read(io: *mut c_void, data: *mut u8, size: i32) -> i32 {
    let io = unsafe { &mut *io.cast::<Io>() };
    let buf = unsafe { std::slice::from_raw_parts_mut(data, size as usize) };
    io.attempt(|io| Ok(io.read(buf)? as i32))
}

#[unsafe(no_mangle)]
unsafe extern "C" fn mux_write(io: *mut c_void, data: *const u8, size: i32) -> i32 {
    let io = unsafe { &mut *io.cast::<Io>() };
    let buf = unsafe { std::slice::from_raw_parts(data, size as usize) };
    io.attempt(|io| {
        io.output.write_all(buf)?;
        Ok(size)
    })
}

#[unsafe(no_mangle)]
unsafe extern "C" fn mux_seek(io: *mut c_void, offset: i64) -> i64 {
    let io = unsafe { &mut *io.cast::<Io>() };
    io.attempt(|io| Ok(io.output.seek(SeekFrom::Start(offset as u64))? as i64))
}

pub enum Container {
    Mp4,
    TransportStream,
}

pub fn write(
    output: &mut (impl Write + Seek),
    container: Container,
    hevc: bool,
    fps: i32,
    mut next: impl FnMut() -> Result<Option<Vec<u8>>>,
) -> Result<()> {
    let mut io = Io {
        next: &mut next,
        chunk: Cursor::default(),
        output,
        error: None,
        eof: false,
    };
    let result = unsafe {
        remux_video(
            std::ptr::from_mut(&mut io).cast(),
            hevc,
            fps,
            matches!(container, Container::TransportStream),
        )
    };
    if let Some(error) = io.error {
        return Err(error);
    }
    ensure!(
        result >= 0 && io.eof,
        "Could not package video (libavformat {result})"
    );
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;
    const H264: &[u8] = include_bytes!("../assets/demo.h264");
    const HEVC: &[u8] = include_bytes!("../tests/sample.hevc");

    #[test]
    fn mp4_from_fragmented_annex_b() {
        for (src, hevc, config, frames) in [(H264, false, b"avcC", 20), (HEVC, true, b"hvcC", 12)] {
            let mut chunks = src.chunks(137);
            let mut output = Cursor::new(Vec::new());
            write(&mut output, Container::Mp4, hevc, 10, || {
                Ok(chunks.next().map(<[u8]>::to_vec))
            })
            .unwrap();
            let bytes = output.into_inner();
            assert_eq!(&bytes[4..8], b"ftyp");
            assert!(bytes.windows(4).any(|s| s == config));
            if hevc {
                // The HEVC fixture has B-frames, requiring composition offsets.
                assert!(bytes.windows(4).any(|s| s == b"ctts"));
            }
            // The finalized MP4 sample-size box includes every access unit,
            // including the last one buffered by the parser until EOF.
            let stsz = bytes.windows(4).rposition(|s| s == b"stsz").unwrap();
            let count = u32::from_be_bytes(bytes[stsz + 12..stsz + 16].try_into().unwrap());
            assert_eq!(count, frames);
        }
    }

    #[test]
    fn recorder_error_does_not_finalize_a_partial_stream() {
        let mut output = Cursor::new(Vec::new());
        let mut chunks = std::iter::repeat_n(H264, 4);
        let err = write(&mut output, Container::Mp4, false, 10, || {
            match chunks.next() {
                Some(bytes) => Ok(Some(bytes.to_vec())),
                None => anyhow::bail!("Recording interrupted"),
            }
        })
        .unwrap_err();
        assert_eq!(err.to_string(), "Recording interrupted");
    }

    #[test]
    fn invalid_input_fails() {
        let mut data = Some(vec![0; 128]);
        assert!(
            write(
                &mut Cursor::new(Vec::new()),
                Container::Mp4,
                false,
                10,
                || Ok(data.take())
            )
            .is_err()
        );
    }

    #[test]
    fn output_errors_reach_the_caller() {
        let mut data = Some(HEVC.to_vec());
        let mut short = Cursor::new([0u8; 128]);
        let err = write(&mut short, Container::Mp4, true, 10, || Ok(data.take())).unwrap_err();
        assert_eq!(
            err.downcast_ref::<std::io::Error>().unwrap().kind(),
            std::io::ErrorKind::WriteZero
        );
    }
}
