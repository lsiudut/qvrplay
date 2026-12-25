// QVR sends little-endian format metadata before each audio payload.
// Output mono signed PCM so both players can use their native audio sink.
use symphonia_codec_aac::AacDecoder;
use symphonia_core::{
    codecs::audio::{AudioCodecParameters, AudioDecoder, well_known::CODEC_ID_AAC},
    packet::PacketRef,
    units::{Duration, Timestamp},
};

pub struct Audio {
    pub stamp: i64,
    pub rate: u32,
    pub samples: Vec<i16>,
}

fn mulaw(byte: u8) -> i16 {
    let v = !byte;
    let magnitude = ((i32::from(v & 15) * 8 + 132) << ((v >> 4) & 7)) - 132;
    if v & 128 != 0 {
        -magnitude as i16
    } else {
        magnitude as i16
    }
}

fn alaw(byte: u8) -> i16 {
    let v = byte ^ 0x55;
    let segment = (v >> 4) & 7;
    let low = i16::from(v & 15) * 16;
    let magnitude = if segment == 0 {
        low + 8
    } else {
        (low + 264) << (segment - 1)
    };
    if v & 128 != 0 { magnitude } else { -magnitude }
}

#[derive(Default)]
pub(super) struct Decoder {
    aac: Option<(u16, Box<AacDecoder>)>,
}

impl Decoder {
    pub fn decode(
        &mut self,
        tag: [u8; 4],
        stamp: i64,
        format: [u8; 8],
        data: &[u8],
    ) -> Option<Audio> {
        if matches!(&tag, b"faac" | b"qaac" | b"0aac") {
            return self.aac(stamp, format, data);
        }
        linear(tag, stamp, format, data)
    }

    // One raw AAC-LC access unit or a group of ADTS frames per QVR packet.
    fn aac(&mut self, stamp: i64, format: [u8; 8], mut data: &[u8]) -> Option<Audio> {
        const RATES: &[u32] = &[
            96000, 88200, 64000, 48000, 44100, 32000, 24000, 22050, 16000, 12000, 11025, 8000,
        ];
        let mut rate = u32::from_le_bytes(format[..4].try_into().unwrap());
        let mut channels = u16::from_le_bytes([format[6], format[7]]);
        let mut samples = Vec::new();
        while !data.is_empty() {
            let frame = if data.len() >= 7 && data[0] == 255 && data[1] & 0xf6 == 0xf0 {
                if data[2] >> 6 != 1 || data[6] & 3 != 0 {
                    return None;
                }
                rate = *RATES.get(usize::from((data[2] >> 2) & 15))?;
                channels = u16::from(((data[2] & 1) << 2) | (data[3] >> 6));
                let header = if data[1] & 1 != 0 { 7 } else { 9 };
                let size = (usize::from(data[3] & 3) << 11)
                    | (usize::from(data[4]) << 3)
                    | usize::from(data[5] >> 5);
                let frame = data.get(header..size)?;
                data = &data[size..];
                frame
            } else {
                std::mem::take(&mut data)
            };
            if !(1..=2).contains(&channels)
                || rate > 48000
                || samples.len() >= rate as usize
                || frame.is_empty()
            {
                return None;
            }
            let index = RATES.iter().position(|&r| r == rate)? as u16;
            let config = (2 << 11) | (index << 7) | (channels << 3);
            if self.aac.as_ref().map(|a| a.0) != Some(config) {
                let mut params = AudioCodecParameters::new();
                params
                    .for_codec(CODEC_ID_AAC)
                    .with_extra_data(Box::new(config.to_be_bytes()));
                let decoder = AacDecoder::try_new(&params, &Default::default()).ok()?;
                self.aac = Some((config, Box::new(decoder)));
            }
            let packet = PacketRef::new(0, Timestamp::new(stamp), Duration::ZERO, frame);
            let audio = self.aac.as_mut()?.1.decode_ref(&packet).ok()?;
            let mut pcm = vec![0i16; audio.samples_interleaved()];
            audio.copy_to_slice_interleaved(&mut pcm);
            if channels == 1 {
                samples.extend(pcm);
            } else {
                samples.extend(
                    pcm.as_chunks::<2>()
                        .0
                        .iter()
                        .map(|p| ((i32::from(p[0]) + i32::from(p[1])) / 2) as i16),
                );
            }
        }
        (!samples.is_empty()).then_some(Audio {
            stamp,
            rate,
            samples,
        })
    }
}

fn linear(tag: [u8; 4], stamp: i64, format: [u8; 8], data: &[u8]) -> Option<Audio> {
    let rate = u32::from_le_bytes(format[..4].try_into().unwrap());
    let bits = u16::from_le_bytes([format[4], format[5]]);
    let channels = usize::from(u16::from_le_bytes([format[6], format[7]]));
    let pcm = matches!(&tag, b"pcm " | b"pcm\0");
    let width = if pcm && bits == 16 { 2 } else { 1 };
    if !(8000..=48000).contains(&rate)
        || !(1..=2).contains(&channels)
        || data.is_empty()
        || !data.len().is_multiple_of(width * channels)
        || data.len() > rate as usize * width * channels
    {
        return None;
    }
    let sample: fn(&[u8]) -> i16 = match &tag {
        b"g711" => |b| mulaw(b[0]),
        b"a711" => |b| alaw(b[0]),
        _ if pcm && bits == 16 => |b| i16::from_le_bytes([b[0], b[1]]),
        _ if pcm && bits == 8 => |b| (i16::from(b[0]) - 128) << 8,
        _ => return None,
    };
    let samples = data
        .chunks_exact(width * channels)
        .map(|frame| {
            if channels == 1 {
                sample(frame)
            } else {
                ((i32::from(sample(frame)) + i32::from(sample(&frame[width..]))) / 2) as i16
            }
        })
        .collect();
    Some(Audio {
        stamp,
        rate,
        samples,
    })
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::PacketReader;

    #[test]
    fn raw_and_adts_silence() {
        let mut decoder = Decoder::default();
        let data = [0xff, 0xf1, 0x60, 0x40, 0x01, 0x7f, 0xfc, 0, 0, 0x20, 7];
        let audio = decoder
            .decode(*b"faac", 0, [0; 8], &data.repeat(2))
            .unwrap();
        assert_eq!(audio.rate, 16000);
        assert_eq!(audio.samples, vec![0; 2048]);
        let format = [0x80, 0x3e, 0, 0, 16, 0, 1, 0];
        assert_eq!(
            decoder
                .decode(*b"qaac", 0, format, &data[7..])
                .unwrap()
                .samples
                .len(),
            1024
        );
        assert!(decoder.decode(*b"faac", 0, format, &data[..9]).is_none());
    }

    #[test]
    fn laws_and_mono_mix() {
        assert_eq!([0xff, 0x7f, 0, 0x80].map(mulaw), [0, 0, -32124, 32124]);
        assert_eq!([0xd5, 0x55, 0x2a, 0xaa].map(alaw), [8, -8, -32256, 32256]);
        let stereo = [0x40, 0x1f, 0, 0, 16, 0, 2, 0];
        let frame = linear(*b"pcm ", 0, stereo, &[0xff, 0x7f, 1, 0]).unwrap();
        assert_eq!(frame.samples, [16384]);
        assert!(linear(*b"pcm ", 0, stereo, &[0]).is_none());
        assert!(linear(*b"G726", 0, stereo, &[0; 4]).is_none());
    }

    #[test]
    fn both_audio_layouts_leave_video_aligned() {
        for extra in [0u32, 8] {
            let mut data = vec![0; 56];
            data[..4].copy_from_slice(b"G711");
            data[16] = 123;
            data[48..52].copy_from_slice(&extra.to_le_bytes());
            data[52..56].copy_from_slice(&(extra + 2).to_le_bytes());
            data.extend([0x40, 0x1f, 0, 0, 8, 0, 1, 0, 0xff, 0x80]);
            data.extend(b"q264");
            data.extend([0; 48]);
            data.extend([1, 0, 0, 0, 42]);
            let mut input = data.as_slice();
            let mut packets = PacketReader::new("test");
            let mut out = None;
            packets
                .read_with_audio(&mut input, &mut Some(&mut |f| out = Some(f)))
                .unwrap();
            let audio = out.unwrap();
            assert_eq!((audio.rate, audio.stamp), (8000, 123));
            assert_eq!(audio.samples, [0, 32124]);
            assert_eq!(packets.read(&mut input).unwrap().unwrap().bytes, [42]);
        }
    }
}
